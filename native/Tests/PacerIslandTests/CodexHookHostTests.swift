import SwiftUI
import XCTest
@testable import PacerCore
@testable import PacerIsland
import PacerMacSupport
import PacerTestSupport

/// A Dot poll the test drives: it records each start and stop, and reports
/// whatever catalog and turns the test hands it.
private final class ScriptedDot: @unchecked Sendable {
    private let lock = NSLock()
    private var catalog: (@Sendable (DurableActivityCatalog?) -> Void)?
    private var history: (@Sendable (String, [DurableTurnHistory]) -> Void)?
    private(set) var homes: [URL] = []
    private(set) var running = 0

    var starts: Int { lock.withLock { homes.count } }
    var active: Int { lock.withLock { running } }
    var lastHome: URL? { lock.withLock { homes.last } }

    func observe(home: URL, catalog: @escaping @Sendable (DurableActivityCatalog?) -> Void,
                 history: @escaping @Sendable (String, [DurableTurnHistory]) -> Void) async {
        lock.withLock { homes.append(home); running += 1; self.catalog = catalog; self.history = history }
        try? await Task.sleep(nanoseconds: 3_600_000_000_000)
        lock.withLock { running -= 1 }
    }
    func report(_ value: DurableActivityCatalog) { lock.withLock { catalog }?(value) }
    func report(_ scope: String, _ turns: [DurableTurnHistory]) { lock.withLock { history }?(scope, turns) }
}

/// The Mac host around Pacer's Codex hooks: which rollouts it watches, when it
/// recomputes the hooks' status, and which Codex home it installs them in.
@MainActor
final class CodexHookHostTests: XCTestCase {
    private let first = "019a0000-0000-7000-8000-0000000000a1"
    private let resumed = "019a0000-0000-7000-8000-0000000000a2"

    private func temporaryHome(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-\(label)-" + UUID().uuidString, isDirectory: true)
        let home = root.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return home
    }

    private func model(home: URL, hooks: CodexHookHostFixture? = nil, durable: MacDurableMonitor = MacDurableMonitor { _, _, _, _ in }) throws -> IslandModel {
        let domain = testDefaultsName("CodexHookHostTests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        addTeardownBlock { removeTestDefaults(domain) }
        ProviderModules(codexMode: .enabled, claudeMode: .disabled, deepseekMode: .disabled).save(to: defaults)
        defaults.set(home.path, forKey: "codexHome")
        defaults.set(false, forKey: "monitorSSH"); defaults.set(false, forKey: IslandModel.monitorsDurableKey)
        let executable = try hooks.map { _ in try CodexHookHostFixture.executable(in: home).path } ?? "/nonexistent/codex"
        defaults.set(executable, forKey: "codexExecutable")
        defaults.set(false, forKey: "systemNotifications")
        let model = IslandModel(demo: false, defaults: defaults, installation: .init(codexInstalled: true, claudeInstalled: false),
            completionDismissalStore: CompletionDismissalStore(fileURL: home.deletingLastPathComponent().appendingPathComponent("dismissals.json")),
            durableMonitor: durable, codexHooks: hooks?.dependencies)
        model.hostApplicationResolver = { _, _, _ in [:] }
        addTeardownBlock { await model.shutdown() }
        return model
    }

    private func line(_ type: String, _ payload: [String: Any], at date: Date) throws -> Data {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": formatter.string(from: date), "payload": payload]) + Data([10])
    }

    /// A rollout with a running turn in the given day folder.
    private func rollout(_ thread: String, day: String, home: URL, at date: Date) throws -> URL {
        let folder = home.appendingPathComponent("sessions/" + day, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-2026-11-21T10-00-00-\(thread).jsonl")
        try (line("session_meta", ["id": thread, "originator": "Codex Desktop", "cwd": "/fixture"], at: date)
            + line("event_msg", ["type": "task_started", "turn_id": "turn-1"], at: date)).write(to: file)
        return file
    }

    /// Appends one UserPromptSubmit row naming `rollout`, as Pacer's hook does.
    private func announce(_ rollout: URL, thread: String, home: URL, at date: Date, event: String = "UserPromptSubmit") throws {
        let spool = CodexHookSpool.current(home: home)
        try FileManager.default.createDirectory(at: spool.deletingLastPathComponent(), withIntermediateDirectories: true)
        let row: [String: Any] = ["v": 1, "hook": 1, "at": date.timeIntervalSince1970, "event": event, "thread": thread,
                                  "turn": "turn-1", "agent": NSNull(), "agentType": NSNull(), "transcript": rollout.path,
                                  "agentTranscript": NSNull(), "approval": NSNull(), "reason": NSNull()]
        let data = try JSONSerialization.data(withJSONObject: row) + Data([10])
        if let handle = try? FileHandle(forWritingTo: spool) {
            try handle.seekToEnd(); try handle.write(contentsOf: data); try handle.close()
        } else {
            try data.write(to: spool)
        }
    }

    private func append(_ data: Data, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd(); try handle.write(contentsOf: data); try handle.close()
    }

    func testARolloutAHookNamesInASpoolAppendIsWatchedForItsNextWrite() async throws {
        let home = try temporaryHome("codex-watch")
        let model = try model(home: home)
        let start = Date().addingTimeInterval(-30)
        let today = try rollout(first, day: "2026/11/21", home: home, at: start)
        try announce(today, thread: first, home: home, at: start)
        model.refreshActivity()
        try await TestWait.until { model.activities.contains { $0.threadID == self.first } }
        XCTAssertTrue(model.watchedLogURLs.contains(CodexHookSpool.current(home: home)))

        // A week-old conversation continues: only the spool's append names its rollout,
        // and the read that append causes is a metrics read.
        let older = try rollout(resumed, day: "2026/11/14", home: home, at: start.addingTimeInterval(1))
        try announce(older, thread: resumed, home: home, at: start.addingTimeInterval(1))
        model.refreshActivity(metricsOnly: true)
        try await TestWait.until { model.activities.contains { $0.threadID == self.resumed } }
        let watched = try await TestWait.until { model.watchedLogURLs.contains(older.standardizedFileURL) || model.watchedLogURLs.contains(older) }
        XCTAssertTrue(watched, "The rollout found by the metrics read is watched")

        // Only that rollout changes now: Codex asks the user a question. No hook row, no panel.
        let question = #"{"questions":[{"title":"PRIVATE question","options":["PRIVATE option"]}]}"#
        try append(line("response_item", ["type": "function_call", "name": "request_user_input_async", "call_id": "call-1", "arguments": question],
                        at: start.addingTimeInterval(2))
                   + line("response_item", ["type": "function_call_output", "call_id": "call-1", "output": #"{"accepted":true}"#],
                          at: start.addingTimeInterval(3)), to: older)
        let asked = try await TestWait.until { model.pendingInputRequests.contains { $0.threadID == self.resumed } }
        XCTAssertTrue(asked, "The question shows from the rollout's own file event")
    }

    func testSpoolAppendsStillReachTheModelAfterSleepAndRotation() async throws {
        let home = try temporaryHome("codex-rewatch"), model = try model(home: home)
        let start = Date().addingTimeInterval(-60)
        let original = try rollout(first, day: "2026/11/21", home: home, at: start)
        let other = try rollout(resumed, day: "2026/11/14", home: home, at: start)
        try announce(original, thread: first, home: home, at: start)
        model.refreshActivity()
        let running = try await TestWait.until { model.activities.contains { $0.threadID == self.first && $0.phase == .running } }
        XCTAssertTrue(running)

        await model.prepareForSleep()
        // Only the contents change during sleep. The wake read returns the same URLs.
        try append(line("event_msg", ["type": "task_complete", "turn_id": "turn-1"], at: Date()), to: original)
        await model.resumeAfterSleep()
        let woke = try await TestWait.until { model.pendingCompletions.contains { $0.threadID == self.first } }
        XCTAssertTrue(woke)
        try announce(other, thread: resumed, home: home, at: start.addingTimeInterval(2))
        let resumedTurn = try await TestWait.until { model.activities.contains { $0.threadID == self.resumed && $0.phase == .running } }
        XCTAssertTrue(resumedTurn, "An append to the existing spool wakes the collapsed panel after sleep")

        try FileManager.default.moveItem(at: CodexHookSpool.current(home: home), to: CodexHookSpool.previous(home: home))
        try announce(other, thread: resumed, home: home, at: start.addingTimeInterval(3), event: "SessionEnd")
        let closed = try await TestWait.until { !model.activities.contains { $0.threadID == self.resumed && $0.phase == .running } }
        XCTAssertTrue(closed)
        try announce(other, thread: resumed, home: home, at: start.addingTimeInterval(4))
        let reopened = try await TestWait.until { model.activities.contains { $0.threadID == self.resumed && $0.phase == .running } }
        XCTAssertTrue(reopened, "Only the replacement spool receives this append")
    }

    func testQuietTurnExpiresWithoutAnotherFileEvent() async throws {
        let home = try temporaryHome("codex-expiry"), model = try model(home: home)
        let start = Date().addingTimeInterval(-3 * 3600 + 5)
        let file = try rollout(first, day: "2026/11/21", home: home, at: start)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try announce(file, thread: first, home: home, at: start)
        model.refreshActivity()
        let appeared = try await TestWait.until { model.activities.contains { $0.threadID == self.first && $0.phase == .running } }
        XCTAssertTrue(appeared)
        let expired = try await TestWait.until { !model.activities.contains { $0.threadID == self.first && $0.phase == .running } }
        XCTAssertTrue(expired, "The deadline alone must release the running task")
    }

    func testRouteRefreshesKeepOneDotPollSoATurnThatEndsBetweenPollsCompletesOnce() async throws {
        let home = try temporaryHome("codex-dot")
        let dot = ScriptedDot()
        let monitor = MacDurableMonitor { home, catalog, history, _ in await dot.observe(home: home, catalog: catalog, history: history) }
        let model = try model(home: home, durable: monitor)
        model.defaults.set(true, forKey: IslandModel.monitorsDurableKey)
        let thread = "019a0000-0000-7000-8000-0000000000d1", start = Date().addingTimeInterval(-60)
        func turn(_ status: DurableTurnHistory.Status, completed: Double? = nil) -> DurableTurnHistory {
            DurableTurnHistory(threadID: thread, name: "Synthetic Dot task", turnID: "turn-1", rootTurnID: nil, status: status,
                               startedAt: start, completedAt: completed.map { start.addingTimeInterval($0) }, report: nil)
        }

        // Routes are refreshed every 30 seconds, and each refresh syncs Dot.
        for _ in 0..<3 { model.syncDurable() }
        try await TestWait.until { dot.active == 1 }
        XCTAssertEqual(dot.starts, 1, "The same home keeps its one poll")

        dot.report(DurableActivityCatalog(scope: "account", threadIDs: [thread]))
        dot.report("account", [turn(.inProgress)])
        try await TestWait.until { model.activities.contains { $0.threadID == thread && $0.phase == .running } }

        // The turn ends; a route refresh comes before the next poll reads it.
        model.syncDurable()
        dot.report("account", [turn(.completed, completed: 50)])
        try await TestWait.until { model.pendingCompletions.contains { $0.threadID == thread } }
        dot.report("account", [turn(.completed, completed: 50)])
        model.syncDurable()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.pendingCompletions.filter { $0.threadID == thread }.count, 1, "One ending, reported once")
        XCTAssertEqual(dot.starts, 1)

        // Turning Dot off stops the poll; on again starts one.
        model.defaults.set(false, forKey: IslandModel.monitorsDurableKey)
        model.syncDurable()
        try await TestWait.until { dot.active == 0 }
        XCTAssertEqual(dot.active, 0)
        model.defaults.set(true, forKey: IslandModel.monitorsDurableKey)
        model.syncDurable()
        try await TestWait.until { dot.starts == 2 && dot.active == 1 }
        XCTAssertEqual(dot.starts, 2)

        // Another Codex home is another poll.
        let other = try temporaryHome("codex-dot-other")
        model.defaults.set(other.path, forKey: "codexHome")
        model.syncDurable()
        try await TestWait.until { dot.starts == 3 && dot.active == 1 }
        XCTAssertEqual(dot.lastHome?.standardizedFileURL, other.standardizedFileURL)

        // Sleep stops the monitor directly; waking syncs it again and it restarts.
        monitor.stop()
        try await TestWait.until { dot.active == 0 }
        model.syncDurable()
        try await TestWait.until { dot.starts == 4 && dot.active == 1 }
        XCTAssertEqual(dot.starts, 4)
    }

    private func store(_ home: URL) -> CodexHookVerificationStore {
        .init(home: home, files: MacFileSystem(), storage: MacClaudeHookStorage())
    }

    func testHealthyStartupSettingsAndUnchangedFileEventsUseOnlyLocalFiles() async throws {
        let home = try temporaryHome("codex-verified"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        try CodexHookHostFixture.seed(home: home)
        let platform = MacCodexHookPlatform()
        let cli = URL(fileURLWithPath: try XCTUnwrap(model.defaults.string(forKey: "codexExecutable")))
        let identity = try XCTUnwrap(CodexExecutableIdentity.read(cli, files: platform.files, platform: platform.executables))
        let inspector = CodexHookLocalInspector(files: platform.files, paths: platform.paths)
        try store(home).save(inspector.fingerprint(home: home, executable: identity, hookSet: .full, host: platform.hostFacts(home: home)))

        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(model.codexInstalledHookCount, 9)
        hooks.advance(600)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(hooks.selectionCount, 1)
        model.syncCodexHooks(.settingsOpened)
        try await TestWait.until { hooks.selectionCount == 2 }
        try CodexHookHostFixture.writeConfig(home: home, set: .full)
        try await TestWait.until { hooks.selectionCount == 3 }
        model.codexApplicationDidLaunch("com.openai.codex")
        try await TestWait.until { hooks.selectionCount == 4 }
        XCTAssertEqual(hooks.selectionCount, 4)
        XCTAssertTrue(hooks.clientLaunches.isEmpty)
    }

    func testStartupReplacesAnEarlierReleasesProgramAndKeepsTheApproval() async throws {
        let home = try temporaryHome("codex-program"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        try CodexHookHostFixture.seed(home: home)
        let program = CodexHookProgram.script(home: home), config = CodexHookTrustWatch.trustFile(home: home)
        try CodexHookHostFixture.write(Data("# An earlier release's program\n".utf8), to: program)
        let trusted = try Data(contentsOf: config)
        // That release had confirmed the setup with its own program.
        let platform = MacCodexHookPlatform(), facts = try XCTUnwrap(platform.hostFacts(home: home))
        let cli = URL(fileURLWithPath: try XCTUnwrap(model.defaults.string(forKey: "codexExecutable")))
        let identity = try XCTUnwrap(CodexExecutableIdentity.read(cli, files: platform.files, platform: platform.executables))
        try store(home).save(CodexHookLocalInspector(files: platform.files, paths: platform.paths)
            .fingerprint(home: home, executable: identity, hookSet: .full,
                         host: .init(launcherSHA256: facts.launcherSHA256, launcherUsable: facts.launcherUsable, runtimeAvailable: true,
                                     programSHA256: facts.programSHA256, policySnapshot: facts.policySnapshot)))

        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(try Data(contentsOf: program), CodexHookProgram.source)
        XCTAssertEqual(try Data(contentsOf: config), trusted)
        XCTAssertFalse(hooks.calls.contains { $0.method.hasPrefix("plugin/") || $0.method.hasPrefix("marketplace/") })
        XCTAssertEqual(try store(home).load()?.programSHA256, platform.hostFacts(home: home)?.programSHA256)
        XCTAssertEqual(platform.hostFacts(home: home)?.programCurrent, true)
    }

    func testTransientConfigRecheckRetainsRunningUntilScheduledRetry() async throws {
        let home = try temporaryHome("codex-transient"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        try CodexHookHostFixture.seed(home: home)
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .running }
        let verified = try XCTUnwrap(store(home).load())

        hooks.failHookReads([-32603, -32603, -32603])
        try CodexHookHostFixture.writeConfig(home: home, set: .full, hash: "changed")
        for (attempt, delay) in [2.0, 10.0].enumerated() {
            let waiting = try await TestWait.until {
                hooks.retryWaiting && hooks.calls.filter { $0.method == "hooks/list" }.count == attempt + 2
            }
            XCTAssertTrue(waiting)
            XCTAssertEqual(model.codexHookStatus, .running)
            hooks.releaseRetry(after: delay)
        }
        let waiting = try await TestWait.until { hooks.scheduledRetryWaiting }
        XCTAssertTrue(waiting)
        XCTAssertEqual(model.codexHookStatus, .running)
        XCTAssertEqual(hooks.calls.filter { $0.method == "hooks/list" }.count, 4)

        hooks.advance(600)
        hooks.releaseRetry(after: 600)
        let recovered = try await TestWait.until {
            // A read can meet the moment in which the file is replaced.
            guard let current = try? self.store(home).load() else { return false }
            return current.configSHA256 != verified.configSHA256
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(model.codexHookStatus, .running)
        XCTAssertEqual(hooks.calls.filter { $0.method == "hooks/list" }.count, 5)
        XCTAssertFalse(model.codexHooksNeedUser)
    }

    func testRemovingRegistrationFromConfigWhileRunningRepairsIt() async throws {
        let home = try temporaryHome("codex-config-repair"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        try CodexHookHostFixture.seed(home: home)
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(model.codexHookStatus, .running)

        let config = CodexHookTrustWatch.trustFile(home: home)
        let registered = try Data(contentsOf: config)
        try CodexHookHostFixture.writeConfig(home: home, set: nil)
        let repaired = try await TestWait.until {
            guard hooks.calls.filter({ $0.method == "hooks/list" }).count >= 2 else { return false }
            return try Data(contentsOf: config) == registered
        }
        XCTAssertTrue(repaired)
        XCTAssertEqual(hooks.calls.filter { $0.method == "plugin/install" }.count, 1)
        XCTAssertEqual(model.codexHookStatus, .running)
    }

    func testConfirmedSetupFailureRecoversWhenTheMarketplaceDirectoryIsDeleted() async throws {
        let home = try temporaryHome("codex-failed"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        let layout = CodexHookPlugin.Layout(home: home)
        try CodexHookHostFixture.write(Data("foreign marker".utf8), to: layout.owner)
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .installFailed }
        XCTAssertTrue(hooks.clientLaunches.isEmpty)

        try FileManager.default.removeItem(at: layout.root)
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(model.codexHookStatus, .running)
        XCTAssertEqual(hooks.calls.filter { $0.method == "plugin/install" }.count, 1)
        XCTAssertEqual(model.defaults.dictionary(forKey: "codexHookManagedHome")?["home"] as? String, home.path)
    }

    func testLiveHomeMoveRemovesOldHooksBeforeInstallingNewHooks() async throws {
        let old = try temporaryHome("codex-old"), new = try temporaryHome("codex-new"), hooks = CodexHookHostFixture()
        let model = try model(home: old, hooks: hooks)
        try CodexHookHostFixture.seed(home: old)
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .running }

        model.defaults.set(new.path, forKey: "codexHome")
        model.syncCodexHooks()
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(hooks.calls.filter { ["plugin/uninstall", "marketplace/remove", "plugin/install"].contains($0.method) },
                       [.init(home: old.path, method: "plugin/uninstall"), .init(home: old.path, method: "marketplace/remove"),
                        .init(home: new.path, method: "plugin/install")])
        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexHookProgram.launcher(home: old).path))
        XCTAssertNil(try store(old).load())
        XCTAssertEqual(model.defaults.dictionary(forKey: "codexHookManagedHome")?["home"] as? String, new.path)
    }

    func testStartupRecoversAnOldSavedHomeBeforeInstallingNewHooks() async throws {
        let old = try temporaryHome("codex-saved"), new = try temporaryHome("codex-configured"), hooks = CodexHookHostFixture()
        let model = try model(home: new, hooks: hooks)
        let oldExecutable = try CodexHookHostFixture.executable(in: old)
        try CodexHookHostFixture.seed(home: old)
        model.defaults.set(["home": old.path, "executable": oldExecutable.path], forKey: "codexHookManagedHome")

        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(hooks.clientLaunches.first?.executable, oldExecutable)
        XCTAssertEqual(hooks.calls.filter { ["plugin/uninstall", "plugin/install"].contains($0.method) },
                       [.init(home: old.path, method: "plugin/uninstall"), .init(home: new.path, method: "plugin/install")])
        XCTAssertEqual(model.defaults.dictionary(forKey: "codexHookManagedHome")?["home"] as? String, new.path)
    }

    func testRetryDuringOldHomeBackoffStillRemovesItBeforeSetup() async throws {
        let old = try temporaryHome("codex-removing"), new = try temporaryHome("codex-target"), hooks = CodexHookHostFixture()
        let model = try model(home: old, hooks: hooks)
        try CodexHookHostFixture.seed(home: old)
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .running }
        hooks.failNextUninstall()

        model.defaults.set(new.path, forKey: "codexHome")
        model.syncCodexHooks()
        try await TestWait.until { hooks.retryWaiting }
        XCTAssertEqual(model.codexHookStatus, .checking)
        XCTAssertEqual(model.defaults.dictionary(forKey: "codexHookManagedHome")?["home"] as? String, old.path)
        XCTAssertFalse(hooks.calls.contains { $0.home == new.path })

        model.syncCodexHooks(.retry)
        model.syncCodexHooks(.settingsOpened)
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(hooks.calls.filter { ["plugin/uninstall", "plugin/install"].contains($0.method) },
                       [.init(home: old.path, method: "plugin/uninstall"), .init(home: old.path, method: "plugin/uninstall"),
                        .init(home: new.path, method: "plugin/install")])
    }

    func testExecutableSettingChangeVerifiesExactlyOnce() async throws {
        let home = try temporaryHome("codex-cli"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        try CodexHookHostFixture.seed(home: home)
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .running }

        let replacement = try CodexHookHostFixture.executable(in: home, named: "other-codex")
        model.defaults.set(replacement.path, forKey: "codexExecutable")
        model.syncCodexHooks()
        model.syncCodexHooks()
        try await TestWait.until { model.codexHookStatus == .running }
        model.syncCodexHooks(.settingsOpened)
        try await TestWait.until { hooks.selectionCount == 3 }
        XCTAssertEqual(hooks.clientLaunches.count, 2)
        XCTAssertEqual(hooks.clientLaunches.last?.executable, replacement)
        XCTAssertEqual(hooks.calls.filter { $0.method == "hooks/list" }.count, 2)
    }

    func testCodexLaunchRechecksAnUpdatedExecutable() async throws {
        let home = try temporaryHome("codex-updated-cli"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        let cli = URL(fileURLWithPath: try XCTUnwrap(model.defaults.string(forKey: "codexExecutable")))
        try CodexHookHostFixture.seed(home: home)
        hooks.failHookReads([-32601])
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .needsCodexUpdate }

        try Data("#!/bin/sh\nexit 100\n".utf8).write(to: cli)
        model.codexApplicationDidLaunch("com.apple.Safari")
        await Task.yield()
        XCTAssertEqual(hooks.selectionCount, 1)
        model.codexApplicationDidLaunch("com.openai.codex")
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(hooks.calls.filter { $0.method == "hooks/list" }.count, 2)
    }

    func testSelectedCLIUpgradeRechecksHooksWithoutAnAppLaunch() async throws {
        let home = try temporaryHome("codex-cli-upgrade"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        let cli = try CodexHookHostFixture.executable(in: home.deletingLastPathComponent())
        hooks.selectExecutable(cli)
        try CodexHookHostFixture.seed(home: home)
        hooks.failHookReads([-32601])
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .needsCodexUpdate }
        XCTAssertEqual(model.codexHookStatus, .needsCodexUpdate)

        try append(Data("# upgraded\n".utf8), to: cli)
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(model.codexHookStatus, .running)
        XCTAssertEqual(hooks.calls.filter { $0.method == "hooks/list" }.count, 2)
    }

    func testSymlinkRetargetingMovesTheCLIWatchToTheNewDestination() async throws {
        let home = try temporaryHome("codex-cli-link"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        let root = home.deletingLastPathComponent()
        let first = try CodexHookHostFixture.executable(in: root.appendingPathComponent("first"))
        let second = try CodexHookHostFixture.executable(in: root.appendingPathComponent("second"))
        let cli = root.appendingPathComponent("codex")
        try FileManager.default.createSymbolicLink(at: cli, withDestinationURL: first)
        hooks.selectExecutable(cli)
        try CodexHookHostFixture.seed(home: home)
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(model.codexHookStatus, .running)

        hooks.failHookReads([-32601])
        let replacement = root.appendingPathComponent("new-codex")
        try FileManager.default.createSymbolicLink(at: replacement, withDestinationURL: second)
        try FileManager.default.removeItem(at: cli)
        try FileManager.default.moveItem(at: replacement, to: cli)
        try await TestWait.until { model.codexHookStatus == .needsCodexUpdate }
        XCTAssertEqual(model.codexHookStatus, .needsCodexUpdate)

        try append(Data("# upgraded\n".utf8), to: second)
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(model.codexHookStatus, .running)
        XCTAssertEqual(hooks.calls.filter { $0.method == "hooks/list" }.count, 3)
    }

    func testPendingApprovalWaitsForATrustFileEventAndReattachesAfterReplacement() async throws {
        let home = try temporaryHome("codex-pending"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        try CodexHookHostFixture.seed(home: home, trusted: false)
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .needsApproval(count: 9) }
        XCTAssertTrue(model.codexHooksNeedUser)
        XCTAssertTrue(model.defaults.bool(forKey: IslandModel.codexHooksApprovalNotifiedKey))

        hooks.advance(180)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(hooks.selectionCount, 1)
        XCTAssertEqual(hooks.clientLaunches.count, 1)
        try CodexHookHostFixture.writeConfig(home: home, set: .full)
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertFalse(model.codexHooksNeedUser)
        XCTAssertEqual(hooks.clientLaunches.count, 2)
        XCTAssertEqual(hooks.calls.filter { $0.method != "initialize" }.map(\.method), ["hooks/list", "hooks/list"])

        let config = CodexHookTrustWatch.trustFile(home: home)
        let original = try String(contentsOf: config, encoding: .utf8)
        let edited = original.replacingOccurrences(of: "trusted_content_hash = 'content'", with: "trusted_content_hash = 'altered'")
        let handle = try FileHandle(forWritingTo: config)
        try handle.write(contentsOf: Data(edited.utf8))
        try handle.close()
        try await TestWait.until { hooks.calls.filter { $0.method == "hooks/list" }.count == 3 }
        XCTAssertEqual(hooks.calls.filter { $0.method == "hooks/list" }.count, 3, "The replacement file is watched for in-place writes")
    }

    func testRemovingRegistrationFromConfigWhileApprovalIsPendingOnlyVerifies() async throws {
        let home = try temporaryHome("codex-config-approval"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        try CodexHookHostFixture.seed(home: home, trusted: false)
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .needsApproval(count: 9) }
        XCTAssertEqual(model.codexHookStatus, .needsApproval(count: 9))

        try CodexHookHostFixture.writeConfig(home: home, set: nil)
        let verified = try await TestWait.until { hooks.calls.filter { $0.method == "hooks/list" }.count == 2 }
        XCTAssertTrue(verified)
        XCTAssertEqual(hooks.calls.filter { $0.method != "initialize" }.map(\.method), ["hooks/list", "hooks/list"])
        XCTAssertEqual(model.codexHookStatus, .needsApproval(count: 9))
    }

    func testSleepCancelsScheduledRetryAndWakeRearmsTheWatch() async throws {
        let home = try temporaryHome("codex-wake"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        try CodexHookHostFixture.seed(home: home, trusted: false)
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .needsApproval(count: 9) }
        hooks.failHookReads([-32603])
        try CodexHookHostFixture.writeConfig(home: home, set: .full)
        let waiting = try await TestWait.until { hooks.scheduledRetryWaiting }
        XCTAssertTrue(waiting)

        await model.prepareForSleep()
        let cancelled = try await TestWait.until { !hooks.scheduledRetryWaiting }
        XCTAssertTrue(cancelled)
        try CodexHookHostFixture.writeConfig(home: home, set: .full, hash: "slept")
        hooks.advance(600)
        model.syncCodexHooks(.settingsOpened)
        model.codexApplicationDidLaunch("com.openai.codex")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(hooks.selectionCount, 2)

        await model.resumeAfterSleep()
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(hooks.calls.filter { $0.method == "hooks/list" }.count, 3)
        try CodexHookHostFixture.writeConfig(home: home, set: .full, trusted: false)
        try await TestWait.until { model.codexHookStatus == .needsApproval(count: 9) }
        XCTAssertEqual(model.codexHookStatus, .needsApproval(count: 9))
    }

    func testImmediateWakeWaitsForSleepCancellationAndCompletesReconciliation() async throws {
        let home = try temporaryHome("codex-quick-wake"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        try CodexHookHostFixture.seed(home: home)
        let replacement = try CodexHookHostFixture.executable(in: home, named: "wake-codex")
        hooks.failHookReads([-32603])
        model.syncCodexHooks(.startup)
        let waiting = try await TestWait.until { hooks.retryWaiting }
        XCTAssertTrue(waiting)
        hooks.holdRetryCancellation()
        defer { hooks.releaseRetryCancellation() }

        let sleep = Task { await model.prepareForSleep() }
        let started = try await TestWait.until { model.sleeping }
        XCTAssertTrue(started)
        let wake = Task { await model.resumeAfterSleep() }
        await sleep.value
        XCTAssertTrue(hooks.retryCancellationWaiting)
        XCTAssertTrue(model.sleeping)
        XCTAssertEqual(hooks.selectionCount, 1)
        model.defaults.set(replacement.path, forKey: "codexExecutable")
        model.syncCodexHooks()
        hooks.releaseRetryCancellation()
        await wake.value

        XCTAssertFalse(model.sleeping)
        try await TestWait.until { model.codexHookStatus == .running }
        XCTAssertEqual(model.codexHookStatus, .running)
        XCTAssertEqual(hooks.clientLaunches.last?.executable, replacement)
        XCTAssertFalse(hooks.retryWaiting)
        XCTAssertEqual(hooks.calls.filter { $0.method == "hooks/list" }.count, 2)
    }

    func testScheduledRetryForAReplacedTargetDoesNotStartAnotherCheck() async throws {
        let old = try temporaryHome("codex-retry-old"), new = try temporaryHome("codex-retry-new"), hooks = CodexHookHostFixture()
        let model = try model(home: old, hooks: hooks)
        try CodexHookHostFixture.seed(home: old, trusted: false)
        model.syncCodexHooks(.startup)
        try await TestWait.until { model.codexHookStatus == .needsApproval(count: 9) }
        XCTAssertEqual(model.codexHookStatus, .needsApproval(count: 9))

        hooks.failHookReads([-32603])
        try CodexHookHostFixture.writeConfig(home: old, set: .full, hash: "changed")
        let waiting = try await TestWait.until { hooks.scheduledRetryWaiting }
        XCTAssertTrue(waiting)
        model.defaults.set(new.path, forKey: "codexHome")
        hooks.advance(600)
        hooks.releaseRetry(after: 600)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(hooks.selectionCount, 2)
        XCTAssertEqual(hooks.calls.filter { $0.method == "hooks/list" }.count, 2)
    }

    func testSettingsUpdateButtonStartsNormalApprovalAndGuideFollowsTrust() async throws {
        let home = try temporaryHome("compaction-update"), hooks = CodexHookHostFixture()
        let model = try model(home: home, hooks: hooks)
        try CodexHookHostFixture.seed(home: home, set: .legacy)
        let cli = URL(fileURLWithPath: try XCTUnwrap(model.defaults.string(forKey: "codexExecutable")))
        let identity = try XCTUnwrap(CodexExecutableIdentity.read(cli, files: MacFileSystem(), platform: MacExecutablePlatform()))
        try store(home).save(supportsCompaction: true, for: identity)
        hooks.awaitApprovalOnInstall()
        model.syncCodexHooks(.startup)
        let available = try await TestWait.until { model.codexHookUpdateAvailable }
        XCTAssertTrue(available)
        XCTAssertEqual(model.codexInstalledHookCount, 7)
        XCTAssertFalse(model.codexHooksNeedUser)
        XCTAssertFalse(model.defaults.bool(forKey: IslandModel.codexHooksApprovalNotifiedKey))
        let panes = SettingsPane.pages(services: AgentProvider.allCases)
        XCTAssertEqual(panes.filter { CodexCompactionHint(model: model, pane: $0) != nil }, [.overview, .codex])
        let guide = model.codexHooksGuideFloat
        XCTAssertFalse(guide.isShowing)

        let hint = try XCTUnwrap(CodexCompactionHint(model: model, pane: .overview))
        let host = NSHostingView(rootView: hint.frame(width: 550).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 550, height: 60),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close(); guide.close() }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        func elements(_ root: AnyObject) -> [AnyObject] {
            [root] + (root.accessibilityChildren?() ?? []).flatMap { elements($0 as AnyObject) }
        }
        let controls = elements(host)
        let button = try XCTUnwrap(controls.first { $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == L10n.text("codex.hooks.update") })
        XCTAssertEqual(button.accessibilityPerformPress?(), true)
        let pending = try await TestWait.until { model.codexHookStatus == .needsApproval(count: 9) }
        XCTAssertTrue(pending)
        XCTAssertEqual(model.codexInstalledHookCount, 9)
        XCTAssertTrue(model.codexHooksNeedUser)
        XCTAssertFalse(panes.contains { CodexCompactionHint(model: model, pane: $0) != nil })
        XCTAssertFalse(guide.isShowing)
        guide.show(on: nil)
        XCTAssertTrue(guide.isShowing)
        try CodexHookHostFixture.writeConfig(home: home, set: .full)
        let done = try await TestWait.until { guide.doneSince != nil }
        XCTAssertTrue(done)
        XCTAssertEqual(model.codexHookStatus, .running)
        XCTAssertFalse(model.codexHookUpdateAvailable)
    }

    func testTheCodexSetupStepsFollowTheHookStatusAsOnWindows() {
        func steps(_ status: CodexHookStatus, desktop: Bool = true) -> CodexSetupSteps { CodexSetupSteps(status: status, opensSettings: desktop) }
        XCTAssertEqual(steps(.off).update, .checking); XCTAssertEqual(steps(.off).allow, .waiting)
        XCTAssertEqual(steps(.checking), steps(.notInstalled))
        XCTAssertFalse(steps(.checking).done)
        XCTAssertEqual(steps(.needsCodexUpdate).update, .needed); XCTAssertEqual(steps(.needsCodexUpdate).allow, .waiting)
        XCTAssertEqual(steps(.needsApproval(count: 7)).update, .ready)
        XCTAssertEqual(steps(.needsApproval(count: 7)).allow, .open, "Codex Desktop opens its settings with the guide")
        XCTAssertEqual(steps(.needsApproval(count: 7), desktop: false).allow, .manual, "Without Codex Desktop the step says what to do")
        XCTAssertEqual(steps(.installFailed).allow, .failed)
        XCTAssertEqual(steps(.running).update, .ready); XCTAssertEqual(steps(.running).allow, .done)
        XCTAssertTrue(steps(.running).done, "The note's button turns to Continue")
        XCTAssertFalse(steps(.needsApproval(count: 7)).done, "Later until the hooks are allowed")
    }
}
