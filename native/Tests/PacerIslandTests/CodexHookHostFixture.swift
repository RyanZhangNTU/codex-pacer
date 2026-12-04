import Foundation
@testable import PacerCore
@testable import PacerIsland
import PacerMacSupport
import XCTest

/// Runs the real client and coordinator with a local JSON-RPC transport.
final class CodexHookHostFixture: ChildProcessLauncher, @unchecked Sendable {
    struct Call: Equatable {
        let home: String
        let method: String
    }

    private let lock = NSLock()
    private var selections = 0
    private var launches: [ChildProcessRequest] = []
    private var requests: [Call] = []
    private var failures: [Int] = []
    private var failUninstall = false
    private var waits: [UUID: (delay: TimeInterval, continuation: AsyncStream<Void>.Continuation)] = [:]
    private var uptime: TimeInterval = 0
    private var pendingInstall = false
    private var selectedExecutable: URL?
    private var holdsRetryCancellation = false
    private var retryCancellation: CheckedContinuation<Void, Never>?

    var selectionCount: Int { lock.withLock { selections } }
    var clientLaunches: [ChildProcessRequest] { lock.withLock { launches } }
    var calls: [Call] { lock.withLock { requests } }
    var retryWaiting: Bool { lock.withLock { waits.values.contains { $0.delay == 2 || $0.delay == 10 } } }
    var retryCancellationWaiting: Bool { lock.withLock { retryCancellation != nil } }
    var scheduledRetryWaiting: Bool { lock.withLock { waits.values.contains { $0.delay == 600 } } }
    func advance(_ seconds: TimeInterval) { lock.withLock { uptime += seconds } }
    func failHookReads(_ codes: [Int]) { lock.withLock { failures = codes } }
    func failNextUninstall() { lock.withLock { failUninstall = true } }
    func awaitApprovalOnInstall() { lock.withLock { pendingInstall = true } }
    func selectExecutable(_ url: URL) { lock.withLock { selectedExecutable = url } }
    func holdRetryCancellation() { lock.withLock { holdsRetryCancellation = true } }
    func releaseRetryCancellation() {
        let continuation = lock.withLock {
            holdsRetryCancellation = false
            defer { retryCancellation = nil }
            return retryCancellation
        }
        continuation?.resume()
    }
    func releaseRetry(after delay: TimeInterval) {
        lock.withLock {
            for wait in waits.values where wait.delay == delay { wait.continuation.finish() }
        }
    }

    var dependencies: CodexHookHostDependencies {
        .init(makePlatform: { Platform(mac: MacCodexHookPlatform(launcher: $0), fixture: self, didSelectExecutable: $1) },
              clock: { self.lock.withLock { self.uptime } }, sleeper: { try await self.sleep($0) })
    }

    private func sleep(_ delay: TimeInterval) async throws {
        guard delay == 2 || delay == 10 || delay == 600 else { try await Task.sleep(for: .seconds(delay)); return }
        let id = UUID()
        let channel = AsyncStream<Void>.makeStream()
        lock.withLock { waits[id] = (delay, channel.continuation) }
        for await _ in channel.stream {}
        lock.withLock { waits[id] = nil }
        if Task.isCancelled, delay == 2 || delay == 10 {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    if holdsRetryCancellation { retryCancellation = continuation }
                    else { continuation.resume() }
                }
            }
        }
        try Task.checkCancellation()
    }

    private struct Platform: CodexHookPlatform {
        let mac: MacCodexHookPlatform
        let fixture: CodexHookHostFixture
        let didSelectExecutable: MacCodexHookPlatform.ExecutableSelectionObserver
        var files: any CodexHookInspectionFiles { mac.files }
        var paths: CodexHookPathRule { mac.paths }
        var storage: any ClaudeHookStorage { mac.storage }
        var launcher: any CodexHookLauncher { mac.launcher }
        var executables: any ExecutablePlatform { mac.executables }
        func executable(for target: CodexHookTarget) -> URL? {
            let executable = fixture.lock.withLock {
                fixture.selections += 1
                return fixture.selectedExecutable ?? URL(fileURLWithPath: target.customExecutable)
            }
            didSelectExecutable(target, executable)
            return executable
        }
        func hostFacts(home: URL) -> CodexHookHostFacts? { mac.hostFacts(home: home) }
        func makeClient(home: URL, executable: URL, timeout: TimeInterval) -> CodexClient {
            .init(executable: executable, home: home, timeout: timeout, processes: fixture,
                  executables: executables, files: files)
        }
        func record(_ failure: CodexHookFailure) {}
    }

    func launch(_ request: ChildProcessRequest, output: @escaping @Sendable (Data) -> Void,
                ended: @escaping @Sendable () -> Void) throws -> any ChildProcessConnection {
        let path = try XCTUnwrap(request.environment["CODEX_HOME"])
        let home = URL(fileURLWithPath: path, isDirectory: true)
        lock.withLock { launches.append(request) }
        let connection = Connection(ended: ended) { data in
            if let reply = try self.reply(data, home: home) { output(reply) }
        }
        if request.arguments.contains("generate-json-schema") {
            let out = try XCTUnwrap(request.arguments.last)
            let schema = URL(fileURLWithPath: out).appendingPathComponent("v2/HooksListResponse.json")
            try Self.write(Data(#"{"definitions":{"HookEventName":{"enum":["preCompact","postCompact"]}}}"#.utf8), to: schema)
            connection.close()
        }
        return connection
    }

    private func reply(_ data: Data, home: URL) throws -> Data? {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        guard let id = json["id"] as? Int, let method = json["method"] as? String else { return nil }
        lock.withLock { requests.append(.init(home: home.path, method: method)) }
        let layout = CodexHookPlugin.Layout(home: home)
        let config = CodexHookTrustWatch.trustFile(home: home)
        let version = layout.cachedHooks.deletingLastPathComponent().deletingLastPathComponent()
        let result: [String: Any]
        switch method {
        case "initialize":
            result = [:]
        case "config/read":
            result = ["config": [:]]
        case "marketplace/add":
            try Self.writeConfig(home: home, set: nil)
            result = ["marketplaceName": CodexHookPlugin.market, "installedRoot": layout.root.path]
        case "plugin/install":
            let hooks = try Data(contentsOf: layout.hooks)
            try Self.write(hooks, to: layout.cachedHooks)
            try Self.write(Data(contentsOf: layout.manifest), to: version.appendingPathComponent(".codex-plugin/plugin.json"))
            try Self.writeConfig(home: home, set: CodexHookSet(installed: hooks), trusted: !lock.withLock { pendingInstall })
            result = [:]
        case "plugin/uninstall":
            let shouldFail = lock.withLock {
                let fail = failUninstall
                failUninstall = false
                return fail
            }
            if shouldFail {
                return try Self.line(["id": id, "error": ["code": -32603, "message": "synthetic RPC error"]])
            }
            try FileManager.default.removeItem(at: version.deletingLastPathComponent())
            try Self.writeConfig(home: home, set: nil)
            result = [:]
        case "marketplace/remove":
            try FileManager.default.removeItem(at: config)
            result = [:]
        case "hooks/list":
            if let error = lock.withLock({ failures.isEmpty ? nil : failures.removeFirst() }) {
                return try Self.line(["id": id, "error": ["code": error, "message": "synthetic RPC error"]])
            }
            let set = try CodexHookSet(installed: Data(contentsOf: layout.cachedHooks))
            let trusted = try String(contentsOf: config, encoding: .utf8).contains("trusted_content_hash")
            let hooks = set.stateKeys.map {
                ["key": $0, "pluginId": CodexHookPlugin.id, "enabled": true, "currentHash": "fixture",
                 "trustStatus": trusted ? "trusted" : "untrusted"] as [String: Any]
            }
            result = ["data": [["cwd": home.path, "hooks": hooks, "errors": []]]]
        default:
            XCTFail("Unexpected hook request \(method)")
            result = [:]
        }
        return try Self.line(["id": id, "result": result])
    }

    static func seed(home: URL, set: CodexHookSet = .full, trusted: Bool = true) throws {
        let launcher = MacCodexHookLauncher()
        let layout = CodexHookPlugin.Layout(home: home)
        try launcher.prepare(home: home)
        try write(CodexHookPlugin.ownerMarker, to: layout.owner)
        for file in try CodexHookPlugin.files(set: set, command: launcher.command(home: home), commandWindows: nil) {
            try write(file.data, to: layout.root.appendingPathComponent(file.relativePath))
        }
        try write(Data(contentsOf: layout.hooks), to: layout.cachedHooks)
        let version = layout.cachedHooks.deletingLastPathComponent().deletingLastPathComponent()
        try write(Data(contentsOf: layout.manifest), to: version.appendingPathComponent(".codex-plugin/plugin.json"))
        try writeConfig(home: home, set: set, trusted: trusted)
    }

    static func writeConfig(home: URL, set: CodexHookSet?, trusted: Bool = true, hash: String = "content") throws {
        let layout = CodexHookPlugin.Layout(home: home)
        var tables = [
            "[features]\nhooks = true\nplugins = true",
            "[marketplaces.codex-pacer-hooks]\nsource_type = 'local'\nsource = '\(layout.root.path)'"
        ]
        if let set {
            tables.append("[plugins.\"pacer-hooks@codex-pacer-hooks\"]\nenabled = true")
            if trusted {
                tables += set.stateKeys.map {
                    "[hooks.state.'\($0)']\ntrusted_hash = 'handler'\ntrusted_content_hash = '\(hash)'"
                }
            }
        }
        try write(Data(tables.joined(separator: "\n").utf8), to: CodexHookTrustWatch.trustFile(home: home))
    }

    static func executable(in home: URL, named name: String = "fake-codex") throws -> URL {
        let url = home.appendingPathComponent(name)
        try write(Data("#!/bin/sh\nexit 99\n".utf8), to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try MacClaudeHookStorage().replace(url, with: data, permissions: 0o600)
    }

    private static func line(_ message: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: message) + Data([10])
    }

    private final class Connection: ChildProcessConnection, Sendable {
        let exited = ShutdownSignal(), ioClosed = ShutdownSignal()
        let ended: @Sendable () -> Void
        let receive: @Sendable (Data) throws -> Void
        init(ended: @escaping @Sendable () -> Void, receive: @escaping @Sendable (Data) throws -> Void) {
            self.ended = ended; self.receive = receive
        }
        var isRunning: Bool { !exited.isFinished }
        var terminationStatus: Int32? { isRunning ? nil : 0 }
        func write(_ data: Data) throws { try receive(data) }
        func errorMessage() -> String { "" }
        func close() { exited.finish(); ioClosed.finish(); ended() }
        func terminateImmediately() { close() }
    }
}
