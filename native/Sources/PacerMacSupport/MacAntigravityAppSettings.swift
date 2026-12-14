import Darwin
import Foundation
import PacerCore

/// Follows Antigravity's atomic file replacements. Only the stamp and the
/// guide's visibility survive a read.
package actor MacAntigravityAppSettings {
    private let url: URL
    private var stamp: PlatformFileMetadata?
    private var explicitlyOff = false
    private var destinations: [String] = []

    package init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Antigravity", isDirectory: true)) {
        url = directory.appendingPathComponent(AntigravityAppSettings.filename, isDirectory: false)
    }

    package func isExplicitlyOff() -> Bool { load(); return explicitlyOff }

    /// Antigravity's SSH list. While Antigravity replaces the file, the last list stands.
    package func sshDestinations() -> [String] { load(); return destinations }

    private func load() {
        let current = MacFileSystem().metadata(url)
        guard current != stamp else { return }
        stamp = nil
        explicitlyOff = false
        let limit = AntigravityAppSettings.maximumBytes
        guard let current, current.isRegularFile, current.size <= UInt64(limit) else { destinations = []; return }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let data = try? handle.read(upToCount: Int(current.size) + 1), data.count == current.size,
              MacFileSystem().metadata(url) == current else { return }
        stamp = current
        // Antigravity treats any non-"true" value as off. Only offer the
        // guide when its settings actually contain the string "false".
        if AntigravityAppSettings.keepsRunning(data, platformDefault: true) == false {
            let key = AntigravityAppSettings.runInBackgroundKey
            let value = try? JSONFieldView.document(data, maximumBytes: limit).fields([key])[key]
            explicitlyOff = value?.string(limit: 8) == "false"
        }
        destinations = AntigravityAppSettings.sshDestinations(data)
    }
}
