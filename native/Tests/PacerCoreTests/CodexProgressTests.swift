import XCTest
@testable import PacerCore

final class CodexProgressTests: XCTestCase {
    private let thread = "11111111-1111-4111-8111-111111111111"
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func activity() -> SessionActivity { SessionActivity(id: "local:" + thread) }
    private func log(_ value: inout SessionActivity, _ type: String, at seconds: Double, outer: String = "event_msg",
                     fields: [String: Any] = [:]) {
        value.consume(["type": outer, "timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(seconds)),
                       "payload": fields.merging(["type": type]) { first, _ in first }])
    }
    private func runtime(_ value: inout SessionActivity, _ method: String, at seconds: Double, turn: String = "turn-1",
                         fields: [String: Any] = [:]) {
        value.applyRuntime(fields.merging(["method": method, "threadId": thread, "turnId": turn,
                                          "at": start.timeIntervalSince1970 + seconds]) { first, _ in first })
    }
    private func report(_ percent: Any, server: String = "pacer_progress", error: Bool = false) -> [String: Any] {
        ["type": "McpToolCall", "id": "call-1", "server": server, "tool": "report_progress", "arguments": ["percent": percent],
         "status": "completed", "result": ["isError": error, "content": [["type": "text", "text": "pacer-progress:accepted"]]]]
    }
    private func ring(_ value: SessionActivity, at seconds: Double, attention: Bool = false) -> TaskProgressRing? {
        TaskProgressRing.make(value, phase: value.phase, enabled: true, at: start.addingTimeInterval(seconds), hasAttention: attention)
    }

    /// After a revert, Codex writes the thread to `rollout-<time>-<thread>_<rollout>.jsonl` (#259).
    /// The thread is the first ID: the task, its progress and its coverage by the live
    /// connection all follow it, not the rollout ID after it.
    func testARevertedThreadsRolloutKeepsItsTaskAndProgress() async throws {
        let rollout = "22222222-2222-4222-8222-222222222222", stamp = "rollout-2026-11-19T06-00-00-"
        XCTAssertEqual(AgentProvider.codex.sessionID(in: stamp + thread + "_" + rollout + ".jsonl"), thread)
        XCTAssertEqual(AgentProvider.codex.sessionID(in: stamp + thread.uppercased() + "_" + rollout), thread)
        XCTAssertEqual(AgentProvider.codex.sessionID(in: stamp + thread + ".jsonl"), thread, "A single ID reads as before")
        XCTAssertEqual(AgentProvider.codex.sessionID(in: "ssh:host.example:" + thread), thread, "Dotted hosts still end in the thread")
        XCTAssertEqual(AgentProvider.codex.sessionID(in: stamp + "not-an-id_" + thread + ".jsonl"), thread, "Only two IDs make a revert")

        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-reverted-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = DateFormatter(); folder.dateFormat = "yyyy/MM/dd"
        let day = home.appendingPathComponent("sessions/" + folder.string(from: start))
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let file = day.appendingPathComponent(stamp + thread + "_" + rollout + ".jsonl")
        func line(_ type: String, _ seconds: Double, _ payload: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(seconds)),
                                                        "payload": payload]) + Data([10])
        }
        try (line("session_meta", 0, ["id": thread, "originator": "Codex Desktop", "cwd": "/fixture", "history_mode": "paginated"])
            + line("event_msg", 1, ["type": "task_started", "turn_id": "turn-1"])
            + line("event_msg", 2, ["type": "item_completed", "thread_id": thread, "turn_id": "turn-1", "item": report(70)])).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(2)], ofItemAtPath: file.path)
        // The rollout before the revert stays beside it, its turn finished earlier.
        let original = day.appendingPathComponent("rollout-2026-11-19T05-00-00-" + thread + ".jsonl")
        try (line("session_meta", -60, ["id": thread, "originator": "Codex Desktop", "cwd": "/fixture", "history_mode": "paginated"])
            + line("event_msg", -59, ["type": "task_started", "turn_id": "turn-0"])
            + line("event_msg", -58, ["type": "item_completed", "thread_id": thread, "turn_id": "turn-0", "item": report(100)])
            + line("event_msg", -57, ["type": "task_complete", "turn_id": "turn-0"])).write(to: original)
        try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(-57)], ofItemAtPath: original.path)

        // Codex's hook names the thread's current rollout, the one after the revert.
        try CodexHookFixture.announce([file], home: home, at: start.addingTimeInterval(5))
        let read = await LocalActivityReader().read(home: home, now: start.addingTimeInterval(5), phaseAwareRate: true)
        XCTAssertEqual(read.activities.count, 1, "Both rollouts are one thread")
        XCTAssertEqual(read.activities.first?.threadID, thread)
        XCTAssertEqual(read.activities.first?.turnID, "turn-1", "The newest rollout is the thread's current turn")
        XCTAssertEqual(read.activities.first?.phase, .running)
        XCTAssertEqual(read.activities.first?.currentProgress?.percent, 70)
    }

    /// Several rollouts of one thread resolve to the most recently observed one,
    /// once, whatever order they arrive in.
    func testOneThreadsRolloutsResolveToTheNewestOnce() {
        var old = SessionActivity(id: "rollout-old-" + thread + ".jsonl"), new = SessionActivity(id: "rollout-new-" + thread + "_22222222-2222-4222-8222-222222222222.jsonl")
        log(&old, "task_started", at: 0, fields: ["turn_id": "turn-0"])
        log(&new, "task_started", at: 9, fields: ["turn_id": "turn-1"])
        XCTAssertEqual(old.threadID, new.threadID)
        for values in [[old, new], [new, old]] {
            XCTAssertEqual(CodexSessionOrigin.inheriting(values).map(\.turnID), ["turn-1"])
        }
    }

    func testReportsUseCompletedOwnedItemsAndNeverAdvanceLifecycle() {
        var value = activity()
        log(&value, "task_started", at: 0, fields: ["turn_id": "turn-1"])
        log(&value, "reasoning", at: 9, outer: "response_item")
        func item(_ percent: Any, at time: Double, turn: String = "turn-1", source: String = "pacer_progress", error: Bool = false) {
            log(&value, "item_completed", at: time, fields: ["thread_id": thread, "turn_id": turn, "item": report(percent, server: source, error: error)])
        }
        item(63, at: 2)
        XCTAssertEqual(value.currentProgress?.percent, 63)
        item(41, at: 4)
        item(99, at: 3)
        item(true, at: 5); item(12.5, at: 6); item("34", at: 6); item(101, at: 6)
        item(99, at: 7, turn: "old-turn"); item(99, at: 7, source: "another_server"); item(99, at: 8, error: true)
        XCTAssertEqual(value.currentProgress?.percent, 41)
        XCTAssertEqual(value.lastObserved, start.addingTimeInterval(9))
        XCTAssertEqual(value.phase, .running)
        XCTAssertEqual(ring(value, at: 10)?.fraction, 0.41)
        log(&value, "task_complete", at: 10, fields: ["turn_id": "turn-1", "error": ["message": "synthetic failure"]])
        XCTAssertEqual(ring(value, at: 10)?.mode, .failed)
        XCTAssertEqual(ring(value, at: 10)?.fraction, 0.41)
        log(&value, "task_started", at: 11, fields: ["turn_id": "turn-2"])
        item(95, at: 12)
        XCTAssertEqual(ring(value, at: 12)?.state, .pending)
    }

    func testClosedTransportIsLocalToTheActiveTurnAndNeverCountsAsProgress() {
        let ready = CodexProgressSetupStatus.ready
        let message = "tool call error: tool call failed for `pacer_progress/report_progress`\n\nCaused by:\n    Transport closed"
        func failed(_ text: String, server: String = "pacer_progress") -> [String: Any] {
            ["type": "McpToolCall", "server": server, "tool": "report_progress", "arguments": ["percent": 99],
             "status": "failed", "error": ["message": text]]
        }
        func item(_ value: inout SessionActivity, _ item: [String: Any], at time: Double,
                  owner: String? = nil, turn: String = "turn-1") {
            log(&value, "item_completed", at: time, fields: ["thread_id": owner ?? thread, "turn_id": turn, "item": item])
        }
        var value = activity()
        log(&value, "task_started", at: 0, fields: ["turn_id": "turn-1"])
        item(&value, report(41), at: 1)
        log(&value, "", at: 2, outer: "compacted")
        item(&value, failed(message), at: 3, owner: "another-thread")
        item(&value, failed(message), at: 3, turn: "turn-0")
        item(&value, failed(message, server: "another-server"), at: 3)
        item(&value, failed("Transport closed temporarily"), at: 3)
        item(&value, failed("Request too large"), at: 3)
        XCTAssertEqual(ready.displayed(for: [value]), .ready)
        item(&value, failed(message), at: 5)
        let disconnected = value
        item(&value, report(39), at: 4)
        XCTAssertEqual(ready.displayed(for: [value]), .disconnected)
        XCTAssertEqual(CodexProgressSetupStatus.conflict.displayed(for: [value]), .conflict)
        XCTAssertEqual(value.currentProgress?.percent, 39)
        XCTAssertEqual(value.phase, .running)
        XCTAssertEqual(value.lastObserved, start)
        XCTAssertEqual(ring(value, at: 6)?.fraction, 0.39)

        var other = SessionActivity(id: "local:22222222-2222-4222-8222-222222222222")
        log(&other, "task_started", at: 0, fields: ["turn_id": "turn-1"])
        item(&other, report(77), at: 6, owner: other.threadID)
        XCTAssertEqual(ready.displayed(for: [value, other]), .disconnected)
        item(&value, report(32), at: 7)
        value.mergeCodexRequestEvidence(from: disconnected)
        XCTAssertEqual(ready.displayed(for: [value, other]), .ready)
        XCTAssertEqual(value.currentProgress?.percent, 32)

        value = disconnected
        log(&value, "task_complete", at: 8, fields: ["turn_id": "turn-1"])
        XCTAssertEqual(ready.displayed(for: [value]), .ready)
        XCTAssertEqual(ring(value, at: 8)?.mode, .done)
        value = disconnected
        log(&value, "task_started", at: 9, fields: ["turn_id": "turn-2"])
        XCTAssertEqual(ready.displayed(for: [value]), .ready)
        XCTAssertNil(value.currentProgress)
    }

    func testChildReadingsFollowItsOwnedTurnAcrossForksAndCompaction() throws {
        let parentID = "22222222-2222-4222-8222-222222222222"
        var child = activity()
        func counts(_ used: Int) -> [String: Any] {
            ["info": ["last_token_usage": ["total_tokens": used], "model_context_window": 112_000]]
        }
        log(&child, "", at: 0, outer: "session_meta", fields: ["id": thread, "parent_thread_id": parentID])
        log(&child, "", at: 0, outer: "session_meta", fields: ["id": parentID])
        log(&child, "task_started", at: 1, fields: ["turn_id": "parent"])
        log(&child, "item_completed", at: 1, fields: ["thread_id": parentID, "turn_id": "parent", "item": report(60)])
        log(&child, "token_count", at: 2, fields: counts(32_000))
        XCTAssertNil(child.contextLevel)
        XCTAssertNil(child.currentProgress)
        log(&child, "thread_settings_applied", at: 3, fields: ["thread_id": thread, "turn_id": "child"])
        log(&child, "task_started", at: 3, fields: ["turn_id": "child"])
        log(&child, "item_completed", at: 4, fields: ["thread_id": thread, "turn_id": "child", "item": report(35)])
        log(&child, "token_count", at: 4, fields: counts(57_000))
        XCTAssertEqual(child.contextLevel?.fraction, 0.45)
        XCTAssertEqual(child.currentProgress?.percent, 35)
        log(&child, "item_completed", at: 5, fields: ["thread_id": thread, "turn_id": "child", "item": report(15)])
        log(&child, "item_completed", at: 6, fields: ["thread_id": parentID, "turn_id": "child", "item": report(90)])
        log(&child, "item_completed", at: 6, fields: ["thread_id": thread, "turn_id": "old", "item": report(90)])
        log(&child, "item_completed", at: 6, fields: ["thread_id": thread, "turn_id": "child", "item": report(90, error: true)])
        XCTAssertEqual(child.currentProgress?.percent, 15)
        log(&child, "", at: 7, outer: "compacted")
        XCTAssertNil(child.contextLevel)
        log(&child, "token_count", at: 8, fields: counts(22_000))
        XCTAssertEqual(child.contextLevel?.fraction, 0.10)

        child.markDiscontinuity()
        log(&child, "task_started", at: 9, fields: ["turn_id": "next"])
        log(&child, "token_count", at: 10, fields: counts(98_000))
        XCTAssertEqual(child.contextLevel?.fraction, 0.10, "An unscoped tail cannot replace the last owned reading")
        XCTAssertNil(child.currentProgress)
    }

    func testLegacyReportRequiresTheMatchingSuccessfulResult() {
        var value = activity()
        log(&value, "task_started", at: 0, fields: ["turn_id": "turn-1"])
        log(&value, "function_call", at: 1, outer: "response_item",
            fields: ["name": "report_progress", "namespace": "mcp__pacer_progress", "call_id": "call-1", "arguments": #"{"percent":0}"#])
        XCTAssertNil(value.currentProgress)
        XCTAssertNil(value.toolWaitStartedAt)
        let output = [["type": "input_text", "text": "Wall time: 0.1 seconds\nOutput:"],
                      ["type": "input_text", "text": "pacer-progress:accepted"]]
        log(&value, "function_call_output", at: 2, outer: "response_item", fields: ["call_id": "other", "output": output])
        XCTAssertNil(value.currentProgress)
        log(&value, "function_call_output", at: 3, outer: "response_item", fields: ["call_id": "call-1", "output": output])
        XCTAssertEqual(value.currentProgress?.percent, 0)
        XCTAssertEqual(value.lastObserved, start)
        log(&value, "task_complete", at: 4, fields: ["turn_id": "turn-1"])
        XCTAssertEqual(ring(value, at: 4)?.mode, .done)
        XCTAssertEqual(ring(value, at: 4)?.fraction, 1)
    }

    func testAttentionAndSleepDoNotEraseExecutionOrToolTiming() {
        var value = activity()
        runtime(&value, "turn/started", at: 0, fields: ["rootTurnId": "turn-1"])
        runtime(&value, "progress/reported", at: 1, fields: ["percent": 63])
        runtime(&value, "item/started", at: 2, fields: ["itemType": "sleep", "itemId": "sleep"])
        XCTAssertEqual(ring(value, at: 3)?.mode, .waiting)
        runtime(&value, "item/started", at: 3, fields: ["itemType": "commandExecution", "itemId": "old-tool"])
        runtime(&value, "item/started", at: 30, fields: ["itemType": "commandExecution", "itemId": "new-tool"])
        XCTAssertEqual(ring(value, at: 34)?.mode, .longStep)
        XCTAssertEqual(ring(value, at: 34, attention: true)?.mode, .attention)
        XCTAssertEqual(value.phase, .running)
        runtime(&value, "item/completed", at: 34, fields: ["itemType": "commandExecution", "itemId": "old-tool"])
        XCTAssertEqual(ring(value, at: 34)?.mode, .working)
        runtime(&value, "thread/status/changed", at: 35, fields: ["status": "active", "flags": ["waitingOnApproval", "waitingOnUserInput"]])
        runtime(&value, "item/agentMessage/delta", at: 36, fields: ["itemId": "answer", "hasText": true])
        XCTAssertEqual(value.phase, .waitingForInput)
        runtime(&value, "thread/status/changed", at: 37, fields: ["status": "active", "flags": ["waitingOnUserInput"]])
        XCTAssertEqual(value.phase, .waitingForInput)
        XCTAssertFalse(value.waitingForApproval)
        runtime(&value, "thread/status/changed", at: 38, fields: ["status": "active", "flags": [String]()])
        XCTAssertEqual(value.phase, .running)
        runtime(&value, "turn/started", at: 39, turn: "turn-2", fields: ["rootTurnId": "turn-1"])
        XCTAssertEqual(value.currentProgress?.percent, 63)
        XCTAssertEqual(value.currentProgress?.reportedAt, start.addingTimeInterval(1))
        runtime(&value, "progress/reported", at: 40, fields: ["percent": 90])
        XCTAssertEqual(value.currentProgress?.percent, 63)
        runtime(&value, "turn/started", at: 41, turn: "turn-3", fields: ["rootTurnId": "turn-3"])
        XCTAssertEqual(ring(value, at: 41)?.state, .pending)
    }

    func testKnownActiveMetadataGetsADashedRingAndMatchingLogEnrichesLive() {
        var live = activity(), logged = activity()
        runtime(&live, "thread/observed", at: 0, fields: ["status": "active"])
        XCTAssertNil(live.turnID)
        XCTAssertEqual(ring(live, at: 0)?.state, .pending)
        runtime(&live, "turn/attached", at: 4, fields: ["startedAt": start.timeIntervalSince1970])
        log(&logged, "task_started", at: 0, fields: ["turn_id": "turn-1"])
        log(&logged, "item_completed", at: 2, fields: ["thread_id": thread, "turn_id": "turn-1", "item": report(45)])
        let merged = ActivitySourceMerger.merge(logged: [logged], streamed: [live]).first
        XCTAssertEqual(merged?.currentProgress?.percent, 45)
        XCTAssertEqual(merged?.lastObserved, start.addingTimeInterval(4))
    }

    func testGoalPauseAndContinuationDoNotCompleteTheRequestEarly() {
        var value = activity()
        let created = start.timeIntervalSince1970
        func goal(_ status: String, at seconds: Double, turn: String = "turn-1") {
            runtime(&value, "thread/goal/updated", at: seconds, turn: turn, fields: [
                "goalStatus": status, "goalCreatedAt": created, "goalUpdatedAt": created + seconds])
        }
        runtime(&value, "turn/started", at: 0, fields: ["rootTurnId": "turn-1"])
        runtime(&value, "progress/reported", at: 1, fields: ["percent": 41])
        goal("active", at: 2)
        runtime(&value, "turn/completed", at: 3, fields: ["status": "failed"])
        XCTAssertEqual(ring(value, at: 3)?.mode, .waiting)
        XCTAssertEqual(ring(value, at: 3)?.percent, 41)
        goal("budgetLimited", at: 4)
        XCTAssertEqual(ring(value, at: 4)?.mode, .paused)
        XCTAssertFalse(ActivityTaskGroup.make([value])[0].isRunning)
        XCTAssertFalse(value.turnFailed)
        goal("active", at: 5)
        runtime(&value, "turn/started", at: 6, turn: "turn-2", fields: ["rootTurnId": "turn-1"])
        XCTAssertEqual(value.currentProgress?.percent, 41)
        goal("complete", at: 7, turn: "turn-2")
        XCTAssertEqual(value.phase, .running)
        runtime(&value, "turn/completed", at: 8, turn: "turn-2", fields: ["status": "completed"])
        XCTAssertEqual(ring(value, at: 8)?.mode, .done)
    }

    func testLiveAttemptEndingDoesNotFillRingWhenLogAlreadyBoundAGoal() {
        var logged = activity(), live = activity()
        let created = start.timeIntervalSince1970
        log(&logged, "task_started", at: 0, fields: ["turn_id": "turn-1"])
        log(&logged, "thread_goal_updated", at: 1, fields: ["threadId": thread, "turnId": "turn-1",
            "goal": ["status": "active", "createdAt": created, "updatedAt": created + 1]])
        log(&logged, "item_completed", at: 2, fields: ["thread_id": thread, "turn_id": "turn-1", "item": report(41)])
        runtime(&live, "turn/started", at: 0)
        runtime(&live, "turn/completed", at: 3, fields: ["status": "completed"])
        let merged = ActivitySourceMerger.merge(logged: [logged], streamed: [live]).first
        XCTAssertEqual(merged?.phase, .running)
        XCTAssertEqual(merged.flatMap { ring($0, at: 4) }?.mode, .waiting)
        XCTAssertEqual(merged?.currentProgress?.percent, 41)
    }

    func testOwnedTerminalEventWithoutKnownStatusStillEndsTheTurn() {
        for fields in [[:], ["status": "future-terminal-status"]] {
            var value = activity()
            runtime(&value, "turn/started", at: 0)
            runtime(&value, "turn/completed", at: 1, turn: "unrelated", fields: fields)
            XCTAssertEqual(value.phase, .running)
            runtime(&value, "turn/completed", at: 2, fields: fields)
            XCTAssertEqual(value.phase, .completed)
            XCTAssertFalse(value.turnFailed)
            XCTAssertEqual(ring(value, at: 2)?.mode, .done)
        }
    }

    func testHeldGoalLeavesTheListAtItsDeadlineAndLateContinuationStartsFresh() {
        for status in ["active", "paused"] {
            var value = activity()
            runtime(&value, "turn/started", at: 0, fields: ["rootTurnId": "turn-1"])
            runtime(&value, "progress/reported", at: 1, fields: ["percent": 41])
            let goal: [String: Any] = ["goalStatus": status, "goalCreatedAt": start.timeIntervalSince1970,
                                       "goalUpdatedAt": start.timeIntervalSince1970 + 2]
            runtime(&value, "thread/goal/updated", at: 2, fields: goal)
            runtime(&value, "turn/completed", at: 3)
            runtime(&value, "thread/goal/updated", at: 900, fields: goal)
            let before = start.addingTimeInterval(902), deadline = start.addingTimeInterval(903)
            var application = ActivityApplicationState(inbox: .init(dismissalStore: nil))
            application.remoteActivities = [value]
            application.reconcile(at: before, retention: 1800, visibility: .init())
            XCTAssertEqual(application.presentation(at: before).rows.count, 1)
            XCTAssertEqual(application.taskGroups().first?.isRunning, status == "active")
            XCTAssertEqual(application.nextDisplayDeadline(at: before, retention: 1800), deadline)
            application.prune(at: deadline, retention: 1800)
            XCTAssertTrue(application.presentation(at: deadline).rows.isEmpty)
            let replay = application.reconcile(at: deadline, retention: 1800, visibility: .init())
            XCTAssertTrue(replay.activities.isEmpty)
            XCTAssertTrue(replay.notices.isEmpty)
            XCTAssertTrue(application.inbox.activities.isEmpty)
            runtime(&value, "turn/started", at: 904, turn: "turn-2", fields: ["rootTurnId": "turn-1"])
            XCTAssertNil(value.currentProgress)
            XCTAssertNil(value.codexGoalDeadline)
        }
    }

    func testCachedMCPConnectionStopsReportingWhenDisabled() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let flag = CodexProgressSetup.flag(home)
        try FileManager.default.createDirectory(at: flag.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try CodexProgressSetup.on.write(to: flag)
        var reporter = CodexProgressReporter(home: home)
        func result(_ method: String, params: String = "{}") throws -> [String: Any] {
            let request = #"{"jsonrpc":"2.0","id":1,"method":"\#(method)","params":\#(params)}"# + "\n"
            let frame = try XCTUnwrap(reporter.receive(Data(request.utf8)).first)
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any])
            return try XCTUnwrap(reply["result"] as? [String: Any])
        }
        let guidance = ProgressPrompt.toolDescription + ProgressPrompt.codexTransportHint
        XCTAssertEqual(try result("initialize")["instructions"] as? String, guidance)
        XCTAssertEqual((try result("tools/list")["tools"] as? [[String: Any]])?.first?["description"] as? String, guidance)
        func report(_ percent: String) throws -> [String: Any] {
            try result("tools/call", params: #"{"name":"report_progress","arguments":{"percent":\#(percent)}}"#)
        }
        XCTAssertEqual(try report("41")["isError"] as? Bool, false)
        XCTAssertEqual(try report("true")["isError"] as? Bool, true)
        XCTAssertEqual(try report("101")["isError"] as? Bool, true)
        try FileManager.default.removeItem(at: flag)
        XCTAssertEqual(try report("63")["isError"] as? Bool, true)
        XCTAssertNil(try result("initialize")["instructions"])
        XCTAssertEqual((try result("tools/list")["tools"] as? [Any])?.count, 0)
    }

    func testCachedMCPConnectionSurvivesOversizedRequests() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let flag = CodexProgressSetup.flag(home)
        try FileManager.default.createDirectory(at: flag.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try CodexProgressSetup.on.write(to: flag)
        var reporter = CodexProgressReporter(home: home)
        let limit = 1024 * 1024
        let fields = #""name":"report_progress","arguments":{"percent":41}"#
        func reply(_ input: Data) throws -> [String: Any] {
            let frames = try reporter.receive(input)
            XCTAssertEqual(frames.count, 1)
            let frame = try XCTUnwrap(frames.first)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any])
        }
        func accepted(_ id: Int, exactLimit: Bool = false) throws {
            var line = #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{\#(fields)}"#
            if exactLimit { line += String(repeating: " ", count: limit - line.utf8.count - 1) }
            let message = try reply(Data((line + "}\n").utf8))
            XCTAssertEqual(message["id"] as? Int, id)
            let result = try XCTUnwrap(message["result"] as? [String: Any])
            XCTAssertEqual(result["isError"] as? Bool, false)
            XCTAssertEqual((result["content"] as? [[String: String]])?.first?["text"], CodexProgressEvidence.acknowledgment)
        }

        try accepted(1)
        let start = #"{"jsonrpc":"2.0","id":"call-2","method":"tools/call","params":{\#(fields),"_meta":{"padding":""#
        let end = #""}}}"#
        let padding = String(repeating: "x", count: limit + 1 - start.utf8.count - end.utf8.count)
        let oversized = Data((start + padding + end).utf8)
        for offset in stride(from: 0, to: oversized.count, by: 4096) {
            XCTAssertTrue(try reporter.receive(oversized[offset..<min(offset + 4096, oversized.count)]).isEmpty)
        }
        let message = try reply(Data([10]))
        XCTAssertEqual(message["id"] as? String, "call-2")
        let error = try XCTUnwrap(message["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, -32600)
        XCTAssertEqual(error["message"] as? String, "Request too large")

        let meta = #""_meta":{"id":8,"padding":"\#(String(repeating: "x", count: 3 * limit))"}"#
        let late = #"{"method":"tools/call","params":{\#(fields),\#(meta)},"jsonrpc":"2.0","id":9}"#
        XCTAssertTrue(try reporter.receive(Data((late + "\n").utf8)).isEmpty)
        try accepted(3, exactLimit: true)
        try accepted(4)
    }

    /// A long turn's log can outgrow the 8 MiB anchor search. Skipping an append
    /// that starts, ends or sets no turn keeps the turn and its progress; a new
    /// turn in the skipped part still replaces it.
    func testSkippingALargeAppendKeepsTheTurnAndItsProgress() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-long-turn-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = DateFormatter(); folder.dateFormat = "yyyy/MM/dd"
        let day = home.appendingPathComponent("sessions/" + folder.string(from: start))
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let file = day.appendingPathComponent("rollout-2026-11-19T06-00-00-" + thread + ".jsonl")
        func line(_ type: String, _ seconds: Double, _ payload: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(seconds)),
                                                        "payload": payload]) + Data([10])
        }
        func progress(_ percent: Int, turn: String, at seconds: Double) throws -> Data {
            try line("event_msg", seconds, ["type": "item_completed", "thread_id": thread, "turn_id": turn, "item": report(percent)])
        }
        // Large tool output, as a long research turn writes between two reads: about 1 MB, no turn of its own.
        // It mentions the turn records, as reading Codex logs or this reader's source would.
        func output(at seconds: Double) throws -> Data {
            try (0..<16).reduce(into: Data()) { data, _ in
                data += try line("response_item", seconds, ["type": "function_call_output", "call_id": "call",
                    "output": #"task_complete turn_context {"type":"task_started"} "# + String(repeating: "x", count: 65_536)])
            }
        }
        func append(_ data: Data, at seconds: Double) throws {
            let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: data)
            try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(seconds)], ofItemAtPath: file.path)
        }
        try (line("session_meta", 0, ["id": thread, "originator": "codex-tui", "cwd": "/fixture"])
            + line("event_msg", 1, ["type": "task_started", "turn_id": "turn-1"]) + progress(30, turn: "turn-1", at: 2)).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(2)], ofItemAtPath: file.path)
        let reader = LocalActivityReader()
        try CodexHookFixture.announceAll(home: home, at: start.addingTimeInterval(3))
        let first = await reader.read(home: home, now: start.addingTimeInterval(3), phaseAwareRate: true)
        XCTAssertEqual(first.activities.first?.currentProgress?.percent, 30)

        // About 10 MB in 1 MB steps, read after each, so the turn's start ends up
        // far beyond the anchor search; the last step reports 60%.
        var skipped = first
        for step in 1...10 {
            let seconds = Double(step) + 2
            try append(output(at: seconds) + (step == 10 ? progress(60, turn: "turn-1", at: seconds) : Data()), at: seconds)
            try CodexHookFixture.announceAll(home: home, at: start.addingTimeInterval(seconds + 1))
            skipped = await reader.read(home: home, now: start.addingTimeInterval(seconds + 1), phaseAwareRate: true)
            XCTAssertEqual(skipped.activities.map(\.turnID), ["turn-1"], "Step \(step) keeps the turn")
        }
        XCTAssertEqual(skipped.activities.first?.phase, .running)
        XCTAssertEqual(skipped.activities.first?.currentProgress?.percent, 60)

        // The turn ends and another starts inside the skipped part: the skip sees
        // a turn boundary, so the reader starts over from the new turn's anchor.
        try append(line("event_msg", 20, ["type": "task_complete", "turn_id": "turn-1"])
            + line("event_msg", 21, ["type": "task_started", "turn_id": "turn-2"])
            + (0..<3).reduce(into: Data()) { data, _ in data += try line("response_item", 22, ["type": "function_call_output", "call_id": "call", "output": String(repeating: "y", count: 65_536)]) }
            + progress(20, turn: "turn-2", at: 23), at: 23)
        try CodexHookFixture.announceAll(home: home, at: start.addingTimeInterval(24))
        let next = await reader.read(home: home, now: start.addingTimeInterval(24), phaseAwareRate: true)
        XCTAssertEqual(next.activities.map(\.turnID), ["turn-2"])
        XCTAssertEqual(next.activities.first?.currentProgress?.percent, 20)
    }
}
