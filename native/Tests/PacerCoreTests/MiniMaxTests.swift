import Foundation
import SQLite3
import XCTest
@testable import PacerCore

final class MiniMaxTests: XCTestCase {
    private struct Events: ActivityFileEvents {
        func watch(_ url: URL, isDirectory: Bool, changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
    }
    private actor Output {
        var value: HarnessActivity?
        func add(_ next: HarnessActivity) { value = next }
    }
    private final class Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var db: OpaquePointer?
        let ms: Int64 = 1_800_000_000_000
        var now: Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
        var store: MiniMaxStore { MiniMaxStore(home: home, files: TestFileSystem()) }
        init() throws {
            let file = home.appendingPathComponent("v2/sqlite/runtime-state.sqlite")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard sqlite3_open(file.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            try exec("""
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
                """)
        }
        func exec(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        deinit {
            sqlite3_close(db)
            try? FileManager.default.removeItem(at: home)
        }
    }

    func testStoreProjectsMeasuredStepsSuccessfulReportsAndBothChildKinds() throws {
        let f = try Fixture()
        let tool: [String: Any] = ["tool_name": CodexProgressEvidence.qualified, "tool_call_status": 2,
            "tool_call_args": "{\"percent\":43}", "tool_call_result_data": """
            {"details":{"server":"pacer_progress","tool":"report_progress","is_error":false,"mcp":{"content":[{"type":"text","text":"pacer-progress:accepted"}]}}}
            """]
        let message = try JSONSerialization.data(withJSONObject: ["tool_calls": [tool], "usage": ["output_tokens": 60, "decode_duration_ms": 3000]])
        try f.exec("""
            INSERT INTO local_runtime_message_rows VALUES (1,'mvs_parent','turn1','assistant',NULL,\(f.ms - 25000),'{"usage":{"output_tokens":40,"decode_duration_ms":2000}}'),
                (2,'mvs_parent','turn1','assistant',NULL,\(f.ms),'\(String(decoding: message, as: UTF8.self))');
            INSERT INTO local_runtime_token_usage VALUES (1,'mvs_parent','turn1',\(f.ms),'fixture-model');
            INSERT INTO local_runtime_sessions VALUES ('ses_child','mvs_parent',NULL,0,'hidden','{}');
            INSERT INTO local_runtime_turn_ingress VALUES ('ses_child','subturn',3,\(f.ms - 1000),\(f.ms),'completed','turn');
            INSERT INTO local_runtime_background_tasks VALUES ('task1','mvs_parent','succeeded',\(f.ms - 1000),\(f.ms),\(f.ms),0,'{"metadata":{"childSessionId":"ses_child"}}'),
                ('bash1','mvs_parent','running',\(f.ms - 1000),\(f.ms),NULL,0,'{}');
            """)
        let turns = try f.store.turns(at: f.now)
        XCTAssertEqual(Set(turns.map(\.session)), ["mvs_parent","ses_child","bash1"])
        let parent = try XCTUnwrap(turns.first { $0.session == "mvs_parent" })
        XCTAssertEqual(parent.model, "fixture-model")
        XCTAssertEqual(parent.rate?.tokensPerSecond, 20)
        XCTAssertEqual(parent.progress?.0, 43)
        XCTAssertEqual(Set(turns.compactMap(\.parent)), ["mvs_parent"])
        let row = parent.project(baseline: .distantPast).0
        XCTAssertEqual(row.phase, .running)
        XCTAssertEqual(row.currentProgress?.percent, 43)
        try f.exec("""
            UPDATE local_runtime_message_rows SET data_json=json_set(json_remove(data_json,'$.usage.decode_duration_ms'),'$.tool_calls[0].tool_call_status',3) WHERE id=2;
            """)
        let missing = try XCTUnwrap(f.store.turns(at: f.now).first { $0.session == "mvs_parent" })
        XCTAssertNil(missing.rate)
        XCTAssertNil(missing.progress)
    }

    func testPendingQuestionTerminalStatesAndCloudHandoff() throws {
        let f = try Fixture()
        try f.exec("""
            INSERT INTO questionnaire_requests VALUES ('q','mvs_parent',\(f.ms),'pending','sync','{"requester":{"runId":"turn1"}}'),
            ('old','mvs_parent',\(f.ms),'pending','sync','{"requester":{"runId":"other"}}');
            """)
        var first = try XCTUnwrap(f.store.turns(at: f.now).first)
        XCTAssertEqual(first.project(baseline: .distantPast).0.phase, .waitingForInput)
        XCTAssertEqual(first.requests.map(\.kind), [.input])
        for (status, phase, failed) in [("completed", ActivityPhase.completed, false), ("failed", .interrupted, true), ("aborted", .interrupted, false)] {
            try f.exec("UPDATE local_runtime_turn_ingress SET status='\(status)',completed_at_ms=\(f.ms)")
            first = try XCTUnwrap(f.store.turns(at: f.now).first)
            let (row, requests) = first.project(baseline: .distantPast)
            XCTAssertTrue(requests.isEmpty); XCTAssertEqual(row.phase, phase); XCTAssertEqual(row.turnFailed, failed)
            XCTAssertEqual(row.lastObserved?.timeIntervalSince(first.start), 30)
        }
        try f.exec("""
            INSERT INTO local_runtime_turn_ingress VALUES ('mvs_parent','handoff',2,\(f.ms),\(f.ms),'completed','turn');
            INSERT INTO local_runtime_message_rows VALUES (1,'mvs_parent','handoff','user','cloud_session_handoff',\(f.ms),'{}');
            """)
        XCTAssertTrue(try f.store.turns(at: f.now).isEmpty)
    }

    func testApprovalReconcilesByRequestAndTurnIncludingDenial() throws {
        let f = try Fixture()
        var task = try XCTUnwrap(f.store.turns(at: f.now).first)
        var cal = Calendar(identifier: .gregorian); cal.timeZone = L10n.timeZone
        let parts = cal.dateComponents([.month,.day,.hour,.minute,.second], from: f.now)
        let name = String(format: "runtime-%02d-%02d.log", parts.month!, parts.day!)
        let time = String(format: "[%02d:%02d:%02d.000] INFO: [approval.service.js:20] ", parts.hour!, parts.minute!, parts.second!)
        let root = f.home.appendingPathComponent("logs")
        let folder = root.appendingPathComponent(task.session)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        let ask = time + #"permission.ask {"session_id":"mvs_parent","request_id":"perm1","tool_name":"mcp__pacer_progress__report_progress","decision":"ask"}"# + "\n"
        func read(_ text: String) throws -> [PendingAttentionRequest] {
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: f.now], ofItemAtPath: file.path)
            task.requests = []
            let logs = MiniMaxPermissions.logs(for: task, root: root, files: TestFileSystem())
            MiniMaxPermissions.apply(logs, to: &task, files: TestFileSystem())
            return task.requests
        }
        let requests = try read(ask + ask)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.requestsProgressApproval, true)
        XCTAssertTrue(try read(ask + time + #"permission.resolved {"session_id":"mvs_parent","request_id":"perm1","decision":"deny"}"# + "\n").isEmpty)
        XCTAssertTrue(try read(ask.replacingOccurrences(of: "mvs_parent", with: "mvs_other")).isEmpty)
        XCTAssertTrue(try read(ask.replacingOccurrences(of: "permission.ask", with: "log payload permission.ask")).isEmpty)
    }

    func testMonitorBaselinesStartupThenAcceptsNewEndingOnlyOnce() async throws {
        let f = try Fixture(), out = Output()
        try f.exec("UPDATE local_runtime_turn_ingress SET status='completed',completed_at_ms=\(f.ms)")
        let instant = f.now
        let monitor = MiniMaxMonitor(io: .init(files: TestFileSystem(), events: Events(), now: { instant }))
        await monitor.start(home: f.home, policy: .expanded) { await out.add($0) }
        let initial = await out.value
        XCTAssertEqual(initial?.activities.first?.hasLiveEvidence, false)
        try f.exec("""
            INSERT INTO local_runtime_turn_ingress VALUES ('mvs_parent','turn2',2,\(f.ms + 10),\(f.ms + 20),'completed','turn');
            INSERT INTO local_runtime_message_rows VALUES (0,'mvs_parent','turn2','user','api',\(f.ms + 10),'{}');
            """)
        await monitor.refresh(); await monitor.refresh()
        let updated = await out.value
        XCTAssertEqual(updated?.activities.map(\.turnID), ["turn2"])
        XCTAssertEqual(updated?.activities.first?.hasLiveEvidence, true)
        await monitor.stop()
    }

    func testProfileAndRegistry() {
        let d = MiniMaxHarness.definition
        XCTAssertEqual(d.descriptor.defaultMode, .automatic)
        XCTAssertEqual(d.descriptor.id.rawValue, "minimax-code")
        XCTAssertEqual(d.environmentHome(["MINIMAX_DATA_DIR": " /first ", "MAVIS_DATA_DIR": "/second"]), "/first")
        XCTAssertEqual(d.environmentHome(["MINIMAX_DATA_DIR":" ", "MAVIS_DATA_DIR":"/second"]), "/second")
        XCTAssertNil(d.environmentHome([:]))
        XCTAssertEqual(d.defaultHome(userHome: URL(fileURLWithPath: "/tmp/fixture")).lastPathComponent, ".minimax")
        XCTAssertTrue(d.descriptor.id.opensApplicationForTasks)
    }
}
