import Foundation
import XCTest
@testable import PacerCore
@testable import PacerEngineSupport

/// Real Windows files and coordinator, with only installation and Codex RPCs replaced.
final class EngineHookFixture: CodexHookPlatform, @unchecked Sendable {
    let root: URL
    var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    var marker: URL { root.appendingPathComponent("notices/approval") }
    let platform: WindowsCodexHookPlatform
    let server = EngineHookServer()
    let clock = EngineHookClock()
    private let lock = NSLock()
    private var clients = 0, helpers = 0, selections = 0
    private var diagnostics: [CodexHookFailure] = []
    var clientCount: Int { lock.withLock { clients } }
    var helperCount: Int { lock.withLock { helpers } }
    var selectionCount: Int { lock.withLock { selections } }
    var failures: [CodexHookFailure] { lock.withLock { diagnostics } }
    static let launcherBytes = Data("fixture launcher".utf8), program = Data("fixture program".utf8)

    init(_ test: XCTestCase) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        self.root = root
        let python = root.appendingPathComponent("runtime/python.exe")
        var platform = WindowsCodexHookPlatform(runtimeRoot: python.deletingLastPathComponent()) {
            .init(python: python, program: EngineHookFixture.program, launcher: { EngineHookFixture.launcherBytes })
        }
        platform.programData = root.appendingPathComponent("policy", isDirectory: true).path
        platform.requirementsPath = { _ in nil }
        self.platform = platform
        try Self.write(Data([0]), python)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        test.addTeardownBlock { try FileManager.default.removeItem(at: root) }
    }

    static func write(_ bytes: Data, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
    }

    static func config(home: URL, set: CodexHookSet, trust: String = "first", plugin: Bool = true) throws {
        let source = CodexHookPlugin.Layout(home: home).root.path
        var lines = ["[marketplaces.codex-pacer-hooks]", "source_type = 'local'", "source = '\(source)'"]
        if plugin {
            lines += ["[plugins.'\(CodexHookPlugin.id)']", "enabled = true"]
            for key in set.stateKeys {
                lines += ["[hooks.state.'\(key)']", "trusted_hash = 'hash'", "trusted_content_hash = '\(trust)'"]
            }
        }
        try write(Data(lines.joined(separator: "\n").utf8), CodexHookTrustWatch.trustFile(home: home))
    }

    static func cache(_ home: URL) throws {
        let layout = CodexHookPlugin.Layout(home: home)
        let version = layout.cachedHooks.deletingLastPathComponent().deletingLastPathComponent()
        try write(Data(contentsOf: layout.hooks), layout.cachedHooks)
        try write(Data(contentsOf: layout.manifest), version.appendingPathComponent(".codex-plugin/plugin.json"))
    }

    @discardableResult
    func install(_ set: CodexHookSet = .full, home other: URL? = nil, attest: Bool = false) throws -> URL {
        let home = other ?? self.home
        let cli = home.appendingPathComponent("fixture-cli.exe")
        let system = try XCTUnwrap(WindowsEnvironment.value("SystemRoot", in: ProcessInfo.processInfo.environment))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: system).appendingPathComponent("System32/where.exe"), to: cli)
        try writeLauncher(home)
        let layout = CodexHookPlugin.Layout(home: home)
        try Self.write(CodexHookPlugin.ownerMarker, layout.owner)
        for file in try CodexHookPlugin.files(set: set, command: launcher.command(home: home), commandWindows: launcher.commandWindows(home: home)) {
            try Self.write(file.data, layout.root.appendingPathComponent(file.relativePath))
        }
        try Self.cache(home)
        try Self.config(home: home, set: set)
        let identity = try XCTUnwrap(CodexExecutableIdentity.read(cli, files: files, platform: executables))
        let store = CodexHookVerificationStore(home: home, files: files, storage: storage)
        try store.save(supportsCompaction: true, for: identity)
        if attest {
            let inspector = CodexHookLocalInspector(files: files, paths: paths)
            try store.save(inspector.fingerprint(home: home, executable: identity, hookSet: set, host: hostFacts(home: home)))
        }
        return cli
    }

    func services(desktop: Bool) -> EngineCodexHookServices {
        .init(platform: self, makeCoordinator: { [self] platform in
            CodexHookCoordinator(platform: platform, clock: { self.clock.time }, sleeper: { try await self.clock.sleep($0) },
                factory: { home, cli in
                    self.lock.withLock { self.clients += 1 }
                    return EngineHookClient(home: home, cli: cli, server: self.server)
                })
        }, fileChanges: { _ in self.clock.changes() }, noticeMarker: marker, opensSettings: { desktop },
        findsExecutable: { WindowsCodexExecutableDiscovery.hookExecutable(customPath: $0) != nil })
    }

    func writeLauncher(_ home: URL) throws {
        try Self.write(Self.launcherBytes, WindowsCodexHookLauncher.launcher(home: home))
        try Self.write(Self.program, CodexHookProgram.script(home: home))
    }
    var files: any CodexHookInspectionFiles { platform.files }
    var paths: CodexHookPathRule { .windows }
    var storage: any ClaudeHookStorage { platform.storage }
    var executables: any ExecutablePlatform { platform.executables }
    var launcher: any CodexHookLauncher { platform.launcher }
    func executable(for target: CodexHookTarget) -> URL? {
        lock.withLock { selections += 1 }
        guard !target.customExecutable.isEmpty else { return nil }
        return platform.executable(for: target)
    }
    func hostFacts(home: URL) -> CodexHookHostFacts? { platform.hostFacts(home: home) }
    func prepareForRepair(home: URL) async throws {
        lock.withLock { helpers += 1 }
        try writeLauncher(home)
    }
    func record(_ failure: CodexHookFailure) { lock.withLock { diagnostics.append(failure) } }
    func makeClient(home: URL, executable: URL, timeout: TimeInterval) -> CodexClient {
        preconditionFailure("Engine hook tests use the injected RPC factory")
    }
}

final class EngineHookClock: @unchecked Sendable {
    private let lock = NSLock()
    private var elapsed: TimeInterval = 0
    private var events: AsyncStream<CodexHookTrigger>.Continuation?
    private var watchID: UUID?
    var watching: Bool { lock.withLock { watchID != nil } }
    var time: TimeInterval { lock.withLock { elapsed } }
    func advance(_ seconds: TimeInterval) { lock.withLock { elapsed += seconds } }
    func changed() { lock.withLock { _ = events?.yield(.trustFileChanged) } }
    func changes() -> AsyncStream<CodexHookTrigger> {
        let channel = AsyncStream<CodexHookTrigger>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        channel.continuation.onTermination = { [weak self] _ in self?.watchStopped(id) }
        lock.withLock { events = channel.continuation; watchID = id }
        return channel.stream
    }
    private func watchStopped(_ id: UUID) {
        lock.withLock {
            if watchID == id { events = nil; watchID = nil }
        }
    }
    func sleep(_ delay: TimeInterval) async throws {
        try Task.checkCancellation()
        if delay == 2 || delay == 10 { lock.withLock { elapsed += delay }; return }
        try await Task.sleep(for: .seconds(delay))
    }

}

actor EngineHookServer {
    enum Answer { case trusted, pending, disconnect, unsupported }
    struct Call { let stage: CodexHookFailure.Stage, home: URL, cli: URL }
    private(set) var calls: [Call] = []
    private(set) var probes = 0
    private var answer = Answer.trusted
    private var gate: AsyncStream<Void>?
    func respond(_ value: Answer) { answer = value }
    func holdList(_ gate: AsyncStream<Void>) { self.gate = gate }
    func probe() -> Bool { probes += 1; return true }

    func request(_ operation: CodexHookRequest, home: URL, cli: URL) async throws -> Data {
        calls.append(.init(stage: operation.stage, home: home, cli: cli))
        let layout = CodexHookPlugin.Layout(home: home)
        let value: [String: Any]
        switch operation {
        case .hooksList:
            if let gate {
                self.gate = nil
                for await _ in gate {}
                try Task.checkCancellation()
            }
            if answer == .disconnect { throw CodexClientError.disconnected }
            if answer == .unsupported { throw CodexClientError.server(method: "hooks/list", code: -32601, message: "fixture") }
            let set = try CodexHookSet(installed: Data(contentsOf: layout.cachedHooks))
            let hooks: [[String: Any]] = set.stateKeys.map {
                ["key": $0, "pluginId": CodexHookPlugin.id, "enabled": true, "currentHash": "fixture",
                 "trustStatus": answer == .pending ? "untrusted" : "trusted"]
            }
            value = ["data": [["cwd": home.path, "hooks": hooks, "errors": []]]]
        case .configRead:
            value = ["config": [String: String]()]
        case .pluginUninstall:
            let versions = layout.cachedHooks.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            try FileManager.default.removeItem(at: versions)
            try EngineHookFixture.config(home: home, set: .legacy, plugin: false)
            value = [:]
        case .marketplaceRemove:
            try EngineHookFixture.write(Data(), CodexHookTrustWatch.trustFile(home: home))
            value = [:]
        case .pluginInstall:
            try EngineHookFixture.cache(home)
            let set = try CodexHookSet(installed: Data(contentsOf: layout.cachedHooks))
            try EngineHookFixture.config(home: home, set: set)
            value = [:]
        case .marketplaceAdd(let root):
            try EngineHookFixture.config(home: home, set: .legacy, plugin: false)
            value = ["marketplaceName": CodexHookPlugin.market, "installedRoot": root.path]
        }
        return try JSONSerialization.data(withJSONObject: value)
    }
}

private struct EngineHookClient: CodexHookRPC {
    let home: URL, cli: URL, server: EngineHookServer
    func hookRequest(_ operation: CodexHookRequest) async throws -> Data { try await server.request(operation, home: home, cli: cli) }
    func probeHookCapability() async -> Bool? { await server.probe() }
    func closeHookClient() async {}
}
