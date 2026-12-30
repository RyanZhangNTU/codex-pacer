import Foundation
import PacerCore

/// Runs the user's own `opencode` CLI through its documented `api` command.
/// The CLI talks to its shared service with the credentials it already owns;
/// Pacer never reads OpenCode's database for secrets or stores a Go API key.
package struct MacOpenCodeLocalHost: OpenCodeLocalHost {
    private let executable: URL?

    package init(executable: URL? = MacOpenCodeLocalHost.discover()) {
        self.executable = executable
    }

    package static func discover(environment: [String: String] = ProcessInfo.processInfo.environment,
                                 home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let custom = environment["OPENCODE_BIN"], custom.hasPrefix("/") {
            candidates.append(URL(fileURLWithPath: custom))
        }
        candidates.append(home.appendingPathComponent(".opencode/bin/opencode"))
        candidates.append(home.appendingPathComponent(".local/bin/opencode"))
        candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/opencode"))
        candidates.append(URL(fileURLWithPath: "/usr/local/bin/opencode"))
        for directory in (environment["PATH"] ?? "").split(separator: ":") {
            candidates.append(URL(fileURLWithPath: String(directory)).appendingPathComponent("opencode"))
        }
        var seen = Set<String>()
        return candidates.first { url in
            seen.insert(url.standardizedFileURL.path).inserted && fm.isExecutableFile(atPath: url.path)
        }
    }

    package func runOpenCode(_ arguments: [String], timeout: TimeInterval) async -> OpenCodeCommandOutcome {
        guard let executable else { return .unavailable }
        return await withCheckedContinuation { continuation in
            let state = LockedCompletion(continuation)
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            var environment = ProcessInfo.processInfo.environment
            environment["NO_COLOR"] = "1"
            process.environment = environment
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            process.terminationHandler = { finished in
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                state.finish(data: data, status: finished.terminationStatus, timedOut: state.didTimeOut)
            }
            do { try process.run() } catch {
                state.finish(data: nil, status: -1, timedOut: false, unavailable: true)
                return
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(1, timeout)) {
                state.timeOut()
                if process.isRunning { process.terminate() }
            }
        }
    }
}

private final class LockedCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<OpenCodeCommandOutcome, Never>?
    private var timedOut = false
    private var finished = false

    init(_ continuation: CheckedContinuation<OpenCodeCommandOutcome, Never>) { self.continuation = continuation }
    var didTimeOut: Bool { lock.lock(); defer { lock.unlock() }; return timedOut }
    func timeOut() { lock.lock(); timedOut = true; lock.unlock() }

    func finish(data: Data?, status: Int32, timedOut: Bool, unavailable: Bool = false) {
        lock.lock()
        guard !finished, let continuation else { lock.unlock(); return }
        finished = true
        self.continuation = nil
        lock.unlock()
        if unavailable { continuation.resume(returning: .unavailable) }
        else if timedOut { continuation.resume(returning: .timedOut) }
        else { continuation.resume(returning: .output(data ?? Data(), status: status)) }
    }
}
