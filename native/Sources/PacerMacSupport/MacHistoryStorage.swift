import Darwin
import Foundation
import PacerCore

package struct MacHistoryStorage: HistoryStorage {
    private let directory: URL
    private let files: MacProgressPluginStorage

    package init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CodexPacerIsland", isDirectory: true)) {
        directory = root.appendingPathComponent("History", isDirectory: true)
        files = MacProgressPluginStorage(profile: root)
    }

    // Bound the lifetime of Foundation's temporary file buffers and JSON objects.
    package func withImportBatch(_ body: () throws -> Void) rethrows {
        try autoreleasepool(invoking: body)
    }

    package func prepare() throws {
        try files.validate(directory)
        if !files.exists(directory) { try files.createDirectory(directory, permissions: 0o700) }
        guard files.isDirectory(directory) else { throw CocoaError(.fileWriteNoPermission) }
        try files.requirePrivate(directory, directory: true)
    }
    private func file(_ name: String) throws -> URL {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.utf8.contains(0) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        try files.requirePrivate(directory, directory: true)
        return directory.appendingPathComponent(name)
    }
    package func names() throws -> Set<String> { try files.names(in: directory) }
    private func limit(_ name: String) -> Int {
        name.hasPrefix("import.") && name.hasSuffix(".checkpoints") ? 64 << 20 : 2 << 20
    }
    package func read(_ name: String) throws -> Data {
        let url = try file(name)
        try files.requirePrivate(url, directory: false)
        let bytes = try files.read(url, maximumBytes: limit(name))
        guard bytes.count <= limit(name) else { throw CocoaError(.fileReadTooLarge) }
        return bytes
    }
    package func replace(_ name: String, with bytes: Data) throws {
        guard bytes.count <= limit(name) else { throw CocoaError(.fileWriteUnknown) }
        try files.replace(file(name), with: bytes, permissions: 0o600)
    }
    package func remove(_ name: String) throws { try files.remove(file(name)) }
}
extension MacFileSystem: HistoryOriginalFiles {
    package func original(_ file: URL, under home: URL, identity: String, offset: UInt64, limit: Int) throws -> Data {
        let parts = file.standardizedFileURL.pathComponents, root = home.standardizedFileURL.pathComponents
        guard parts.starts(with: root), parts.count > root.count, offset <= UInt64(Int64.max), (1...8 << 20).contains(limit)
        else { throw CocoaError(.fileReadNoPermission) }
        let directory = O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC
        var parent = open(home.path, directory)
        guard parent >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(parent) }
        for component in parts.dropFirst(root.count).dropLast() {
            let next = openat(parent, component, directory)
            guard next >= 0 else { throw CocoaError(.fileReadNoPermission) }
            close(parent); parent = next
        }
        let fd = openat(parent, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_uid == getuid(),
              before.st_nlink == 1, "\(before.st_dev):\(before.st_ino)" == identity else { throw CocoaError(.fileReadNoPermission) }
        try handle.seek(toOffset: offset)
        let bytes = try handle.read(upToCount: limit) ?? Data()
        guard fstat(fd, &after) == 0, before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw CocoaError(.fileReadUnknown) }
        return bytes
    }
}
