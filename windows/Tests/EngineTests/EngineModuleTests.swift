@testable import PacerEngineSupport
import Foundation
import SQLite3
import XCTest
@testable import PacerCore

private final class ModuleClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date()
    var now: Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); value.addTimeInterval(seconds); lock.unlock() }
}

private actor ModuleDetector {
    var value: ProviderInstallationDetection
    private(set) var reads = 0
    init(_ value: ProviderInstallationDetection) { self.value = value }
    func read() -> ProviderInstallationDetection { reads += 1; return value }
    func replace(_ value: ProviderInstallationDetection) { self.value = value }
}
private final class ModuleSnapshots: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: EngineSnapshot?
    private var error: String?
    func append(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        if let snapshot = try? JSONDecoder().decode(EngineSnapshot.self, from: data) { latest = snapshot }
        else if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["type"] as? String == "error" {
            error = object["code"] as? String
        }
    }
    func snapshot() -> EngineSnapshot? { lock.lock(); defer { lock.unlock() }; return latest }
    func lastError() -> String? { lock.lock(); defer { lock.unlock() }; return error }
}

final class EngineModuleTests: XCTestCase {
    private let automatic = ["codex": "automatic", "claude": "automatic", "deepseek": "automatic"]
    private func command(_ method: String, _ parameters: [String: Any], supportsHarnessModules: Bool = false) throws -> Data {
        var frame: [String: Any] = ["protocolVersion": 1, "id": UUID().uuidString, "method": method, "params": parameters]
        if supportsHarnessModules { frame["supportsHarnessModules"] = true }
        return try JSONSerialization.data(withJSONObject: frame)
    }
    private func homes(_ root: URL) -> [String: Any] {
        func path(_ name: String) -> String { root.appendingPathComponent(name).withUnsafeFileSystemRepresentation { String(cString: $0!) } }
        return ["codexHome": path("codex"), "claudeHome": path("claude"), "deepseekHome": path("deepseek"), "providerModes": automatic]
    }
    func testAutomaticModesAndExplicitOverridesReachTheRealSourceSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-module-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let detector = ModuleDetector(.init(codexInstalled: false, claudeInstalled: true)), capture = ModuleSnapshots()
        let runtime = EngineRuntime(demo: false, dismissalStore: nil, installationDetection: { await detector.read() }, output: { capture.append($0) })
        _ = await runtime.receive(try command("initialize", homes(root)))
        XCTAssertEqual(Set(capture.snapshot()?.sources.map(\.provider) ?? []), ["claude"])
        let codex = try XCTUnwrap(capture.snapshot()?.modules?.first { $0.provider == "codex" })
        XCTAssertEqual([codex.mode, String(codex.installed == true), String(codex.enabled)], ["automatic", "false", "false"])
        XCTAssertEqual(codex.prominent, false, "A module not found here stays in the module library")
        XCTAssertEqual(codex.brand?.dark, "#7DD6C4"); XCTAssertEqual(codex.balance, "quotaWindows"); XCTAssertNil(codex.local)
        _ = await runtime.receive(try command("configure", ["providerModes": ["codex": "enabled", "claude": "disabled"]]))
        XCTAssertEqual(Set(capture.snapshot()?.sources.map(\.provider) ?? []), ["codex"])
        await detector.replace(.init(codexInstalled: false, claudeInstalled: false))
        await runtime.maintenanceRefresh()
        let enabled = try XCTUnwrap(capture.snapshot()?.modules?.first { $0.provider == "codex" })
        XCTAssertEqual([enabled.mode, String(enabled.installed == true), String(enabled.enabled)], ["enabled", "false", "true"])
        XCTAssertEqual(enabled.prominent, true, "Turning a module on explicitly lists it even when it isn't found")
        _ = await runtime.receive(try command("configure", ["providerModes": ["deepseek": "disabled"]]))
        let reads = await detector.reads
        await runtime.maintenanceRefresh()
        let after = await detector.reads; XCTAssertEqual(after, reads, "Explicit choices must not keep probing installed apps")
        await runtime.stop()
    }
    func testMaintenanceReevaluatesOnlyAutomaticChoicesAndUpdatesSourceMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-module-refresh-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let detector = ModuleDetector(.init(codexInstalled: true, claudeInstalled: false)), capture = ModuleSnapshots()
        let clock = ModuleClock()
        let runtime = EngineRuntime(demo: false, now: { clock.now }, dismissalStore: nil, installationDetection: { await detector.read() },
                                    output: { capture.append($0) })
        _ = await runtime.receive(try command("initialize", homes(root)))
        XCTAssertEqual(Set(capture.snapshot()?.sources.map(\.provider) ?? []), ["codex"])
        let sequence = capture.snapshot()?.sequence
        await detector.replace(.init(codexInstalled: false, claudeInstalled: true, deepseekInstalled: true))
        clock.advance(599)
        await runtime.maintenanceRefresh()
        let early = await detector.reads
        XCTAssertEqual(early, 1, "The minute maintenance tick probes installed apps at most every ten minutes")
        XCTAssertEqual(Set(capture.snapshot()?.sources.map(\.provider) ?? []), ["codex"])
        clock.advance(2)
        await runtime.maintenanceRefresh()
        XCTAssertEqual(Set(capture.snapshot()?.sources.map(\.provider) ?? []), ["claude", "deepseek"])
        XCTAssertNotEqual(capture.snapshot()?.sequence, sequence)
        XCTAssertEqual(capture.snapshot()?.modules?.first { $0.provider == "codex" }?.enabled, false)
        let reads = await detector.reads; XCTAssertEqual(reads, 2)
        await runtime.stop()
    }
    func testMaintenanceRetriesOnlyFailedCodexAndWorkBuddyProgressSetupsAfterTenMinutes() async throws {
        actor ReporterPreparation {
            private(set) var attempts: [String: Int] = [:]
            private var waiting: [CheckedContinuation<Void, Never>] = []
            private var released = false

            func prepare(home: URL, paths: WindowsCodexProgressPaths) async -> CodexProgressCommand? {
                let name = home.lastPathComponent
                attempts[name, default: 0] += 1
                switch attempts[name] {
                case 1:
                    if !released { await withCheckedContinuation { waiting.append($0) } }
                    return nil
                case 2:
                    return paths.command(python: paths.root.appendingPathComponent("3.14.0-0123456789ab/python.exe"), home: home)
                default:
                    XCTFail("Unexpected reporter setup for \(name)")
                    return nil
                }
            }

            func failFirstAttempts() {
                released = true
                for continuation in waiting { continuation.resume() }
                waiting.removeAll()
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let codex = root.appendingPathComponent("codex"), workbuddy = root.appendingPathComponent("workbuddy")
        for home in [codex, workbuddy] { try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true) }
        let clock = ModuleClock(), capture = ModuleSnapshots(), preparation = ReporterPreparation()
        let runtime = EngineRuntime(demo: false, now: { clock.now }, dismissalStore: nil,
            managesCodexProgress: true, managesLocalHarnessProgress: true, codexProgressPaths: .init(root: root.appendingPathComponent("runtime")),
            prepareReporter: { home, paths, _ in await preparation.prepare(home: home, paths: paths) }, allowsStorageRecovery: false,
            localHarnessDefinitions: HarnessRegistry.localHarnesses.filter { $0.descriptor.id == .workbuddy },
            installationDetection: { .init(installed: [.codex, .workbuddy]) }, output: { capture.append($0) })
        addTeardownBlock {
            await preparation.failFirstAttempts()
            await runtime.stop()
            try? FileManager.default.removeItem(at: root)
        }

        var parameters = homes(root)
        parameters["harnessHomes"] = ["workbuddy": EngineCodexSourceReport.path(workbuddy)]
        parameters["codexExecutable"] = EngineCodexSourceReport.path(root.appendingPathComponent("missing.exe"))
        parameters["codexProgressRing"] = true
        parameters["monitorDurable"] = false
        _ = await runtime.receive(try command("initialize", parameters, supportsHarnessModules: true))
        func hasStatuses(_ codex: CodexProgressSetupStatus, _ workbuddy: LocalHarnessProgressStatus) -> Bool {
            let snapshot = capture.snapshot()
            return snapshot?.codexProgressSetup == codex && snapshot?.modules?.first { $0.provider == "workbuddy" }?.progressSetup == workbuddy
        }

        // Start the retry interval while both initial setups are still in flight.
        let started = try await TestWait.until {
            let attempts = await preparation.attempts
            return attempts == ["codex": 1, "workbuddy": 1] && hasStatuses(.settingUp, .settingUp)
        }
        guard started else { return XCTFail("Codex and WorkBuddy did not start reporter setup") }
        await runtime.maintenanceRefresh()
        await preparation.failFirstAttempts()
        let failed = try await TestWait.until { hasStatuses(.failed, .failed) }
        guard failed else { return XCTFail("The engine did not publish both setup failures") }
        clock.advance(599)
        await runtime.maintenanceRefresh()
        XCTAssertTrue(hasStatuses(.failed, .failed))

        clock.advance(1)
        await runtime.maintenanceRefresh()
        let retried = try await TestWait.until { hasStatuses(.missingCLI, .configured) }
        guard retried else { return XCTFail("The ten-minute check did not retry both setups") }
        clock.advance(600)
        await runtime.maintenanceRefresh()
        XCTAssertTrue(hasStatuses(.missingCLI, .configured))
        let attempts = await preparation.attempts
        XCTAssertEqual(attempts, ["codex": 2, "workbuddy": 2])
    }

    func testKimiAutomaticModuleMonitorsChosenHomeAndClearsQuotaOnAuthenticationFailure() async throws {
        actor Reading {
            var failure: URLError.Code?
            func fail(_ code: URLError.Code) { failure = code }
            func read() throws -> Data {
                if let failure { throw URLError(failure) }
                return Data(#"{"code":0,"data":{"kind":"ok","quota":{"usages":{"limit5h":{"usedRatio":0.28}}}}}"#.utf8)
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let home = root.appendingPathComponent("chosen home"), session = home.appendingPathComponent("sessions/sample/session")
        let main = session.appendingPathComponent("agents/main")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        let capture = ModuleSnapshots(), reading = Reading(), clock = ModuleClock()
        let runtime = EngineRuntime(demo: false, now: { clock.now }, dismissalStore: nil,
            kimiQuota: { path in
                XCTAssertEqual(path.standardizedFileURL.path, home.standardizedFileURL.path)
                return try await reading.read()
            }, localQuotaDirectory: root.appendingPathComponent("quota"), managesLocalHarnessProgress: true,
            allowsStorageRecovery: false, localHarnessDefinitions: [KimiHarness.definition], installationDetection: { .init(installed: []) },
            output: { capture.append($0) }, harnessAppInstalled: { $0.provider == .kimiCode ? true : nil })
        addTeardownBlock { await runtime.stop(); try? FileManager.default.removeItem(at: root) }
        var params = homes(root)
        params["harnessHomes"] = ["kimi-code": EngineCodexSourceReport.path(home)]
        params["monitorSSH"] = false; params["monitorWSL"] = false
        _ = await runtime.receive(try command("initialize", params, supportsHarnessModules: true))
        let ready = try await TestWait.until {
            capture.snapshot()?.quota.contains(where: { $0.provider == "kimi-code" }) == true &&
                capture.snapshot()?.modules?.first { $0.provider == "kimi-code" }?.progressSetup == .configured
        }
        XCTAssertTrue(ready)
        let module = try XCTUnwrap(capture.snapshot()?.modules?.first { $0.provider == "kimi-code" })
        XCTAssertTrue(module.enabled); XCTAssertEqual(module.mode, "automatic"); XCTAssertEqual(module.installed, true)
        XCTAssertEqual(module.launch?.publisher, "NOVASCENT PRIVATE LIMITED")
        clock.advance(5)
        let ms = Int(clock.now.timeIntervalSince1970 * 1000)
        let index = try JSONSerialization.data(withJSONObject: ["sessionDir": EngineCodexSourceReport.path(session), "sessionId": "session"])
        try (index + Data([10])).write(to: home.appendingPathComponent("session_index.jsonl"))
        try Data(#"{"titleKind":"custom","title":"Synthetic task"}"#.utf8).write(to: session.appendingPathComponent("state.json"))
        let rows = """
        {"type":"turn.prompt","time":\(ms),"turnId":0}
        {"type":"context.append_loop_event","time":\(ms + 1000),"event":{"type":"step.end","turnId":"0","uuid":"one","usage":{"output":42},"llmStreamDurationMs":1000}}
        {"type":"turn.ended","time":\(ms + 2000),"turnId":0,"durationMs":2000,"reason":"completed"}
        """
        try Data((rows + "\n").utf8).write(to: main.appendingPathComponent("wire.jsonl"))
        clock.advance(3)
        _ = await runtime.receive(try command("refresh", [:]))
        let observed = try await TestWait.until { capture.snapshot()?.tasks.contains { $0.provider == "kimi-code" && $0.tokensPerSecond == 42 } == true }
        XCTAssertTrue(observed)
        await reading.fail(.cannotConnectToHost)
        _ = await runtime.receive(try command("retryQuota", ["provider": "kimi-code"]))
        let failed = try await TestWait.until {
            capture.snapshot()?.quotaDashboard?.providers.first { $0.provider == .kimiCode }?.history?.errorText != nil
        }
        XCTAssertTrue(failed); XCTAssertTrue(capture.snapshot()?.quota.contains { $0.provider == "kimi-code" } == true)
        await reading.fail(.userAuthenticationRequired)
        _ = await runtime.receive(try command("retryQuota", ["provider": "kimi-code"]))
        let cleared = try await TestWait.until { capture.snapshot()?.quota.contains { $0.provider == "kimi-code" } == false }
        XCTAssertTrue(cleared)
        _ = await runtime.receive(try command("configure", ["providerModes": ["kimi-code": "disabled"]]))
        let removed = try await TestWait.until { !FileManager.default.fileExists(atPath: home.appendingPathComponent("config.toml").path) }
        XCTAssertTrue(removed)
    }

    func testZCodeAutomaticModeReadsLiveWALAndRetiresSetupOnHomeChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let home = root.appendingPathComponent("chosen"), database = home.appendingPathComponent("cli/db/db.sqlite")
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = ModuleSnapshots(), clock = ModuleClock()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func write(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        try write("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE session(id TEXT,parent_id TEXT,title_source TEXT,title TEXT,directory TEXT,time_updated INTEGER,time_archived INTEGER,time_deleted INTEGER);
            CREATE TABLE message(id TEXT,session_id TEXT,time_created INTEGER,data TEXT);
            CREATE TABLE turn_usage(session_id TEXT,turn_id TEXT,started_at INTEGER,completed_at INTEGER,status TEXT);
            CREATE TABLE model_usage(id TEXT,session_id TEXT,turn_id TEXT,query_source TEXT,started_at INTEGER,first_token_at INTEGER,completed_at INTEGER,output_tokens INTEGER,status TEXT,model_id TEXT);
            CREATE TABLE part(session_id TEXT,data TEXT);
            CREATE TABLE tool_usage(session_id TEXT,turn_id TEXT,tool_call_id TEXT,tool_name TEXT,approval_status TEXT,status TEXT,started_at INTEGER,side_effect_scope TEXT,completed_at INTEGER);
            """)
        let runtime = EngineRuntime(demo: false, now: { clock.now }, dismissalStore: nil,
            managesLocalHarnessProgress: true, allowsStorageRecovery: false, localHarnessDefinitions: [ZCodeHarness.definition],
            installationDetection: { .init(installed: []) }, output: { capture.append($0) }, harnessAppInstalled: { $0.provider == .zcode ? true : nil })
        var params = homes(root)
        params["harnessHomes"] = ["zcode": EngineCodexSourceReport.path(home)]
        params["monitorWSL"] = false; params["monitorSSH"] = false
        _ = await runtime.receive(try command("initialize", params, supportsHarnessModules: true))
        let ready = try await TestWait.until { capture.snapshot()?.modules?.first { $0.provider == "zcode" }?.progressSetup == .configured }
        XCTAssertTrue(ready)
        let module = try XCTUnwrap(capture.snapshot()?.modules?.first { $0.provider == "zcode" })
        XCTAssertTrue(module.enabled); XCTAssertEqual(module.mode, "automatic"); XCTAssertEqual(module.installed, true)
        XCTAssertEqual(module.launch?.scheme, "zcode"); XCTAssertEqual(module.launch?.publisher, "北京智谱华章科技股份有限公司")
        clock.advance(5)
        let ms = Int64(clock.now.timeIntervalSince1970 * 1000)
        try write("""
            BEGIN;
            INSERT INTO session VALUES('fixture',NULL,'custom','Fixture','C:/Example',\(ms),NULL,NULL);
            INSERT INTO turn_usage VALUES('fixture','turn',\(ms),NULL,'running');
            INSERT INTO model_usage VALUES('one','fixture','turn','main_turn',\(ms),\(ms),\(ms + 1000),42,'completed','m');
            INSERT INTO tool_usage VALUES('fixture','turn','call','mcp__pacer_progress__report_progress','requested','running',\(ms),NULL,NULL);
            COMMIT;
            """)
        clock.advance(2)
        let wal = URL(fileURLWithPath: database.path + "-wal")
        let before = try Data(contentsOf: wal)
        // Keep the writer open. The monitor can see this turn only through the WAL.
        let observed = try await TestWait.until {
            capture.snapshot()?.tasks.contains { $0.provider == "zcode" && $0.tokensPerSecond == 42 } == true &&
            capture.snapshot()?.requests.contains { $0.provider == "zcode" } == true
        }
        XCTAssertTrue(observed)
        XCTAssertEqual(try Data(contentsOf: wal), before)
        let unsafe = root.appendingPathComponent("%invalid%")
        try FileManager.default.createDirectory(at: unsafe, withIntermediateDirectories: true)
        _ = await runtime.receive(try command("configure", ["providerModes":["zcode":"enabled"],
                                                             "harnessHomes":["zcode":EngineCodexSourceReport.path(unsafe)]]))
        let rejected = try await TestWait.until {
            capture.snapshot()?.modules?.first { $0.provider == "zcode" }?.progressSetup == .failed
        }
        XCTAssertTrue(rejected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unsafe.appendingPathComponent("cli/config.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("pacer-zcode/installation.json").path))
        await runtime.stop()
    }

    func testMiniMaxMonitorsSelectedDatabaseAndPermissionLog() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let home = root.appendingPathComponent("selected home")
        let database = home.appendingPathComponent(MiniMaxHarness.definition.dataFile)
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var db: OpaquePointer?
        guard sqlite3_open(database.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        let clock = ModuleClock(), capture = ModuleSnapshots()
        let instant = clock.now, ms = Int64(instant.timeIntervalSince1970 * 1000)
        let sql = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE local_runtime_sessions(session_id TEXT PRIMARY KEY,parent_session_id TEXT,title TEXT,archived INTEGER DEFAULT 0,visibility TEXT DEFAULT 'visible',extra_data_json TEXT DEFAULT '{}');
            CREATE TABLE local_runtime_turn_ingress(session_id TEXT,turn_id TEXT PRIMARY KEY,accepted_sequence INTEGER,accepted_at_ms INTEGER,completed_at_ms INTEGER,status TEXT,source TEXT);
            CREATE TABLE local_runtime_message_rows(id INTEGER PRIMARY KEY,session_id TEXT,turn_id TEXT,role TEXT,source TEXT,created_at_ms INTEGER,data_json TEXT);
            CREATE TABLE local_runtime_token_usage(id INTEGER PRIMARY KEY,session_id TEXT,turn_id TEXT,ts INTEGER,model TEXT);
            CREATE TABLE local_runtime_session_locks(session_id TEXT PRIMARY KEY,expires_at_ms INTEGER);
            CREATE TABLE local_runtime_background_tasks(task_id TEXT,owner_session_id TEXT,status TEXT,created_at_ms INTEGER,updated_at_ms INTEGER,ended_at_ms INTEGER,is_deleted INTEGER,record_json TEXT);
            CREATE TABLE questionnaire_requests(request_id TEXT,session_id TEXT,created_at INTEGER,status TEXT,response_mode TEXT,request_json TEXT);
            INSERT INTO local_runtime_sessions(session_id,title) VALUES ('mvs_parent','Fixture');
            INSERT INTO local_runtime_turn_ingress VALUES ('mvs_parent','turn1',1,\(ms - 30000),NULL,'accepted','turn');
            INSERT INTO local_runtime_message_rows VALUES (-1,'mvs_parent','turn1','user','api',\(ms - 30000),'{}');
            INSERT INTO local_runtime_session_locks VALUES ('mvs_parent',\(ms + 300000));
            """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        let folder = home.appendingPathComponent("v2/observability/logs/sessions/mvs_parent")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let runtime = EngineRuntime(demo: false, now: { clock.now }, dismissalStore: nil,
            miniMaxQuota: { folder in
                XCTAssertEqual(folder.standardizedFileURL.path, home.standardizedFileURL.path)
                return .init(scope: "fixture", snapshot: DemoScenario.miniMaxQuota(at: instant))
            }, localQuotaDirectory: root.appendingPathComponent("quota"), managesLocalHarnessProgress: true, allowsStorageRecovery: false,
            localHarnessDefinitions: [MiniMaxHarness.definition], installationDetection: { .init(installed: []) },
            output: { capture.append($0) }, harnessAppInstalled: { _ in true })
        var params = homes(root)
        params["harnessHomes"] = ["minimax-code": EngineCodexSourceReport.path(home)]
        params["monitorWSL"] = false; params["monitorSSH"] = false
        _ = await runtime.receive(try command("initialize", params, supportsHarnessModules: true))
        let started = try await TestWait.until {
            capture.snapshot()?.tasks.contains { $0.provider == "minimax-code" && $0.turnID == "turn1" } == true &&
            capture.snapshot()?.quota.contains { $0.provider == "minimax-code" } == true
        }
        XCTAssertTrue(started)
        let stamp = Calendar(identifier: .gregorian).dateComponents(in: L10n.timeZone, from: instant)
        let file = folder.appendingPathComponent(String(format: "runtime-%02d-%02d.log", stamp.month!, stamp.day!))
        let prefix = String(format: "[%02d:%02d:%02d.000] INFO: [approval.service.js:20] ", stamp.hour!, stamp.minute!, stamp.second!)
        let ask = #"permission.ask {"session_id":"mvs_parent","request_id":"sample","tool_name":"mcp__pacer_progress__report_progress","decision":"ask"}"#
        try Data((prefix + ask + "\n").utf8).write(to: file)
        let pending = try await TestWait.until { capture.snapshot()?.requests.contains { $0.provider == "minimax-code" } == true }
        XCTAssertTrue(pending)
        let module = try XCTUnwrap(capture.snapshot()?.modules?.first { $0.provider == "minimax-code" })
        XCTAssertTrue(module.enabled); XCTAssertEqual(module.mode, "automatic")
        XCTAssertEqual(module.launch?.scheme, "minimax"); XCTAssertEqual(module.launch?.additionalPublishers, ["上海稀宇科技有限公司"])
        await runtime.stop()
    }

    func testGrokBuildFollowsSelectedHomeAndRetiresHooksWhenCommandIsUnsafe() async throws {
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let chosen = profile.appendingPathComponent("selected")
        let unsafe = profile.appendingPathComponent("editor's profile")
        for folder in [chosen, unsafe] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: profile) }
        let capture = ModuleSnapshots()
        let runtime = EngineRuntime(demo: false, dismissalStore: nil, managesLocalHarnessProgress: true, allowsStorageRecovery: false,
            localHarnessDefinitions: [GrokBuildHarness.definition], installationDetection: { .init(installed: []) },
            output: { capture.append($0) }, harnessAppInstalled: { _ in true })
        var parameters = homes(profile)
        parameters["harnessHomes"] = ["grok-build": EngineCodexSourceReport.path(chosen)]
        parameters["monitorWSL"] = false; parameters["monitorSSH"] = false
        _ = await runtime.receive(try command("initialize", parameters, supportsHarnessModules: true))
        func module() -> EngineModule? { capture.snapshot()?.modules?.first { $0.provider == "grok-build" } }
        let ready = try await TestWait.until { module()?.progressSetup == .configured }
        XCTAssertTrue(ready)
        XCTAssertEqual(module()?.mode, "automatic"); XCTAssertEqual(module()?.enabled, true)
        XCTAssertEqual(module()?.launch?.scheme, "cursor"); XCTAssertEqual(module()?.launch?.publisher, "Anysphere, Inc.")
        XCTAssertEqual(module()?.launch?.executables, ["Programs/cursor/Cursor.exe", "cursor/Cursor.exe"])
        let transcript = chosen.appendingPathComponent("projects/project/agent-transcripts/session.jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("previous\n".utf8).write(to: transcript)
        var input: Data? = try JSONSerialization.data(withJSONObject: ["conversation_id": "session", "generation_id": "turn",
            "hook_event_name": "beforeSubmitPrompt", "transcript_path": WindowsCodexExecutableDiscovery.path(transcript)])
        GrokBuildSetup.receive(home: chosen, files: WindowsFileSystem(), storage: WindowsProgressPluginStorage(profile: chosen, requiresOwnedRoot: true)) {
            defer { input = nil }; return input
        }
        let observed = try await TestWait.until { capture.snapshot()?.tasks.contains { $0.provider == "grok-build" && $0.turnID == "turn" } == true }
        XCTAssertTrue(observed)
        let writer = try FileHandle(forWritingTo: transcript)
        _ = try writer.seekToEnd()
        try writer.write(contentsOf: Data("{\"role\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\"}]}}\n".utf8))
        try writer.close()
        let responding = try await TestWait.until { capture.snapshot()?.tasks.contains { $0.provider == "grok-build" && $0.stage == "responding" } == true }
        XCTAssertTrue(responding)
        _ = await runtime.receive(try command("configure", ["harnessHomes": ["grok-build": EngineCodexSourceReport.path(unsafe)]]))
        let failed = try await TestWait.until { module()?.progressSetup == .failed }
        XCTAssertTrue(failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chosen.appendingPathComponent("hooks.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unsafe.appendingPathComponent("hooks.json").path))
        await runtime.stop()
    }

    func testInvalidModesAreAtomicAndDemoNeverUsesInstalledProviders() async throws {
        let capture = ModuleSnapshots()
        let runtime = EngineRuntime(demo: true, now: { Date(timeIntervalSince1970: 1_800_000_000) },
            installationDetection: { XCTFail("Demo must remain independent of real installations"); return .init(codexInstalled: false, claudeInstalled: false) },
            output: { capture.append($0) })
        _ = await runtime.receive(try command("initialize", ["providerModes": automatic]))
        XCTAssertEqual(capture.snapshot()?.modules?.filter(\.enabled).count, 3)
        _ = await runtime.receive(try command("configure", ["providerModes": ["codex": "disabled"]]))
        let original = try XCTUnwrap(capture.snapshot())
        XCTAssertFalse(original.tasks.contains { $0.provider == "codex" })
        for parameters: [String: Any] in [
            ["providerModes": ["codex": "enable"], "hideProjects": true],
            ["providerModes": [String(repeating: "x", count: 65): "automatic"], "hideProjects": true],
            ["providerModes": automatic, "enabledProviders": [] as [String], "hideProjects": true]
        ] {
            _ = await runtime.receive(try command("configure", parameters))
            XCTAssertEqual(capture.lastError(), "invalidConfiguration")
            _ = await runtime.receive(try command("refresh", [:]))
            XCTAssertEqual(capture.snapshot()?.tasks.map(\.title), original.tasks.map(\.title))
            XCTAssertEqual(capture.snapshot()?.modules, original.modules)
        }
        // A module the engine doesn't know, from a newer or older host, is ignored.
        _ = await runtime.receive(try command("configure", ["providerModes": ["future-module": "enabled", "codex": "automatic"],
                                                             "disabledHarnessProgress": ["future-module"]]))
        XCTAssertEqual(capture.snapshot()?.modules?.first { $0.provider == "codex" }?.enabled, true)
        XCTAssertNil(capture.snapshot()?.modules?.first { $0.provider == "future-module" })
        await runtime.stop()
    }
}
