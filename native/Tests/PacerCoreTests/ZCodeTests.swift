import Foundation
import SQLite3
import XCTest
@testable import PacerCore

final class ZCodeTests: XCTestCase {
    func testOnlyPermissionWakeAndConfirmedProgressSurviveTheHook() throws {
        let events = ["SessionStart","UserPromptSubmit","PreToolUse","PermissionRequest","PostToolUse","PostToolUseFailure","Stop"]
        var payload: [String: Any] = ["session_id": "sess_fixture", "turnId": "turn-1", "timestamp": "2026-01-02T03:04:05Z",
            "tool_name": CodexProgressEvidence.qualified, "tool_input": ["percent": 72], "transcript_path": "/unused/private",
            "tool_response": ["content": [["type":"text","text":CodexProgressEvidence.receipt]]]]
        func parse() throws -> ZCodeHook? { ZCodeHook.parse(try JSONSerialization.data(withJSONObject: payload)) }
        for event in events {
            payload["hook_event_name"] = event
            let receipt = try parse()
            XCTAssertEqual(receipt != nil, ["PermissionRequest","PostToolUse"].contains(event), event)
            XCTAssertEqual(receipt?.percent, event == "PostToolUse" ? 72 : nil)
            if let receipt {
                let output = String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)
                XCTAssertFalse(output.contains("unused")); XCTAssertFalse(output.contains("tool_"))
            }
        }
        payload["hook_event_name"] = "PostToolUse"
        payload["tool_response"] = ["isError": true, "content": [["type":"text","text":CodexProgressEvidence.receipt]]]
        XCTAssertNil(try parse())
        payload["tool_response"] = CodexProgressEvidence.receipt
        payload["tool_name"] = "other"
        XCTAssertNil(try parse())
        payload["turnId"] = nil
        payload["hook_event_name"] = "PermissionRequest"
        XCTAssertNil(try parse())
    }

    func testQuotaPeriodsMissingResetAndRejection() throws {
        let short: [String: Any] = ["type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":13,"nextResetTime":1_800_000_000_000]
        let week: [String: Any] = ["type":"TOKENS_LIMIT","unit":6,"number":1,"percentage":20]
        let tools: [String: Any] = ["type":"TIME_LIMIT","unit":5,"number":1,"remaining":60,"usage":100]
        func decode(_ limits: [[String: Any]], success: Bool = true) throws -> [QuotaWindow] {
            let bytes = try JSONSerialization.data(withJSONObject: ["success":success,"code":200,"data":["limits":limits]])
            return try ZCodeQuota.decode(bytes, at: Date()).windows
        }
        XCTAssertEqual(try decode([tools, week, short]).map(\.remainingPercent), [87,80,60])
        let two = try decode([tools,short])
        XCTAssertEqual(two.map(\.id), ["zcode/fiveHour","zcode/monthlyTools"])
        XCTAssertNotNil(two.first?.resetsAt); XCTAssertNil(two.last?.resetsAt)
        XCTAssertThrowsError(try decode([["type":"TOKENS_LIMIT","unit":3,"number":5]]))
        XCTAssertThrowsError(try decode([short], success: false))
        XCTAssertThrowsError(try ZCodeQuota.decode(Data("{}".utf8), at: Date()))
    }

    func testQuotaTimeoutAccountChangeAndSignOut() async {
        actor Source {
            var state = LocalHarnessQuotaState()
            var result: ZCodeQuota.Reading? = .init(scope: "a", body: Data(#"{"code":200,"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":13}]}}"#.utf8))
            func set(_ value: ZCodeQuota.Reading?) { result = value }
            func read() throws -> ZCodeQuota.Reading {
                guard let result else { throw URLError(.userAuthenticationRequired) }
                return result
            }
            func publish(_ value: LocalHarnessQuotaState) { state = value }
        }
        let source = Source()
        let coordinator = ZCodeQuotaCoordinator(home: FileManager.default.temporaryDirectory,
            read: { _ in try await source.read() }, clock: { Date() }, output: { state, _ in await source.publish(state) })
        await coordinator.refresh(expanded: true, force: true)
        let good = await source.state
        XCTAssertEqual(good.snapshot?.windows.first?.remainingPercent, 87)
        await source.set(.init(scope: "a", body: nil))
        await coordinator.refresh(expanded: true, force: true)
        let failed = await source.state
        XCTAssertEqual(failed.snapshot, good.snapshot); XCTAssertNotNil(failed.error)
        await source.set(.init(scope: "b", body: nil))
        await coordinator.refresh(expanded: true, force: true)
        let changed = await source.state
        XCTAssertNil(changed.snapshot)
        await source.set(nil)
        await coordinator.refresh(expanded: true, force: true)
        let signedOut = await source.state
        XCTAssertNil(signedOut.snapshot); XCTAssertNotNil(signedOut.error)
    }

    func testCredentialScopeBindsHostAndKeyWithinProcess() throws {
        let first = try XCTUnwrap(URL(string: "https://api.z.ai"))
        let second = try XCTUnwrap(URL(string: "https://open.bigmodel.cn"))
        let scope = ZCodeQuota.Credential(endpoint: first, key: "fixture.only").scope
        XCTAssertEqual(Data(base64Encoded: scope)?.count, 32)
        XCTAssertEqual(ZCodeQuota.Credential(endpoint: first, key: "fixture.only").scope, scope)
        XCTAssertNotEqual(ZCodeQuota.Credential(endpoint: second, key: "fixture.only").scope, scope)
        XCTAssertNotEqual(ZCodeQuota.Credential(endpoint: first, key: "another.fixture").scope, scope)
    }

    func testCredentialRequiresAnUnambiguousPersonalCodingPlan() throws {
        func fixture(template: String, selected: String = "plan", url: String? = nil, enabled: Bool = true) throws -> Data {
            var config: [String: Any] = ["access":["type":"zhipu-coding-plan-api-key","apiKey":"fixture.only"]]
            if let url { config["api"] = ["baseUrl":url] }
            return try JSONSerialization.data(withJSONObject: ["schemaVersion":1,"config":[
                "defaultModelSelection":["providerId":selected],"providerConfigRules":["providerRules":[
                    ["providerId":"plan","templateId":template,"enabled":enabled,"config":config]]]]])
        }
        for (template, host) in [("zai-api","api.z.ai"),("bigmodel-api","open.bigmodel.cn")] {
            let auth = try ZCodeQuota.credential(in: fixture(template: template))
            XCTAssertEqual(auth.endpoint.host, host); XCTAssertEqual(auth.endpoint.path, "/api/monitor/usage/quota/limit")
        }
        for bytes in try [fixture(template: "custom"), fixture(template: "zai-api", selected: "other"),
                          fixture(template: "zai-api", url: "https://other.invalid"), fixture(template: "zai-api", enabled: false)] {
            XCTAssertThrowsError(try ZCodeQuota.credential(in: bytes))
        }
    }

    func testDatabaseOverridesAreIndependentOfTheUserHookDirectory() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(".zcode")
        func resolve(_ path: String?, config: String = "{}") throws -> URL? {
            try ZCodeHarness.databaseLocation(home: home, environmentPath: path, config: Data(config.utf8))
        }
        XCTAssertNil(try resolve(nil))
        XCTAssertNil(ZCodeHarness.databaseOverride(["ZCODE_STORAGE_DIR":"/workspace"]))
        XCTAssertEqual(ZCodeHarness.databaseOverride(["ZCODE_SESSION_DB":"db"]), "db")
        XCTAssertThrowsError(try resolve(ZCodeHarness.databaseOverride(["ZCODE_SESSION_DB":"one","ZCODE_SESSION_DB_PATH":"two"])))
        let custom = #"{"storage":{"sessionDbPath":"~/my-db"}}"#
        XCTAssertEqual(try resolve(nil, config: custom)?.lastPathComponent, "my-db")
        let absolute = home.appendingPathComponent("another.db").path
        XCTAssertEqual(try resolve(absolute, config: custom)?.path, absolute)
        XCTAssertThrowsError(try resolve("relative.db"))
    }

    func testWorkspaceLinksRoundTripOnBothHosts() throws {
        for path in ["/tmp/Example + 资料?#", #"C:\Project A+B"#] {
            let url = try XCTUnwrap(ZCodeHarness.destination(workspace: path))
            XCTAssertTrue(ZCodeHarness.validDestination(url))
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, path)
            XCTAssertFalse(url.absoluteString.contains("+"))
        }
        XCTAssertNil(ZCodeHarness.destination(workspace: "//remote"))
        XCTAssertFalse(ZCodeHarness.validDestination(URL(string: "zcode://share/import?code=sample")!))
    }

    func testSharedWalTurnIdentityApprovalsAndMeasuredSteps() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ZCodeStore(home: home, files: TestFileSystem())
        try FileManager.default.createDirectory(at: store.database.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(store.database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func write(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        try write("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE session(id TEXT,parent_id TEXT,title_source TEXT,title TEXT,owner_project_path TEXT,directory TEXT,time_updated INTEGER,time_archived INTEGER,time_deleted INTEGER);
            CREATE TABLE message(id TEXT,session_id TEXT,time_created INTEGER,data TEXT);
            CREATE TABLE turn_usage(session_id TEXT,turn_id TEXT,started_at INTEGER,completed_at INTEGER,status TEXT);
            CREATE TABLE model_usage(id TEXT,session_id TEXT,turn_id TEXT,query_source TEXT,started_at INTEGER,first_token_at INTEGER,completed_at INTEGER,output_tokens INTEGER,status TEXT,model_id TEXT);
            CREATE TABLE part(session_id TEXT,data TEXT);
            CREATE TABLE tool_usage(session_id TEXT,turn_id TEXT,tool_call_id TEXT,tool_name TEXT,approval_status TEXT,status TEXT,started_at INTEGER,side_effect_scope TEXT,completed_at INTEGER);
            INSERT INTO session VALUES('sess_parent',NULL,'first_input','private',NULL,'/work/project',20000,NULL,NULL),
              ('sess_child','sess_parent','generated','Review',NULL,'/work/project',20000,NULL,NULL);
            INSERT INTO message VALUES('u','sess_parent',1000,'{"role":"user","anchor":{"turnId":"a","origin":"realUser"}}');
            INSERT INTO turn_usage VALUES('sess_parent','a',1000,NULL,'running'),('sess_child','b',2000,4000,'error');
            INSERT INTO model_usage VALUES('one','sess_parent','a','main_turn',1000,1800,2800,20,'completed','m'),
              ('two','sess_parent','a','main_turn',3000,3800,5800,40,'completed','m');
            INSERT INTO tool_usage VALUES('sess_parent','a','call','mcp__pacer_progress__report_progress','requested','running',6000,NULL,NULL);
            """)
        func turns() throws -> [ZCodeStore.Turn] { try store.turns(since: .init(timeIntervalSince1970: 0)) }
        func parent() throws -> ZCodeStore.Turn { try XCTUnwrap(turns().first { $0.session == "sess_parent" }) }
        let now = Date(timeIntervalSince1970: 6)
        let monitor = ZCodeMonitor(io: .init(files: TestFileSystem(), events: NoFileEvents(), now: { now }))
        let snapshots = Snapshots()
        await monitor.start(home: home, policy: .collapsed) { await snapshots.record($0) }
        let initial = await snapshots.latest
        XCTAssertEqual(initial?.requests.first?.suppressesNotice, true)
        XCTAssertFalse(try XCTUnwrap(initial?.activities.first { $0.threadID == "sess_child" }).hasLiveEvidence)
        XCTAssertEqual(try turns().count, 2)
        let child = try XCTUnwrap(turns().first { $0.session == "sess_child" }).project(baseline: .distantFuture).0
        XCTAssertEqual(child.parentThreadID, "sess_parent"); XCTAssertTrue(child.turnFailed); XCTAssertFalse(child.hasLiveEvidence)
        let historical = try parent().project(baseline: .distantFuture)
        XCTAssertEqual(historical.0.phase, .waitingForInput); XCTAssertTrue(historical.1[0].suppressesNotice)
        let waiting = try parent().project(baseline: .distantPast)
        XCTAssertNil(waiting.0.title); XCTAssertTrue(waiting.1[0].requestsProgressApproval)
        XCTAssertEqual(try parent().performance?.tokensPerSecond, 20)
        try write("UPDATE tool_usage SET approval_status='denied',status='error'")
        XCTAssertEqual(try parent().project(baseline: .distantPast).0.phase, .running)
        try write("UPDATE tool_usage SET tool_name='AskUserQuestion', side_effect_scope='userInteraction',approval_status='requested',status='running'")
        XCTAssertEqual(try parent().project(baseline: .distantPast).1.first?.kind, .input)
        try write("UPDATE tool_usage SET approval_status='allowed'")
        XCTAssertTrue(try parent().requests.isEmpty)
        try write("""
            UPDATE tool_usage SET status='completed',tool_name='mcp__pacer_progress__report_progress',completed_at=6400;
            INSERT INTO part VALUES('sess_parent','{"type":"tool","tool":"mcp__pacer_progress__report_progress","callID":"call","state":{"status":"completed","input":{"percent":42},"output":"pacer-progress:accepted"}}');
            """)
        XCTAssertEqual(try parent().progress?.percent, 42)
        for (outcome, phase) in [("completed", ActivityPhase.completed), ("cancelled", .interrupted), ("error", .interrupted)] {
            try write("UPDATE turn_usage SET status='\(outcome)',completed_at=7000 WHERE turn_id='a'")
            let task = try parent().project(baseline: .distantPast).0
            XCTAssertEqual(task.phase, phase); XCTAssertEqual(task.turnFailed, outcome == "error")
        }
        try write("UPDATE model_usage SET first_token_at=NULL WHERE id='two'")
        XCTAssertNil(try parent().performance)
        try write("""
            INSERT INTO message VALUES('next','sess_parent',9000,'{"role":"user","anchor":{"turnId":"new","origin":"realUser"}}')
            """)
        XCTAssertEqual(try parent().id, "new"); XCTAssertNil(try parent().outcome)
        await monitor.refresh()
        let live = await snapshots.latest
        XCTAssertTrue(try XCTUnwrap(live?.activities.first { $0.threadID == "sess_parent" }).hasLiveEvidence)
        await monitor.stop()
        try write("ALTER TABLE session DROP COLUMN owner_project_path")
        XCTAssertEqual(try parent().workspace, "/work/project", "The 4.0 schema has only directory")
    }
}

private actor Snapshots {
    var latest: HarnessActivity?
    func record(_ value: HarnessActivity) { latest = value }
}
private struct NoFileEvents: ActivityFileEvents {
    func watch(_ url: URL, isDirectory: Bool, changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
}
