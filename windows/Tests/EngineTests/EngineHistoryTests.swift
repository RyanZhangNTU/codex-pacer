import Foundation
import XCTest
@testable import PacerCore
@testable import PacerEngineSupport

private final class EngineHistoryFiles: HistoryStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    func prepare() {}
    func names() -> Set<String> { lock.withLock { Set(files.keys) } }
    func read(_ name: String) throws -> Data {
        guard let data = lock.withLock({ files[name] }) else { throw CocoaError(.fileNoSuchFile) }
        return data
    }
    func replace(_ name: String, with bytes: Data) { lock.withLock { files[name] = bytes } }
    func remove(_ name: String) { lock.withLock { files[name] = nil } }
    func position(_ provider: AgentProvider) throws -> HistoryLocalPosition {
        struct Manifest: Decodable { let resume: HistoryResume }
        let manifest = try JSONDecoder().decode(Manifest.self, from: read("manifest.json"))
        return try XCTUnwrap(manifest.resume.local[provider.rawValue])
    }
}

private actor HistoryQuotaClient: CodexQuotaConnection {
    private let now: @Sendable () -> Date
    private var count = 0
    private var waiting: CheckedContinuation<Void, Never>?
    init(now: @escaping @Sendable () -> Date) { self.now = now }
    var paused: Bool { waiting != nil }
    func release() { waiting?.resume(); waiting = nil }
    func shutdown() { release() }
    func currentAccountScope() -> String? { "fixture" }
    func readQuota() async throws -> QuotaSnapshot {
        count += 1
        if count == 2 { await withCheckedContinuation { waiting = $0 } }
        let window = QuotaWindow(id: "codex/primary", usedPercent: Double(count), durationMinutes: 300,
                                 resetsAt: now().addingTimeInterval(3600))
        return .init(buckets: [.init(id: "codex", name: nil, plan: nil, windows: [window], credits: nil)],
                     capturedAt: now(), accountScope: "fixture", resetCredits: nil)
    }
}

private actor RecordedHarness: LocalHarnessMonitor, LocalHarnessQuotaSource {
    struct Quota: LocalHarnessQuotaCoordinator {
        let publish: @Sendable () async -> Void
        func invalidateSource() {}
        func flush() async {}
        func refresh(expanded: Bool, force: Bool) async { await publish() }
    }
    private(set) var log: [String] = []
    private(set) var history: HistorySource?
    private let reading: @Sendable () -> QuotaSnapshot
    init(reading: @escaping @Sendable () -> QuotaSnapshot) { self.reading = reading }

    func record(in history: HistorySource?, remote: RemoteHistoryFactory?) {
        self.history = history
        log.append(history != nil && remote != nil ? "record" : "nothing")
    }
    func observeQuota(_ observer: @escaping @Sendable (LocalQuotaFactory?) async -> Void) async {
        await observer { [reading] _, _, _, output in
            Quota {
                var state = LocalHarnessQuotaState()
                state.snapshot = reading()
                state.refreshing = true
                await output(state, [])
                state.refreshing = false
                await output(state, [])
            }
        }
    }
    func start(home: URL, policy: ActivityRefreshPolicy, publish: @escaping @Sendable (HarnessActivity) async -> Void) { log.append("start") }
    func refresh() {}
    func updatePolicy(_ policy: ActivityRefreshPolicy) {}
    func stop() { history = nil; log.append("stop") }
}

final class EngineHistoryTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-history-" + UUID().uuidString, isDirectory: true)
    private let storage = EngineHistoryFiles()
    private let clock = EngineHookClock()
    private let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 90)
    private var interval: DateInterval { .init(start: start, duration: 3600) }
    private var now: Date { start.addingTimeInterval(clock.time) }
    private var codex: URL { root.appendingPathComponent("codex", isDirectory: true) }
    private var claude: URL { root.appendingPathComponent("claude", isDirectory: true) }
    private var deepseek: URL { root.appendingPathComponent("deepseek", isDirectory: true) }

    private func command(_ method: String, _ params: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "id": UUID().uuidString, "method": method, "params": params])
    }

    private func engine(_ providers: [String], recording: Bool = true, delay: Duration = .seconds(120),
                        quota: CodexQuotaServices? = nil) async throws -> EngineRuntime {
        for directory in [codex.appendingPathComponent("sessions"), claude.appendingPathComponent("projects"),
                          deepseek.appendingPathComponent("sessions")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let runtime = EngineRuntime(demo: false, now: { [clock, start] in start.addingTimeInterval(clock.time) },
            dismissalStore: nil, historyStorage: recording ? storage : nil, historyReadBackDelay: delay,
            quotaServices: quota, activityHostServices: .init(resolve: { _ in [:] }),
            codexProgressPaths: .init(root: root.appendingPathComponent("progress")), installationDetection: { [clock] in
                .init(codexInstalled: clock.time < 600, claudeInstalled: false)
            }, output: { _ in })
        addTeardownBlock { [root] in await runtime.stop(); try? FileManager.default.removeItem(at: root) }
        _ = await runtime.receive(try command("initialize", [
            "enabledProviders": providers, "monitorSSH": false, "monitorWSL": false,
            "codexHome": EngineCodexSourceReport.path(codex), "claudeHome": EngineCodexSourceReport.path(claude),
            "deepseekHome": EngineCodexSourceReport.path(deepseek)
        ]))
        return runtime
    }

    @discardableResult
    private func rollout(_ home: URL, appending file: URL? = nil, delegated: Bool = false) throws -> URL {
        let thread = file.flatMap { CodexRolloutName.threadID(of: $0) } ?? UUID().uuidString.lowercased()
        let url = file ?? home.appendingPathComponent("sessions/2027/01/15/rollout-2027-01-15T08-00-00-\(thread).jsonl")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let turn = UUID().uuidString.lowercased(), at = now
        var data = Data()
        func row(_ type: String, _ payload: [String: String]) throws {
            let stamp = ISO8601DateFormatter().string(from: now)
            data += try JSONSerialization.data(withJSONObject: ["timestamp": stamp, "type": type, "payload": payload])
            data.append(10)
            clock.advance(1)
        }
        if file == nil {
            try row("session_meta", ["id": thread, "originator": delegated ? ClaudeCodexDelegation.originator : "codex_cli_rs",
                                     "cwd": "C:/fixture/project"])
        }
        try row("event_msg", ["type": "task_started", "turn_id": turn])
        try row("turn_context", ["model": "gpt-6.3-astra", "turn_id": turn])
        try row("response_item", ["type": "function_call", "name": "Read", "call_id": "tool"])
        try row("response_item", ["type": "function_call_output", "call_id": "tool", "output": "fixture"])
        try row("event_msg", ["type": "task_complete", "turn_id": turn])
        if file == nil { try data.write(to: url) }
        else {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        }
        try CodexHookFixture.announce([url], home: home, turn: turn, at: at)
        return url
    }

    private func expectTurns(_ count: Int, recorder: HistoryRecorder) async throws {
        let found = try await TestWait.until {
            let turns = HistoryDay.joinedSegments(await recorder.records(in: self.interval))
            return turns.count == count && turns.allSatisfy { $0.marks.last?.state == .completed }
        }
        XCTAssertTrue(found)
    }

    func testLiveCodexDisableRejectsLateReadsAndQuitFlushes() async throws {
        let runtime = try await engine(["codex"])
        let current = await runtime.history
        let history = try XCTUnwrap(current), ticket = try XCTUnwrap(history.source(.codex))
        try rollout(codex)
        await runtime.refresh(discover: true)
        try await expectTurns(1, recorder: history.recorder)
        _ = await runtime.receive(try command("configure", ["enabledProviders": []]))
        let off = await runtime.history
        XCTAssertNil(off?.source(.codex))
        XCTAssertTrue(off?.importSources().homes.isEmpty == true)
        XCTAssertTrue(try storage.position(.codex).off)
        try rollout(codex)
        _ = await EngineRuntime.makeCodexReader().read(home: codex, now: now, history: ticket)
        await runtime.refresh(discover: true)
        await runtime.stop()
        XCTAssertTrue(try storage.position(.codex).off)
        let reopened = HistoryRecorder(storage: storage, clock: { [now] in now })
        let turns = HistoryDay.joinedSegments(await reopened.records(in: interval))
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns.first?.tools.values.first?.name, "Read")
    }

    func testChangedHomeRecordsDelegatedTurnAndRejectsOldTicket() async throws {
        let runtime = try await engine(["codex"])
        let previous = await runtime.history
        let old = try XCTUnwrap(previous?.source(.codex))
        let other = root.appendingPathComponent("replacement", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        _ = await runtime.receive(try command("configure", ["codexHome": EngineCodexSourceReport.path(other)]))
        let latest = await runtime.history
        let history = try XCTUnwrap(latest)
        XCTAssertNotEqual(history.source(.codex)?.id, old.id)
        XCTAssertTrue(history.importSources().homes[.codex]?.first?.path == other.path)
        XCTAssertTrue(history.lookup().homes[.codex]?.path == other.path)
        try rollout(codex)
        _ = await EngineRuntime.makeCodexReader().read(home: codex, now: now, history: old)
        try rollout(other, delegated: true)
        await runtime.refresh(discover: true)
        try await expectTurns(1, recorder: history.recorder)
        await runtime.stop()
        let reopened = HistoryRecorder(storage: storage, clock: { [now] in now })
        let turns = HistoryDay.joinedSegments(await reopened.records(in: interval))
        XCTAssertEqual(turns.map(\.origin), [.delegated])
        XCTAssertFalse(try storage.position(.codex).off)
    }

    func testSleepReadsBackTheTurnAddedToAnExistingRollout() async throws {
        let runtime = try await engine(["codex"], delay: .milliseconds(50))
        let current = await runtime.history
        let recorder = try XCTUnwrap(current?.recorder)
        let file = try rollout(codex)
        await runtime.refresh(discover: true)
        try await expectTurns(1, recorder: recorder)
        let stopped = now.historyMS
        await runtime.prepareForSleep()
        XCTAssertEqual(try storage.position(.codex).through, stopped)
        XCTAssertFalse(try storage.position(.codex).off)
        clock.advance(5)
        try rollout(codex, appending: file)
        clock.advance(5)
        let woke = now.historyMS
        await runtime.resumeAfterSleep()
        let recovered = try await TestWait.until {
            let days = await recorder.records(in: self.interval)
            return HistoryDay.filled(days)[.codex]?.isSuperset(of: [stopped, woke]) == true &&
                HistoryDay.joinedSegments(days).count == 2
        }
        XCTAssertTrue(recovered)
        XCTAssertTrue(storage.names().contains { $0.hasPrefix("import.") })
        try await expectTurns(2, recorder: recorder)
    }

    func testNilStorageLeavesReadersDisconnected() async throws {
        let runtime = try await engine(["codex"], recording: false)
        try rollout(codex)
        await runtime.refresh(discover: true)
        await runtime.stop()
        let history = await runtime.history
        XCTAssertNil(history)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("History").path))
    }

    func testAutomaticRemovalRetiresTheSource() async throws {
        let runtime = try await engine(["codex"])
        _ = await runtime.receive(try command("configure", ["providerModes": ["codex": "automatic"]]))
        let before = await runtime.history
        XCTAssertNotNil(before?.source(.codex))
        clock.advance(601)
        await runtime.maintenanceRefresh()
        let after = await runtime.history
        XCTAssertNil(after?.source(.codex))
        await runtime.stop()
        XCTAssertTrue(try storage.position(.codex).off)
    }

    func testRemoteReconnectAndSSHMonitoringSwitches() async throws {
        let runtime = try await engine(["codex"])
        _ = await runtime.receive(try command("configure", ["monitorSSH": true]))
        let current = await runtime.history
        var history = try XCTUnwrap(current)
        let factory = try XCTUnwrap(history.remoteHistory())
        let ssh = ConnectionSource.sshPrefix + "fixture", wsl = ConnectionSource.wslPrefix + "fixture"
        func resumes(_ id: String) async throws -> Bool {
            let target = RemoteActivityTarget(id: id, name: "fixture", alias: "fixture", home: "")
            let connection = factory.connect(target, id: UUID())
            let attached = await connection.attach(.codex, root: String(repeating: "b", count: 64), version: 1)
            let ticket = try XCTUnwrap(attached)
            connection.close()
            await history.recorder.flush()
            clock.advance(1)
            return ticket.resume != nil
        }
        for id in [ssh, wsl] {
            let first = try await resumes(id), again = try await resumes(id)
            XCTAssertFalse(first)
            XCTAssertTrue(again)
        }
        _ = await runtime.receive(try command("configure", ["sshHostsOff": [ssh]]))
        _ = await runtime.receive(try command("configure", ["sshHostsOff": []]))
        let individual = try await resumes(ssh), reconnect = try await resumes(wsl)
        XCTAssertFalse(individual)
        XCTAssertTrue(reconnect)
        _ = await runtime.receive(try command("configure", ["monitorSSH": false]))
        _ = await runtime.receive(try command("configure", ["monitorSSH": true]))
        let all = try await resumes(ssh)
        XCTAssertFalse(all)
        _ = try await resumes(wsl)
        let before = try await resumes(wsl)
        XCTAssertTrue(before)
        history.setWSL(false)
        history.setWSL(true)
        history.bindWSL([RemoteActivityTarget(id: wsl, name: "fixture", alias: "fixture", home: "")])
        let switched = try await resumes(wsl), later = try await resumes(wsl)
        XCTAssertFalse(switched)
        XCTAssertTrue(later)
    }

    func testWakeIgnoresSeedAndAcceptsTheFirstNewQuotaReading() async throws {
        let client = HistoryQuotaClient { [clock, start] in start.addingTimeInterval(clock.time) }
        let runtime = try await engine(["codex"], quota: .init(makeClient: { _, _ in client }, history: nil))
        let current = await runtime.history
        let recorder = try XCTUnwrap(current?.recorder)
        let first = try await TestWait.until { await recorder.records(in: self.interval).flatMap(\.quota).count == 1 }
        XCTAssertTrue(first)
        // Wake at the same instant so a seed would pass the new source's time check.
        await runtime.prepareForSleep()
        await runtime.resumeAfterSleep()
        let waiting = try await TestWait.until { await client.paused }
        XCTAssertTrue(waiting)
        let seeded = await recorder.records(in: interval)
        XCTAssertTrue(seeded.flatMap(\.quota).isEmpty)
        clock.advance(1)
        await client.release()
        let received = try await TestWait.until {
            await recorder.records(in: self.interval).flatMap(\.quota).map(\.used) == [1, 2]
        }
        XCTAssertTrue(received)
    }

    private func writeClaudeAndDeepSeek() throws {
        let thread = UUID().uuidString.lowercased()
        let transcript = claude.appendingPathComponent("projects/sample/\(thread).jsonl")
        let format = ISO8601DateFormatter()
        let lines = [
            #"{"type":"user","uuid":"u1","parentUuid":null,"sessionId":"\#(thread)","timestamp":"\#(format.string(from: now))","promptId":"turn","message":{"role":"user","content":"fixture"}}"#,
            #"{"type":"assistant","uuid":"u2","parentUuid":"u1","sessionId":"\#(thread)","timestamp":"\#(format.string(from: now.addingTimeInterval(1)))","requestId":"one","message":{"id":"m1","role":"assistant","model":"claude-opus-5-5","stop_reason":"end_turn","content":[{"type":"text","text":"fixture"}],"usage":{"input_tokens":10,"cache_read_input_tokens":20,"cache_creation_input_tokens":0,"output_tokens":50}}}"#,
            #"{"type":"system","uuid":"u3","parentUuid":"u2","sessionId":"\#(thread)","timestamp":"\#(format.string(from: now.addingTimeInterval(2)))","subtype":"stop_hook_summary","preventedContinuation":false,"hookErrors":[],"hookAdditionalContext":[]}"#
        ]
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: transcript)

        let log = deepseek.appendingPathComponent("sessions/workspace/session-\(thread)/" + DeepSeekSessionReader.logName)
        let at = now.historyMS
        let records = [
            #"{"type":"session","version":4,"id":"session-\#(thread)","createdAt":\#(at),"delegationDepth":0}"#,
            #"{"type":"turn/start","seq":1,"time":\#(at),"data":{"turn":1}}"#,
            #"{"type":"step/start","seq":2,"time":\#(at + 1000),"data":{"turn":1,"step":1}}"#,
            #"{"type":"turn/end","seq":3,"time":\#(at + 2000),"data":{"turn":1,"reason":{"kind":"completed"}}}"#
        ]
        // A single raw block in a Zstandard frame.
        let bytes = Data((records.joined(separator: "\n") + "\n").utf8), header = bytes.count << 3 | 1
        let frame = Data([0x28, 0xB5, 0x2F, 0xFD, 0, 11 << 3, UInt8(header & 255), UInt8(header >> 8 & 255), UInt8(header >> 16)])
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (frame + bytes).write(to: log)
        clock.advance(4)
    }

    func testOtherServicesAreRecordedWithTheirQuotaGroupsAndGetNewTickets() async throws {
        let home = root.appendingPathComponent("antigravity", isDirectory: true), cli = root.appendingPathComponent("antigravity-cli", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let time: @Sendable () -> Date = { [clock, start] in start.addingTimeInterval(clock.time) }
        let reset = start.addingTimeInterval(5 * 86_400)
        let monitor = RecordedHarness {
            let at = time(), used = 10 + at.timeIntervalSince(reset.addingTimeInterval(-5 * 86_400))
            return QuotaSnapshot(buckets: ["gemini", "3p"].map { group in
                .init(id: group, name: nil, plan: nil, windows: [.init(id: "antigravity:\(group)-weekly", usedPercent: used, durationMinutes: 10080, resetsAt: reset)], credits: nil)
            }, capturedAt: at, accountScope: "fixture", resetCredits: nil)
        }
        let base = try XCTUnwrap(HarnessRegistry.localHarnesses.first { $0.descriptor.id == .antigravity })
        let definition = LocalHarnessDefinition(descriptor: base.descriptor, platforms: base.platforms, home: base.home,
            detectsDataDirectory: base.detectsDataDirectory, dataFile: base.dataFile, windowsExecutables: base.windowsExecutables) { _ in monitor }
        let runtime = EngineRuntime(demo: false, now: time, dismissalStore: nil, historyStorage: storage, historyReadBackDelay: .seconds(120),
            antigravityCLIHome: cli, localQuotaDirectory: root.appendingPathComponent("quota", isDirectory: true),
            activityHostServices: .init(resolve: { _ in [:] }), localHarnessDefinitions: [definition],
            installationDetection: { .init(installed: [.antigravity]) }, output: { _ in })
        addTeardownBlock { [root] in await runtime.stop(); try? FileManager.default.removeItem(at: root) }
        func send(_ method: String, _ params: [String: Any]) async throws {
            let bytes = try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "id": UUID().uuidString, "method": method,
                "supportsHarnessModules": true, "params": params])
            _ = await runtime.receive(bytes)
        }
        try await send("initialize", ["enabledProviders": ["antigravity"], "monitorSSH": false, "monitorWSL": false,
            "codexHome": EngineCodexSourceReport.path(codex), "claudeHome": EngineCodexSourceReport.path(claude),
            "deepseekHome": EngineCodexSourceReport.path(deepseek), "harnessHomes": ["antigravity": EngineCodexSourceReport.path(home)]])
        let started = try await TestWait.until { await monitor.log == ["record", "start"] }
        XCTAssertTrue(started)
        let current = await runtime.history
        let history = try XCTUnwrap(current)
        let read = try await TestWait.until { await history.recorder.records(in: self.interval).flatMap(\.quota).count == 2 }
        XCTAssertTrue(read)
        let readings = await history.recorder.records(in: interval).flatMap(\.quota)
        XCTAssertEqual(Set(readings.map(\.meter)), [.init(.antigravity, group: "gemini"), .init(.antigravity, group: "3p")])
        let sources = history.importSources()
        XCTAssertEqual(sources.homes[.antigravity], [home])
        XCTAssertEqual(sources.antigravityCLI, cli)

        // An import holds the homes that it began with, so turning any module off stops it.
        XCTAssertTrue(history.recorder.imports.begin())
        try await send("configure", ["enabledProviders": ["antigravity"]])
        XCTAssertFalse(history.recorder.imports.stopping)
        clock.advance(1)
        try await send("configure", ["enabledProviders": []])
        XCTAssertTrue(history.recorder.imports.stopping)
        history.recorder.imports.report(.failed)
        let off = await runtime.history
        XCTAssertNil(off?.source(.antigravity))
        XCTAssertTrue(off?.importSources().homes.isEmpty == true)
        XCTAssertTrue(try storage.position(.antigravity).off)
        try await send("configure", ["enabledProviders": ["antigravity"]])
        let again = try await TestWait.until { await monitor.log == ["record", "start", "stop", "record", "start"] }
        XCTAssertTrue(again)
        let ticket = await monitor.history
        XCTAssertNotNil(ticket)
    }

    func testClaudeAndDeepSeekReceiveNewTicketsAtTheSameHomes() async throws {
        let providers = ["claude", "deepseek"]
        let runtime = try await engine(providers)
        let current = await runtime.history
        let recorder = try XCTUnwrap(current?.recorder)
        for pass in 1...3 {
            if pass == 2 {
                _ = await runtime.receive(try command("configure", ["enabledProviders": []]))
                _ = await runtime.receive(try command("configure", ["enabledProviders": providers]))
            }
            if pass == 3 {
                await runtime.prepareForSleep()
                clock.advance(5)
                await runtime.resumeAfterSleep()
            }
            try writeClaudeAndDeepSeek()
            await runtime.refresh(discover: true)
            try await expectTurns(pass * 2, recorder: recorder)
            let turns = HistoryDay.joinedSegments(await recorder.records(in: interval))
            XCTAssertEqual(turns.filter { $0.provider == .claude && !$0.requests.isEmpty }.count, pass)
            XCTAssertEqual(turns.filter { $0.provider == .deepseek }.count, pass)
        }
    }

    func testDesktopExclusionsUseMirrorAndCloudIDsButKeepLocalCLIThreads() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Claude"), home = root.appendingPathComponent(".claude")
        let environment = ["APPDATA": WindowsCodexExecutableDiscovery.path(root)]
        let account = UUID().uuidString, organization = UUID().uuidString
        let directory = app.appendingPathComponent("claude-code-sessions/\(account)/\(organization)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": account]).write(to: app.appendingPathComponent("config.json"))
        let mirror = UUID().uuidString.lowercased(), local = UUID().uuidString.lowercased()
        func session(_ cli: String, _ fields: [String: Any]) throws {
            let id = "local_" + UUID().uuidString
            var row = fields
            row["sessionId"] = id; row["cliSessionId"] = cli
            try JSONSerialization.data(withJSONObject: row).write(to: directory.appendingPathComponent(id + ".json"))
        }
        try session(mirror, ["wslConfig": ["distribution": "fixture"]])
        try session(local, ["bridgeSessionIds": ["session_cloud"], "remoteControlSpawn": ["ccrSessionId": "cse_spawn"]])
        XCTAssertEqual(WindowsClaudeSessions.excluded(home, userHome: root, environment: environment), [mirror])
        XCTAssertEqual(WindowsClaudeSessions.excluded(home, includingCloud: true, userHome: root, environment: environment),
                       [mirror, "cloud", "spawn"])
    }

    func testSmallImportSizesNeedNoEnglishWords() {
        XCTAssertEqual([0, 1, 999, 1_000, 5_700_000].map(EngineHistoryImport.size), ["0 KB", "1 KB", "1 KB", "1 KB", "5.7 MB"])
    }

    func testWSLHistoryNamesTheDistributionForBothReaders() async throws {
        let recorder = HistoryRecorder(storage: storage, clock: { [start] in start })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex, .claude])
        defer { factory.stop() }
        for distro in ["Ubuntu", "Ubuntu-22.04", "bad@name"] {
            let profile = WindowsWSLProfile(distro: distro, user: "fixture", uid: 1000, home: "/home/fixture", identity: "2:40",
                codexHome: "/home/fixture/codex", claudeHome: "/home/fixture/claude", codexIdentity: "2:41", claudeIdentity: "2:42")
            for provider in [AgentProvider.codex, .claude] {
                let target = try XCTUnwrap(profile.target(provider))
                let connection = factory.connect(target, id: UUID())
                let ticket = await connection.attach(provider == .codex ? .codex : .claude, root: "fixture", version: 1)
                let host = try XCTUnwrap(ticket?.host)
                let names = await recorder.remoteDisplayNames()
                XCTAssertEqual(HistoryMachineNames(names).name(host, transport: .wsl), distro == "bad@name" ? "WSL" : distro)
                connection.close()
            }
        }
    }

    func testJSONBooleansAndRemoteClaudeToolModes() async throws {
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(#"{"flag":true,"count":1}"#.utf8)) as? [String: NSNumber])
        let flag = try XCTUnwrap(fields["flag"]), count = try XCTUnwrap(fields["count"])
        XCTAssertEqual(String(cString: flag.objCType), "c")
        XCTAssertNotEqual(String(cString: count.objCType), "c")

        let recorder = HistoryRecorder(storage: storage, clock: { [start] in start })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.claude])
        let target = RemoteActivityTarget(id: "remote-ssh-discovered:fixture", name: "fixture", alias: "fixture", home: "")
        let connection = factory.connect(target, id: UUID())
        let attached = await connection.attach(.claude, root: String(repeating: "a", count: 64), version: 1)
        let ticket = try XCTUnwrap(attached)
        var state = ClaudeActivityState(sourceID: target.id, sourceName: target.name)
        state.beginRemoteHistory(since: ticket.since)
        let thread = UUID().uuidString.lowercased()
        func line(_ kind: String, _ seconds: Int, _ extra: String = "") {
            let at = start.timeIntervalSince1970 + Double(seconds)
            let text = #"{"origin":"transcript","kind":"\#(kind)","sessionId":"\#(thread)","promptId":"turn","at":\#(at)\#(extra)}"#
            state.consume(Data(text.utf8), now: start.addingTimeInterval(10))
        }
        line("prompt", 0)
        for (index, value) in ["true", "false", "1"].enumerated() {
            line("toolStart", index * 2 + 1, #","itemId":"tool\#(index)","historyTool":"Read","isBackground":\#(value)"#)
            // An unverified start leaves only the end, with unknown mode.
            line("toolEnd", index * 2 + 2, #","itemId":"tool\#(index)","historyEnd":true"#)
        }
        ticket.submit(try XCTUnwrap(state.history))
        connection.close()
        factory.stop()
        await recorder.flush()
        let days = await recorder.records(in: interval)
        let turn = try XCTUnwrap(HistoryDay.joinedSegments(days).first)
        let tools = turn.tools.values.sorted { ($0.end ?? 0) < ($1.end ?? 0) }
        XCTAssertEqual(tools.map(\.mode), [.background, .foreground, .unknown])
    }
}
