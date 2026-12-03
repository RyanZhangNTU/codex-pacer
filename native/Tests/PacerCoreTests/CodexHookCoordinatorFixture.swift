import Foundation
import XCTest
@testable import PacerCore

final class HookTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0
    private var alarms: [UUID: (TimeInterval, AsyncStream<Void>.Continuation)] = [:]
    private var delays: [TimeInterval] = []
    private let holdBackoff: Bool

    init(holdBackoff: Bool = false) { self.holdBackoff = holdBackoff }

    var now: TimeInterval { lock.withLock { time } }
    var backoffs: [TimeInterval] { lock.withLock { delays } }
    var waiting: Bool { lock.withLock { !alarms.isEmpty } }

    func advance(_ seconds: TimeInterval) {
        lock.withLock {
            time += seconds
            for alarm in alarms.values where alarm.0 <= time { alarm.1.finish() }
        }
    }

    func sleep(_ delay: TimeInterval) async throws {
        try Task.checkCancellation()
        if delay == 2 || delay == 10 {
            lock.withLock { delays.append(delay) }
            if !holdBackoff { advance(delay); return }
        }
        let id = UUID(), channel = AsyncStream<Void>.makeStream()
        lock.withLock { alarms[id] = (time + delay, channel.continuation) }
        for await _ in channel.stream {}
        _ = lock.withLock { alarms.removeValue(forKey: id) }
        try Task.checkCancellation()
    }
}

final class HookTestPlatform: CodexHookPlatform, CodexHookLauncher, @unchecked Sendable {
    let profile: HookProfile
    let lock = NSLock()
    private var diagnostics: [CodexHookFailure] = []
    private var prepares = 0
    private var removals: [URL] = []
    private var selected: [URL] = []
    private var executableAvailable = true
    func setExecutableAvailable(_ available: Bool) { lock.withLock { executableAvailable = available } }

    let files: any CodexHookInspectionFiles
    init(_ profile: HookProfile, denyConfigRead: Bool) {
        self.profile = profile
        self.files = InspectionFiles(denyConfigRead: denyConfigRead)
    }

    var failures: [CodexHookFailure] { lock.withLock { diagnostics } }
    var prepareCount: Int { lock.withLock { prepares } }
    var selections: Int { lock.withLock { selected.count } }
    var removed: [URL] { lock.withLock { removals } }
    func selected(_ home: URL) -> Bool { lock.withLock { selected.contains(home) } }

    var storage: any ClaudeHookStorage { HookStorage() }
    var paths: CodexHookPathRule { profile.paths }
    var executables: any ExecutablePlatform { FixtureExecutablePlatform() }
    var launcher: any CodexHookLauncher { self }

    func hostFacts(home: URL) -> CodexHookHostFacts? {
        if lock.withLock({ removals.contains(home) }) {
            return .init(launcherSHA256: nil, launcherUsable: false, runtimeAvailable: true, programSHA256: nil, policySnapshot: Data())
        }
        return profile.facts
    }
    func executable(for target: CodexHookTarget) -> URL? {
        let available = lock.withLock { selected.append(target.home); return executableAvailable }
        guard available else { return nil }
        return target.home.appendingPathComponent(target.customExecutable.isEmpty ? "test-cli" : target.customExecutable)
    }
    func command(home: URL) -> String? { "fixture-hook" }
    func commandWindows(home: URL) -> String? { nil }
    func prepare(home: URL) throws { lock.withLock { prepares += 1 } }
    func remove(home: URL) throws { lock.withLock { removals.append(home) } }
    func record(_ failure: CodexHookFailure) { lock.withLock { diagnostics.append(failure) } }
    func makeClient(home: URL, executable: URL, timeout: TimeInterval) -> CodexClient {
        preconditionFailure("Tests inject a local hook RPC fixture")
    }
}

actor HookTestServer {
    static let inlineFeatures = "features = { hooks = true, plugins = true }"

    struct Call: Sendable {
        let home: URL
        let executable: URL
        let stage: CodexHookFailure.Stage
    }

    private(set) var calls: [Call] = []
    private(set) var probes = 0
    private var support: Bool? = true
    private var failures: [CodexHookFailure.Stage: CodexClientError] = [:]
    private var pending = 0
    private var missing = false
    private var reportedSet: CodexHookSet?
    func reportSet(_ set: CodexHookSet) { reportedSet = set }
    private var paused: CodexHookFailure.Stage?
    private var gate: CheckedContinuation<Void, Never>?
    private var timeoutAfter: CodexHookFailure.Stage?
    private var finishOnClose = false
    func releaseOnClose() { finishOnClose = true }
    func close() { if finishOnClose { release() } }

    func setSupport(_ support: Bool?) { self.support = support }
    func setPending(_ count: Int) { pending = count }
    func setMissing(_ value: Bool) { missing = value }
    func fail(_ stage: CodexHookFailure.Stage, _ error: CodexClientError?) { failures[stage] = error }
    func timeoutAfterWriting(_ stage: CodexHookFailure.Stage) { timeoutAfter = stage }
    func pause(_ stage: CodexHookFailure.Stage) { paused = stage }
    var blocked: Bool { gate != nil }
    func release() { gate?.resume(); gate = nil }
    func probe() async -> Bool? {
        probes += 1
        await suspendIfRequested(.schemaProbe)
        return support
    }

    private func suspendIfRequested(_ stage: CodexHookFailure.Stage) async {
        if paused == stage {
            paused = nil
            await withCheckedContinuation { gate = $0 }
        }
    }

    func send(_ operation: CodexHookRequest, home: URL, executable: URL) async throws -> Data {
        calls.append(.init(home: home, executable: executable, stage: operation.stage))
        await suspendIfRequested(operation.stage)
        if let failure = failures[operation.stage] { throw failure }
        let layout = CodexHookPlugin.Layout(home: home)
        let config = home.appendingPathComponent("config.toml")
        let cached = try? Data(contentsOf: layout.cachedHooks)
        let set = cached.flatMap { try? CodexHookSet(installed: $0) } ?? .legacy
        let p = HookProfile(home: home, set: set)
        let document = (try? String(contentsOf: config, encoding: .utf8)) ?? ""
        let inline = document.hasPrefix(Self.inlineFeatures)
        func writeConfig(_ tables: [String]) throws {
            let sections = inline ? [Self.inlineFeatures] + tables.filter { !$0.hasPrefix("[features]") } : tables
            try p.write(Data(sections.joined(separator: "\n").utf8), config)
        }
        let value: [String: Any]
        switch operation {
        case .configRead:
            let normalized = document.replacingOccurrences(of: Self.inlineFeatures, with: p.tables[0])
            let parsed = try? CodexHookConfigReader.parse(Data(normalized.utf8)).get()
            var layer: [String: Any] = [:]
            if parsed?.hasPlugin == true { layer["plugins"] = [CodexHookPlugin.id: ["enabled": parsed?.pluginEnabled == true]] }
            if parsed?.hasMarketplace == true {
                layer["marketplaces"] = [CodexHookPlugin.market: ["source_type": parsed?.sourceType ?? "", "source": parsed?.source ?? ""]]
            }
            value = ["layers": [["name": ["type": "user", "file": config.path], "config": layer]]]
        case .hooksList(let requested):
            XCTAssertEqual(requested.path, home.path)
            let keys = reportedSet?.stateKeys ?? (cached == nil ? [] : set.stateKeys)
            let rows: [[String: Any]] = keys.enumerated().compactMap { index, key in
                if missing && index == 0 { return nil }
                return ["key": key, "pluginId": CodexHookPlugin.id, "enabled": true, "currentHash": "fixture",
                        "trustStatus": index < pending ? "untrusted" : "trusted"]
            }
            value = ["data": [["cwd": home.path, "hooks": rows, "errors": []]]]
        case .marketplaceAdd(let root):
            XCTAssertEqual(root.path, layout.root.path)
            let remaining = document.replacingOccurrences(of: #"(?ms)^\[marketplaces\.codex-pacer-hooks\].*?(?=^\[|\z)"#,
                                                         with: "", options: .regularExpression)
            try p.write(Data((remaining + "\n" + p.tables[2]).utf8), config)
            value = ["marketplaceName": CodexHookPlugin.market, "installedRoot": root.path]
        case .pluginInstall(let manifest):
            XCTAssertEqual(manifest.path, layout.marketplace.path)
            let hooks = try Data(contentsOf: layout.hooks)
            let installed = HookProfile(home: home, set: try CodexHookSet(installed: hooks))
            try installed.write(hooks, layout.cachedHooks)
            try installed.write(Data(contentsOf: layout.manifest), installed.cachedManifest)
            try writeConfig(installed.tables)
            value = [:]
        case .pluginUninstall:
            let versions = p.version.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: versions.path) { try FileManager.default.removeItem(at: versions) }
            try writeConfig([p.tables[2]])
            value = [:]
        case .marketplaceRemove:
            try writeConfig([])
            value = [:]
        }
        if timeoutAfter == operation.stage {
            timeoutAfter = nil
            throw CodexClientError.timeout(method: operation.stage.method.rawValue, seconds: 30)
        }
        return try JSONSerialization.data(withJSONObject: value)
    }
}

struct HookTestClient: CodexHookRPC {
    let home: URL
    let executable: URL
    let server: HookTestServer
    func hookRequest(_ operation: CodexHookRequest) async throws -> Data { try await server.send(operation, home: home, executable: executable) }
    func probeHookCapability() async -> Bool? { await server.probe() }
    func closeHookClient() async { await server.close() }
}

struct HookCoordinatorFixture {
    let profile: HookProfile
    let target: CodexHookTarget
    let platform: HookTestPlatform
    let clock: HookTestClock
    let server: HookTestServer
    let coordinator: CodexHookCoordinator
    let identity: CodexExecutableIdentity

    init(_ test: XCTestCase, set: CodexHookSet = .full, holdBackoff: Bool = false, denyConfigRead: Bool = false) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        test.addTeardownBlock { try FileManager.default.removeItem(at: home) }
        let profile = HookProfile(home: home, set: set)
        try profile.populate(legacyFixture: nil)
        let cli = home.appendingPathComponent("test-cli")
        try profile.write(Data([1]), cli)
        let platform = HookTestPlatform(profile, denyConfigRead: denyConfigRead)
        let server = HookTestServer(), clock = HookTestClock(holdBackoff: holdBackoff)
        self.profile = profile
        self.target = .init(home: home, enabled: true)
        self.platform = platform
        self.server = server
        self.clock = clock
        self.identity = try XCTUnwrap(CodexExecutableIdentity.read(cli, files: profile.files, platform: platform.executables))
        self.coordinator = .init(platform: platform, clock: { clock.now }, sleeper: { try await clock.sleep($0) },
                                 factory: { HookTestClient(home: $0, executable: $1, server: server) })
    }

    func run(_ trigger: CodexHookTrigger, target other: CodexHookTarget? = nil) async -> CodexHookUpdate? {
        await coordinator.reconcile(target: other ?? target, trigger: trigger)
    }

    func attest() throws {
        try profile.store.save(profile.inspector.fingerprint(home: profile.home, executable: identity, hookSet: profile.set, host: profile.facts))
    }

    func changeTrust(_ value: String) throws {
        let text = profile.tables.joined(separator: "\n").replacingOccurrences(of: "'content'", with: "'\(value)'")
        try profile.write(Data(text.utf8), profile.config)
    }
}
