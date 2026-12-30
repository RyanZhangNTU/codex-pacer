import Foundation
import FoundationNetworking
import XCTest
@testable import PacerCore
@testable import PacerEngineSupport

private final class WSLChild: ChildProcessConnection, @unchecked Sendable {
    let exited = ShutdownSignal(), ioClosed = ShutdownSignal()
    let output: @Sendable (Data) async -> Void, ended: @Sendable () async -> Void
    private let lock = NSLock()
    private var input = Data()
    var rpc = false
    init(output: @escaping @Sendable (Data) async -> Void, ended: @escaping @Sendable () async -> Void) { self.output = output; self.ended = ended }
    var isRunning: Bool { !exited.isFinished }
    var terminationStatus: Int32? { isRunning ? nil : 0 }
    func errorMessage() -> String { "Synthetic source unavailable" }
    func write(_ data: Data) throws {
        lock.lock(); input.append(data); let rpc = rpc; lock.unlock()
        guard rpc, let row = try JSONSerialization.jsonObject(with: data) as? [String: Any], let id = row["id"] else { return }
        let method = row["method"] as? String, result: [String: Any]
        switch method {
        case "initialize": result = [:]
        case "account/read": result = ["account": ["type": "chatgpt", "planType": "fixture"]]
        case "account/rateLimits/read": result = ["rateLimits": ["primary": ["usedPercent": 25, "windowDurationMins": 300]]]
        default: XCTFail("WSL quota must stay read-only"); result = [:]
        }
        let bytes = try JSONSerialization.data(withJSONObject: ["id": id, "result": result]) + Data([10])
        Task { await output(bytes) }
    }
    func close() { exited.finish(); ioClosed.finish() }
    func terminateImmediately() { close() }
    func send(_ row: [String: Any]) async throws { await output(try JSONSerialization.data(withJSONObject: row) + Data([10])) }
    func disconnect() async { close(); await ended() }
}
private final class WSLLaunches: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(ChildProcessRequest, Data, WSLChild)] = []
    func launch(_ request: ChildProcessRequest, input: Data, output: @escaping @Sendable (Data) async -> Void,
                ended: @escaping @Sendable () async -> Void) -> WSLChild {
        let child = WSLChild(output: output, ended: ended)
        lock.lock(); values.append((request, input, child)); lock.unlock(); return child
    }
    func all() -> [(ChildProcessRequest, Data, WSLChild)] { lock.lock(); defer { lock.unlock() }; return values }
    func children(in distro: String, provider: AgentProvider) -> [WSLChild] {
        all().compactMap { request, input, child in
            guard request.arguments[1] == distro else { return nil }
            let codex = String(decoding: input, as: UTF8.self).contains(" ssh-lifetime ")
            return codex == (provider == .codex) ? child : nil
        }
    }
}
private actor WSLUpdates {
    var snapshot: RealtimeActivitySnapshot?
    func receive(_ value: RealtimeActivitySnapshot) { snapshot = value }
}
private final class WSLFrames: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [EngineSnapshot] = []
    private var results: [[String: Any]] = []
    func append(_ data: Data) {
        if let value = try? JSONDecoder().decode(EngineSnapshot.self, from: data) {
            lock.lock(); frames.append(value); lock.unlock()
        } else if let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            lock.lock(); results.append(value); lock.unlock()
        }
    }
    func latest() -> EngineSnapshot? { lock.lock(); defer { lock.unlock() }; return frames.last }
    func count() -> Int { lock.lock(); defer { lock.unlock() }; return frames.count }
    func snapshots() -> [EngineSnapshot] { lock.lock(); defer { lock.unlock() }; return frames }
    func result(_ id: String) -> [String: Any]? { lock.lock(); defer { lock.unlock() }; return results.last { $0["id"] as? String == id } }
}
private final class WSLClockWatch: ActivityFileWatch {
    func stop() {}
}
private func clockReply(_ profile: WindowsWSLProfile, clockMS: Any?) throws -> Data {
    let data = try JSONEncoder().encode(profile)
    var row = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    row["clockMS"] = clockMS
    return try JSONSerialization.data(withJSONObject: row)
}
private actor WSLClockProbe {
    let profile: WindowsWSLProfile
    var lag: Int
    var running = true
    var probes: [String] = []
    var runningChecks = 0
    var hold = false
    var held: CheckedContinuation<Void, Never>?
    init(_ profile: WindowsWSLProfile, lag: Int) { self.profile = profile; self.lag = lag }
    func setLag(_ ms: Int) { lag = ms }
    func stop() { running = false }
    func holdNext() { hold = true }
    func release() { held?.resume(); held = nil }
    func capture(_ args: [String]) async -> Data? {
        if args.first == "--list" {
            if args.contains("--running") {
                runningChecks += 1
                if !running { return Data("Second\n".utf8) }
            }
            return Data((profile.distro + "\nSecond\n").utf8)
        }
        let name = args[1]
        probes.append(name)
        let ms = Int(Date().timeIntervalSince1970 * 1000) - (name == profile.distro ? lag : 0)
        if hold {
            hold = false
            await withCheckedContinuation { held = $0 }
        }
        return try? clockReply(profile, clockMS: ms)
    }
}
private extension EngineRuntime {
    func finishWSLDiscovery() async {
        while let task = wslDiscovery { await task.value }
    }
    func tickWSLFallback() async throws {
        let epoch = try XCTUnwrap(wslFallbackEpoch)
        runWSLFallback(epoch: epoch)
        await finishWSLDiscovery()
    }
}
final class WindowsWSLTests: XCTestCase {
    private func profile(distro: String = "Fixture Linux", user: String = "synthetic", uid: UInt32 = 1000,
                         home: String = "/home/synthetic", stamp: String = "2:40") -> WindowsWSLProfile {
        .init(distro: distro, user: user, uid: uid, home: home, identity: stamp,
              codexHome: home + "/custom codex", claudeHome: home + "/custom claude", codexIdentity: "2:41", claudeIdentity: "2:42")
    }
    private func activate(_ registry: WindowsWSLRegistry, _ profile: WindowsWSLProfile) {
        XCTAssertTrue(registry.accept([profile], installed: [profile.distro.lowercased()], ticket: registry.begin()))
    }
    private func clockCommand(_ method: String, _ params: [String: Any] = [:]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "id": UUID().uuidString, "method": method, "params": params])
    }
    private func monitorClocks(lag: Int) async throws -> (EngineRuntime, WSLClockProbe, WindowsWSLRegistry, WSLLaunches, WSLFrames) {
        let probe = WSLClockProbe(profile(), lag: lag), launches = WSLLaunches(), frames = WSLFrames()
        let services = WindowsWSLServices(capture: { _, args, _, _ in await probe.capture(args) },
            start: { launches.launch($0, input: $1, output: $2, ended: $3) }, watchRegistrations: { _ in WSLClockWatch() })
        let runtime = EngineRuntime(demo: false, dismissalStore: nil, desktopServices: .init(), wslServices: services, output: { frames.append($0) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { await probe.release(); await runtime.stop(); try? FileManager.default.removeItem(at: root) }
        _ = await runtime.receive(try clockCommand("initialize", ["enabledProviders": ["codex", "claude"], "monitorWSL": true,
            "monitorSSH": false, "codexHome": EngineCodexSourceReport.path(root), "claudeHome": EngineCodexSourceReport.path(root)]))
        await runtime.finishWSLDiscovery()
        return (runtime, probe, services.registry, launches, frames)
    }
    func testDistributionDecodingAndPathConversionCannotBorrowAnotherSource() throws {
        let values = "\u{feff}Fixture Linux\r\nUbuntu-24.04\r\n"
        XCTAssertEqual(WindowsWSLServices.distributions(Data(values.utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] })), ["Fixture Linux", "Ubuntu-24.04"])
        XCTAssertEqual(WindowsWSLServices.distributions(Data("Fixture Linux\nUbuntu-24.04\n".utf8)), ["Fixture Linux", "Ubuntu-24.04"])
        XCTAssertNil(WindowsWSLServices.distributions(Data("same\nSAME\n".utf8)))
        XCTAssertNil(WindowsWSLServices.distributions(Data(repeating: 1, count: 65537)))
        for name in ["-option", "bad/name", "bad\\name", "bad\0name", "bad;name"] { XCTAssertFalse(WindowsWSLProfile.validDistro(name)) }
        XCTAssertEqual(WindowsWSLProfile.linuxPath("\\\\wsl.localhost\\Fixture Linux\\home\\synthetic\\.codex", distro: "Fixture Linux"), "/home/synthetic/.codex")
        XCTAssertEqual(WindowsWSLProfile.linuxPath("\\\\WSL$\\Fixture Linux\\home\\Case", distro: "fixture linux"), "/home/Case")
        XCTAssertEqual(WindowsWSLProfile.linuxPath("//wsl.localhost/Fixture Linux/home/Case", distro: "Fixture Linux"), "/home/Case")
        for path in ["C:\\Users\\synthetic\\.codex", "\\\\wsl.localhost\\Different\\home\\synthetic", "//wsl.localhost/Different/home/synthetic", "/home/../other", "\\\\server\\share\\.codex"] {
            XCTAssertNil(WindowsWSLProfile.linuxPath(path, distro: "Fixture Linux"))
        }
        XCTAssertNotEqual(profile().id, profile(user: "other", uid: 1001).id)
        XCTAssertNotEqual(profile().id, profile(distro: "Other").id)
        XCTAssertNotEqual(profile().id, profile(stamp: "2:90").id)
        XCTAssertNotEqual(profile().target(.codex)?.home, profile().target(.claude)?.home)
        XCTAssertNil(profile().target(.deepseek))
    }
    func testDiscoveryProbesOnlyRunningDistributionsAndCancellationCannotReplaceANewSlot() async throws {
        let first = profile(), registry = WindowsWSLRegistry()
        let data = try JSONEncoder().encode(first)
        actor Calls {
            var args: [[String]] = []
            func add(_ values: [String], profile: Data) -> Data {
                args.append(values)
                if values == ["--list", "--quiet"] { return Data("Fixture Linux\nStopped\n".utf8) }
                if values == ["--list", "--running", "--quiet"] { return Data("Fixture Linux\n".utf8) }
                return profile
            }
        }
        let calls = Calls(), services = WindowsWSLServices(registry: registry, capture: { _, args, timeout, limit in
            XCTAssertLessThanOrEqual(timeout, 5); XCTAssertLessThanOrEqual(limit, 65536)
            return await calls.add(args, profile: data)
        })
        await services.discover()
        let args = await calls.args
        XCTAssertEqual(args.count, 3)
        XCTAssertTrue(args.filter { $0.first == "--distribution" }.allSatisfy { $0[1] == "Fixture Linux" })
        XCTAssertEqual(registry.targets(.codex).first?.id, first.id)
        await services.discover(checkInstalled: false, forceProfiles: false)
        let followUp = await calls.args
        XCTAssertEqual(Array(followUp.dropFirst(args.count)), [["--list", "--running", "--quiet"]])
        let old = registry.begin(), next = registry.begin()
        registry.suspend(ticket: old)
        XCTAssertTrue(registry.accept([profile(distro: "New")], installed: ["new"], ticket: next))
        XCTAssertFalse(registry.accept([first], installed: [first.distro.lowercased()], ticket: old))
        XCTAssertEqual(registry.snapshot().profiles.first?.distro, "New")
        registry.suspend(); XCTAssertTrue(registry.targets(.codex).isEmpty)
        XCTAssertEqual(registry.snapshot().profiles.count, 1, "An offline source retains its identity and completion namespace")
    }
    func testInvocationStreamsLargeSharedCommandAndRevokesBeforeForwardingLateFrames() async throws {
        let profile = profile(), registry = WindowsWSLRegistry(), launches = WSLLaunches()
        activate(registry, profile)
        let services = WindowsWSLServices(registry: registry, start: { launches.launch($0, input: $1, output: $2, ended: $3) })
        let target = try XCTUnwrap(profile.target(.codex)), route = try XCTUnwrap(registry.arguments(target))
        let claude = try XCTUnwrap(profile.target(.claude))
        let setup = try services.setupArguments(claude)
        XCTAssertEqual(setup.prefix(3), ["--pacer-wsl", "claude", profile.id])
        let encoded = try XCTUnwrap(setup.last?.split(separator: " ").last).description
        let payload = try XCTUnwrap(Data(base64Encoded: encoded))
        let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        XCTAssertEqual(settings["home"] as? String, profile.claudeHome); XCTAssertEqual(settings["requireHome"] as? Bool, true)
        XCTAssertNil(settings["automatic"], "Only an automatic run keeps removed telemetry keys removed")
        let automatic = try services.setupArguments(claude, automatic: true)
        let automaticPayload = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(automatic.last?.split(separator: " ").last).description))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: automaticPayload) as? [String: Any])?["automatic"] as? Bool, true)
        actor Frames { var count = 0; func receive(_ data: Data) { count += 1 } }
        let frames = Frames(), command = String(repeating: "x", count: 100_000)
        let child = try services.launcher().launch(.init(executable: WindowsExecutables.ssh, arguments: route + [command],
            environment: ["WSLENV": "CODEX_HOME/p", "CODEX_HOME": "C:/foreign", "CLAUDE_CODE_OAUTH_TOKEN": "PRIVATE", "SystemRoot": "C:/Windows"]),
            output: { await frames.receive($0) }, ended: {})
        let invocation = try XCTUnwrap(launches.all().first)
        XCTAssertFalse(invocation.0.arguments.contains(command)); XCTAssertLessThan(invocation.0.arguments.joined().utf8.count, 30000)
        XCTAssertEqual(invocation.1, Data(("100000\n" + command).utf8)); XCTAssertNil(invocation.0.environment["WSLENV"])
        XCTAssertNil(invocation.0.environment["CODEX_HOME"]); XCTAssertNil(invocation.0.environment["CLAUDE_CODE_OAUTH_TOKEN"])
        try await invocation.2.send(["kind": "status", "connected": true])
        let accepted = await frames.count; XCTAssertEqual(accepted, 1)
        registry.suspend()
        XCTAssertThrowsError(try services.setupArguments(claude))
        try await invocation.2.send(["kind": "runtimeBatch", "events": []])
        let after = await frames.count; XCTAssertEqual(after, accepted)
        XCTAssertThrowsError(try services.launcher().launch(.init(executable: WindowsExecutables.ssh, arguments: route + [command], environment: [:]), output: { _ in }, ended: {}))
        child.close(); XCTAssertTrue(child.exited.isFinished); XCTAssertTrue(child.ioClosed.isFinished)
    }
    func testSharedRealtimeMonitorOwnsWSLRuntimeAttentionCompletionEofAndReconnection() async throws {
        let profile = profile(), registry = WindowsWSLRegistry(), launches = WSLLaunches(), updates = WSLUpdates()
        activate(registry, profile)
        let services = WindowsWSLServices(registry: registry, start: { launches.launch($0, input: $1, output: $2, ended: $3) })
        let monitor = RealtimeActivityMonitor(services: .init(processes: services.launcher(), ssh: WindowsExecutables.ssh,
            sshTargets: { _ in registry.targets(.codex) }, sshArguments: { registry.arguments($0) }), retryInterval: 60)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        await monitor.startAsync(home: home, includeSSH: true) { await updates.receive($0) }
        let child = try XCTUnwrap(launches.all().first?.2), thread = "019a0000-0000-7000-8000-000000000001", now = Date().timeIntervalSince1970
        try await child.send(["kind": "status", "connected": true, "sourceAvailable": true])
        try await child.send(["kind": "runtimeBatch", "events": [["method": "turn/started", "threadId": thread, "turnId": "turn", "at": now]]])
        let running = await monitor.activities(); XCTAssertEqual(running.first?.sourceHostID, profile.id); XCTAssertEqual(running.first?.phase, .running)
        try await child.send(["kind": "runtimeBatch", "events": [["method": "turn/completed", "threadId": thread, "turnId": "turn", "at": now, "status": "interrupted"]]])
        let ended = await monitor.activities(); XCTAssertEqual(ended.first?.phase, .interrupted)
        var inbox = CompletionInbox(); inbox.bindSourceHomes(provider: .codex, localHome: home, remoteHomes: [profile.id: profile.codexHome])
        inbox.observe(running, at: Date(), retention: 600); inbox.observe(ended, at: Date(), retention: 600)
        await monitor.retryInactiveHelpers()
        await monitor.startAsync(home: home, includeSSH: true) { await updates.receive($0) }
        XCTAssertEqual(launches.all().count, 1, "Retrying sources does not resubscribe a healthy helper")
        await child.disconnect()
        XCTAssertTrue(inbox.unreadActivities.contains { $0.sourceHostID == profile.id })
        await monitor.startAsync(home: home, includeSSH: true) { await updates.receive($0) }
        // Failed helper backoff is source-owned; a plain restart must not
        // replace healthy helpers or acknowledge their retained completions.
        XCTAssertTrue(inbox.unreadActivities.contains { $0.sourceHostID == profile.id })
        XCTAssertEqual(launches.all().count, 1, "A plain restart retains the helper's backoff")
        await monitor.retryInactiveHelpers()
        await monitor.startAsync(home: home, includeSSH: true) { await updates.receive($0) }
        XCTAssertEqual(launches.all().count, 2, "The explicit task-source retry bypasses inactive helper backoff")
        XCTAssertTrue(inbox.unreadActivities.contains { $0.sourceHostID == profile.id })
        await monitor.shutdown(); XCTAssertFalse(child.isRunning)
    }
    func testNavigationTokenBindsDistroUserRootAndProviderWithoutAWindowsProfileFallback() throws {
        let profile = profile(), thread = "019a0000-0000-7000-8000-000000000001"
        for provider in [AgentProvider.codex, .claude] {
            let resume = WindowsWSLResume(profile: profile, provider: provider, session: thread)
            let token = try XCTUnwrap(resume.token), decoded = try XCTUnwrap(WindowsWSLResume.decode(token))
            XCTAssertEqual(decoded, resume); XCTAssertEqual(decoded.arguments?.prefix(4), ["--distribution", profile.distro, "--user", profile.user])
            XCTAssertEqual(decoded.arguments?.dropFirst(4).first, "--exec")
            var row = SessionActivity(id: provider.activityID(sessionID: thread, sourceHostID: profile.id), sourceHostID: profile.id, provider: provider, sessionID: thread)
            row.applyRuntime(["method": "turn/started", "threadId": thread, "turnId": "turn"])
            var input = ActivityNavigationServices.Input(context: UUID().uuidString, activity: row, home: FileManager.default.temporaryDirectory, transcript: nil)
            XCTAssertThrowsError(try WindowsActivityNavigation.resolve(input))
            input.wslProfile = profile
            XCTAssertEqual(try WindowsActivityNavigation.resolve(input).kind, "wslTerminal")
            input.wslProfile = self.profile(distro: "Other")
            XCTAssertThrowsError(try WindowsActivityNavigation.resolve(input))
        }
        XCTAssertNil(WindowsWSLResume(profile: profile, provider: .codex, session: "not-a-session; prompt").token)
        XCTAssertNil(WindowsWSLResume(profile: profile, provider: .deepseek, session: thread).token)
        XCTAssertNil(WindowsWSLResume.decode("../not-token"))
    }
    func testClaudeQuotaUsesOnlyTheSelectedLinuxCredentialSnapshotAndRejectsReplacement() async throws {
        let profile = profile(), registry = WindowsWSLRegistry()
        activate(registry, profile)
        let credential = try JSONSerialization.data(withJSONObject: ["claudeAiOauth": ["accessToken": "fixture-oauth-token", "expiresAt": Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000]])
        let config = try JSONSerialization.data(withJSONObject: ["oauthAccount": ["accountUuid": "fixture-account", "organizationUuid": "fixture-org"]])
        func envelope(stamp: UInt64) throws -> Data {
            try JSONSerialization.data(withJSONObject: [".credentials.json": ["data": credential.base64EncodedString(), "stamp": [2, 55, UInt64(credential.count), stamp, stamp]],
                ".claude.json": ["data": config.base64EncodedString(), "stamp": [2, 56, UInt64(config.count), 100, 100]]])
        }
        let before = try envelope(stamp: 100), after = try envelope(stamp: 200)
        actor Reads { var count = 0; var replace = false; func next(_ before: Data, _ after: Data) -> Data { count += 1; return replace && count % 2 == 0 ? after : before }; func replacing() { count = 0; replace = true } }
        let reads = Reads(), services = WindowsWSLServices(registry: registry, capture: { _, args, _, _ in
            XCTAssertEqual(args.prefix(4), ["--distribution", profile.distro, "--user", profile.user])
            return await reads.next(before, after)
        })
        let transport: ClaudeQuotaClient.Transport = { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/api/oauth/usage")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-oauth-token")
            return (Data("{\"five_hour\":{\"utilization\":25}}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let quota = try await services.readQuota(profile: profile, provider: .claude, transport: transport)
        XCTAssertEqual(quota.buckets.first?.windows.first?.remainingPercent, 75)
        await reads.replacing()
        do { _ = try await services.readQuota(profile: profile, provider: .claude, transport: transport); XCTFail("A changed Linux credential file cannot publish its former reading") }
        catch ClaudeQuotaError.accountChanged { } catch { XCTFail("Unexpected quota replacement result") }
        registry.suspend()
        do { _ = try await services.readQuota(profile: profile, provider: .claude, transport: transport); XCTFail("Offline sources cannot borrow Windows credentials") }
        catch ClaudeQuotaError.accountChanged { } catch { XCTFail("Unexpected offline result") }
    }
    func testCodexQuotaRunsReadOnlyRpcInsideTheExactLinuxProfile() async throws {
        let profile = profile(), registry = WindowsWSLRegistry(), launches = WSLLaunches()
        activate(registry, profile)
        let envelope = try JSONSerialization.data(withJSONObject: ["auth.json": ["data": "", "stamp": [2, 60, 10, 100, 100]]])
        let executable = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["PACER_DESKTOP_PIPE_FIXTURE"]))
        let services = WindowsWSLServices(executable: executable, registry: registry, capture: { _, _, _, _ in envelope }, start: {
            let child = launches.launch($0, input: $1, output: $2, ended: $3); child.rpc = true; return child
        })
        let quota = try await services.readQuota(profile: profile, provider: .codex)
        XCTAssertEqual(quota.buckets.first?.windows.first?.remainingPercent, 75)
        let launch = try XCTUnwrap(launches.all().first)
        XCTAssertEqual(launch.0.arguments.prefix(4), ["--distribution", profile.distro, "--user", profile.user])
        XCTAssertTrue(String(decoding: launch.1, as: UTF8.self).contains("codex -s read-only -a never app-server --listen stdio://"))
        XCTAssertFalse(launch.2.isRunning)
        XCTAssertFalse(String(decoding: launch.1, as: UTF8.self).contains(FileManager.default.homeDirectoryForCurrentUser.path))
    }
    func testEngineWiresSharedWSLTasksAndDisablingOrSleepingReleasesTheOwnedHelper() async throws {
        let profile = profile(), registry = WindowsWSLRegistry(), launches = WSLLaunches(), frames = WSLFrames()
        let data = try JSONEncoder().encode(profile)
        let services = WindowsWSLServices(registry: registry, capture: { _, args, _, _ in
            if args.first == "--list" { return Data((profile.distro + "\n").utf8) }
            if args.contains(where: { $0.contains("print('verified')") }) { return Data("verified\n".utf8) }
            return data
        }, start: { launches.launch($0, input: $1, output: $2, ended: $3) }, watchRegistrations: { _ in nil })
        let desktop = CodexDesktopServices()
        let runtime = EngineRuntime(demo: false, dismissalStore: nil, desktopServices: desktop, wslServices: services, output: { frames.append($0) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-wsl-engine-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func command(_ method: String, _ params: [String: Any] = [:], id: String = UUID().uuidString) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "id": id, "method": method, "params": params])
        }
        func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
            let end = Date().addingTimeInterval(TestWait.limit)
            while !condition(), Date() < end { try await Task.sleep(nanoseconds: 5_000_000) }
            XCTAssertTrue(condition(), file: file, line: line)
        }
        _ = await runtime.receive(try command("initialize", ["enabledProviders": ["codex"], "monitorWSL": true,
            "codexHome": EngineCodexSourceReport.path(root)]))
        try await until { !launches.all().isEmpty }
        let child = try XCTUnwrap(launches.all().last?.2), thread = "019a0000-0000-7000-8000-000000000001"
        try await child.send(["kind": "status", "connected": true, "sourceAvailable": true])
        try await child.send(["kind": "runtimeBatch", "events": [["method": "turn/started", "threadId": thread, "turnId": "one", "at": Date().timeIntervalSince1970]]])
        XCTAssertEqual(frames.latest()?.tasks.first?.sourceID, profile.id)
        XCTAssertEqual(frames.latest()?.sources.first { $0.transport == "wsl" && $0.provider == "codex" }?.state, "connected")
        XCTAssertEqual(frames.latest()?.connections?.hosts.first?.id, profile.id)
        XCTAssertTrue(frames.latest()?.connections?.hosts.first?.modules.first?.readsQuota == true)
        try await child.send(["kind": "runtimeBatch", "events": [["method": "turn/completed", "threadId": thread, "turnId": "one", "status": "completed", "at": Date().timeIntervalSince1970]]])
        XCTAssertTrue(frames.latest()?.tasks.first?.unread == true)
        XCTAssertNotNil(frames.latest()?.activityLinks?.first)
        let link = try XCTUnwrap(frames.latest()?.activityLinks?.first)
        _ = await runtime.receive(try command("prepareActivityOpen", ["context": link.context], id: "wsl-open"))
        let opened = try XCTUnwrap(frames.result("wsl-open")?["value"] as? [String: Any])
        XCTAssertEqual(opened["kind"] as? String, "wslTerminal", "A WSL source does not need an SSH target to navigate")
        let token = try XCTUnwrap(opened["terminal"] as? String), resume = try XCTUnwrap(WindowsWSLResume.decode(token))
        XCTAssertEqual(resume.profile, profile); XCTAssertEqual(resume.provider, .codex); XCTAssertEqual(resume.session, thread)
        XCTAssertNil(opened["hostApplication"])
        _ = await runtime.receive(try command("cancelActivityOpen", ["context": link.context]))
        XCTAssertTrue(frames.latest()?.tasks.first?.unread == true, "Preparing or cancelling a terminal cannot acknowledge the ending")
        _ = await runtime.receive(try command("configure", ["monitorWSL": false]))
        XCTAssertTrue(frames.latest()?.tasks.allSatisfy { $0.sourceID != profile.id } == true)
        XCTAssertFalse(child.isRunning)
        XCTAssertTrue(frames.latest()?.connections?.hosts.isEmpty == true)
        let prior = launches.all().count
        _ = await runtime.receive(try command("configure", ["monitorWSL": true]))
        try await until { launches.all().count > prior }
        let beforeReconnect = launches.all().count
        let disconnected = try XCTUnwrap(launches.all().last?.2)
        await disconnected.disconnect()
        try await until { launches.all().count > beforeReconnect }
        let waking = try XCTUnwrap(launches.all().last?.2)
        await runtime.prepareForSleep(); XCTAssertTrue(registry.snapshot().active.isEmpty)
        XCTAssertFalse(waking.isRunning, "Sleep releases an active Linux helper, not only an already disabled source")
        await runtime.resumeAfterSleep()
        await runtime.stop()
        let count = frames.count()
        try await child.send(["kind": "runtimeBatch", "events": [["method": "turn/started", "threadId": thread, "turnId": "late"]]])
        XCTAssertEqual(frames.count(), count)
    }
    func testUnregisteringAStoppedDistributionClearsItsUnreadEnding() async throws {
        actor Lists {
            var stage = 0
            func advance() { stage += 1 }
            func read(_ args: [String], bytes: Data) -> Data {
                if args == ["--list", "--quiet"] {
                    return Data((stage < 2 ? "Fixture Linux\nAnother distro\n" : "Another distro\n").utf8)
                }
                if args == ["--list", "--running", "--quiet"] {
                    return stage == 0 ? Data("Fixture Linux\n".utf8) : Data()
                }
                return bytes
            }
        }
        let profile = profile(), registry = WindowsWSLRegistry(), launches = WSLLaunches(), frames = WSLFrames()
        let lists = Lists(), bytes = try JSONEncoder().encode(profile)
        let services = WindowsWSLServices(registry: registry, capture: { _, args, _, _ in await lists.read(args, bytes: bytes) },
            start: { launches.launch($0, input: $1, output: $2, ended: $3) }, watchRegistrations: { _ in nil })
        let desktop = CodexDesktopServices()
        let runtime = EngineRuntime(demo: false, dismissalStore: nil, desktopServices: desktop, wslServices: services,
            output: { frames.append($0) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-wsl-unregister-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { await runtime.stop(); try? FileManager.default.removeItem(at: root) }
        func command(_ method: String, _ params: [String: Any] = [:]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "id": UUID().uuidString, "method": method, "params": params])
        }
        _ = await runtime.receive(try command("initialize", ["enabledProviders": ["codex"], "monitorWSL": true,
            "monitorSSH": false, "codexHome": EngineCodexSourceReport.path(root)]))
        let launched = try await TestWait.until { !launches.all().isEmpty }
        XCTAssertTrue(launched)
        let child = try XCTUnwrap(launches.all().last?.2), thread = "019a0000-0000-7000-8000-000000000001"
        try await child.send(["kind": "status", "connected": true, "sourceAvailable": true])
        for method in ["turn/started", "turn/completed"] {
            try await child.send(["kind": "runtimeBatch", "events": [["method": method, "threadId": thread,
                "turnId": "one", "status": "completed", "at": Date().timeIntervalSince1970]]])
        }
        XCTAssertTrue(frames.latest()?.tasks.contains { $0.sourceID == profile.id && $0.unread } == true)
        await lists.advance()
        _ = await runtime.receive(try command("refreshWSL"))
        let offline = try await TestWait.until {
            frames.latest()?.sources.contains { $0.sourceName == "WSL · Fixture Linux" && $0.state == "offline" } == true
        }
        XCTAssertTrue(offline)
        XCTAssertTrue(frames.latest()?.tasks.contains { $0.sourceID == profile.id && $0.unread } == true,
            "Stopping an installed distribution keeps its unread completion.")
        await lists.advance()
        _ = await runtime.receive(try command("refreshWSL"))
        let removed = try await TestWait.until {
            frames.latest()?.wslAvailability == .available &&
                frames.latest()?.sources.contains { $0.sourceName == "WSL · Fixture Linux" } == false
        }
        XCTAssertTrue(removed)
        XCTAssertFalse(frames.latest()?.tasks.contains { $0.sourceID == profile.id } == true)
    }

    func testWSLIsOptInAndAnEmptyInstallationBlocksEnablement() async throws {
        actor Probe {
            var commands: [[String]] = []
            var installed = false
            func capture(_ args: [String]) -> Data {
                commands.append(args)
                return installed && args == ["--list", "--quiet"] ? Data("Fixture Linux\n".utf8) : Data()
            }
            func install() { installed = true }
        }
        let probe = Probe(), frames = WSLFrames()
        let services = WindowsWSLServices(capture: { _, args, _, _ in await probe.capture(args) }, watchRegistrations: { _ in nil })
        let runtime = EngineRuntime(demo: false, dismissalStore: nil, wslServices: services, output: { frames.append($0) })
        addTeardownBlock { await runtime.stop() }
        func command(_ method: String, _ params: [String: Any] = [:], id: String = UUID().uuidString) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "id": id, "method": method, "params": params])
        }
        _ = await runtime.receive(try command("initialize", ["enabledProviders": ["codex"]]))
        await runtime.maintenanceRefresh()
        let before = await probe.commands
        XCTAssertTrue(before.isEmpty, "Starting with default preferences does not enumerate WSL")
        _ = await runtime.receive(try command("refreshWSL"))
        let unavailable = try await TestWait.until { frames.latest()?.wslAvailability == .unavailable }
        XCTAssertTrue(unavailable)
        let inspection = await probe.commands
        XCTAssertEqual(inspection, [["--list", "--quiet"]])
        _ = await runtime.receive(try command("configure", ["monitorWSL": true], id: "wsl-enable"))
        XCTAssertEqual(frames.result("wsl-enable")?["code"] as? String, "invalidConfiguration")
        await probe.install()
        _ = await runtime.receive(try command("configure", ["monitorWSL": true], id: "wsl-enable"))
        XCTAssertEqual(frames.result("wsl-enable")?["ok"] as? Bool, true)
        let checked = try await TestWait.until { await probe.commands.contains(["--list", "--running", "--quiet"]) }
        XCTAssertTrue(checked)
        let after = await probe.commands
        XCTAssertTrue(after.allSatisfy { $0.first == "--list" }, "A stopped distribution is not launched")
    }

    func testWSLRefreshCompletesAcrossUnrelatedSourceChange() async throws {
        actor List {
            var calls = 0
            var released = false
            func read() async -> Data? {
                calls += 1
                while !released {
                    do { try await Task.sleep(nanoseconds: 5_000_000) }
                    catch { return nil }
                }
                return Data("Fixture Linux\n".utf8)
            }
            func release() { released = true }
        }
        let list = List(), registry = WindowsWSLRegistry(), frames = WSLFrames()
        let services = WindowsWSLServices(registry: registry, capture: { _, _, _, _ in await list.read() },
            watchRegistrations: { _ in nil })
        let runtime = EngineRuntime(demo: false, dismissalStore: nil, wslServices: services, output: { frames.append($0) })
        addTeardownBlock { await list.release(); await runtime.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-wsl-refresh-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func command(_ method: String, _ params: [String: Any] = [:]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "id": UUID().uuidString, "method": method, "params": params])
        }
        _ = await runtime.receive(try command("initialize", ["enabledProviders": ["codex"],
            "codexHome": EngineCodexSourceReport.path(root)]))
        _ = await runtime.receive(try command("refreshWSL"))
        let began = try await TestWait.until { await list.calls == 1 }
        XCTAssertTrue(began)
        XCTAssertEqual(frames.latest()?.wslAvailability, .checking)
        _ = await runtime.receive(try command("configure", ["deepseekHome": EngineCodexSourceReport.path(root)]))
        _ = await runtime.receive(try command("refreshWSL"))
        await list.release()
        let settled = try await TestWait.until {
            let calls = await list.calls
            return calls == 2 && frames.latest()?.wslAvailability == .available
        }
        XCTAssertTrue(settled, "The queued manual refresh should finish and leave Settings out of Checking")
        XCTAssertEqual(registry.installations, ["Fixture Linux"])
    }

    func testWSLClockUsesCaptureSpanAndKeepsJitterWithinFiveSeconds() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000), end = start.addingTimeInterval(20)
        let last = 1_800_000_020_000
        func offset(_ sample: Any?, known: Int = 0) throws -> Int {
            let probe = try JSONDecoder().decode(WindowsWSLProbe.self, from: clockReply(profile(), clockMS: sample))
            XCTAssertEqual(probe.profile, profile())
            return probe.offset(start: start, end: end, known: known)
        }
        XCTAssertEqual(try offset(last - 12_000), 0)
        XCTAssertEqual(try offset(last - 23_000), 0)
        XCTAssertEqual(try offset(last + 3_000), 0)
        XCTAssertEqual(try offset(last - 7_200_000), 7_200_000)
        XCTAssertEqual(try offset(last + 7_200_000), -7_200_000)
        XCTAssertEqual(try offset(last - 7_195_000, known: 7_200_000), 7_200_000)
        XCTAssertEqual(try offset(last - 7_194_999, known: 7_200_000), 7_194_999)
        XCTAssertEqual(try offset(last, known: 7_200_000), 0)
        let invalid: [Any?] = [nil, "bad", true, -1, Int.max]
        for garbage in invalid {
            XCTAssertEqual(try offset(garbage), 0)
        }
    }

    func testAlignedWSLClocksLeaveNoFallback() async throws {
        let (runtime, probe, registry, launches, _) = try await monitorClocks(lag: 0)
        XCTAssertEqual(launches.all().count, 4)
        XCTAssertTrue(registry.snapshot().clockOffsets.isEmpty)
        let epoch = await runtime.wslFallbackEpoch, checks = await probe.runningChecks
        XCTAssertNil(epoch)
        await runtime.maintenanceRefresh()
        await runtime.finishWSLDiscovery()
        let probes = await probe.probes, after = await probe.runningChecks
        XCTAssertEqual(probes.count, 2)
        XCTAssertEqual(checks, after)
    }

    func testWSLClockCorrectionRetriesOnlyTheTwoAffectedHelpersOnce() async throws {
        let (runtime, probe, registry, launches, frames) = try await monitorClocks(lag: 7_200_000)
        let first = profile(), old = launches.all()
        XCTAssertEqual(old.count, 4)
        XCTAssertEqual(Set(registry.snapshot().clockOffsets.keys), [first.id])
        let epoch = await runtime.wslFallbackEpoch
        let armed = try XCTUnwrap(epoch)
        await probe.setLag(7_197_000)
        try await runtime.tickWSLFallback()
        XCTAssertEqual(launches.all().count, 4)
        XCTAssertTrue(old.allSatisfy { $0.2.isRunning })

        let codex = try XCTUnwrap(launches.children(in: first.distro, provider: .codex).first)
        let claude = try XCTUnwrap(launches.children(in: first.distro, provider: .claude).first)
        let thread = "019a0000-0000-7000-8000-000000000001", now = Date().timeIntervalSince1970
        try await claude.send(["kind": "status", "connected": true, "claudeHome": true])
        try await claude.send(["kind": "claudeBatch", "records": [["kind": "prompt", "origin": "hook",
            "sessionId": "owner", "promptId": "turn", "at": now]]])
        let running = try await TestWait.until { frames.latest()?.tasks.contains { $0.sourceID == first.id && $0.provider == "claude" } == true }
        XCTAssertTrue(running)
        try await codex.send(["kind": "status", "connected": true, "sourceAvailable": true])
        let turn: [[String: Any]] = [
            ["method": "turn/started", "threadId": thread, "turnId": "one", "at": now],
            ["method": "turn/completed", "threadId": thread, "turnId": "one", "status": "completed", "at": now]
        ]
        for event in turn { try await codex.send(["kind": "runtimeBatch", "events": [event]]) }
        let ending = try XCTUnwrap(frames.latest()?.tasks.first { $0.sourceID == first.id && $0.unread })
        XCTAssertEqual(frames.snapshots().flatMap(\.notices).filter { $0.kind == "completed" }.count, 1)
        let count = frames.count()
        await probe.setLag(0)
        try await runtime.tickWSLFallback()
        XCTAssertTrue(registry.snapshot().clockOffsets.isEmpty)
        XCTAssertEqual(launches.all().count, 6)
        for provider in [AgentProvider.codex, .claude] {
            let affected = launches.children(in: first.distro, provider: provider)
            XCTAssertEqual(affected.map(\.isRunning), [false, true])
            XCTAssertEqual(launches.children(in: "Second", provider: provider).map(\.isRunning), [true])
            await affected.first?.disconnect()
            XCTAssertNotNil(registry.profile(id: first.id, provider: provider), "Late EOF must not revoke the new route")
        }
        let replacement = try XCTUnwrap(launches.children(in: first.distro, provider: .codex).last)
        try await replacement.send(["kind": "status", "connected": true, "sourceAvailable": true])
        try await replacement.send(["kind": "runtimeBatch", "events": turn])
        let updates = frames.snapshots().dropFirst(count)
        XCTAssertFalse(updates.isEmpty)
        XCTAssertTrue(updates.allSatisfy { $0.tasks.contains { $0.id == ending.id && $0.unread } })
        XCTAssertTrue(updates.allSatisfy { $0.tasks.contains { $0.sourceID == first.id && $0.provider == "claude" } })
        XCTAssertFalse(updates.flatMap(\.notices).contains { $0.kind == "completed" })
        let disarmed = await runtime.wslFallbackEpoch
        XCTAssertNil(disarmed)
        let checks = await probe.runningChecks
        await runtime.runWSLFallback(epoch: armed)
        await runtime.finishWSLDiscovery()
        let probes = await probe.probes, after = await probe.runningChecks
        XCTAssertEqual(probes, [first.distro, "Second", first.distro, first.distro])
        XCTAssertEqual(after, checks)
        XCTAssertEqual(launches.all().count, 6)
    }

    func testStoppedWSLClockIsForgottenAndOnlyRunningListIsChecked() async throws {
        let (runtime, probe, registry, launches, _) = try await monitorClocks(lag: 7_200_000)
        await probe.stop()
        try await runtime.tickWSLFallback()
        XCTAssertTrue(registry.snapshot().clockOffsets.isEmpty)
        XCTAssertFalse(registry.snapshot().active.contains(profile().id))
        try await runtime.tickWSLFallback()
        let probes = await probe.probes
        XCTAssertEqual(probes.count, 2)
        XCTAssertEqual(launches.all().count, 4)
        XCTAssertTrue(launches.all().allSatisfy { $0.2.isRunning == ($0.0.arguments[1] == "Second") })
    }

    func testDisablingWSLDuringClockCorrectionCancelsTheProbeAndFallback() async throws {
        let (runtime, probe, registry, launches, _) = try await monitorClocks(lag: 7_200_000)
        let epoch = await runtime.wslFallbackEpoch
        await probe.setLag(0)
        await probe.holdNext()
        await runtime.runWSLFallback(epoch: try XCTUnwrap(epoch))
        let started = try await TestWait.until { await probe.held != nil }
        XCTAssertTrue(started)
        let old = await runtime.wslDiscovery
        _ = await runtime.receive(try clockCommand("configure", ["monitorWSL": false]))
        await probe.release()
        await old?.value
        let pending = await runtime.wslDiscovery, fallback = await runtime.wslFallbackEpoch
        XCTAssertNil(pending)
        XCTAssertNil(fallback)
        XCTAssertTrue(registry.snapshot().clockOffsets.isEmpty)
        XCTAssertEqual(launches.all().count, 4)
        XCTAssertTrue(launches.all().allSatisfy { !$0.2.isRunning })
    }

    func testWakeRechecksClocksBeforeAnOldWSLProbeReturns() async throws {
        let (runtime, probe, registry, launches, _) = try await monitorClocks(lag: 0)
        await probe.holdNext()
        _ = await runtime.receive(try clockCommand("refreshWSL"))
        let started = try await TestWait.until { await probe.held != nil }
        XCTAssertTrue(started)
        let old = await runtime.wslDiscovery
        await runtime.prepareForSleep()
        await probe.setLag(7_200_000)
        await runtime.resumeAfterSleep()
        await runtime.finishWSLDiscovery()
        await probe.release()
        await old?.value
        XCTAssertEqual(Set(registry.snapshot().clockOffsets.keys), [profile().id])
        let epoch = await runtime.wslFallbackEpoch
        XCTAssertNotNil(epoch)
        XCTAssertEqual(launches.all().filter { $0.2.isRunning }.count, 4)
        XCTAssertEqual(launches.all().count, 8)
    }

    func testWSLFallbackFindsASecondProviderInARunningDistro() async throws {
        let full = profile(), registry = WindowsWSLRegistry()
        var codexOnly = full
        codexOnly.claudeIdentity = nil
        let before = try JSONEncoder().encode(codexOnly), after = try JSONEncoder().encode(full)
        actor Probe {
            var rootsReady = false
            func completeRoots() { rootsReady = true }
            func read(_ args: [String], before: Data, after: Data) -> Data {
                args.first == "--list" ? Data("Fixture Linux\n".utf8) : (rootsReady ? after : before)
            }
        }
        let probe = Probe()
        let services = WindowsWSLServices(registry: registry, capture: { _, args, _, _ in await probe.read(args, before: before, after: after) })
        let start = Date()
        await services.discover(at: start)
        XCTAssertNotNil(registry.targets(.codex).first)
        XCTAssertTrue(registry.targets(.claude).isEmpty)
        let initial = try XCTUnwrap(registry.snapshot().profiles.first)
        XCTAssertTrue(registry.snapshot().covers(initial, providers: [.codex, .deepseek]))
        XCTAssertFalse(registry.snapshot().covers(initial, providers: [.codex, .claude]))
        await probe.completeRoots()
        await services.discover(checkInstalled: false, forceProfiles: false, at: start.addingTimeInterval(60))
        XCTAssertTrue(registry.targets(.claude).isEmpty, "The probe still observes the five minute budget")
        await services.discover(checkInstalled: false, forceProfiles: false, at: start.addingTimeInterval(360))
        XCTAssertEqual(registry.targets(.codex).first, full.target(.codex))
        XCTAssertEqual(registry.targets(.claude).first, full.target(.claude))
        XCTAssertTrue(registry.snapshot().covers(full, providers: [.codex, .claude]))
    }

    func testWSLHelperDisconnectKeepsSiblingEventsUntilDistroStops() async throws {
        actor Frames {
            var accepted = 0
            func receive(_ bytes: Data) { accepted += 1 }
        }
        actor Probe {
            var running = true, verified = false
            func capture(_ args: [String], profile: Data) -> Data? {
                if args == ["--list", "--quiet"] { return Data("Fixture Linux\n".utf8) }
                if args.first == "--list" { return running ? Data("Fixture Linux\n".utf8) : Data() }
                return verified ? profile : nil
            }
            func verify() { verified = true }
            func stop() { running = false }
        }
        let profile = profile(), registry = WindowsWSLRegistry(), launches = WSLLaunches(), frames = Frames()
        activate(registry, profile)
        let probe = Probe(), data = try JSONEncoder().encode(profile), start = Date()
        let services = WindowsWSLServices(registry: registry, capture: { _, args, _, _ in await probe.capture(args, profile: data) },
            start: { launches.launch($0, input: $1, output: $2, ended: $3) })
        let launcher = services.launcher(disconnected: { _, _ in })
        for provider in [AgentProvider.codex, .claude] {
            let route = try XCTUnwrap(registry.arguments(try XCTUnwrap(profile.target(provider))))
            _ = try launcher.launch(.init(executable: WindowsExecutables.ssh, arguments: route + ["fixture"], environment: [:]),
                output: { await frames.receive($0) }, ended: {})
        }
        let codex = try XCTUnwrap(launches.all().first?.2), claude = try XCTUnwrap(launches.all().last?.2)
        try await claude.send(["kind": "status", "connected": true])
        let before = await frames.accepted
        XCTAssertEqual(before, 1)
        await codex.disconnect()
        XCTAssertTrue(claude.isRunning)
        XCTAssertNil(registry.profile(id: profile.id, provider: .codex))
        XCTAssertNotNil(registry.profile(id: profile.id, provider: .claude))
        await services.discover(checkInstalled: false, forceProfiles: false, at: start)
        XCTAssertNil(registry.profile(id: profile.id, provider: .codex), "A failed probe cannot reauthorize the disconnected route")
        try await claude.send(["kind": "runtimeBatch", "events": [["method": "turn/completed"]]])
        let after = await frames.accepted
        XCTAssertEqual(after, 2, "The still-running helper must deliver its completion during rediscovery")
        await probe.verify()
        await services.discover(checkInstalled: false, forceProfiles: false, at: start.addingTimeInterval(300))
        XCTAssertNotNil(registry.profile(id: profile.id, provider: .codex))
        await probe.stop()
        await services.discover(checkInstalled: false, forceProfiles: false, at: start.addingTimeInterval(301))
        XCTAssertNil(registry.profile(id: profile.id, provider: .claude))
        try await claude.send(["kind": "status", "connected": true])
        let afterStop = await frames.accepted
        XCTAssertEqual(afterStop, after, "A confirmed distribution stop revokes every route")
        claude.close()
    }
}
