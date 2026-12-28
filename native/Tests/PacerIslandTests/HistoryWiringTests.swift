import XCTest
import PacerMacSupport
import PacerTestSupport
@testable import PacerCore
@testable import PacerIsland

@MainActor
final class HistoryWiringTests: XCTestCase {
    func testDemoNeverOpensARealHistoryStore() async {
        let model = IslandModel(demo: true, demoArguments: nil)
        XCTAssertNil(model.historyRecorder)
        XCTAssertNil(model.remoteHistory)
        XCTAssertNil(model.historyLookup)
        for provider in AgentProvider.allCases { XCTAssertNil(model.historySource(provider)) }
        await model.shutdown()
    }

    func testEstimateAndImportFollowEnabledModulesAndAutomaticDetection() async throws {
        let name = testDefaultsName("history-modules")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = URL(fileURLWithPath: name).deletingLastPathComponent()
        for key in ["codexHome", "claudeHome", "deepseekHome"] {
            defaults.set(root.appendingPathComponent(key).path, forKey: key)
        }
        ProviderModules(claudeMode: .disabled).save(to: defaults)
        let model = IslandModel(demo: true, demoArguments: [], defaults: defaults,
                                installation: .init(installed: [.codex, .claude]),
                                historyDirectory: root.appendingPathComponent("cycles"))
        addTeardownBlock {
            await model.shutdown()
            removeTestDefaults(name)
        }

        let stamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
        let id = UUID().uuidString.lowercased()
        let rollout = Data("""
        {"timestamp":"\(stamp)","type":"session_meta","payload":{"id":"\(id)","originator":"Codex Desktop"}}
        {"timestamp":"\(stamp)","type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}}
        """.utf8)
        let transcript = Data("""
        {"timestamp":"\(stamp)","type":"user","sessionId":"\(id)","promptId":"turn","message":{"role":"user"}}
        """.utf8)
        func write(_ data: Data, to url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        try write(rollout, to: model.home.appendingPathComponent("archived_sessions/rollout-\(id).jsonl"))
        try write(transcript, to: model.claudeHome.appendingPathComponent("projects/example/\(id).jsonl"))
        let now = Date().addingTimeInterval(1)
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { now })
        let sources = model.historyImportSources
        XCTAssertEqual(sources.homes, [.codex: [model.home]])
        XCTAssertEqual(Set(sources.currentCycles.keys), [.codex])
        let estimate = try await recorder.estimateImport(sources)
        XCTAssertEqual(estimate.providers, [.codex])
        XCTAssertEqual(estimate.bytes, Int64(rollout.count))
        let result = try await recorder.startImport(sources)
        XCTAssertEqual(result.tasks, 1)
        let days = await recorder.records(in: .init(start: now.addingTimeInterval(-120), end: now))
        XCTAssertEqual(HistoryDay.joinedSegments(days).map(\.provider), [.codex])

        ProviderModules(codexMode: .disabled, deepseekMode: .enabled).save(to: defaults)
        model.applySettings(sourceChanged: false)
        let changed = model.historyImportSources
        XCTAssertEqual(changed.homes, [.claude: [model.claudeHome], .deepseek: [model.deepseekHome]])
        XCTAssertEqual(Set(changed.currentCycles.keys), [.claude])
        let remaining = try await recorder.estimateImport(changed)
        XCTAssertEqual(remaining.providers, [.claude])
        XCTAssertEqual(remaining.bytes, Int64(transcript.count))

        model.historyRecorder = recorder
        var settings = ProviderModules(codexMode: .disabled, deepseekMode: .enabled)
        for provider in [AgentProvider.antigravity, .workbuddy, .workbuddyAI] {
            settings.setMode(.enabled, for: provider)
            settings.save(to: defaults)
            model.applySettings(sourceChanged: false)
            XCTAssertTrue(model.isModuleEnabled(provider))
            XCTAssertTrue(recorder.imports.begin())
            model.applySettings(sourceChanged: false)
            XCTAssertFalse(recorder.imports.stopping)
            settings.setMode(.disabled, for: provider)
            settings.save(to: defaults)
            model.applySettings(sourceChanged: false)
            XCTAssertTrue(recorder.imports.stopping, provider.rawValue)
            recorder.imports.report(.finished(result))
        }
    }
}

extension HistoryWiringTests {
    func testSleepAndQuitRetireRemoteReadersAndWakeRequiresNewBaseline() async throws {
        let name = testDefaultsName("history-sleep")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = URL(fileURLWithPath: name).deletingLastPathComponent()
        for key in ["codexHome", "claudeHome", "deepseekHome"] { defaults.set(root.appendingPathComponent(key).path, forKey: key) }
        defaults.set(false, forKey: "monitorSSH")
        defaults.set(false, forKey: IslandModel.monitorsDurableKey)
        defaults.set("/nonexistent/codex", forKey: "codexExecutable")
        ProviderModules(codexMode: .enabled, claudeMode: .disabled, deepseekMode: .disabled).save(to: defaults)
        let model = IslandModel(defaults: defaults, installation: .init(installed: [.codex]),
            historyDirectory: root.appendingPathComponent("cycles"),
            completionDismissalStore: CompletionDismissalStore(fileURL: root.appendingPathComponent("dismissals.json")))
        addTeardownBlock { await model.shutdown(); removeTestDefaults(name) }
        let now = Date()
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { now })
        model.historyRecorder = recorder
        let target = RemoteActivityTarget(id: "fixture", name: "Synthetic", alias: "fixture", home: "")
        let before = try XCTUnwrap(model.remoteHistory).connect(target, id: UUID())
        let attached = await before.attach(.codex, root: "root", version: 1)
        let old = try XCTUnwrap(attached)
        let thread = UUID().uuidString
        func batch(_ id: String) -> HistoryBatch {
            let request = HistoryRequest(id: id, at: now.historyMS, tokens: .init(output: 10))
            return .init(rows: [.init(thread: thread, turn: "turn", parent: nil, project: nil, model: nil,
                started: nil, continuation: false, at: now.historyMS, fact: .request(request))])
        }
        old.submit(batch("live"))
        await model.prepareForSleep()
        XCTAssertFalse(old.isCurrent)
        XCTAssertNil(model.remoteHistory)
        await model.resumeAfterSleep()
        old.submit(batch("stale"))
        let obsolete = await before.attach(.codex, root: "root", version: 1)
        XCTAssertNil(obsolete)
        let after = try XCTUnwrap(model.remoteHistory).connect(target, id: UUID())
        let resumed = await after.attach(.codex, root: "root", version: 1)
        let current = try XCTUnwrap(resumed)
        current.submit(batch("awake"))
        let page = try await recorder.analytics(.init(.day, anchor: now), now: now.addingTimeInterval(1)).dayPage()
        let task = try XCTUnwrap(page.tasks.first)
        XCTAssertEqual(page.count, 1)
        XCTAssertEqual(task.usage.requests, 2)
        let names = await HistoryMachineNames(recorder.remoteDisplayNames())
        XCTAssertEqual(task.sourceTag(names), "Synthetic")
        XCTAssertEqual(task.sourceTag(.init()), "SSH")
        await model.shutdown()
        XCTAssertFalse(current.isCurrent)
        XCTAssertNil(model.remoteHistory)
    }

    /// A Mac that slept used nothing itself, so the rise of the meter still
    /// tells whose it is. A module that was off can have been used.
    func testOnlyAModuleThatWasOffLeavesAQuotaReadingInDoubt() async throws {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var time = Date()
            var now: Date { lock.withLock { time } }
            func advance(_ seconds: Double) { lock.withLock { time += seconds } }
        }
        let name = testDefaultsName("history-meter")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = URL(fileURLWithPath: name).deletingLastPathComponent()
        for key in ["codexHome", "claudeHome", "deepseekHome"] { defaults.set(root.appendingPathComponent(key).path, forKey: key) }
        defaults.set(false, forKey: "monitorSSH")
        defaults.set(false, forKey: IslandModel.monitorsDurableKey)
        defaults.set("/nonexistent/codex", forKey: "codexExecutable")
        ProviderModules(codexMode: .enabled, claudeMode: .disabled, deepseekMode: .disabled).save(to: defaults)
        let model = IslandModel(defaults: defaults, installation: .init(installed: [.codex]),
            historyDirectory: root.appendingPathComponent("cycles"),
            completionDismissalStore: CompletionDismissalStore(fileURL: root.appendingPathComponent("dismissals.json")))
        addTeardownBlock { await model.shutdown(); removeTestDefaults(name) }
        let clock = Clock(), start = clock.now
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { clock.now })
        model.historyRecorder = recorder
        func read(_ used: Double) throws {
            clock.advance(3600)
            let window = QuotaWindow(id: "seven_day", usedPercent: used, durationMinutes: 10080, resetsAt: start.addingTimeInterval(500_000))
            try XCTUnwrap(model.historySource(.codex)).quota(.init(
                buckets: [.init(id: "codex", name: "Codex", plan: nil, windows: [window], credits: nil)],
                capturedAt: clock.now, accountScope: "account", resetCredits: nil))
        }
        try read(1); try read(2)
        await model.prepareForSleep()
        clock.advance(28_800)
        await model.resumeAfterSleep()
        try read(3)
        for mode in [ProviderModuleMode.disabled, .enabled] {
            clock.advance(60)
            ProviderModules(codexMode: mode, claudeMode: .disabled, deepseekMode: .disabled).save(to: defaults)
            model.applySettings(sourceChanged: false)
        }
        try read(4)
        let days = recorder.queue.sync { recorder.store.snapshots(from: start.historyMS, until: clock.now.historyMS + 1) }
        let readings = days.flatMap(\.quota)
        XCTAssertEqual(readings.map(\.used), [1, 2, 3, 4])
        XCTAssertEqual(readings.map(\.gap), [true, false, false, true])
    }

    /// What this Mac's tasks did while Pacer was closed or asleep is read from
    /// their logs once it follows them again.
    func testTheAppReadsWhatItMissedOnceItRunsAgain() async throws {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var time = Date().addingTimeInterval(-7200)
            var now: Date { lock.withLock { time } }
            func advance(_ seconds: Double) { lock.withLock { time += seconds } }
        }
        let name = testDefaultsName("history-missed")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = URL(fileURLWithPath: name).deletingLastPathComponent(), clock = Clock()
        for key in ["codexHome", "claudeHome", "deepseekHome"] { defaults.set(root.appendingPathComponent(key).path, forKey: key) }
        defaults.set(false, forKey: "monitorSSH")
        defaults.set(false, forKey: IslandModel.monitorsDurableKey)
        defaults.set("/nonexistent/codex", forKey: "codexExecutable")
        ProviderModules(codexMode: .enabled, claudeMode: .disabled, deepseekMode: .disabled).save(to: defaults)
        func work() throws {
            let id = UUID().uuidString.lowercased(), stamp = ISO8601DateFormatter().string(from: clock.now)
            let url = root.appendingPathComponent("codexHome/sessions/2026/12/23/rollout-2026-12-23T00-00-00-\(id).jsonl")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("""
            {"timestamp":"\(stamp)","type":"session_meta","payload":{"id":"\(id)","originator":"Codex Desktop"}}
            {"timestamp":"\(stamp)","type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}}
            {"timestamp":"\(stamp)","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn"}}

            """.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: clock.now], ofItemAtPath: url.path)
        }
        let earlier = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { clock.now })
        _ = earlier.bind(.codex, home: root.appendingPathComponent("codexHome"))
        clock.advance(60); earlier.invalidate(.codex, .quit)
        await earlier.flush()
        clock.advance(600); try work()
        clock.advance(600)

        let model = IslandModel(defaults: defaults, installation: .init(installed: [.codex]),
            historyDirectory: root.appendingPathComponent("cycles"),
            completionDismissalStore: CompletionDismissalStore(fileURL: root.appendingPathComponent("dismissals.json")))
        addTeardownBlock { await model.shutdown(); removeTestDefaults(name) }
        model.historyReadBackDelay = .milliseconds(20)
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { clock.now })
        model.historyRecorder = recorder
        func tasks() async -> Int {
            HistoryDay.joinedSegments(await recorder.records(in: .init(start: clock.now.addingTimeInterval(-7200), end: clock.now))).count
        }
        XCTAssertNotNil(model.historySource(.codex))
        let started = try await TestWait.until { await tasks() == 1 }
        XCTAssertTrue(started)
        await model.prepareForSleep()
        clock.advance(600); try work()
        clock.advance(600)
        await model.resumeAfterSleep()
        XCTAssertNotNil(model.historySource(.codex))
        let awake = try await TestWait.until { await tasks() == 2 }
        XCTAssertTrue(awake)
        let lost = await recorder.lostTimes(now: clock.now)
        XCTAssertNil(lost[.codex])
    }

    /// History reads later what a machine did while Pacer could not reach it,
    /// but not what it did while the user had it switched off.
    func testMachineSwitchedOnAgainStartsAFreshRecord() async throws {
        let name = testDefaultsName("history-switch")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = URL(fileURLWithPath: name).deletingLastPathComponent()
        for key in ["codexHome", "claudeHome", "deepseekHome"] { defaults.set(root.appendingPathComponent(key).path, forKey: key) }
        defaults.set(false, forKey: IslandModel.monitorsDurableKey)
        defaults.set("/nonexistent/codex", forKey: "codexExecutable")
        ProviderModules(codexMode: .enabled, claudeMode: .disabled, deepseekMode: .disabled).save(to: defaults)
        let model = IslandModel(defaults: defaults, installation: .init(installed: [.codex]),
            historyDirectory: root.appendingPathComponent("cycles"),
            completionDismissalStore: CompletionDismissalStore(fileURL: root.appendingPathComponent("dismissals.json")))
        addTeardownBlock { await model.shutdown(); removeTestDefaults(name) }
        model.historyRecorder = HistoryRecorder(storage: MacHistoryStorage(root: root))
        model.applySettings(sourceChanged: false)
        let target = RemoteActivityTarget(id: ConnectionSource.sshPrefix + "fixture", name: "Synthetic", alias: "fixture", home: "")
        func resume() async throws -> Int? {
            let connection = try XCTUnwrap(model.remoteHistory).connect(target, id: UUID())
            let attached = await connection.attach(.codex, root: "root", version: 1)
            connection.close()
            return try XCTUnwrap(attached).resume
        }
        let first = try await resume(), reconnected = try await resume()
        XCTAssertNil(first); XCTAssertNotNil(reconnected)
        model.setSSHHost(target.id, monitored: false)
        model.setSSHHost(target.id, monitored: true)
        let machine = try await resume(), after = try await resume()
        XCTAssertNil(machine); XCTAssertNotNil(after)
        for on in [false, true] {
            defaults.set(on, forKey: "monitorSSH")
            model.applySettings(sourceChanged: false)
        }
        let all = try await resume()
        XCTAssertNil(all)
    }
}
