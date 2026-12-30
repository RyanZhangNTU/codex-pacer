#if os(Windows)
import Foundation
import PacerCore

/// Runs the installed OpenCode CLI through `opencode api`, which uses the
/// user's existing shared-service sign-in. A missing CLI or non-zero exit is
/// reported as unavailable; Pacer keeps any previous good quota reading.
struct WindowsOpenCodeLocalHost: OpenCodeLocalHost {
    func runOpenCode(_ arguments: [String], timeout: TimeInterval) async -> OpenCodeCommandOutcome {
        guard let executable = Self.discover(), let data = await WindowsSubprocess.capture(
            executable: executable, arguments: arguments, timeout: timeout, limit: OpenCodeGoUsage.maximumBytes) else {
            return .unavailable
        }
        return .output(data, status: 0)
    }

    static func discover(environment: [String: String] = ProcessInfo.processInfo.environment,
                         home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let custom = environment["OPENCODE_BIN"], !custom.isEmpty {
            candidates.append(URL(fileURLWithPath: custom))
        }
        candidates.append(home.appendingPathComponent(".opencode/bin/opencode.exe"))
        candidates.append(home.appendingPathComponent(".local/bin/opencode.exe"))
        let path = environment["PATH"] ?? environment["Path"] ?? ""
        for directory in path.split(separator: ";") {
            candidates.append(URL(fileURLWithPath: String(directory)).appendingPathComponent("opencode.exe"))
            candidates.append(URL(fileURLWithPath: String(directory)).appendingPathComponent("opencode.cmd"))
        }
        var seen = Set<String>()
        return candidates.first { url in
            seen.insert(url.standardizedFileURL.path).inserted && fm.isExecutableFile(atPath: url.path)
        }
    }
}
#endif
