import Foundation
import SQLite3
import XCTest
@testable import PacerCore

final class WorkBuddyHarnessTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_800_000_000)
    private let updated: Int64 = 1_800_000_000_000

    private struct NoEvents: ActivityFileEvents {
        func watch(_ url: URL, isDirectory: Bool,
                   changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
    }

    private actor Updates {
        var history: [HarnessActivity] = []
        func append(_ value: HarnessActivity) { history.append(value) }
    }

    private final class Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        static let owner = "11111111-1111-1111-1111-111111111111"
        static let otherOwner = "22222222-2222-2222-2222-222222222222"
        static let session = "33333333-3333-3333-3333-333333333333"
        private var db: OpaquePointer?

        init() throws {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let url = home.appendingPathComponent("workbuddy.db")
            guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            try exec("PRAGMA journal_mode=WAL")
            try selectAccount(Self.owner)
        }

        deinit {
            if let db { sqlite3_close(db) }
            try? FileManager.default.removeItem(at: home)
        }

        func exec(_ sql: String) throws {
            let query = sql.replacingOccurrences(of: "'account-a'", with: "'\(Self.owner)'")
                .replacingOccurrences(of: "'account-b'", with: "'\(Self.otherOwner)'")
                .replacingOccurrences(of: "'account'", with: "'\(Self.owner)'")
            guard sqlite3_exec(db, query, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }

        func selectAccount(_ owner: String?) throws {
            let directory = home.appendingPathComponent("storage/skeleton", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("account-snapshot.json")
            if let owner {
                try Data("{\"primary\":{\"version\":1,\"uid\":\"\(owner)\"}}".utf8).write(to: file)
            } else { try FileManager.default.removeItem(at: file) }
        }

        func createSessions() throws {
            try exec("""
                CREATE TABLE sessions(id TEXT PRIMARY KEY, user_id TEXT, status TEXT, updated_at INTEGER, deleted_at INTEGER,
                transport TEXT, visibility TEXT, is_playground INTEGER, is_background_automation INTEGER, title TEXT)
                """)
        }
    }

    private func monitor() throws -> any LocalHarnessMonitor {
        var modules = LocalHarnessMonitors(platform: .windows, io: .init(files: TestFileSystem(), events: NoEvents(), now: { [at] in at }))
        let definition = try XCTUnwrap(modules.definition(for: WorkBuddyHarness.id(.international)))
        return modules.monitor(for: definition)
    }

    func testAnOldRowResumesAheadOfUnrelatedSessionsAndStaysTracked() async throws {
        let fixture = try Fixture(), monitor = try monitor(), updates = Updates()
        try fixture.createSessions()
        try fixture.exec("""
            INSERT INTO sessions VALUES
            ('old-row','account','working',\(updated - 5000),NULL,'local',NULL,0,0,'Resumed task');
            WITH RECURSIVE ids(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM ids WHERE n<600)
            INSERT INTO sessions SELECT 'irrelevant-'||n,'account','working',\(updated),
                CASE n%6 WHEN 0 THEN \(updated) END, CASE n%6 WHEN 1 THEN 'cloud' ELSE 'local' END,
                CASE n%6 WHEN 2 THEN 'hidden' END,0,CASE n%6 WHEN 3 THEN 1 ELSE 0 END,NULL
                FROM ids WHERE n%6 < 4;
            WITH RECURSIVE ids(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM ids WHERE n<600)
            INSERT INTO sessions SELECT 'other-'||n,'account-b','working',\(updated),NULL,'local',NULL,0,0,NULL FROM ids;
            UPDATE sessions SET updated_at=\(updated - 1000) WHERE id='old-row';
            """)
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        let first = await updates.history.last
        XCTAssertEqual(first?.activities.compactMap(\.title), ["Resumed task"])
        XCTAssertEqual(first?.activities.first?.phase, .running)
        try fixture.exec("""
            WITH RECURSIVE ids(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM ids WHERE n<70)
            INSERT INTO sessions SELECT 'new-'||n,'account','working',\(updated),NULL,'local',NULL,0,0,NULL FROM ids;
            """)
        await monitor.refresh()
        let crowded = await updates.history.last
        XCTAssertEqual(crowded?.activities.count, 65)
        XCTAssertEqual(crowded?.activities.first { $0.title == "Resumed task" }?.phase, .running)
        await monitor.stop()
    }

    func testPublishedWorkHasStableIdentityAndNoNotificationOnStop() async throws {
        let fixture = try Fixture(), monitor = try monitor(), updates = Updates()
        try fixture.createSessions()
        try fixture.exec("""
            INSERT INTO sessions VALUES
            ('test-active','account','working',\(updated),NULL,'local',NULL,0,NULL,'fixture title'),
            ('test-planning','account','planning',\(updated - 1),NULL,'local',NULL,0,0,NULL),
            ('test-pending','account','pending',\(updated),NULL,'local',NULL,0,0,NULL),
            ('test-cloud','cloud-account','working',\(updated),NULL,'cloud',NULL,0,0,NULL),
            ('test-deleted','account','working',\(updated),\(updated),'local',NULL,0,0,NULL),
            ('test-hidden','account','working',\(updated),NULL,'local','hidden',0,0,NULL),
            ('test-playground','account','working',\(updated - 2),NULL,'local',NULL,1,0,NULL),
            ('test-job','account','working',\(updated),NULL,'local',NULL,0,1,NULL),
            ('test-old','account','working',\(updated - 901_000),NULL,'local',NULL,0,0,NULL),
            ('test-future','account','working',\(updated + 60_000),NULL,'local',NULL,0,0,NULL)
            """)
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        await monitor.refresh()
        let initial = await updates.history
        XCTAssertEqual(initial.count, 1, "An unchanged refresh should not publish twice")
        let start = try XCTUnwrap(initial.first)
        XCTAssertEqual(start.status, .ready)
        XCTAssertEqual(start.activities.map(\.stage), [.thinking, .starting, .thinking], "A local task is never shown as a cloud poll")
        let active = try XCTUnwrap(start.activities.first)
        XCTAssertFalse(active.id.contains("test-active"))
        XCTAssertEqual(active.project, "WorkBuddy AI", "The international build keeps its own name on the bar and panel")
        XCTAssertTrue(start.activities.allSatisfy { $0.project == "WorkBuddy AI" },
                      "Home-screen tasks name the module, never their dated folder (11/16 review)")
        XCTAssertEqual(active.title, "fixture title", "A WorkBuddy task shows its session title like other services' tasks")
        XCTAssertEqual(ActivityTaskRowPresentation.title(active, hideProjects: false), "fixture title")
        XCTAssertEqual(ActivityTaskRowPresentation.title(active, hideProjects: true), L10n.text("activity.hidden_name"),
                       "Hide Project Names hides it")
        XCTAssertNil(active.turnID)
        XCTAssertNil(active.threadURL)

        let provider = WorkBuddyHarness.id(.international)
        var state = ActivityApplicationState()
        state.replaceHarness(provider, with: start)
        let running = state.reconcile(at: at, retention: 1800, visibility: .init())
        XCTAssertEqual(running.activities.count, 3, "WorkBuddy flags ordinary tasks from its home screen as playground sessions")
        XCTAssertTrue(running.requests.isEmpty)
        XCTAssertTrue(running.notices.isEmpty)
        XCTAssertTrue(state.presentation(at: at).rows.allSatisfy { $0.rate == nil && $0.ratePlaceholder != nil })

        try fixture.exec("UPDATE sessions SET updated_at=\(updated + 1) WHERE id='test-active'")
        await monitor.refresh()
        let touched = await updates.history.last
        XCTAssertEqual(touched?.activities.first?.id, active.id)
        try fixture.exec("UPDATE sessions SET status='completed' WHERE id IN ('test-active','test-planning','test-playground')")
        await monitor.refresh()
        let history = await updates.history
        state.replaceHarness(provider, with: try XCTUnwrap(history.last))
        let settled = state.reconcile(at: at, retention: 1800, visibility: .init())
        XCTAssertTrue(settled.activities.isEmpty)
        XCTAssertTrue(settled.notices.isEmpty)
        XCTAssertTrue(state.inbox.activities.isEmpty)
        await monitor.stop()
        await monitor.refresh()
        let afterStop = await updates.history
        XCTAssertEqual(afterStop.count, history.count)
    }

    func testVerifiedOwnerChangeClearsRowsAndIncompatibleSchemaIsReported() async throws {
        let fixture = try Fixture(), monitor = try monitor(), updates = Updates()
        try fixture.createSessions()
        try fixture.exec("INSERT INTO sessions VALUES ('task-a','account-a','working',\(updated),NULL,'local',NULL,0,0,NULL)")
        await monitor.start(home: fixture.home, policy: .collapsed) { await updates.append($0) }
        let initial = await updates.history
        XCTAssertEqual(initial.last?.activities.count, 1)
        try fixture.exec("INSERT INTO sessions VALUES ('task-b','account-b','completed',\(updated),NULL,'local',NULL,0,0,NULL)")
        await monitor.refresh()
        let multiple = await updates.history
        XCTAssertEqual(multiple.last?.status, .ready)
        XCTAssertEqual(multiple.last?.activities.count, 1, "Other signed-out accounts must not affect the selected one")
        try fixture.selectAccount(nil)
        await monitor.refresh()
        let signedOut = await updates.history
        XCTAssertEqual(signedOut.last?.status, .unavailable)
        XCTAssertEqual(signedOut.last?.activities.count, 0)
        try fixture.selectAccount(Fixture.otherOwner)
        try fixture.exec("DROP TABLE sessions; CREATE TABLE sessions(id TEXT)")
        await monitor.refresh()
        let incompatible = await updates.history
        XCTAssertEqual(incompatible.last?.status, .incompatible)
        XCTAssertEqual(incompatible.last?.activities.count, 0)
        await monitor.stop()
    }

    func testAutomationRunsKeepOneIdentityThroughQueueQuestionProgressAndCompletion() async throws {
        let fixture = try Fixture(), monitor = try monitor(), updates = Updates()
        try fixture.createSessions()
        let session = Fixture.session
        try fixture.exec("""
            ALTER TABLE sessions ADD COLUMN cwd TEXT;
            CREATE TABLE automations(id TEXT PRIMARY KEY,owner_user_id TEXT,deleted_at INTEGER);
            CREATE TABLE automation_runs(thread_id TEXT PRIMARY KEY,automation_id TEXT,status TEXT,created_at INTEGER,
                updated_at INTEGER,result_success INTEGER,reason_code TEXT,metadata_json TEXT);
            CREATE INDEX idx_automation_runs_status_created_at ON automation_runs(status,created_at);
            CREATE TABLE session_usage(session_id TEXT PRIMARY KEY,used INTEGER,size INTEGER,updated_at INTEGER,credit_json TEXT);
            INSERT INTO automations VALUES ('local-job','account',NULL),('other-job','account-b',NULL),('deleted-job','account',1);
            INSERT INTO automation_runs VALUES
            ('run-1','local-job','QUEUED',\(updated - 10000),\(updated - 10000),NULL,NULL,NULL),
            ('foreign','other-job','IN_PROGRESS',\(updated),\(updated),NULL,NULL,NULL),
            ('deleted','deleted-job','IN_PROGRESS',\(updated),\(updated),NULL,NULL,NULL),
            ('archived','local-job','ARCHIVED',\(updated),\(updated),1,NULL,NULL),
            ('contradictory','local-job','IN_PROGRESS',\(updated),\(updated),1,NULL,NULL),
            ('stale','local-job','IN_PROGRESS',\(updated - 901000),\(updated - 901000),NULL,NULL,NULL);
            """)
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        let queued = await updates.history.last
        let initial = try XCTUnwrap(queued?.activities.first)
        XCTAssertEqual(queued?.activities.count, 1)
        XCTAssertEqual(initial.stage, .starting)
        XCTAssertEqual(initial.phase, .running)

        try fixture.exec("""
            INSERT INTO sessions VALUES ('\(session)','account','pending',\(updated - 1000),NULL,'local',NULL,0,1,
                'PRIVATE SESSION TITLE','C:/fixture');
            INSERT INTO session_usage VALUES ('\(session)',120,200, \(updated - 500),'{"r1":2.5}');
            UPDATE automation_runs SET status='IN_PROGRESS',created_at=\(updated - 9000),updated_at=\(updated - 8000),
                metadata_json='{"conversationId":"\(session)","sessionId":"\(session)","resultTitle":"PRIVATE RESULT"}' WHERE thread_id='run-1';
            """)
        let workspace = fixture.home.appendingPathComponent("projects/C-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let transcript = workspace.appendingPathComponent(session + ".jsonl")
        let lines = """
            {"type":"message","role":"user","sessionId":"\(session)","id":"u1","timestamp":\(updated - 7000),"providerData":{"conversationRequestId":"r1","startsNewUserRequest":true}}
            {"type":"function_call","sessionId":"\(session)","id":"p1","parentId":"u1","callId":"pacer1","timestamp":\(updated - 6000),"name":"mcp__pacer_progress__report_progress","arguments":{"percent":43},"providerData":{"conversationRequestId":"r1"}}
            {"type":"function_call_result","status":"completed","sessionId":"\(session)","id":"p2","parentId":"p1","callId":"pacer1","timestamp":\(updated - 5000),"output":{"type":"text","text":"pacer-progress:accepted"},"providerData":{"conversationRequestId":"r1"}}
            {"type":"function_call","sessionId":"\(session)","id":"q1","parentId":"p2","callId":"ask1","timestamp":\(updated - 2000),"name":"AskUserQuestion","providerData":{"conversationRequestId":"r1"}}

            """
        try Data(lines.utf8).write(to: transcript)
        await monitor.refresh()
        let waiting = await updates.history.last
        XCTAssertEqual(waiting?.activities.map(\.id), [initial.id])
        XCTAssertEqual(waiting?.activities.first?.turnID, initial.turnID)
        XCTAssertEqual(waiting?.activities.first?.phase, .waitingForInput)
        XCTAssertEqual(waiting?.activities.first?.currentProgress?.percent, 43)
        XCTAssertEqual(waiting?.requests.first?.threadID, initial.threadID)
        XCTAssertEqual(waiting?.usage?.sessionCredits, 2.5)
        XCTAssertEqual(waiting?.activities.first?.turnCharge, .credits(2.5))
        XCTAssertFalse(String(describing: waiting).contains("PRIVATE"))

        try fixture.exec("""
            UPDATE automation_runs SET status='ACCEPTED',updated_at=\(updated),result_success=1 WHERE thread_id='run-1';
            INSERT INTO automation_runs VALUES
            ('restart','local-job','ACCEPTED',\(updated - 2000),\(updated),0,'restart_interrupted',NULL),
            ('failure','local-job','ACCEPTED',\(updated - 1500),\(updated),0,NULL,NULL);
            """)
        await monitor.refresh()
        let ending = await updates.history.last
        let tasks = try XCTUnwrap(ending?.activities)
        XCTAssertEqual(tasks.count, 3)
        XCTAssertTrue(ending?.requests.isEmpty == true)
        let complete = try XCTUnwrap(tasks.first { $0.id == initial.id })
        XCTAssertEqual(complete.phase, .completed)
        XCTAssertTrue(complete.hasLiveEvidence)
        XCTAssertEqual(tasks.filter { $0.phase == .interrupted && $0.turnFailed }.count, 1)
        XCTAssertEqual(tasks.filter { $0.phase == .interrupted && !$0.turnFailed }.count, 1)
        await monitor.stop()

        let reopened = try self.monitor(), reopenedUpdates = Updates()
        await reopened.start(home: fixture.home, policy: .expanded) { await reopenedUpdates.append($0) }
        let historical = await reopenedUpdates.history.last
        XCTAssertEqual(historical?.activities.map(\.id), tasks.map(\.id))
        XCTAssertTrue(historical?.activities.allSatisfy(\.isHistoricalCompletion) == true)
        await reopened.stop()
    }

    func testTranscriptWaitingCompletionCancellationAndPrivateFields() throws {
        var transcript = WorkBuddyTranscript()
        let session = Fixture.session
        let prompt = "{\"type\":\"message\",\"role\":\"user\",\"sessionId\":\"\(session)\",\"id\":\"u1\",\"timestamp\":\(updated - 4000),\"providerData\":{\"conversationRequestId\":\"r1\",\"startsNewUserRequest\":true},\"content\":[{\"type\":\"input_text\",\"text\":\"PRIVATE PROMPT\"}]}"
        let call = "{\"type\":\"function_call\",\"sessionId\":\"\(session)\",\"id\":\"f1\",\"parentId\":\"u1\",\"callId\":\"ask1\",\"timestamp\":\(updated - 3000),\"name\":\"AskUserQuestion\",\"providerData\":{\"conversationRequestId\":\"r1\"}}"
        let result = "{\"type\":\"function_call_result\",\"sessionId\":\"\(session)\",\"id\":\"f2\",\"parentId\":\"f1\",\"callId\":\"ask1\",\"timestamp\":\(updated - 2000),\"providerData\":{\"conversationRequestId\":\"r1\"}}"
        let final = "{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"sessionId\":\"\(session)\",\"id\":\"a1\",\"parentId\":\"f2\",\"timestamp\":\(updated - 1000),\"providerData\":{\"conversationRequestId\":\"r1\",\"model\":\"default-model\",\"requestModelName\":\"Auto\"},\"content\":[{\"type\":\"output_text\",\"text\":\"PRIVATE REPLY\"}]}"
        let stop = "{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"incomplete\",\"sessionId\":\"\(session)\",\"id\":\"stop\",\"parentId\":\"a1\",\"timestamp\":\(updated),\"providerData\":{\"conversationRequestId\":\"r1\",\"isPartialAborted\":true}}"
        func consume(_ value: String) { XCTAssertTrue(transcript.consume(Data(value.utf8), session: session, now: at)) }
        consume(prompt)
        consume(call)
        XCTAssertEqual(transcript.turn?.question?.call, "ask1")
        XCTAssertEqual(transcript.turn?.awaiting?.kind, .input, "A question waits on the user's answer, not a go-ahead")
        consume(final)
        XCTAssertNil(transcript.turn?.ending, "An unreturned tool cannot prove completion")
        consume(result)
        XCTAssertNil(transcript.turn?.question)
        consume(final)
        XCTAssertEqual(transcript.turn?.ending, .reply)
        XCTAssertEqual(transcript.turn?.model?.displayName, L10n.text("provider.automatic"))
        XCTAssertNil(transcript.turn?.rate)
        consume(stop)
        XCTAssertEqual(transcript.turn?.ending, .cancelled)
        XCTAssertFalse(String(describing: transcript.turn).contains("PRIVATE"))
    }

    func testAUserLineInsideTheRequestKeepsItsChainAndOtherRecordsAreSkipped() throws {
        // Seen 11/15 on WorkBuddy AI 5.9.4: after a TaskOutput result an isMeta user
        // line, and the request's last 208 lines, final reply included, hung off it.
        var transcript = WorkBuddyTranscript()
        let session = Fixture.session
        var stamp = updated - 9000
        func line(_ fields: [String: Any], metadata: [String: Any] = [:]) throws -> Data {
            var row = fields
            row["sessionId"] = session; row["timestamp"] = stamp; stamp += 10
            row["providerData"] = ["conversationRequestId": "request"].merging(metadata) { _, new in new }
            return try JSONSerialization.data(withJSONObject: row)
        }
        let rows = [
            try line(["type": "session-meta", "id": "meta-record"]),
            try line(["type": "message", "role": "user", "id": "start"], metadata: ["startsNewUserRequest": true]),
            try line(["type": "ai-title", "id": "title-record", "parentId": "start"]),
            try line(["type": "function_call", "name": "TaskOutput", "id": "task", "parentId": "start", "callId": "task-call"]),
            try line(["type": "file-history-snapshot", "id": "snapshot-record"]),
            try line(["type": "function_call_result", "status": "completed", "id": "task-result", "parentId": "task", "callId": "task-call"]),
            try line(["type": "message", "role": "user", "id": "meta-user", "parentId": "task-result",
                      "content": [["type": "input_text", "text": "PRIVATE"]]], metadata: ["isMeta": true]),
            try line(["type": "credit-usage", "id": "usage-record"]),
            try line(["type": "message", "role": "assistant", "status": "completed", "id": "reply", "parentId": "meta-user",
                      "content": [["type": "output_text", "text": "PRIVATE REPLY"]]]),
        ]
        for row in rows { XCTAssertTrue(transcript.consume(row, session: session, now: at)) }
        XCTAssertEqual(transcript.turn?.id, "request")
        XCTAssertEqual(transcript.turn?.ending, .reply, "The request's final reply still ends the turn")
        XCTAssertFalse(String(describing: transcript.turn).contains("PRIVATE"))
    }

    func testOnlyAnAcknowledgedProgressToolCanSupplyAnEstimate() throws {
        var transcript = WorkBuddyTranscript()
        let session = Fixture.session
        func write(_ fields: [String: Any], milliseconds: Int64 = 0) throws {
            var row = fields
            row["sessionId"] = session; row["timestamp"] = updated + milliseconds
            var metadata: [String: Any] = ["conversationRequestId": "request"]
            if fields["role"] as? String == "user" { metadata["startsNewUserRequest"] = true }
            row["providerData"] = metadata
            XCTAssertTrue(transcript.consume(try JSONSerialization.data(withJSONObject: row), session: session, now: at))
        }
        try write(["type": "message", "role": "user", "id": "start"], milliseconds: -2000)
        try write(["type": "function_call", "name": "TodoWrite", "id": "todo", "parentId": "start", "callId": "todo-call",
                   "arguments": ["todos": [["status": "completed"]]]])
        try write(["type": "function_call_result", "status": "completed", "id": "todo-result", "parentId": "todo",
                   "callId": "todo-call", "output": ["type": "text", "text": "pacer-progress:accepted"]])
        XCTAssertNil(transcript.turn?.progress)
        try write(["type": "function_call", "name": "DeferExecuteTool", "id": "progress", "parentId": "todo-result", "callId": "report-call",
                   "arguments": #"{"toolName":"mcp__pacer_progress__report_progress","params":{"percent":37}}"#])
        XCTAssertNil(transcript.turn?.progress)
        try write(["type": "function_call_result", "status": "completed", "id": "report-result", "parentId": "progress", "callId": "report-call",
                   "output": ["type": "text", "text": "pacer-progress:accepted"]], milliseconds: -20)
        XCTAssertEqual(transcript.turn?.progress?.percent, 37)
        XCTAssertEqual(transcript.turn?.progress?.at, at)
        try write(["type": "function_call", "name": "mcp__pacer_progress__report_progress", "id": "bad", "parentId": "report-result",
                   "callId": "report-bad", "arguments": ["percent": 99]])
        try write(["type": "function_call_result", "status": "failed", "id": "bad-result", "parentId": "bad",
                   "callId": "report-bad", "output": ["type": "text", "text": "pacer-progress:accepted"]])
        XCTAssertEqual(transcript.turn?.progress?.percent, 37)
    }

    func testARunningTasksReportShowsWithoutAFileEvent() async throws {
        // WorkBuddy appends through a stream it keeps open, and Windows reports
        // no change for that until the file closes. The monitor notices anyway.
        let fixture = try Fixture(), monitor = try monitor(), updates = Updates()
        let session = Fixture.session
        try fixture.createSessions()
        try fixture.exec("""
            ALTER TABLE sessions ADD COLUMN cwd TEXT;
            INSERT INTO sessions VALUES ('\(session)','account','working',\(updated - 2000),NULL,'local',NULL,1,0,'Fixture task','C:/fixture');
            """)
        let workspace = fixture.home.appendingPathComponent("projects/C-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let file = workspace.appendingPathComponent(session + ".jsonl")
        func event(_ type: String, _ id: String, _ parent: String?, _ milliseconds: Int64, _ fields: [String: Any] = [:],
                   metadata: [String: Any] = [:]) throws -> Data {
            var row = fields
            row["type"] = type; row["id"] = id; row["parentId"] = parent
            row["timestamp"] = updated + milliseconds; row["sessionId"] = session
            row["providerData"] = ["conversationRequestId": "r1"].merging(metadata) { _, new in new }
            return try JSONSerialization.data(withJSONObject: row) + Data([10])
        }
        let start = try event("message", "user", nil, -9000, ["role": "user"], metadata: ["startsNewUserRequest": true])
        try start.write(to: file)
        await monitor.start(home: fixture.home, policy: .collapsed) { await updates.append($0) }
        let before = await updates.history.last?.activities.first
        XCTAssertEqual(before?.phase, .running)
        XCTAssertNil(before?.currentProgress)

        let report = try event("function_call", "call", "user", -2000, ["callId": "p1", "name": "DeferExecuteTool",
            "arguments": ["toolName": "mcp__pacer_progress__report_progress", "params": ["percent": 40]]])
        let result = try event("function_call_result", "result", "call", -1900, ["callId": "p1", "status": "completed",
            "output": ["type": "text", "text": "pacer-progress:accepted"]])
        let handle = try FileHandle(forWritingTo: file)
        _ = try handle.seekToEnd(); try handle.write(contentsOf: report + result); try handle.close()
        var shown: Int?
        for _ in 0..<40 where shown == nil {
            try await Task.sleep(nanoseconds: 100_000_000)
            shown = await updates.history.last?.activities.first?.currentProgress?.percent
        }
        XCTAssertEqual(shown, 40, "The report shows within seconds, not at the next 15-second check")
        await monitor.stop()
    }

    func testARunningTaskShowsWhatWorkBuddysAgentLogSays() async throws {
        // An HY model thinks for minutes before its first step, and WorkBuddy
        // writes that response to the transcript only once it ends (11/15).
        let fixture = try Fixture(), monitor = try monitor(), updates = Updates()
        let session = Fixture.session
        try fixture.createSessions()
        try fixture.exec("""
            ALTER TABLE sessions ADD COLUMN cwd TEXT;
            INSERT INTO sessions VALUES ('\(session)','account','working',\(updated - 2000),NULL,'local',NULL,1,0,'Fixture task','C:/fixture');
            """)
        let workspace = fixture.home.appendingPathComponent("projects/C-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let opening = "{\"type\":\"message\",\"role\":\"user\",\"sessionId\":\"\(session)\",\"id\":\"u1\",\"timestamp\":\(updated - 9000),\"providerData\":{\"conversationRequestId\":\"r1\",\"startsNewUserRequest\":true}}\n"
        try Data(opening.utf8).write(to: workspace.appendingPathComponent(session + ".jsonl"))
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = WorkBuddyRunLog.localZone; formatter.dateFormat = "yyyy-MM-dd"
        let logs = fixture.home.appendingPathComponent("logs/" + formatter.string(from: at), isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let log = logs.appendingPathComponent("2027-01-15-08-00-00__" + String(repeating: "a", count: 32) + ".log")
        // The log's last word is from the session's previous request.
        var lines = WorkBuddyRunLogTests.transition(session, "TOOL_STARTED", to: "tool_executing", at: at.addingTimeInterval(-60))
        func stage(after line: String?) async throws -> ActivityStage? {
            if let line { lines += line }
            try Data(lines.utf8).write(to: log)
            try FileManager.default.setAttributes([.modificationDate: at], ofItemAtPath: log.path)
            await monitor.refresh()
            return await updates.history.last?.activities.first?.stage
        }
        let before = try await stage(after: nil)
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        XCTAssertNil(before)
        var shown = try await stage(after: nil)
        XCTAssertEqual(shown, .thinking, "An earlier request's state doesn't describe this one, which is with the model")
        shown = try await stage(after: WorkBuddyRunLogTests.transition(session, "AGENT_STARTED", to: "agent_running", at: at.addingTimeInterval(-8)))
        XCTAssertEqual(shown, .starting, "Before its first model request the task is starting")
        shown = try await stage(after: WorkBuddyRunLogTests.transition(session, "MODEL_STREAM_STARTED", to: "model_streaming", at: at.addingTimeInterval(-7)))
        XCTAssertEqual(shown, .thinking, "The model thinks while the transcript holds only the request")
        shown = try await stage(after: WorkBuddyRunLogTests.transition(session, "MODEL_STREAM_STARTED", to: "model_streaming", at: at.addingTimeInterval(-5),
                                                                        extra: " | streamingToolName=Write"))
        XCTAssertEqual(shown, .tool)
        shown = try await stage(after: WorkBuddyRunLogTests.transition(session, "TOOL_ENDED", to: "agent_running", at: at.addingTimeInterval(-4)))
        XCTAssertEqual(shown, .thinking)
        await monitor.stop()
    }

    func testAToolWaitingForTheUsersGoAheadKeepsTheTask() async throws {
        // Seen 11/15: WorkBuddy asks before an image that costs credits. The
        // session turns pending with the tool call open and no question.
        let fixture = try Fixture(), monitor = try monitor(), updates = Updates()
        let session = Fixture.session
        try fixture.createSessions()
        try fixture.exec("""
            ALTER TABLE sessions ADD COLUMN cwd TEXT;
            INSERT INTO sessions VALUES ('\(session)','account','working',\(updated - 2000),NULL,'local',NULL,1,0,'Fixture task','C:/fixture');
            """)
        let workspace = fixture.home.appendingPathComponent("projects/C-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let file = workspace.appendingPathComponent(session + ".jsonl")
        func event(_ type: String, _ id: String, _ parent: String?, _ milliseconds: Int64, _ fields: [String: Any] = [:],
                   metadata: [String: Any] = [:]) throws -> Data {
            var row = fields
            row["type"] = type; row["id"] = id; row["parentId"] = parent
            row["timestamp"] = updated + milliseconds; row["sessionId"] = session
            row["providerData"] = ["conversationRequestId": "r1"].merging(metadata) { _, new in new }
            return try JSONSerialization.data(withJSONObject: row) + Data([10])
        }
        let start = try event("message", "user", nil, -9000, ["role": "user"], metadata: ["startsNewUserRequest": true])
        let call = try event("function_call", "call", "user", -3000, ["callId": "image", "name": "DeferExecuteTool"])
        try (start + call).write(to: file)
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        let first = await updates.history.last?.activities.first
        let working = try XCTUnwrap(first)
        XCTAssertEqual(working.phase, .running)

        try fixture.exec("UPDATE sessions SET status='pending',updated_at=\(updated - 1000) WHERE id='\(session)'")
        await monitor.refresh()
        let waiting = await updates.history.last
        XCTAssertEqual(waiting?.activities.map(\.id), [working.id], "The task stays while WorkBuddy waits on the user")
        XCTAssertEqual(waiting?.activities.first?.phase, .waitingForInput)
        XCTAssertEqual(waiting?.requests.map(\.kind), [.approval])
        XCTAssertEqual(waiting?.requests.first?.threadID, working.threadID)

        let result = try event("function_call_result", "result", "call", -500, ["callId": "image", "status": "completed"])
        try (start + call + result).write(to: file)
        try fixture.exec("UPDATE sessions SET status='working',updated_at=\(updated) WHERE id='\(session)'")
        await monitor.refresh()
        let resumed = await updates.history.last
        XCTAssertEqual(resumed?.activities.first?.phase, .running, "Once the user goes ahead, the task works again")
        XCTAssertTrue(resumed?.requests.isEmpty == true)
        await monitor.stop()
    }

    func testParallelToolResultKeepsEarlierOpenCallAndQuestionAwaiting() async throws {
        // Pacer asks models to batch report_progress with other tool calls.
        // When report_progress returns first, the earlier open tool must still
        // hold the pending approval wait.
        let fixture = try Fixture(), monitor = try monitor(), updates = Updates()
        let session = Fixture.session
        try fixture.createSessions()
        try fixture.exec("""
            ALTER TABLE sessions ADD COLUMN cwd TEXT;
            INSERT INTO sessions VALUES ('\(session)','account','working',\(updated - 2000),NULL,'local',NULL,1,0,'Fixture task','C:/fixture');
            """)
        let workspace = fixture.home.appendingPathComponent("projects/C-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let file = workspace.appendingPathComponent(session + ".jsonl")
        func event(_ type: String, _ id: String, _ parent: String?, _ milliseconds: Int64, _ fields: [String: Any] = [:],
                   metadata: [String: Any] = [:]) throws -> Data {
            var row = fields
            row["type"] = type; row["id"] = id; row["parentId"] = parent
            row["timestamp"] = updated + milliseconds; row["sessionId"] = session
            row["providerData"] = ["conversationRequestId": "r1"].merging(metadata) { _, new in new }
            return try JSONSerialization.data(withJSONObject: row) + Data([10])
        }
        let start = try event("message", "user", nil, -9000, ["role": "user"], metadata: ["startsNewUserRequest": true])
        let gated = try event("function_call", "call1", "user", -3000, ["callId": "image", "name": "DeferExecuteTool"])
        let report = try event("function_call", "call2", "call1", -2900, ["callId": "pacer1",
            "name": "mcp__pacer_progress__report_progress", "arguments": ["percent": 40]])
        let reportDone = try event("function_call_result", "res2", "call2", -2800, ["callId": "pacer1",
            "status": "completed", "output": ["type": "text", "text": "pacer-progress:accepted"]])
        try (start + gated + report + reportDone).write(to: file)
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        let first = await updates.history.last?.activities.first
        let working = try XCTUnwrap(first)
        XCTAssertEqual(working.phase, .running)
        XCTAssertEqual(working.currentProgress?.percent, 40)

        try fixture.exec("UPDATE sessions SET status='pending',updated_at=\(updated - 1000) WHERE id='\(session)'")
        await monitor.refresh()
        let waiting = await updates.history.last
        XCTAssertEqual(waiting?.activities.map(\.id), [working.id], "A finished sibling call must not drop a still-open approval wait")
        XCTAssertEqual(waiting?.activities.first?.phase, .waitingForInput)
        XCTAssertEqual(waiting?.activities.first?.currentProgress?.percent, 40)
        XCTAssertEqual(waiting?.requests.map(\.kind), [.approval])
        XCTAssertEqual(waiting?.requests.first?.threadID, working.threadID)

        let gatedDone = try event("function_call_result", "res1", "res2", -500, ["callId": "image", "status": "completed"])
        try (start + gated + report + reportDone + gatedDone).write(to: file)
        try fixture.exec("UPDATE sessions SET status='working',updated_at=\(updated) WHERE id='\(session)'")
        await monitor.refresh()
        let resumed = await updates.history.last
        XCTAssertEqual(resumed?.activities.first?.phase, .running)
        XCTAssertTrue(resumed?.requests.isEmpty == true)
        await monitor.stop()

        // Overlapping questions and tool calls also retain earlier open entries in order.
        var transcript = WorkBuddyTranscript()
        func line(_ type: String, _ id: String, _ parent: String?, _ ms: Int64, _ fields: [String: Any] = [:],
                  metadata: [String: Any] = [:]) throws {
            let bytes = try event(type, id, parent, ms, fields, metadata: metadata)
            XCTAssertTrue(transcript.consume(bytes, session: session, now: at))
        }
        try line("message", "u1", nil, -5000, ["role": "user"], metadata: ["startsNewUserRequest": true])
        try line("function_call", "q1", "u1", -4000, ["callId": "ask1", "name": "AskUserQuestion"])
        try line("function_call", "q2", "q1", -3500, ["callId": "ask2", "name": "AskUserQuestion"])
        try line("function_call", "b1", "q2", -3000, ["callId": "bash1", "name": "Bash"])
        try line("function_call_result", "r2", "b1", -2500, ["callId": "ask2", "status": "completed"])
        XCTAssertEqual(transcript.turn?.question?.call, "ask1")
        XCTAssertEqual(transcript.turn?.awaiting?.kind, .input)
        XCTAssertEqual(transcript.turn?.awaiting?.call.call, "ask1")
        try line("function_call_result", "r1", "r2", -2000, ["callId": "ask1", "status": "completed"])
        XCTAssertNil(transcript.turn?.question)
        XCTAssertEqual(transcript.turn?.latestCall?.call, "bash1")
        XCTAssertEqual(transcript.turn?.awaiting?.kind, .approval)
        XCTAssertEqual(transcript.turn?.awaiting?.call.call, "bash1")
        try line("function_call_result", "r3", "r1", -1500, ["callId": "bash1", "status": "completed"])
        XCTAssertTrue(transcript.turn?.calls.isEmpty == true)
        XCTAssertNil(transcript.turn?.latestCall)
        XCTAssertNil(transcript.turn?.awaiting)
    }

    func testProjectsTurnModelThoughtLevelAndThroughputFromLocalRecords() async throws {
        let fixture = try Fixture(), monitor = try monitor(), updates = Updates()
        let session = Fixture.session
        try fixture.createSessions()
        try fixture.exec("""
            ALTER TABLE sessions ADD COLUMN cwd TEXT;
            ALTER TABLE sessions ADD COLUMN model TEXT;
            ALTER TABLE sessions ADD COLUMN thought_level TEXT;
            INSERT INTO sessions VALUES ('\(session)','account','working',\(updated),NULL,'local',NULL,0,0,
                'Fixture task','C:/fixture','deepseek-v4.1-flash-sg','high');
            """)
        let workspace = fixture.home.appendingPathComponent("projects/C-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let file = workspace.appendingPathComponent(session + ".jsonl")
        func event(_ type: String, _ id: String, _ parent: String?, _ milliseconds: Int64, _ fields: [String: Any] = [:],
                   metadata: [String: Any] = [:]) throws -> Data {
            var row = fields
            row["type"] = type; row["id"] = id; row["parentId"] = parent
            row["timestamp"] = updated + milliseconds; row["sessionId"] = session
            row["providerData"] = ["conversationRequestId": "r1"].merging(metadata) { _, new in new }
            return try JSONSerialization.data(withJSONObject: row) + Data([10])
        }
        let first: [String: Any] = ["stepSeq": 1, "messageId": "request1", "model": "deepseek-v4.1-flash-sg",
            "requestModelId": "deepseek-v4.1-flash-sg", "requestModelName": "Deepseek-V4.1-Flash"]
        let second: [String: Any] = ["stepSeq": 2, "messageId": "request2", "model": "deepseek-v4.1-flash-sg",
            "usage": ["requests": 1, "outputTokens": 80]]
        let start = try event("message", "user", nil, -17_000, ["role": "user"], metadata: ["startsNewUserRequest": true])
        let reasoning = try event("reasoning", "reasoning", "user", -15_000, ["rawContent": "PRIVATE REASONING"], metadata: first)
        let call = try event("function_call", "call", "reasoning", -13_000, ["callId": "tool"],
            metadata: first.merging(["usage": ["requests": 1, "outputTokens": 200]]) { _, new in new })
        let result = try event("function_call_result", "result", "call", -3000, ["callId": "tool"],
            metadata: first.merging(["usage": ["requests": 1, "outputTokens": 999]]) { _, new in new })
        try (start + reasoning + call + result).write(to: file)
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        let running = await updates.history.last?.activities.first
        XCTAssertEqual(running?.modelName, "Deepseek-V4.1-Flash")
        XCTAssertEqual(running?.reasoningEffort, "high")
        XCTAssertEqual(running?.responsePerformance?.tokensPerSecond, 50)

        // The following response took two seconds. The preceding ten-second
        // tool run and its repeated usage do not enter this measurement.
        let reply = try event("message", "reply", "result", -1000, ["role": "assistant", "status": "completed",
            "content": [["type": "output_text", "text": "PRIVATE REPLY"]]], metadata: second)
        try (start + reasoning + call + result + reply).write(to: file)
        try fixture.exec("UPDATE sessions SET status='completed',thought_level='low' WHERE id='\(session)'")
        await monitor.refresh()
        let snapshot = await updates.history.last
        let completed = try XCTUnwrap(snapshot?.activities.first)
        XCTAssertEqual(completed.phase, .completed)
        XCTAssertEqual(completed.modelName, "Deepseek-V4.1-Flash")
        XCTAssertEqual(completed.reasoningEffort, "high")
        let row = ActivityTaskRowPresentation(activity: completed, unread: true, at: at)
        XCTAssertEqual(row.model, "DeepSeek V4.1 Flash", "Another family keeps its brand in a short name")
        XCTAssertEqual(row.effort, L10n.text("model.effort.high"))
        XCTAssertEqual(row.rate?.value, 40)
        XCTAssertEqual(completed.title, "Fixture task", "The session title is the task title, as for the other services")
        XCTAssertEqual(completed.project, "fixture", "A folder the user chose names the task's project")
        await monitor.stop()
    }

    func testBilledCreditsFollowEachRequestAndCanArriveAfterCompletion() async throws {
        let fixture = try Fixture(), monitor = try monitor(), updates = Updates()
        let session = Fixture.session, secondSession = "44444444-4444-4444-4444-444444444444"
        try fixture.createSessions()
        try fixture.exec("""
            ALTER TABLE sessions ADD COLUMN cwd TEXT;
            CREATE TABLE session_usage(session_id TEXT PRIMARY KEY,used INTEGER,size INTEGER,updated_at INTEGER,credit_json TEXT);
            INSERT INTO sessions VALUES
            ('\(session)','account','working',\(updated - 1000),NULL,'local',NULL,0,0,NULL,'C:/fixture'),
            ('\(secondSession)','account','completed',\(updated - 5000),NULL,'local',NULL,0,0,NULL,'C:/fixture');
            INSERT INTO session_usage VALUES
            ('\(session)',200,500,\(updated - 2000),'{"r1":0.53,"earlier":12}'),
            ('\(secondSession)',100,500,\(updated - 5000),'{"r1":1}');
            """)
        let workspace = fixture.home.appendingPathComponent("projects/C-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        func turn(_ request: String, session: String, start: Int64, end: Int64? = nil) -> Data {
            let anchor = """
                {"type":"message","role":"user","id":"u-\(request)","sessionId":"\(session)","timestamp":\(updated + start),"providerData":{"conversationRequestId":"\(request)","startsNewUserRequest":true}}
                """
            guard let end else { return Data((anchor + "\n").utf8) }
            let reply = """
                {"type":"message","role":"assistant","status":"completed","id":"a-\(request)","parentId":"u-\(request)","sessionId":"\(session)","timestamp":\(updated + end),"content":[{"type":"output_text","text":"test"}],"providerData":{"conversationRequestId":"\(request)"}}
                """
            return Data((anchor + "\n" + reply + "\n").utf8)
        }
        let transcript = workspace.appendingPathComponent(session + ".jsonl")
        try turn("r1", session: session, start: -9000).write(to: transcript)
        try turn("r1", session: secondSession, start: -8000, end: -5000)
            .write(to: workspace.appendingPathComponent(secondSession + ".jsonl"))
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        let running = await updates.history.last
        let first = try XCTUnwrap(running?.activities.first { $0.phase == .running })
        XCTAssertEqual(first.contextLevel?.fraction, 0.4)
        XCTAssertEqual(running?.activities.first { $0.phase == .completed }?.contextLevel?.fraction, 0.2)
        XCTAssertEqual(first.turnCharge, .credits(0.53))
        XCTAssertEqual(running?.activities.first { $0.phase == .completed }?.turnCharge, .credits(1))
        XCTAssertEqual(running?.usage?.sessionCredits, 12.53)
        XCTAssertEqual(running?.usage?.daily?.reduce(0) { $0 + $1.amount } ?? 0, 13.53, accuracy: 1e-9,
                       "History counts every charge of the week, by its session's update when the request ID has no time")

        let oldTurn = turn("r1", session: session, start: -9000, end: -800)
        try oldTurn.write(to: transcript)
        try fixture.exec("UPDATE sessions SET status='completed',updated_at=\(updated - 800) WHERE id='\(session)'")
        await monitor.refresh()
        let ended = await updates.history.last?.activities.first { $0.id == first.id }
        XCTAssertEqual(ended?.phase, .completed)
        XCTAssertEqual(ended?.turnCharge, .credits(0.53))

        try fixture.exec("UPDATE session_usage SET credit_json='{\"r1\":0.57,\"earlier\":12}',updated_at=\(updated - 750) WHERE session_id='\(session)'")
        await monitor.refresh()
        let settled = await updates.history.last?.activities.first { $0.id == first.id }
        let charged = try XCTUnwrap(settled)
        XCTAssertEqual(charged.turnID, ended?.turnID)
        XCTAssertEqual(charged.phaseChangedAt, ended?.phaseChangedAt)
        XCTAssertEqual(charged.turnCharge, .credits(0.57))
        XCTAssertNil(charged.turnCost, "Credits never enter the CNY accounting")
        let row = ActivityTaskRowPresentation(activity: charged, unread: true, at: at)
        XCTAssertEqual(row.cost, "0.57 " + L10n.text("harness.credit_unit"))
        XCTAssertFalse(row.peakCost)

        try (oldTurn + turn("r2", session: session, start: -200)).write(to: transcript)
        try fixture.exec("UPDATE sessions SET status='working',updated_at=\(updated) WHERE id='\(session)'")
        await monitor.refresh()
        let next = await updates.history.last?.activities.first { $0.id == first.id }
        var newTurn = try XCTUnwrap(next)
        newTurn.mergeDisplayMetadata(from: charged)
        XCTAssertNotEqual(newTurn.turnID, charged.turnID)
        XCTAssertNil(newTurn.turnCharge, "A new request cannot inherit the previous request's charge")

        try fixture.exec("UPDATE session_usage SET credit_json='{\"r1\":0.57,\"r2\":0}',updated_at=\(updated) WHERE session_id='\(session)'")
        await monitor.refresh()
        let free = await updates.history.last?.activities.first { $0.id == first.id }
        XCTAssertEqual(free?.turnCharge, .credits(0), "A recorded zero differs from a missing charge")
        await monitor.stop()
    }
}

/// The task records of WorkBuddy, live and imported.
extension WorkBuddyHarnessTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date { lock.withLock { value } }
        func set(_ value: Date) { lock.withLock { self.value = value } }
    }
    /// One line of a transcript, `second` seconds after the fixture's time.
    private func line(_ type: String, _ request: String, _ second: Int, _ fields: [String: Any] = [:], metadata: [String: Any] = [:]) throws -> Data {
        var row = fields
        row["type"] = type; row["id"] = "\(type)-\(request)-\(second)"; row["sessionId"] = Fixture.session
        row["timestamp"] = updated + Int64(second) * 1000; row["cwd"] = "/work/sample"
        row["providerData"] = ["conversationRequestId": request, "model": "glm-5.2"].merging(metadata) { _, new in new }
        return try JSONSerialization.data(withJSONObject: row, options: .sortedKeys) + Data([10])
    }
    private func user(_ request: String, _ second: Int, opens: Bool = true) throws -> Data {
        try line("message", request, second, ["role": "user"], metadata: opens ? ["startsNewUserRequest": true] : [:])
    }
    private func bill(_ response: String, input: Int = 1_000, read: Int = 800, output: Int = 50, credit: Double? = 0.25) -> [String: Any] {
        var raw: [String: Any] = ["prompt_cache_hit_tokens": read]
        raw["credit"] = credit
        return ["messageId": response, "usage": ["requests": 1, "inputTokens": input, "outputTokens": output], "rawUsage": raw]
    }
    private func call(_ name: String, _ request: String, _ second: Int, _ id: String, arguments: String = "{}", metadata: [String: Any] = [:]) throws -> Data {
        try line("function_call", request, second, ["callId": id, "name": name, "arguments": arguments], metadata: metadata)
    }
    private func result(_ request: String, _ second: Int, _ id: String) throws -> Data {
        try line("function_call_result", request, second, ["callId": id, "status": "completed"])
    }
    private func reply(_ request: String, _ second: Int, status: String = "completed", metadata: [String: Any] = [:]) throws -> Data {
        try line("message", request, second, ["role": "assistant", "status": status, "content": [["type": "output_text", "text": "PRIVATE REPLY"]]], metadata: metadata)
    }
    private func rows(_ history: inout WorkBuddyHistory, _ lines: [Data]) throws -> [HistoryObservation] {
        try lines.flatMap { data -> [HistoryObservation] in
            guard let record = try WorkBuddyRecord(data.dropLast(), session: Fixture.session, maximumBytes: 1 << 20) else { return [] }
            return history.consume(record, thread: Fixture.session)
        }
    }
    private func states(_ rows: [HistoryObservation]) -> [String] {
        rows.compactMap { row in
            guard case .state(let state) = row.fact else { return nil }
            return "\(state) \((row.at - Int(updated)) / 1000)"
        }
    }
    /// A finished turn, one with a question and an MCP tool that fails, and one the user stopped.
    private func sample() throws -> [Data] {
        [try user("r1", 0), try line("reasoning", "r1", 2, metadata: ["messageId": "m1"]),
         try call("Bash", "r1", 3, "c1", arguments: #"{"command":"make test","run_in_background":true}"#, metadata: bill("m1")),
         try result("r1", 5, "c1"), try line("message", "r1", 9, ["role": "assistant", "status": "completed",
            "content": [["type": "output_text", "text": String(repeating: "答", count: 1400)]]], metadata: bill("m2", credit: 0.5)),
         try user("r2", 20), try call("AskUserQuestion", "r2", 23, "c2", metadata: bill("m3")), try result("r2", 40, "c2"),
         try call("DeferExecuteTool", "r2", 42, "c3", arguments: #"{"toolName":"mcp__image__make"}"#, metadata: bill("m4", credit: nil)),
         try result("r2", 60, "c3"), try reply("r2", 62, status: "failed"),
         try user("r3", 100), try call("Read", "r3", 102, "c4", metadata: bill("m5")),
         try line("message", "r3", 104, ["role": "assistant", "status": "incomplete"], metadata: ["isPartialAborted": true])]
    }
    private static let told = [
        "sample | new | whole | running@0 completed@9 | glm-5.2 0-3 200/800/50 credits 250000 | glm-5.2 5-9 200/800/50 credits 500000 | Bash 3-5",
        "sample | new | whole | running@20 waitingForUser@23 running@40 failed@62 | glm-5.2 20-23 200/800/50 credits 250000 | " +
            "glm-5.2 40-42 200/800/50 | AskUserQuestion 23-40 | mcp__image__make 42-60",
        "sample | new | whole | running@100 interrupted@104 | glm-5.2 100-102 200/800/50 credits 250000 | Read 102--1"]

    func testATranscriptIsRecordedLiveAndImportedAlike() async throws {
        let fixture = try Fixture(), session = Fixture.session, clock = Clock(at.addingTimeInterval(-10)), home = fixture.home
        try fixture.createSessions()
        try fixture.exec("""
            ALTER TABLE sessions ADD COLUMN cwd TEXT;
            CREATE TABLE session_usage(session_id TEXT PRIMARY KEY,used INTEGER,size INTEGER,updated_at INTEGER,credit_json TEXT);
            INSERT INTO sessions VALUES ('\(session)','account','working',\(updated),NULL,'local',NULL,0,0,'Fixture task','/work/sample');
            INSERT INTO session_usage VALUES ('\(session)',1050,200000,\(updated),'{}');
            """)
        let folder = home.appendingPathComponent("projects/work-sample", isDirectory: true), file = folder.appendingPathComponent(session + ".jsonl")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let live = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock.now }), provider = WorkBuddyHarness.id(.international)
        let source = live.bind(provider, home: home)
        _ = await live.records(in: .init(start: at, end: at))
        var modules = LocalHarnessMonitors(platform: .windows, io: .init(files: TestFileSystem(), events: NoEvents(), now: { clock.now }))
        let monitor = modules.monitor(for: try XCTUnwrap(modules.definition(for: provider))), lines = try sample()
        // Each part arrives while the task runs; the last part ends inside a line.
        for (count, second) in [(2, 2), (3, 4), (8, 41), (lines.count, 105)] {
            clock.set(at.addingTimeInterval(Double(second)))
            try lines.prefix(count).reduce(Data(), +).write(to: file)
            if count == 2 {
                await monitor.record(in: source, remote: nil)
                await monitor.start(home: home, policy: .expanded) { _ in }
            } else { await monitor.refresh() }
        }
        await monitor.stop()
        let recorded = await live.story(from: at)
        XCTAssertEqual(recorded, Self.told)
        let kept = await live.records(in: .init(start: at, duration: 3600)), requests = HistoryDay.joinedSegments(kept).flatMap(\.requests.values)
        XCTAssertEqual(Set(requests.map(\.capacity)), [200_000]); XCTAssertEqual(Set(requests.map(\.context)), [1_050])

        let files = HistoryImportTestFiles(), later = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock.now })
        clock.set(at.addingTimeInterval(4000))
        try FileManager.default.setAttributes([.modificationDate: at.addingTimeInterval(105)], ofItemAtPath: file.path)
        _ = later.bind(provider, home: home)
        let result = try await later.startImport(.init(homes: [provider: [home]], files: files))
        XCTAssertEqual(result.requests, 5); XCTAssertEqual(result.tasks, 1); XCTAssertEqual(result.skippedFiles, [:])
        let imported = await later.story(from: at)
        XCTAssertEqual(imported, Self.told)

        let days = await later.records(in: .init(start: at, duration: 3600)), segments = HistoryDay.joinedSegments(days)
        let detail = await HistoryDetailLookup(recorder: later, homes: [provider: home], files: files).detail(for: segments, hideProjectNames: false)
        XCTAssertEqual(detail.title, "Fixture task"); XCTAssertEqual(Array(detail.commands.values), ["make test"])
        let tools = Dictionary(uniqueKeysWithValues: segments.flatMap(\.tools.values).map { ($0.name ?? "", $0.mode) })
        XCTAssertEqual(tools["Bash"], .background); XCTAssertEqual(tools["Read"], .foreground)
    }

    func testBindingDuringWorkAndDuringAQuestion() async throws {
        let fixture = try Fixture(), session = Fixture.session, home = fixture.home
        try fixture.createSessions()
        try fixture.exec("""
            ALTER TABLE sessions ADD COLUMN cwd TEXT;
            INSERT INTO sessions VALUES ('\(session)','account','working',\(updated + 10000),NULL,'local',NULL,0,0,'Fixture task','/work/sample');
            """)
        let folder = home.appendingPathComponent("projects/work-sample", isDirectory: true), file = folder.appendingPathComponent(session + ".jsonl")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (provider, waiting) in [(AgentProvider.workbuddy, false), (.workbuddyAI, true)] {
            let clock = Clock(at.addingTimeInterval(10))
            let live = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock.now })
            var modules = LocalHarnessMonitors(platform: .windows, io: .init(files: TestFileSystem(), events: NoEvents(), now: { clock.now }))
            let monitor = modules.monitor(for: try XCTUnwrap(modules.definition(for: provider)))
            var data = try user("request", 1)
            if waiting { data += try call("AskUserQuestion", "request", 5, "question") }
            try data.write(to: file)
            let source = live.bind(provider, home: home)
            await monitor.record(in: source, remote: nil)
            await monitor.start(home: home, policy: .expanded) { _ in }
            await monitor.refresh()
            clock.set(at.addingTimeInterval(30))
            if waiting { data += try result("request", 15, "question") }
            data += try reply("request", 20, metadata: bill("reply"))
            try data.write(to: file)
            await monitor.refresh()
            await monitor.stop()
            let days = await live.records(in: .init(start: at, duration: 60)), turns = HistoryDay.joinedSegments(days)
            XCTAssertEqual(turns.count, 1)
            let turn = try XCTUnwrap(turns.first)
            XCTAssertTrue(turn.partial)
            XCTAssertEqual(turn.marks.map(\.state), waiting ? [.waitingForUser, .running, .completed] : [.running, .completed])
            XCTAssertEqual(turn.marks.first?.at, source.since)
            XCTAssertEqual(turn.requests.count, 1)
            try FileManager.default.setAttributes([.modificationDate: clock.now], ofItemAtPath: file.path)
            _ = try await live.startImport(.init(homes: [provider: [home]], files: HistoryImportTestFiles()))
            let joined = await live.records(in: .init(start: at, duration: 60))
            XCTAssertEqual(HistoryDay.joinedSegments(joined).map(\.id), [turn.id])
            XCTAssertEqual(HistoryDay.joinedSegments(joined).first?.start, at.historyMS + 1000)
        }

        let now = at.addingTimeInterval(10)
        var finished = WorkBuddyTranscript(recording: true)
        finished.consume(try user("old", 1), session: session, now: now)
        finished.consume(try reply("old", 4, metadata: bill("final")), session: session, now: now)
        XCTAssertEqual(states(finished.drain(capacity: nil, since: now.historyMS)), ["running 1", "completed 4"])
        var pending = WorkBuddyTranscript(recording: true)
        pending.consume(try user("active", 1), session: session, now: now)
        XCTAssertEqual(states(pending.drain(capacity: nil, since: now.historyMS)), ["running 10"])
        pending.recordWait(.init(call: "approval", time: at.addingTimeInterval(5)), session: session)
        XCTAssertEqual(states(pending.drain(capacity: nil, since: now.historyMS)), ["waitingForUser 5"], "Only the baseline attaches")
    }

    /// Nothing is missing while a question waits for its answer or a command
    /// runs. After any other long silence nobody knows what the task did.
    func testImportTellsALongWaitFromASilence() async throws {
        let fixture = try Fixture(), session = Fixture.session, home = fixture.home, provider = WorkBuddyHarness.id(.international)
        let folder = home.appendingPathComponent("projects/work-sample", isDirectory: true), file = folder.appendingPathComponent(session + ".jsonl")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lines = [try user("r1", 0), try call("AskUserQuestion", "r1", 5, "c1", metadata: bill("m1")), try result("r1", 2400, "c1"),
                     try reply("r1", 2410, metadata: bill("m2")),
                     try user("r2", 3000), try call("Bash", "r2", 3005, "c2", metadata: bill("m3")), try result("r2", 5000, "c2"),
                     try reply("r2", 5005, metadata: bill("m4")),
                     try user("r3", 6000), try call("Read", "r3", 6005, "c3", metadata: bill("m5")), try result("r3", 6006, "c3"),
                     try reply("r3", 8100, metadata: bill("m6"))]
        try lines.reduce(Data(), +).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: at.addingTimeInterval(8100)], ofItemAtPath: file.path)
        let clock = Clock(at.addingTimeInterval(12_000)), recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock.now })
        _ = recorder.bind(provider, home: home)
        let imported = try await recorder.startImport(.init(homes: [provider: [home]], files: HistoryImportTestFiles()))
        XCTAssertEqual(imported.requests, 6)
        let days = await recorder.records(in: .init(start: at, duration: 12_000))
        let turns = HistoryDay.joinedSegments(days).sorted { $0.start < $1.start }
        XCTAssertEqual(turns.map(\.partial), [false, false, true])
        XCTAssertEqual(turns.first?.marks.map(\.state), [.running, .waitingForUser, .running, .completed])
        XCTAssertEqual(turns.last?.marks.map(\.state), [.running, .gap, .running, .completed])
    }

    /// WorkBuddy AI goes on in the same request after a checkpoint, and a report
    /// line of the user belongs to it as well.
    func testARequestThatGoesOnAfterItsReplyIsOneTurn() throws {
        var history = WorkBuddyHistory()
        let all = try rows(&history, [try user("r1", 0), try reply("r1", 4, metadata: bill("m1")), try user("r1", 6, opens: false),
                                      try call("Read", "r1", 9, "c1", metadata: bill("m2")), try result("r1", 10, "c1"), try reply("r1", 12, metadata: bill("m3"))])
        XCTAssertEqual(states(all), ["running 0", "completed 4", "running 9", "completed 12"])
        XCTAssertEqual(Set(all.map(\.turn)), ["r1"])
        let requests = all.compactMap { row -> HistoryRequest? in if case .request(let request) = row.fact { return request } else { return nil } }
        XCTAssertEqual(requests.map(\.start), [0, 6, 10].map { Int(updated) + $0 * 1000 })
        // Another request's leftovers and a second copy of its opening line change nothing.
        XCTAssertTrue(try rows(&history, [try reply("r0", 20, metadata: bill("m0")), try user("r1", 21)]).isEmpty)
    }

    /// Only the database says that a tool waits for the user's go-ahead, and that
    /// a turn without a last line has ended.
    func testWhatOnlyTheDatabaseSays() throws {
        var history = WorkBuddyHistory()
        func wait(_ call: String, _ second: Double) -> [HistoryObservation] {
            history.wait(for: call, thread: Fixture.session, at: at.addingTimeInterval(second)).map { [$0] } ?? []
        }
        XCTAssertTrue(wait("c1", 0).isEmpty); XCTAssertNil(history.end(.completed, thread: Fixture.session, at: at))
        var all = try rows(&history, [try user("r1", 0), try call("DeferExecuteTool", "r1", 3, "c1", metadata: bill("m1"))])
        all += wait("c1", 3) + wait("c1", 3)
        all += try rows(&history, [try result("r1", 30, "c1")])
        XCTAssertNil(history.end(.completed, thread: Fixture.session, at: at.addingTimeInterval(10)), "The database's row is older than the transcript")
        all += [history.end(.interrupted, thread: Fixture.session, at: at.addingTimeInterval(33)), history.end(.interrupted, thread: Fixture.session, at: at.addingTimeInterval(34))].compactMap { $0 }
        XCTAssertEqual(states(all), ["running 0", "waitingForUser 3", "running 30", "interrupted 33"])

        // Two calls at once: the newest seems to wait until it finishes, and the other still does.
        all = try rows(&history, [try user("r2", 40), try call("DeferExecuteTool", "r2", 43, "c2", metadata: bill("m2")), try call("Read", "r2", 44, "c3")])
        all += wait("c3", 44)
        all += try rows(&history, [try result("r2", 46, "c3")])
        all += wait("c2", 43) + wait("c2", 43)
        all += try rows(&history, [try result("r2", 70, "c2")])
        XCTAssertEqual(states(all), ["running 40", "waitingForUser 44", "running 46", "waitingForUser 46", "running 70"])
    }

    func testAQuestionWaitsForItsOwnAnswer() throws {
        var history = WorkBuddyHistory()
        let all = try rows(&history, [try user("r1", 0), try call("AskUserQuestion", "r1", 3, "c1", metadata: bill("m1")), try call("AskUserQuestion", "r1", 4, "c2"),
                                      try call("Read", "r1", 5, "c3"), try result("r1", 6, "c3"), try result("r1", 20, "c2"), try result("r1", 30, "c1"),
                                      try reply("r1", 33, metadata: bill("m2"))])
        XCTAssertEqual(states(all), ["running 0", "waitingForUser 3", "running 30", "completed 33"])
    }

    /// WorkBuddy keeps tasks from its home screen in a folder named by date and time.
    func testAFolderThatWorkBuddyNamedIsNoProject() throws {
        for (folder, project) in [("/w/2026-12-25-19-13-05", nil), (#"C:\work\sample app"#, "sample app"), ("/w/2026-plan", "2026-plan")] as [(String, String?)] {
            var history = WorkBuddyHistory()
            let opening = try JSONSerialization.data(withJSONObject: ["type": "message", "role": "user", "id": "u", "sessionId": Fixture.session, "timestamp": updated,
                "cwd": folder, "providerData": ["conversationRequestId": "r", "startsNewUserRequest": true]] as [String: Any]) + Data([10])
            XCTAssertEqual(try rows(&history, [opening]).first?.project, project)
        }
    }
}
