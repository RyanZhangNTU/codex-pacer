import XCTest
@testable import PacerCore

final class ClaudeActivityTests: XCTestCase {
    private var fixtureHomeRoot: URL {
        #if canImport(PacerMacSupport)
        // Keep the original Mac fixture spelling. Foundation directory
        // enumeration resolves /var aliases; production discovery is unchanged.
        return URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        #else
        return FileManager.default.temporaryDirectory
        #endif
    }
    private let session = "a5a9fbea-c065-46d8-885c-d87413816c90"
    private let turn = "dc0520e2-1720-42a8-a1d1-d2031bf2b145"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func consume(_ kind: String, state: inout ClaudeActivityState, offset: Double, extra: [String: Any] = [:], attaching: Bool = false) {
        let record: [String: Any] = ["kind": kind, "origin": "hook", "sessionId": session, "promptId": turn, "at": now.timeIntervalSince1970 + offset]
        state.consume(ClaudeActivityRecord.encode(record.merging(extra) { _, newer in newer })!, now: now.addingTimeInterval(100), attaching: attaching)
    }
    func testHostLaunchEvidenceComesFromLocalLaunchHooksAndSurvivesOrdinaryUpdates() {
        var local = ClaudeActivityState()
        consume("metadata", state: &local, offset: 1, extra: ["sessionLaunch": true, "origin": "transcript"])
        XCTAssertNil(local.activities.first?.hostLaunchAt)
        consume("metadata", state: &local, offset: 2, extra: ["sessionLaunch": true])
        consume("prompt", state: &local, offset: 3)
        consume("metadata", state: &local, offset: 4)
        consume("metadata", state: &local, offset: 1, extra: ["sessionLaunch": true], attaching: true)
        XCTAssertEqual(local.activities.first?.hostLaunchAt, now.addingTimeInterval(2))
        consume("metadata", state: &local, offset: 5, extra: ["sessionLaunch": true])
        XCTAssertEqual(local.activities.first?.hostLaunchAt, now.addingTimeInterval(5))

        var remote = ClaudeActivityState(sourceID: "remote-ssh-discovered:fixture")
        consume("metadata", state: &remote, offset: 6, extra: ["sessionLaunch": true])
        XCTAssertNil(remote.activities.first?.hostLaunchAt)
    }
    private func nextStepBox(_ endTurn: Any?, promptID: String? = nil) -> [Data] {
        var raw: [String: Any] = ["type": "user", "sessionId": session, "uuid": "result-box", "timestamp": "2027-01-15T08:00:03Z",
            "entrypoint": "claude-desktop", "toolUseResult": [["type": "text", "text": "PRIVATE box"]],
            "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "box-1", "content": "PRIVATE recap"]]]]
        if let promptID { raw["promptId"] = promptID }
        if let endTurn { raw["mcpMeta"] = ["_meta": ["claude/endTurn": endTurn]] }
        return ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(raw)!, sessionID: session)
    }
    func testTranscriptProjectionNeverRetainsTextToolArgumentsOrInfersTTFT() throws {
        let raw: [String: Any] = ["type": "assistant", "sessionId": session, "timestamp": "2027-01-15T08:00:02Z", "uuid": "answer-1",
            "message": ["role": "assistant", "model": "claude-sonnet-4", "stop_reason": "end_turn", "content": [
                ["type": "text", "text": "SECRET_PRIVATE_RESPONSE"], ["type": "thinking", "thinking": "SECRET_REASONING"],
                ["type": "tool_use", "id": "tool-1", "name": "Bash", "input": ["command": "SECRET_COMMAND"]]], "usage": ["output_tokens": 100]]]
        let rows = ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(raw)!, sessionID: session)
        let joined = rows.compactMap { String(data: $0, encoding: .utf8) }.joined()
        XCTAssertFalse(joined.contains("SECRET")); XCTAssertFalse(joined.contains("Bash")); XCTAssertFalse(joined.contains("hasText")); XCTAssertFalse(joined.contains("ttft"))
        XCTAssertTrue(joined.contains("toolStart")); XCTAssertTrue(joined.contains("thinking"))
    }
    func testInheritedForeignSessionIsExcludedFromTranscriptOwner() {
        let raw = ClaudeActivityRecord.encode(["type": "user", "sessionId": "other-session", "timestamp": "2027-01-15T08:00:00Z", "uuid": "prompt-1", "message": ["content": "SECRET_PROMPT"]])!
        XCTAssertTrue(ClaudeActivityRecord.transcript(raw, sessionID: session).isEmpty)
        XCTAssertTrue(ClaudeActivityRecord.transcript(raw, sessionID: "agent-1", parentID: session).isEmpty)
    }
    func testCustomTitleWithoutTimestampIsMetadataOnly() throws {
        let raw = ClaudeActivityRecord.encode(["type": "custom-title", "sessionId": session, "customTitle": "Safe synthetic task title"] )!
        let rows = ClaudeActivityRecord.transcript(raw, sessionID: session)
        XCTAssertEqual(rows.count, 1)
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: rows[0]) as? [String: Any])
        XCTAssertEqual(value["kind"] as? String, "metadata"); XCTAssertNil(value["promptId"])
    }
    func testBlockingQuestionAndUnrelatedBackgroundToolCannotClearAttention() throws {
        var state = ClaudeActivityState()
        consume("prompt", state: &state, offset: 0)
        consume("toolStart", state: &state, offset: 1, extra: ["itemId": "background"])
        consume("toolStart", state: &state, offset: 2, extra: ["itemId": "question", "attention": "input"])
        XCTAssertEqual(state.activities.first?.phase, .waitingForInput)
        consume("toolEnd", state: &state, offset: 3, extra: ["itemId": "background"])
        XCTAssertEqual(state.attention.count, 1); XCTAssertEqual(state.activities.first?.phase, .waitingForInput)
        consume("toolEnd", state: &state, offset: 4, extra: ["itemId": "question"])
        XCTAssertTrue(state.attention.isEmpty); XCTAssertEqual(state.activities.first?.phase, .running)
    }
    func testTrackedWaitingSessionSurvivesNewerMetadataPastTheStateLimit() {
        var state = ClaudeActivityState()
        consume("prompt", state: &state, offset: 0)
        consume("toolStart", state: &state, offset: 1, extra: ["itemId": "question", "attention": "input"])
        for n in 0..<515 {
            let row = ClaudeActivityRecord.encode(["kind": "metadata", "origin": "transcript",
                "sessionId": "unrelated-\(n)", "at": now.timeIntervalSince1970 + 2 + Double(n) / 100])!
            state.consume(row, now: now.addingTimeInterval(100))
        }
        XCTAssertEqual(state.activities.count, 512)
        XCTAssertEqual(state.activities.first { $0.threadID == session }?.phase, .waitingForInput)
        XCTAssertEqual(state.openTranscriptIDs, [session])
    }

    func testVerifiedMirrorExclusionRemovesOnlyLocalStateAndDescendantsNotRealSSHIdentities() throws {
        var local = ClaudeActivityState(), remote = ClaudeActivityState(sourceID: "remote-ssh-discovered:fixture", sourceName: "Fixture SSH")
        let other = "dddddddd-dddd-dddd-dddd-dddddddddddd"
        consume("prompt", state: &local, offset: 0); consume("prompt", state: &remote, offset: 0)
        consume("approval", state: &local, offset: 1, extra: ["itemId": "permission"])
        let child = ClaudeActivityRecord.encode(["kind": "subagentStart", "origin": "hook", "sessionId": "child-1", "parentId": session,
            "promptId": turn, "at": now.timeIntervalSince1970 + 1])!
        local.consume(child, now: now.addingTimeInterval(10))
        local.consume(ClaudeActivityRecord.encode(["kind": "prompt", "origin": "hook", "sessionId": other, "promptId": "other-turn",
            "at": now.timeIntervalSince1970 + 1])!, now: now.addingTimeInterval(10))
        local.setExcludedSessionIDs([session]); remote.setExcludedSessionIDs([session])
        XCTAssertEqual(local.activities.compactMap(\.threadID), [other]); XCTAssertTrue(local.attention.isEmpty)
        XCTAssertTrue(local.excludedActivityIDs.contains(AgentProvider.claude.activityID(sessionID: session, sourceHostID: nil)))
        XCTAssertTrue(local.excludedActivityIDs.contains(AgentProvider.claude.activityID(sessionID: "child-1", sourceHostID: nil)))
        XCTAssertTrue(local.knownStartedSessionIDs.contains(session), "Excluded mirror prompts must not force metadata scans on every turn")
        XCTAssertEqual(remote.activities.first?.threadID, session); XCTAssertTrue(remote.excludedActivityIDs.isEmpty)
        consume("stopVerified", state: &local, offset: 2); consume("stopVerified", state: &remote, offset: 2)
        let span = ClaudeActivityRecord.encode(["kind": "request", "sessionId": session, "promptId": turn, "requestId": "req-1",
            "startedAt": now.timeIntervalSince1970 + 1, "at": now.timeIntervalSince1970 + 3, "outputTokens": 100, "durationMs": 2000.0])!
        local.consume(span, now: now.addingTimeInterval(10)); remote.consume(span, now: now.addingTimeInterval(10))
        XCTAssertEqual(local.activities.compactMap(\.threadID), [other]); XCTAssertTrue(local.performanceUpdates.isEmpty)
        XCTAssertEqual(remote.activities.first?.phase, .completed); XCTAssertEqual(remote.activities.first?.responsePerformance?.tokensPerSecond, 50)
    }
    func testStopHookCandidateDoesNotEndContinuedPrompt() {
        var state = ClaudeActivityState()
        consume("prompt", state: &state, offset: 0)
        consume("stopRequested", state: &state, offset: 1)
        XCTAssertEqual(state.activities.first?.phase, .running)
        consume("toolStart", state: &state, offset: 2, extra: ["itemId": "continued-tool"])
        XCTAssertEqual(state.activities.first?.stage, .tool)
        let verified = ClaudeActivityRecord.encode(["origin": "transcript", "kind": "stopVerified", "sessionId": session, "at": now.timeIntervalSince1970 + 3])!
        state.consume(verified, now: now.addingTimeInterval(10))
        XCTAssertEqual(state.activities.first?.phase, .completed)
    }
    func testStopSummaryOnlyEndsWhenContinuationWasNotPrevented() {
        let common: [String: Any] = ["type": "system", "sessionId": session, "timestamp": "2027-01-15T08:00:02Z", "subtype": "stop_hook_summary", "hookErrors": [String](), "hookAdditionalContext": [String]()]
        let blocked = ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(common.merging(["preventedContinuation": true]) { _, v in v })!, sessionID: session)
        XCTAssertFalse(blocked.contains { String(data: $0, encoding: .utf8)!.contains("stopVerified") })
        let ended = ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(common.merging(["preventedContinuation": false]) { _, v in v })!, sessionID: session)
        XCTAssertTrue(ended.contains { String(data: $0, encoding: .utf8)!.contains("stopVerified") })
        let block = ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(common.merging(["preventedContinuation": false, "hookErrors": ["Synthetic blocking hook"]]) { _, v in v })!, sessionID: session)
        XCTAssertFalse(block.contains { String(data: $0, encoding: .utf8)!.contains("stopVerified") })
        let continued = ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(common.merging(["preventedContinuation": false, "hookAdditionalContext": ["Synthetic continuation"]]) { _, v in v })!, sessionID: session)
        XCTAssertFalse(continued.contains { String(data: $0, encoding: .utf8)!.contains("stopVerified") })
    }
    func testNextStepBoxEndsTheTurnAndAwaitsTheReplyUntilTheNextPrompt() throws {
        // Claude Desktop 2.1.299: the box's tool result ends the turn, and no
        // end_turn or stop_hook_summary follows it.
        func ends(_ rows: [Data]) -> Bool { rows.contains { String(decoding: $0, as: UTF8.self).contains("stopVerified") } }
        let rows = nextStepBox(true, promptID: turn)
        XCTAssertTrue(ends(rows))
        XCTAssertFalse(rows.map { String(decoding: $0, as: UTF8.self) }.joined().contains("PRIVATE"))
        XCTAssertFalse(ends(nextStepBox(nil, promptID: turn))); XCTAssertFalse(ends(nextStepBox(false, promptID: turn)))
        XCTAssertFalse(ends(nextStepBox("true", promptID: turn))); XCTAssertFalse(ends(nextStepBox(true)), "An unowned result cannot end a turn")

        // Hooks see the box start and end just before its result is written.
        var state = ClaudeActivityState(), policy = AttentionPolicy()
        consume("prompt", state: &state, offset: 0)
        consume("toolStart", state: &state, offset: 1, extra: ["itemId": "box-1", "attention": "none"])
        consume("toolEnd", state: &state, offset: 2.997, extra: ["itemId": "box-1"])
        _ = policy.activityNotices(state.activities, at: now.addingTimeInterval(3))
        for row in rows { state.consume(row, now: now.addingTimeInterval(10)) }
        XCTAssertEqual(state.activities.first?.phase, .completed)
        XCTAssertEqual(state.attention.map(\.kind), [.input])
        consume("stopRequested", state: &state, offset: 4)
        XCTAssertEqual(state.activities.first?.phase, .completed); XCTAssertEqual(state.attention.count, 1)

        // One notice asks for the reply; the ending adds no second one.
        let notices = policy.activityNotices(state.activities, at: now.addingTimeInterval(4))
        XCTAssertEqual(notices.map(\.kind), [.completed])
        XCTAssertEqual(policy.requestNotices(state.attention).map(\.kind), [.waitingForInput])
        XCTAssertTrue(AttentionPolicy.excludingPendingReplies(notices, activityIDs: Set(state.attention.map(\.activity.id))).isEmpty)
        XCTAssertEqual(AttentionPolicy.excludingPendingReplies(notices, activityIDs: []), notices)

        consume("prompt", state: &state, offset: 20, extra: ["promptId": "next-turn"])
        XCTAssertTrue(state.attention.isEmpty); XCTAssertEqual(state.activities.first?.phase, .running)

        // A baseline replay cannot tell whether the box was already answered.
        var baseline = ClaudeActivityState()
        consume("prompt", state: &baseline, offset: 0, attaching: true)
        for row in rows { baseline.consume(row, now: now.addingTimeInterval(10), attaching: true) }
        XCTAssertEqual(baseline.activities.first?.phase, .completed); XCTAssertTrue(baseline.attention.isEmpty)
    }
    func testNextStepReplyClearsOnlyForAnOwnedCurrentEngineInterruption() throws {
        for scenario in ["engine", "human", "typed", "otherPrompt", "older"] {
            var state = ClaudeActivityState()
            consume("prompt", state: &state, offset: 0, extra: ["typedInterruptMarker": scenario == "typed"])
            consume("toolStart", state: &state, offset: 1, extra: ["itemId": "box-1"])
            for row in nextStepBox(true, promptID: turn) { state.consume(row, now: now.addingTimeInterval(10)) }
            let ended = try XCTUnwrap(state.activities.first)
            XCTAssertEqual(ended.phase, .completed); XCTAssertEqual(state.attention.count, 1)
            var raw: [String: Any] = ["type": "user", "sessionId": session, "uuid": "interrupt-1",
                "promptId": scenario == "otherPrompt" ? "previous-prompt" : turn,
                "timestamp": scenario == "older" ? "2027-01-15T08:00:02Z" : "2027-01-15T08:00:04Z",
                "message": ["role": "user", "content": [["type": "text", "text": "[Request interrupted by user]"]]]]
            if scenario == "human" { raw["origin"] = ["kind": "human"]; raw["promptSource"] = "sdk"; raw["turnOrigin"] = "human" }
            let rows = ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(raw)!, sessionID: session)
            for row in rows { state.consume(row, now: now.addingTimeInterval(10)) }
            XCTAssertEqual(state.attention.count, scenario == "engine" ? 0 : 1, scenario)
            XCTAssertEqual(state.activities.first?.phase, .completed, "Clearing a reply must not replace the verified ending")
            XCTAssertEqual(state.activities.first?.phaseChangedAt, ended.phaseChangedAt)
            if scenario == "engine" {
                for row in rows { state.consume(row, now: now.addingTimeInterval(10)) }
                XCTAssertTrue(state.attention.isEmpty, "Duplicate markers cannot restore a reply")
                XCTAssertEqual(state.activities.first?.phaseChangedAt, ended.phaseChangedAt)
            }
        }
    }
    func testThinkingAndTextBlocksSharingEndTurnDoNotPrematurelyCompleteTask() {
        var state = ClaudeActivityState()
        let prompt = ClaudeActivityRecord.encode(["type": "user", "sessionId": session, "timestamp": "2027-01-15T08:00:00Z", "promptId": turn, "uuid": "user-1", "message": ["role": "user", "content": "synthetic"]])!
        for row in ClaudeActivityRecord.transcript(prompt, sessionID: session) { state.consume(row, now: now.addingTimeInterval(10)) }
        for (index, type) in ["thinking", "text"].enumerated() {
            let raw = ClaudeActivityRecord.encode(["type": "assistant", "sessionId": session, "timestamp": index == 0 ? "2027-01-15T08:00:01Z" : "2027-01-15T08:00:04Z", "uuid": "block-\(index)", "apiBlockIndex": index, "requestId": "req-shared", "message": ["id": "msg-shared", "role": "assistant", "stop_reason": "end_turn", "usage": ["output_tokens": 256], "content": [["type": type, "text": "synthetic"]]]])!
            for row in ClaudeActivityRecord.transcript(raw, sessionID: session, promptID: turn) { state.consume(row, now: now.addingTimeInterval(10)) }
            XCTAssertEqual(state.activities.first?.phase, .running)
            XCTAssertNil(state.activities.first?.firstTokenLatency); XCTAssertNil(state.activities.first?.responsePerformance)
        }
        let summary = ClaudeActivityRecord.encode(["type": "system", "subtype": "stop_hook_summary", "sessionId": session, "timestamp": "2027-01-15T08:00:05Z", "preventedContinuation": false, "hookErrors": [String](), "hookAdditionalContext": [String]()])!
        for row in ClaudeActivityRecord.transcript(summary, sessionID: session, promptID: turn) { state.consume(row, now: now.addingTimeInterval(10)) }
        XCTAssertEqual(state.activities.first?.phase, .completed)
    }
    func testSpanAccountingCannotCreateActivityAndEnrichesEndedMatchingTurn() throws {
        var state = ClaudeActivityState()
        let request: [String: Any] = ["kind": "request", "sessionId": session, "promptId": turn, "requestId": "req-1", "startedAt": now.timeIntervalSince1970 + 1, "at": now.timeIntervalSince1970 + 5, "outputTokens": 120, "durationMs": 3000.0, "ttftMs": 200.0]
        let bytes = ClaudeActivityRecord.encode(request)!
        state.consume(bytes, now: now.addingTimeInterval(10)); XCTAssertTrue(state.activities.isEmpty)
        consume("prompt", state: &state, offset: 0); consume("stopVerified", state: &state, offset: 5)
        let ended = try XCTUnwrap(state.activities.first?.phaseChangedAt)
        state.consume(bytes, now: now.addingTimeInterval(10))
        let activity = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(activity.phase, .completed); XCTAssertEqual(activity.phaseChangedAt, ended)
        XCTAssertEqual(activity.displayedOutputEstimate(at: now.addingTimeInterval(10))?.value, 40)
        XCTAssertEqual(activity.firstTokenLatency, 0.2)
        XCTAssertEqual(activity.firstTokenReportedAt, now.addingTimeInterval(1.2))
    }
    func testRequestWithoutPromptIDBindsOnlyToTheCurrentTurnThatStartedFirst() throws {
        var state = ClaudeActivityState()
        func request(_ id: String, start: Double, end: Double) -> Data {
            ClaudeActivityRecord.encode(["kind": "request", "sessionId": session, "requestId": id, "startedAt": now.timeIntervalSince1970 + start,
                "at": now.timeIntervalSince1970 + end, "outputTokens": 120, "durationMs": (end - start) * 1000, "ttftMs": 300.0])!
        }
        consume("prompt", state: &state, offset: 0)
        state.consume(request("req-early", start: -5, end: -1), now: now.addingTimeInterval(10))
        XCTAssertNil(state.activities.first?.firstTokenLatency, "A request that began before the turn cannot be attributed to it")
        XCTAssertEqual(state.unmatchedRequests, 1)
        state.consume(request("req-1", start: 1, end: 4), now: now.addingTimeInterval(10))
        let activity = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(activity.displayedOutputEstimate(at: now.addingTimeInterval(5))?.value, 40)
        XCTAssertEqual(activity.firstTokenLatency, 0.3)
        state.consume(ClaudeActivityRecord.encode(["kind": "prompt", "origin": "hook", "sessionId": session, "promptId": "next-turn",
            "at": now.timeIntervalSince1970 + 10])!, now: now.addingTimeInterval(20))
        state.consume(request("req-late", start: 6, end: 9), now: now.addingTimeInterval(20))
        XCTAssertEqual(state.unmatchedRequests, 2, "A late span from the previous turn cannot enrich the next turn")
    }
    func testChildSpanNeverOverwritesRootMetric() throws {
        var state = ClaudeActivityState()
        consume("prompt", state: &state, offset: 0)
        let span = ClaudeActivityRecord.encode(["kind": "request", "sessionId": session, "agentId": "child-1", "promptId": turn, "requestId": "req-child", "at": now.timeIntervalSince1970 + 5, "startedAt": now.timeIntervalSince1970 + 1, "durationMs": 4000.0, "outputTokens": 100])!
        state.consume(span, now: now.addingTimeInterval(10))
        XCTAssertNil(state.activities.first?.responsePerformance); XCTAssertEqual(state.activities.count, 1)
        let child = ClaudeActivityRecord.encode(["kind": "subagentStart", "origin": "hook", "sessionId": "child-1", "parentId": session, "promptId": turn, "at": now.timeIntervalSince1970 + 1])!
        state.consume(child, now: now.addingTimeInterval(10)); state.consume(span, now: now.addingTimeInterval(10))
        XCTAssertNil(state.activities.first(where: { $0.threadID == session })?.responsePerformance)
        XCTAssertEqual(state.activities.first(where: { $0.threadID == "child-1" })?.responsePerformance?.tokensPerSecond, 25)
    }
    func testFastTurnSwitchRejectsEndedAndOverlappingOldSpansButAcceptsCurrentLateUsage() throws {
        var state = ClaudeActivityState()
        consume("prompt", state: &state, offset: 0)
        let next = "next-fast-turn"
        state.consume(ClaudeActivityRecord.encode(["kind": "prompt", "origin": "hook", "sessionId": session,
            "promptId": next, "at": now.timeIntervalSince1970 + 0.7])!, now: now.addingTimeInterval(10))
        func request(_ id: String, start: Double, end: Double) -> Data {
            ClaudeActivityRecord.encode(["kind": "request", "sessionId": session, "requestId": id,
                "startedAt": now.timeIntervalSince1970 + start, "at": now.timeIntervalSince1970 + end,
                "outputTokens": 30, "durationMs": (end - start) * 1000, "ttftMs": 50.0])!
        }
        for (id, start, end) in [("old-ended", 0.1, 0.4), ("old-overlap", 0.6, 1.4)] {
            state.consume(request(id, start: start, end: end), now: now.addingTimeInterval(10))
        }
        XCTAssertEqual(state.activities.first?.turnID, next)
        XCTAssertNil(state.activities.first?.responsePerformance)
        XCTAssertNil(state.activities.first?.firstTokenLatency)
        XCTAssertTrue(state.performanceUpdates.isEmpty)
        XCTAssertEqual(state.unmatchedRequests, 2)
        state.consume(ClaudeActivityRecord.encode(["kind": "stopVerified", "origin": "hook", "sessionId": session,
            "promptId": next, "at": now.timeIntervalSince1970 + 2])!, now: now.addingTimeInterval(10))
        state.consume(request("current", start: 0.7, end: 1.7), now: now.addingTimeInterval(10))
        XCTAssertEqual(state.activities.first?.phase, .completed)
        XCTAssertEqual(state.activities.first?.responsePerformance?.tokensPerSecond, 30)
        XCTAssertEqual(state.activities.first?.firstTokenLatency, 0.05)
        XCTAssertEqual(state.activities.first?.phaseChangedAt, now.addingTimeInterval(2), "Late metrics cannot extend retention")
    }
    func testStartupBatchStaysQuietAndDoesNotInventInterruptionFromSilence() {
        var state = ClaudeActivityState(), policy = AttentionPolicy()
        let rows: [[String: Any]] = [
            ["kind": "prompt", "origin": "hook", "sessionId": session, "promptId": turn, "at": now.timeIntervalSince1970],
            ["kind": "stopVerified", "origin": "transcript", "sessionId": session, "at": now.timeIntervalSince1970 + 1]]
        state.consume(ClaudeActivityRecord.encode(["kind": "claudeBatch", "attaching": true, "records": rows])!, now: now.addingTimeInterval(2))
        XCTAssertEqual(state.activities.first?.phase, .completed)
        XCTAssertFalse(state.activities.first?.liveTurnStarted ?? true)
        XCTAssertTrue(policy.activityNotices(state.activities, at: now.addingTimeInterval(2)).isEmpty)
        var running = ClaudeActivityState(); consume("prompt", state: &running, offset: 0)
        XCTAssertEqual(running.activities.first?.observedPhase(at: now.addingTimeInterval(10_000)), .running)
    }
    func testHistoricalEndingAcrossTwoPublicationsNeverCreatesUnreadOrNotice() {
        var state = ClaudeActivityState(sourceID: "remote-ssh-discovered:synthetic", sourceName: "Synthetic host")
        var inbox = CompletionInbox(), policy = AttentionPolicy()
        let prompt = ["kind": "prompt", "origin": "hook", "sessionId": session, "promptId": turn, "at": now.timeIntervalSince1970] as [String: Any]
        state.consume(ClaudeActivityRecord.encode(["kind": "claudeBatch", "attaching": true, "records": [prompt]])!, now: now)
        inbox.observe(state.activities, at: now, retention: 60); XCTAssertTrue(policy.activityNotices(state.activities, at: now).isEmpty)
        let stop = ["kind": "stopVerified", "origin": "transcript", "sessionId": session, "at": now.timeIntervalSince1970 + 1] as [String: Any]
        state.consume(ClaudeActivityRecord.encode(["kind": "claudeBatch", "attaching": true, "records": [stop]])!, now: now.addingTimeInterval(2))
        inbox.observe(state.activities, at: now.addingTimeInterval(2), retention: 60)
        XCTAssertTrue(inbox.unreadActivities.isEmpty); XCTAssertTrue(policy.activityNotices(state.activities, at: now.addingTimeInterval(2)).isEmpty)
        let liveTurn = "live-new-prompt"
        consume("prompt", state: &state, offset: 3, extra: ["promptId": liveTurn])
        inbox.observe(state.activities, at: now.addingTimeInterval(3), retention: 60); _ = policy.activityNotices(state.activities, at: now.addingTimeInterval(3))
        consume("stopVerified", state: &state, offset: 4, extra: ["promptId": liveTurn])
        inbox.observe(state.activities, at: now.addingTimeInterval(4), retention: 60)
        XCTAssertEqual(inbox.unreadActivities.count, 1); XCTAssertEqual(policy.activityNotices(state.activities, at: now.addingTimeInterval(4)).count, 1)
    }
    func testOldHistoricalCompleteTailSurvivesUntilFinalBaselineAndOldRunningRemainsUnconfirmed() {
        var completed = ClaudeActivityState(), running = ClaudeActivityState()
        let start: [String: Any] = ["kind": "prompt", "origin": "hook", "sessionId": session, "promptId": turn, "at": now.timeIntervalSince1970 - 1800]
        let stop: [String: Any] = ["kind": "stopVerified", "origin": "transcript", "sessionId": session, "at": now.timeIntervalSince1970 - 1798]
        completed.consume(ClaudeActivityRecord.encode(["kind": "claudeBatch", "attaching": true, "baselineFinal": true, "records": [start, stop]])!, now: now)
        XCTAssertEqual(completed.activities.first?.phase, .completed)
        XCTAssertTrue(completed.activities.first?.isHistoricalCompletion ?? false)
        running.consume(ClaudeActivityRecord.encode(["kind": "claudeBatch", "attaching": true, "baselineFinal": true, "records": [start]])!, now: now)
        XCTAssertEqual(running.activities.first?.phase, .unknown)
    }
    func testEngineInterruptMarkerRejectsHumanSpoofTypedMarkerAndOtherPrompt() {
        for scenario in ["engine", "human", "typed", "otherPrompt"] {
            var state = ClaudeActivityState()
            consume("prompt", state: &state, offset: 0, extra: ["typedInterruptMarker": scenario == "typed"])
            var raw: [String: Any] = ["type": "user", "sessionId": session,
                "promptId": scenario == "otherPrompt" ? "previous-prompt" : turn,
                "timestamp": "2027-01-15T08:00:01Z", "uuid": "interrupt-1",
                "message": ["role": "user", "content": [["type": "text", "text": "[Request interrupted by user]"]]]]
            if scenario == "human" { raw["origin"] = ["kind": "human"]; raw["promptSource"] = "sdk"; raw["turnOrigin"] = "human" }
            let rows = ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(raw)!, sessionID: session)
            for row in rows { state.consume(row, now: now.addingTimeInterval(2)) }
            XCTAssertEqual(state.activities.first?.phase, scenario == "engine" ? .interrupted : .running, scenario)
            XCTAssertFalse(state.activities.first?.turnFailed ?? true); XCTAssertNil(state.activities.first?.firstTokenLatency)
            XCTAssertFalse(rows.contains { String(data: $0, encoding: .utf8)!.contains("Request interrupted") })
        }
    }
    func testNativeReaderKeepsInitialHistoricalProvenanceAcrossTailChunks() throws {
        let home = fixtureHomeRoot.appendingPathComponent("pacer-claude-reader-" + UUID().uuidString)
        let dir = home.appendingPathComponent("projects/synthetic"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = dir.appendingPathComponent(session + ".jsonl")
        let row = ClaudeActivityRecord.encode(["type": "user", "sessionId": session, "promptId": turn, "uuid": "u1", "timestamp": "2027-01-15T08:00:00Z", "message": ["content": "synthetic"]])! + Data([10])
        var bytes = Data(); for _ in 0..<600 { bytes.append(row) }; try bytes.write(to: file)
        var reader = ClaudeActivityReader(); let first = reader.read(home: home, discover: true, now: now)
        XCTAssertFalse(first.caughtUp)
        let second = reader.read(home: home, discover: false, now: now)
        XCTAssertTrue(second.caughtUp)
        for record in first.records + second.records {
            let value = try XCTUnwrap(JSONSerialization.jsonObject(with: record) as? [String: Any]); XCTAssertEqual(value["attaching"] as? Bool, true)
        }
        let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd(); try handle.write(contentsOf: row); try handle.close()
        let live = reader.read(home: home, discover: false, now: now)
        XCTAssertTrue(live.records.contains { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["kind"] as? String == "prompt" })
    }
    func testVerifiedMirrorsSpendNoTranscriptReadCursorOrWatchBudgetAndCannotStarveLocalFile() throws {
        let home = fixtureHomeRoot.appendingPathComponent("pacer-claude-mirror-budget-" + UUID().uuidString)
        let dir = home.appendingPathComponent("projects/synthetic")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let genuine = dir.appendingPathComponent(session + ".jsonl")
        let row = ClaudeActivityRecord.encode(["type": "user", "sessionId": session, "promptId": turn, "uuid": "local-user",
            "timestamp": "2027-01-15T08:00:00Z", "message": ["content": "synthetic"]])! + Data([10])
        try row.write(to: genuine)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: genuine.path)
        var exclusions: Set<String> = [], mirrorURLs: Set<URL> = []
        for index in 0..<32 {
            let id = "aabbccdd-0000-0000-0000-" + String(format: "%012d", index)
            exclusions.insert(id)
            let mirror = dir.appendingPathComponent((index == 0 ? id.uppercased() : id) + ".jsonl")
            // These files need not contain parseable data: an excluded source
            // must never be opened, even when it is newer than genuine data.
            try Data("PRIVATE synthetic mirror\n".utf8).write(to: mirror)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(Double(index))], ofItemAtPath: mirror.path)
            mirrorURLs.insert(mirror)
            let subagents = dir.appendingPathComponent(id + "/subagents")
            try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
            let child = subagents.appendingPathComponent("agent-child-\(index).jsonl")
            try Data("PRIVATE synthetic child\n".utf8).write(to: child); mirrorURLs.insert(child)
        }
        var reader = ClaudeActivityReader()
        let result = reader.read(home: home, discover: true, excludingSessionIDs: exclusions, now: now)
        XCTAssertEqual(reader.fileReads, 1); XCTAssertEqual(reader.attachedTranscriptCount, 1)
        XCTAssertTrue(result.watchURLs.contains(genuine)); XCTAssertTrue(mirrorURLs.isDisjoint(with: Set(result.watchURLs)))
        XCTAssertTrue(result.records.contains { String(data: $0, encoding: .utf8)?.contains(session) == true })
        XCTAssertFalse(result.records.contains { String(data: $0, encoding: .utf8)?.contains("PRIVATE") == true })
        _ = reader.read(home: home, discover: false, excludingSessionIDs: exclusions, now: now)
        XCTAssertEqual(reader.fileReads, 1); XCTAssertEqual(reader.scans, 1, "An unchanged exclusion cache does not require discovery")
    }
    func testExclusionPurgesAttachedCursorAndReplacementReattachesAsQuietHistoryBeforeNextLiveTurn() throws {
        let home = fixtureHomeRoot.appendingPathComponent("pacer-claude-mirror-reattach-" + UUID().uuidString)
        let dir = home.appendingPathComponent("projects/synthetic")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = dir.appendingPathComponent(session + ".jsonl")
        func transcript(_ prompt: String, offset: Int) -> Data {
            let start = "2027-01-15T08:00:" + String(format: "%02d", offset) + "Z"
            let end = "2027-01-15T08:00:" + String(format: "%02d", offset + 1) + "Z"
            return ClaudeActivityRecord.encode(["type": "user", "sessionId": session, "promptId": prompt, "uuid": "user-" + prompt,
                "timestamp": start, "message": ["content": "synthetic"]])! + Data([10]) +
                ClaudeActivityRecord.encode(["type": "system", "subtype": "stop_hook_summary", "sessionId": session,
                    "promptId": prompt, "timestamp": end, "preventedContinuation": false,
                    "hookErrors": [String](), "hookAdditionalContext": [String]()])! + Data([10])
        }
        try transcript(turn, offset: 0).write(to: file)
        var reader = ClaudeActivityReader()
        _ = reader.read(home: home, discover: true, now: now.addingTimeInterval(20))
        XCTAssertEqual(reader.fileReads, 1)
        XCTAssertEqual(reader.excludeSessionIDs([session]), [file]); XCTAssertEqual(reader.attachedTranscriptCount, 0)
        let excluded = reader.read(home: home, discover: false, excludingSessionIDs: [session], now: now.addingTimeInterval(20))
        XCTAssertTrue(excluded.records.isEmpty); XCTAssertFalse(excluded.watchURLs.contains(file)); XCTAssertEqual(reader.fileReads, 1)
        // The excluded file is replaced while no cursor watches it. Removing
        // the exclusion must baseline the replacement, not replay its ending.
        try transcript("replacement-prompt", offset: 2).write(to: file, options: .atomic)
        let attached = reader.read(home: home, discover: true, now: now.addingTimeInterval(20))
        XCTAssertEqual(reader.fileReads, 2); XCTAssertEqual(reader.attachedTranscriptCount, 1)
        var state = ClaudeActivityState(), inbox = CompletionInbox(), policy = AttentionPolicy()
        for row in attached.records { state.consume(row, now: now.addingTimeInterval(20)) }
        state.finalizeHistoricalBaseline(now: now.addingTimeInterval(20))
        let historical = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(historical.phase, .completed); XCTAssertTrue(historical.isHistoricalCompletion)
        inbox.observe(state.activities, at: now.addingTimeInterval(20), retention: 60)
        XCTAssertTrue(inbox.unreadActivities.isEmpty); XCTAssertTrue(policy.activityNotices(state.activities, at: now.addingTimeInterval(20)).isEmpty)
        let writer = try FileHandle(forWritingTo: file); try writer.seekToEnd()
        try writer.write(contentsOf: transcript("next-live-prompt", offset: 21)); try writer.close()
        let live = reader.read(home: home, discover: false, now: now.addingTimeInterval(23))
        for row in live.records { state.consume(row, now: now.addingTimeInterval(23)) }
        XCTAssertEqual(state.activities.first?.phase, .completed); XCTAssertFalse(state.activities.first?.isHistoricalCompletion ?? true)
        inbox.observe(state.activities, at: now.addingTimeInterval(23), retention: 60)
        XCTAssertEqual(inbox.unreadActivities.count, 1); XCTAssertEqual(policy.activityNotices(state.activities, at: now.addingTimeInterval(23)).count, 1)
    }
    func testIdleCursorSkipsFileReadsButFirstAppendAndAtomicReplacementStayObservable() throws {
        let home = fixtureHomeRoot.appendingPathComponent("pacer-claude-idle-reader-" + UUID().uuidString)
        let dir = home.appendingPathComponent("projects/synthetic")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = dir.appendingPathComponent(session + ".jsonl")
        func row(_ id: String) -> Data {
            ClaudeActivityRecord.encode(["type": "user", "sessionId": session, "promptId": id, "uuid": id,
                "timestamp": "2027-01-15T08:00:00Z", "origin": ["kind": "human"], "message": ["content": "synthetic"]])! + Data([10])
        }
        try row("initial").write(to: file)
        var reader = ClaudeActivityReader()
        _ = reader.read(home: home, discover: true, now: now)
        let baseline = reader.fileReads
        XCTAssertEqual(baseline, 1)
        for _ in 0..<10 {
            let idle = reader.read(home: home, discover: false, now: now)
            XCTAssertTrue(idle.caughtUp); XCTAssertTrue(idle.records.isEmpty)
        }
        XCTAssertEqual(reader.fileReads, baseline, "Unchanged EOF cursors must not reopen files")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd(); try handle.write(contentsOf: row("live")); try handle.close()
        let appended = reader.read(home: home, discover: false, now: now)
        XCTAssertEqual(reader.fileReads, baseline + 1)
        XCTAssertTrue(appended.records.contains { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["promptId"] as? String == "live" })
        try row("replaced").write(to: file, options: .atomic)
        let replaced = reader.read(home: home, discover: false, now: now)
        XCTAssertEqual(reader.fileReads, baseline + 2)
        XCTAssertTrue(replaced.records.contains { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["attaching"] as? Bool == true })
        try FileManager.default.removeItem(at: file)
        let removed = reader.read(home: home, discover: false, now: now)
        XCTAssertTrue(removed.records.contains { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["kind"] as? String == "unavailable" })
    }
    func testInitialPartialRecordAndNewAppendKeepSeparateHistoricalProvenance() throws {
        let home = fixtureHomeRoot.appendingPathComponent("pacer-claude-mixed-tail-" + UUID().uuidString)
        let dir = home.appendingPathComponent("projects/synthetic"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = dir.appendingPathComponent(session + ".jsonl")
        let historical = ClaudeActivityRecord.encode(["type": "user", "sessionId": session, "promptId": turn, "uuid": "old-user", "timestamp": "2027-01-15T08:00:00Z", "message": ["content": "synthetic"]])! + Data([10])
        let live = ClaudeActivityRecord.encode(["type": "user", "sessionId": session, "promptId": "new-prompt", "uuid": "new-user", "timestamp": "2027-01-15T08:00:01Z", "message": ["content": "synthetic"]])! + Data([10])
        let boundary = historical.count / 2; try historical.prefix(boundary).write(to: file)
        var reader = ClaudeActivityReader(); _ = reader.read(home: home, discover: true, now: now)
        let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd(); try handle.write(contentsOf: historical.dropFirst(boundary) + live); try handle.close()
        let mixed = reader.read(home: home, discover: false, now: now)
        let values = try mixed.records.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        XCTAssertTrue(values.contains { $0["attaching"] as? Bool == true && ($0["records"] as? [[String: Any]])?.contains { $0["promptId"] as? String == turn } == true })
        XCTAssertTrue(values.contains { $0["kind"] as? String == "prompt" && $0["promptId"] as? String == "new-prompt" && $0["attaching"] == nil })
    }
    func testNativeAndSshDrainLargeAttachmentAppendsWithoutLosingPromptOwnership() throws {
        let home = fixtureHomeRoot.appendingPathComponent("pacer-claude-burst-" + UUID().uuidString)
        let dir = home.appendingPathComponent("projects/synthetic")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = dir.appendingPathComponent(session + ".jsonl")
        let prompt = ClaudeActivityRecord.encode(["type": "user", "sessionId": session, "uuid": "user-1", "promptId": turn,
            "timestamp": "2027-01-15T08:00:00Z", "origin": ["kind": "human"], "message": ["content": "PRIVATE synthetic prompt"]])! + Data([10])
        try prompt.write(to: file)
        var reader = ClaudeActivityReader(), native = ClaudeActivityState()
        consume("prompt", state: &native, offset: 0)
        for row in reader.read(home: home, discover: true, now: now).records { native.consume(row, now: now) }
        let attachments: [[String: Any]] = [
            ["type": "attachment", "sessionId": session, "uuid": "attachment-1", "parentUuid": "user-1", "timestamp": "2027-01-15T08:00:01Z", "attachment": ["content": String(repeating: "PRIVATE", count: 24_000)]],
            ["type": "attachment", "sessionId": session, "uuid": "attachment-2", "parentUuid": "attachment-1", "timestamp": "2027-01-15T08:00:02Z", "attachment": ["content": String(repeating: "PRIVATE", count: 24_000)]],
            ["type": "assistant", "sessionId": session, "uuid": "answer-1", "parentUuid": "attachment-2", "timestamp": "2027-01-15T08:00:04Z", "requestId": "req-1", "message": ["id": "msg-1", "model": "claude-sonnet-4", "usage": ["output_tokens": 100], "stop_reason": "end_turn", "content": [["type": "text", "text": "PRIVATE response"]]]],
            ["type": "system", "subtype": "stop_hook_summary", "sessionId": session, "uuid": "stop-1", "parentUuid": "answer-1", "timestamp": "2027-01-15T08:00:05Z", "preventedContinuation": false, "hookErrors": [String](), "hookAdditionalContext": [String]()]]
        let burst = attachments.reduce(into: Data()) { bytes, row in bytes.append(ClaudeActivityRecord.encode(row)!); bytes.append(10) }
        XCTAssertGreaterThan(burst.count, 256 * 1024)
        let burstFile = home.appendingPathComponent("burst.jsonl"); try burst.write(to: burstFile)
        // The Python helper sees the same first prompt before the large append,
        // then drains it using the real Tailer rather than a parser-only fixture.
        let program = Data(ClaudeActivityProbe.script.utf8).base64EncodedString()
        let script = "__name__='fixture'\nimport base64,json,sys,pathlib\nexec(base64.b64decode('" + program + "').decode(),globals())\ntailer=Tailer(pathlib.Path(sys.argv[1]));tailer.discover();initial=tailer.read()\nwith open(sys.argv[2],'ab') as stream:stream.write(pathlib.Path(sys.argv[3]).read_bytes())\nchunks=[]\nfor _ in range(10):\n tailer.poll();chunks.append(tailer.read())\n if not tailer.dirty:break\ntailer.close();print(json.dumps({'initial':initial,'chunks':chunks},separators=(',',':')))\n"
        let child = Process(), output = Pipe()
        child.executableURL = PythonFixture.executable; child.arguments = ["-c", script, home.path, file.path, burstFile.path]
        child.standardInput = FileHandle.nullDevice; child.standardOutput = output; child.standardError = FileHandle.nullDevice
        let pythonFixture = try PythonFixture.prepare(child); defer { pythonFixture.remove() }; try child.run(); let bytes = output.fileHandleForReading.readDataToEndOfFile(); child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        let projected = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let chunks = try XCTUnwrap(projected["chunks"] as? [[[String: Any]]]); XCTAssertGreaterThan(chunks.count, 1)
        var remote = ClaudeActivityState(sourceID: "synthetic", sourceName: "Synthetic SSH")
        consume("prompt", state: &remote, offset: 0)
        for rows in [projected["initial"] as? [[String: Any]] ?? []] + chunks {
            remote.consume(ClaudeActivityRecord.encode(["kind": "claudeBatch", "records": rows])!, now: now.addingTimeInterval(10))
        }
        var reads = 0, caughtUp = false, nativeRows: [Data] = []
        while !caughtUp && reads < 10 {
            let result = reader.read(home: home, discover: false, now: now.addingTimeInterval(10))
            nativeRows += result.records; for row in result.records { native.consume(row, now: now.addingTimeInterval(10)) }
            reads += 1; caughtUp = result.caughtUp
        }
        XCTAssertTrue(caughtUp); XCTAssertGreaterThan(reads, 1)
        XCTAssertFalse((nativeRows.compactMap { String(data: $0, encoding: .utf8) }.joined() + String(decoding: bytes, as: UTF8.self)).contains("PRIVATE"))
        for value in [try XCTUnwrap(native.activities.first), try XCTUnwrap(remote.activities.first)] {
            XCTAssertEqual(value.phase, .completed); XCTAssertEqual(value.turnID, turn)
            XCTAssertEqual(value.modelName, "claude-sonnet-4")
            XCTAssertEqual(value.responsePerformance?.tokensPerSecond, 25); XCTAssertNil(value.firstTokenLatency)
        }
    }
    /// A Stop hook that only fails (a removed plugin's script) still ends the turn;
    /// one that blocks keeps it open, in the native reader and the SSH collector alike.
    func testAStopHookThatOnlyFailsEndsTheTurnForBothCollectors() throws {
        for (error, ends) in [("hook_non_blocking_error", true), ("hook_blocking_error", false)] {
            let home = fixtureHomeRoot.appendingPathComponent("pacer-claude-stop-error-" + UUID().uuidString)
            let dir = home.appendingPathComponent("projects/synthetic")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: home) }
            let file = dir.appendingPathComponent(session + ".jsonl")
            try (ClaudeActivityRecord.encode(["type": "user", "sessionId": session, "uuid": "user-1", "promptId": turn,
                "timestamp": "2027-01-15T08:00:00Z", "origin": ["kind": "human"], "message": ["content": "PRIVATE synthetic prompt"]])! + Data([10])).write(to: file)
            let ending: [[String: Any]] = [
                ["type": "assistant", "sessionId": session, "uuid": "answer-1", "parentUuid": "user-1", "timestamp": "2027-01-15T08:00:04Z", "requestId": "req-1",
                 "message": ["id": "msg-1", "model": "claude-sonnet-4", "usage": ["output_tokens": 100], "stop_reason": "end_turn", "content": [["type": "text", "text": "PRIVATE response"]]]],
                ["type": "attachment", "sessionId": session, "uuid": "hook-1", "parentUuid": "answer-1", "timestamp": "2027-01-15T08:00:05Z",
                 "attachment": ["type": error, "hookEvent": "Stop", "hookName": "Stop", "toolUseID": "stop-use-1", "stderr": "PRIVATE hook output"]],
                ["type": "system", "subtype": "stop_hook_summary", "sessionId": session, "uuid": "stop-1", "parentUuid": "hook-1", "toolUseID": "stop-use-1",
                 "timestamp": "2027-01-15T08:00:06Z", "preventedContinuation": false, "hookErrors": ["PRIVATE hook error"], "hookAdditionalContext": [String]()]]
            let appended = ending.reduce(into: Data()) { bytes, row in bytes.append(ClaudeActivityRecord.encode(row)!); bytes.append(10) }
            let appendFile = home.appendingPathComponent("append.jsonl"); try appended.write(to: appendFile)

            var reader = ClaudeActivityReader(), native = ClaudeActivityState()
            for row in reader.read(home: home, discover: true, now: now).records { native.consume(row, now: now) }
            let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd(); try handle.write(contentsOf: appended); try handle.close()
            var nativeRows: [Data] = []
            for _ in 0..<4 {
                let result = reader.read(home: home, discover: false, now: now.addingTimeInterval(10))
                nativeRows += result.records; for row in result.records { native.consume(row, now: now.addingTimeInterval(10)) }
                if result.caughtUp { break }
            }

            let program = Data(ClaudeActivityProbe.script.utf8).base64EncodedString()
            let script = """
            import base64,json,sys,pathlib
            __name__='fixture'
            exec(base64.b64decode('\(program)').decode(),globals())
            path=pathlib.Path(sys.argv[2])
            prompt=path.read_bytes()
            ending=pathlib.Path(sys.argv[3]).read_bytes()
            tailer=Tailer(pathlib.Path(sys.argv[1]))
            tailer.discover()
            initial=tailer.read()
            def drain():
                chunks=[]
                for _ in range(4):
                    tailer.poll()
                    chunks.append(tailer.read())
                    if not tailer.dirty: break
                return chunks
            with path.open('ab') as stream: stream.write(ending)
            chunks=drain()
            path.write_bytes(prompt)
            drain()
            summary=json.loads(ending.splitlines()[-1])
            summary['parentUuid']='user-1'
            with path.open('ab') as stream: stream.write(json.dumps(summary).encode()+bytes([10]))
            replay=drain()
            tailer.close()
            print(json.dumps({'initial':initial,'chunks':chunks,'replay':[row['kind'] for batch in replay for row in batch]}))
            """
            try FileManager.default.removeItem(at: file)
            try (ClaudeActivityRecord.encode(["type": "user", "sessionId": session, "uuid": "user-1", "promptId": turn,
                "timestamp": "2027-01-15T08:00:00Z", "origin": ["kind": "human"], "message": ["content": "PRIVATE synthetic prompt"]])! + Data([10])).write(to: file)
            let child = Process(), output = Pipe()
            child.executableURL = PythonFixture.executable; child.arguments = ["-c", script, home.path, file.path, appendFile.path]
            child.standardInput = FileHandle.nullDevice; child.standardOutput = output; child.standardError = FileHandle.nullDevice
            let pythonFixture = try PythonFixture.prepare(child); defer { pythonFixture.remove() }
            try child.run(); let bytes = output.fileHandleForReading.readDataToEndOfFile(); child.waitUntilExit()
            XCTAssertEqual(child.terminationStatus, 0)
            let projected = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let replay = try XCTUnwrap(projected["replay"] as? [String])
            XCTAssertFalse(replay.contains("stopVerified"), "Truncation removed the only attachment explaining this summary")
            var remote = ClaudeActivityState(sourceID: "synthetic", sourceName: "Synthetic SSH")
            for rows in [projected["initial"] as? [[String: Any]] ?? []] + (projected["chunks"] as? [[[String: Any]]] ?? []) {
                remote.consume(ClaudeActivityRecord.encode(["kind": "claudeBatch", "records": rows])!, now: now.addingTimeInterval(10))
            }

            XCTAssertFalse((nativeRows.compactMap { String(data: $0, encoding: .utf8) }.joined() + String(decoding: bytes, as: UTF8.self)).contains("PRIVATE"))
            for (name, value) in [("native", try XCTUnwrap(native.activities.first)), ("ssh", try XCTUnwrap(remote.activities.first))] {
                XCTAssertEqual(value.turnID, turn, name + " " + error)
                if ends { XCTAssertEqual(value.phase, .completed, name + " " + error) }
                else { XCTAssertNotEqual(value.phase, .completed, name + " " + error + " blocks the stop, so Claude goes on") }
            }
        }
    }

    func testLongLinesKeepTheReplyAfterThemUpToTheLimitForBothCollectors() throws {
        // A screenshot takes more than 1 MiB on one line, and the next reply names
        // that line as its parent. Over the limit, one size finishes just above it
        // and the other crosses it before its newline arrives; both lose real bytes.
        let limit = ClaudeActivityReader.maximumLiveBacklog
        for (length, dropped) in [(1_400_000, false), (limit + 1_000, true), (limit + 400_000, true)] {
            let root = fixtureHomeRoot.appendingPathComponent("pacer-claude-long-line-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let homes = ["local", "ssh"].map(root.appendingPathComponent), home = homes[0]
            let files = homes.map { $0.appendingPathComponent("projects/synthetic/\(session).jsonl") }
            let prompt = ClaudeActivityRecord.encode(["type": "user", "sessionId": session, "uuid": "user-1", "promptId": turn,
                "timestamp": "2027-01-15T08:00:00Z", "origin": ["kind": "human"], "message": ["content": "synthetic"]])! + Data([10])
            for file in files {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try prompt.write(to: file)
            }
            var reader = ClaudeActivityReader(), native = ClaudeActivityState()
            consume("prompt", state: &native, offset: 0)
            for row in reader.read(home: home, discover: true, now: now).records { native.consume(row, now: now) }
            // Only a dropped line's successors need to name their own prompt.
            let owner = dropped ? ["promptId": turn] : [:]
            let additions: [[String: Any]] = [
                ["type": "attachment", "sessionId": session, "uuid": "oversize", "parentUuid": "user-1", "timestamp": "2027-01-15T08:00:01Z", "attachment": ["content": "PRIVATE" + String(repeating: "X", count: length)]],
                ["type": "assistant", "sessionId": session, "uuid": "answer-1", "parentUuid": "oversize", "timestamp": "2027-01-15T08:00:04Z", "requestId": "req-1", "message": ["id": "msg-1", "usage": ["output_tokens": 100], "content": [["type": "text", "text": "PRIVATE response"]]]].merging(owner) { $1 },
                ["type": "system", "subtype": "stop_hook_summary", "sessionId": session, "parentUuid": "answer-1", "timestamp": "2027-01-15T08:00:05Z", "preventedContinuation": false, "hookErrors": [String](), "hookAdditionalContext": [String]()].merging(owner) { $1 }]
            let burst = additions.reduce(into: Data()) { bytes, row in bytes.append(ClaudeActivityRecord.encode(row)!); bytes.append(10) }
            let burstFile = root.appendingPathComponent("burst.jsonl"); try burst.write(to: burstFile)
            let program = Data(ClaudeActivityProbe.script.utf8).base64EncodedString()
            let script = "__name__='fixture'\nimport base64,json,sys,pathlib\nexec(base64.b64decode('" + program + "').decode(),globals())\ntailer=Tailer(pathlib.Path(sys.argv[1]));tailer.discover();tailer.read()\ndata=pathlib.Path(sys.argv[3]).read_bytes();rows=[]\nfor part in (data[:1<<22],data[1<<22:]):\n with open(sys.argv[2],'ab') as stream:stream.write(part)\n for _ in range(80):\n  tailer.poll();rows.extend(tailer.read())\n  if not tailer.dirty:break\ntailer.close();print(json.dumps(rows,separators=(',',':')))\n"
            let child = Process(), output = Pipe()
            child.executableURL = PythonFixture.executable; child.arguments = ["-c", script, homes[1].path, files[1].path, burstFile.path]
            child.standardInput = FileHandle.nullDevice; child.standardOutput = output; child.standardError = FileHandle.nullDevice
            let pythonFixture = try PythonFixture.prepare(child); defer { pythonFixture.remove() }; try child.run(); let bytes = output.fileHandleForReading.readDataToEndOfFile(); child.waitUntilExit()
            XCTAssertEqual(child.terminationStatus, 0)
            let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [[String: Any]])
            var remote = ClaudeActivityState(sourceID: "synthetic", sourceName: "Synthetic SSH")
            consume("prompt", state: &remote, offset: 0)
            remote.consume(ClaudeActivityRecord.encode(["kind": "claudeBatch", "records": rows])!, now: now.addingTimeInterval(10))
            var local: [[String: Any]] = []
            let stream = try FileHandle(forWritingTo: files[0]); defer { try? stream.close() }
            try stream.seekToEnd()
            for part in [burst.prefix(1 << 22), burst.dropFirst(1 << 22)] {
                try stream.write(contentsOf: part)
                var caughtUp = false
                for _ in 0..<80 where !caughtUp {
                    let result = reader.read(home: home, discover: false, now: now.addingTimeInterval(10))
                    for row in result.records {
                        local.append(try XCTUnwrap(JSONSerialization.jsonObject(with: row) as? [String: Any]))
                        native.consume(row, now: now.addingTimeInterval(10))
                    }
                    caughtUp = result.caughtUp
                }
                XCTAssertTrue(caughtUp)
            }
            for (collector, rows) in [("local", local), ("ssh", rows)] {
                XCTAssertEqual(rows.contains { $0["kind"] as? String == "discontinuity" }, dropped, "\(collector) \(length)")
                XCTAssertTrue(rows.contains { $0["kind"] as? String == "modelBlock" && $0["promptId"] as? String == turn }, "\(collector) \(length)")
            }
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE"))
            for value in [try XCTUnwrap(native.activities.first), try XCTUnwrap(remote.activities.first)] {
                XCTAssertEqual(value.phase, .completed); XCTAssertEqual(value.turnID, turn)
                if dropped { XCTAssertNil(value.responsePerformance); XCTAssertNil(value.firstTokenLatency) }
            }
        }
    }
    func testNativeAndSshProjectionAgreeForListContentWithoutPrivateText() throws {
        let fixtures: [[String: Any]] = [
            ["type": "user", "sessionId": session, "promptId": turn, "uuid": "user-1", "timestamp": "2027-01-15T08:00:00Z", "entrypoint": "sdk-ts", "origin": ["kind": "human"], "message": ["role": "user", "content": [["type": "text", "text": "PRIVATE prompt"]]]],
            ["type": "assistant", "sessionId": session, "uuid": "answer-1", "timestamp": "2027-01-15T08:00:01Z", "entrypoint": "cli", "requestId": "req-1", "message": ["id": "msg-1", "role": "assistant", "model": "claude-sonnet-4", "stop_reason": "end_turn", "usage": ["output_tokens": 100], "content": [["type": "thinking", "thinking": "PRIVATE reasoning"], ["type": "text", "text": "PRIVATE response"], ["type": "tool_use", "id": "tool-1", "name": "AskUserQuestion", "input": ["question": "PRIVATE question"]]]]],
            ["type": "user", "sessionId": session, "promptId": turn, "uuid": "result-1", "timestamp": "2027-01-15T08:00:02Z", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "tool-1", "content": "PRIVATE output"]]]],
            ["type": "user", "sessionId": session, "promptId": turn, "uuid": "result-2", "timestamp": "2027-01-15T08:00:03Z", "mcpMeta": ["_meta": ["claude/endTurn": true]], "toolUseResult": [["type": "text", "text": "PRIVATE box"]], "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "tool-2", "content": "PRIVATE recap"]]]]
        ]
        let (expected, actual, bytes) = try nativeAndSshRows(fixtures)
        XCTAssertTrue(NSArray(array: actual).isEqual(to: expected))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE"))
        XCTAssertTrue(actual.contains { $0["kind"] as? String == "modelBlock" })
        XCTAssertTrue(actual.contains { $0["kind"] as? String == "toolEnd" })
        XCTAssertEqual(actual.filter { $0["kind"] as? String == "stopVerified" }.compactMap { $0["awaitsReply"] as? Bool }, [true])
        XCTAssertEqual(actual.compactMap { $0["embedded"] as? Bool }, [true, false])
    }
    /// Projects the same transcript lines with the native reader and the SSH helper.
    private func nativeAndSshRows(_ fixtures: [[String: Any]]) throws -> ([[String: Any]], [[String: Any]], Data) {
        let native = fixtures.flatMap { fixture in ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(fixture)!, sessionID: session, promptID: turn) }
        let expected = try native.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        let fixtureData = try JSONSerialization.data(withJSONObject: fixtures)
        let program = Data(ClaudeActivityProbe.script.utf8).base64EncodedString()
        let script = "import base64,json,sys\nexec(base64.b64decode('" + program + "').decode(),globals())\nrows=[]\nfor value in json.loads(base64.b64decode(sys.argv[1])):\n rows.extend(transcript(json.dumps(value).encode(),sys.argv[2],None,sys.argv[3]))\nprint(json.dumps(rows,separators=(',',':')))\n"
        // Set a library name before evaluating so no helper listener starts.
        let child = Process(), output = Pipe()
        child.executableURL = PythonFixture.executable
        child.arguments = ["-c", "__name__='fixture'\n" + script, fixtureData.base64EncodedString(), session, turn]
        child.standardInput = FileHandle.nullDevice; child.standardOutput = output; child.standardError = FileHandle.nullDevice
        let pythonFixture = try PythonFixture.prepare(child); defer { pythonFixture.remove() }; try child.run(); let bytes = output.fileHandleForReading.readDataToEndOfFile(); child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        return (expected, try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [[String: Any]]), bytes)
    }
    func testNativeAndSshForwardOnlyMainContextCountsAndPostBoundaryTokens() throws {
        let assistant: [String: Any] = ["type": "assistant", "timestamp": "2027-01-15T08:00:00Z",
            "message": ["model": "claude-sonnet-4", "usage": ["input_tokens": 5, "cache_read_input_tokens": 9,
                "cache_creation_input_tokens": 20, "output_tokens": 40]]]
        let boundary: [String: Any] = ["type": "system", "subtype": "compact_boundary", "timestamp": "2027-01-15T08:00:01Z",
            "compactMetadata": ["preTokens": 74, "postTokens": 12, "summary": "synthetic-sentinel"]]
        let (local, remote, bytes) = try nativeAndSshRows([assistant, assistant.merging(["isSidechain": true]) { _, new in new }, boundary])
        XCTAssertTrue(NSArray(array: remote).isEqual(to: local))
        XCTAssertEqual(remote.compactMap { $0["contextUsed"] as? Int }, [74, 12])
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("synthetic-sentinel"))
    }

    func testTranscriptModelAndEffortSkipSyntheticRecordsInBothReaders() throws {
        func answer(_ id: String, at second: Int, model: String, effort: [String: Any]) -> [String: Any] {
            ["type": "assistant", "sessionId": session, "promptId": turn, "uuid": id, "timestamp": "2027-01-15T08:00:0\(second)Z",
             "message": ["id": "msg-" + id, "role": "assistant", "model": model, "content": [["type": "text", "text": "PRIVATE"]]]].merging(effort) { old, _ in old }
        }
        let fixtures = [answer("a", at: 1, model: "claude-opus-5-5", effort: ["perTurnEffort": "xhigh", "effort": "high"]),
                        answer("b", at: 2, model: "<synthetic>", effort: ["effort": "low"]),
                        answer("c", at: 3, model: "claude-opus-5-5", effort: [:])]
        let (expected, actual, bytes) = try nativeAndSshRows(fixtures)
        XCTAssertTrue(NSArray(array: actual).isEqual(to: expected))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE"))
        let metadata = actual.filter { $0["kind"] as? String == "metadata" }
        XCTAssertEqual(metadata.compactMap { $0["model"] as? String }, ["claude-opus-5-5", "claude-opus-5-5"])
        XCTAssertEqual(metadata.compactMap { $0["effort"] as? String }, ["xhigh"], "The turn's own effort wins over the session default")
        var state = ClaudeActivityState()
        for row in expected { state.consume(try JSONSerialization.data(withJSONObject: row), now: now.addingTimeInterval(10)) }
        let value = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(value.modelName, "claude-opus-5-5")
        XCTAssertEqual(value.reasoningEffort, "xhigh", "Older records without an effort keep the same model's known effort")
    }
    func testOnlyAgentSDKEntrypointsMarkASessionAsEmbedded() throws {
        func launch(_ entrypoints: [String?]) throws -> Bool {
            var state = ClaudeActivityState()
            for (index, entrypoint) in entrypoints.enumerated() {
                var raw: [String: Any] = ["type": "user", "sessionId": session, "promptId": turn, "uuid": "user-\(index)",
                    "timestamp": "2027-01-15T08:00:0\(index)Z", "origin": ["kind": "human"], "message": ["role": "user", "content": "PRIVATE prompt"]]
                if let entrypoint { raw["entrypoint"] = entrypoint }
                let rows = ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(raw)!, sessionID: session)
                // Only the yes/no leaves the transcript, never the launcher's name.
                XCTAssertFalse(rows.compactMap { String(data: $0, encoding: .utf8) }.joined().contains("sdk-"))
                for row in rows { state.consume(row, now: now.addingTimeInterval(10)) }
            }
            return try XCTUnwrap(state.activities.first).launchedByEmbeddingApp
        }
        XCTAssertTrue(try launch(["sdk-ts"])); XCTAssertTrue(try launch(["sdk-py"])); XCTAssertTrue(try launch(["sdk-cli"]))
        XCTAssertFalse(try launch(["cli"])); XCTAssertFalse(try launch(["claude-desktop"])); XCTAssertFalse(try launch(["claude-vscode"]))
        XCTAssertFalse(try launch([nil]))
        XCTAssertTrue(try launch(["sdk-ts", nil]), "A record without a launcher keeps the known one")
        XCTAssertFalse(try launch(["sdk-ts", "cli"]), "Resuming in a terminal shows the session again")
    }
}

extension ClaudeActivityTests {

    /// macOS asks its automounter about anything below /home, where servers keep projects.
    func testRecordsOfARemoteFolderAreNotLookedUpOnDisk() throws {
        let fields = try XCTUnwrap(ClaudeTranscriptFields(JSONSerialization.data(withJSONObject: [
            "sessionId": "11111111-1111-4111-8111-111111111111", "timestamp": "2027-01-15T08:00:01Z", "type": "user",
            "cwd": "/home/nobody/website", "message": ["role": "user", "content": "PRIVATE"]
        ] as [String: Any])))
        let start = ContinuousClock.now
        for _ in 0..<500 {
            let rows = ClaudeActivityRecord.transcriptRows(fields, sessionID: "11111111-1111-4111-8111-111111111111", history: false)
            XCTAssertEqual(rows.compactMap { $0["project"] as? String }.first, "website")
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1.5))
    }

    func testHistoryProjectionParityOwnershipAndWireBudget() throws {
        let message: [String: Any] = ["id": "m", "model": "claude-haiku-5-5", "role": "assistant",
            "usage": ["input_tokens": 11, "output_tokens": 31, "cache_read_input_tokens": 20,
                      "cache_creation_input_tokens": 60, "speed": "fast",
                      "cache_creation": ["ephemeral_5m_input_tokens": 50, "ephemeral_1h_input_tokens": 10]],
            "content": [["type": "text", "text": "PRIVATE reply"], ["type": "thinking", "thinking": "PRIVATE reasoning"],
                        ["type": "tool_use", "id": "cmd", "name": "Bash", "input": ["run_in_background": true, "command": "PRIVATE command"]],
                        ["type": "tool_use", "id": "ask", "name": "AskUserQuestion", "input": ["question": "PRIVATE question"]]]]
        let fixture: [String: Any] = ["sessionId": session, "promptId": turn, "timestamp": "2027-01-15T08:00:01Z",
                                      "type": "assistant", "sessionTitle": "Live Title", "requestId": "r", "message": message]
        let source = try XCTUnwrap(ClaudeTranscriptFields(JSONSerialization.data(withJSONObject: fixture)))
        let local = ClaudeActivityRecord.transcriptRows(source, sessionID: session, history: true)
        let body = #"""
        import base64,json,sys,ast
        __name__='fixture'
        program=base64.b64decode(sys.argv[1]).decode()
        ast.parse(program,feature_version=(3,6));exec(program)
        v=json.loads(base64.b64decode(sys.argv[2]));s=v['sessionId']
        def project(value,owner=s,parent=None):return transcript_record(value,owner,parent,history=True)
        def extra(rows):return any(any(k in row for k in HISTORY_FIELDS) for row in rows)
        on=project(v);off=transcript_record(v,s)
        assert not extra(off)
        assert [dict((k,val) for k,val in r.items() if k not in HISTORY_FIELDS) for r in on]==off
        copied=dict(v,isSidechain=True)
        unowned=dict(v);del unowned['promptId']
        for rows in [project(copied),project(dict(v,agentId='other')),project(unowned),project(v,'other'),
                     project(copied,'child',s),project(dict(copied,agentId='other'),'child',s)]:
            assert not extra(rows)
        child=project(dict(copied,agentId='agent-child'),'child',s)
        assert [r.get('agentId') for r in child if 'historyModel' in r or 'historyTool' in r]==['child']*3
        deferred=transcript_record(unowned,s,prompt=PENDING_OWNER,history=True)
        assert extra(deferred) and not extra(unowned_rows(deferred))
        hook=dict(on[-1],origin='hook',input='PRIVATE',speed='fast',historyModel='PRIVATE',write=99)
        assert not extra(sanitized(json.dumps(hook)))
        for field in (True,1.25,-1,10**12+1):
            bad=dict(v['message']['usage'],input_tokens=field)
            assert not any('historyModel' in r for r in project(dict(v,message=dict(v['message'],usage=bad))))
        badtool=dict(v['message']['content'][-1],name='/PRIVATE path')
        assert not any('historyTool' in r for r in project(dict(v,message=dict(v['message'],content=[badtool]))))
        def sizes(enabled):
            rows=[]
            for i in range(128):
                sample=dict(v,requestId='request-%03d'%i,cwd='/PRIVATE/project',message=dict(v['message'],id='message-%03d'%i,stop_reason='tool_use'))
                rows.extend(dict(r,historical=False) for r in transcript_record(sample,s,history=enabled))
            frames=list(batch_frames(rows,True))
            return [sum(len(f)+1 for f in frames),max(len(f)+1 for f in frames)]
        stress=[dict(on[0],title='😀'*240,project='測'*240) for i in range(1025)]
        frames=list(batch_frames(stress,True));decoded=[json.loads(f) for f in frames]
        assert [r for f in decoded for r in f['records']]==stress
        assert all(len(f['records'])<=512 for f in decoded)
        assert [f['baselineFinal'] for f in decoded]==[False]*(len(frames)-1)+[True]
        print(json.dumps(dict(on=on,sizes=sizes(False)+sizes(True)+[max(len(f)+1 for f in frames)])))
        """#
        let child = Process(), output = Pipe()
        child.arguments = ["-c", body, Data(ClaudeActivityProbe.script.utf8).base64EncodedString(),
                           try JSONSerialization.data(withJSONObject: fixture).base64EncodedString()]
        child.standardOutput = output
        let temporary = try PythonFixture.prepare(child)
        defer { temporary.remove() }
        try child.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE"))
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let remote = try XCTUnwrap(result["on"] as? [[String: Any]])
        XCTAssertTrue(NSArray(array: remote).isEqual(to: local))
        let sizes = try XCTUnwrap(result["sizes"] as? [Int])
        print("CLAUDE WIRE 128 requests live bytes/peak, recorded bytes/peak, stress peak", sizes)
        XCTAssertLessThanOrEqual(sizes.max() ?? .max, 1 << 20)
        var state = ClaudeActivityState(sourceID: "fixture", sourceName: "Synthetic")
        state.beginRemoteHistory(since: now.historyMS)
        let prompt: [String: Any] = ["kind": "prompt", "origin": "transcript", "sessionId": session, "promptId": turn, "at": now.timeIntervalSince1970]
        state.consume(try JSONSerialization.data(withJSONObject: ["kind": "claudeBatch", "records": [prompt] + remote]), now: now)
        XCTAssertEqual(state.activities.first?.title, "Live Title")
        XCTAssertEqual(state.activities.first?.modelName, "claude-haiku-5-5")
        XCTAssertEqual(state.attention.first?.kind, .input)
        XCTAssertEqual(state.activities.first?.phase, .waitingForInput)
    }

    func testRemoteHistoryRejectsCopiedAndMalformedFactsEvenWhenLiveMeterSettles() throws {
        var state = ClaudeActivityState(sourceID: "fixture", sourceName: "SENTINEL")
        state.beginRemoteHistory(since: now.historyMS)
        consume("prompt", state: &state, offset: 0)
        let usage: [String: Any] = ["origin": "transcript", "messageId": "msg", "outputTokens": 12, "toolIds": [],
            "historyModel": "claude-haiku-5-5", "input": 1, "read": 2, "write": 3, "terminal": true]
        let invalid: [[String: Any]] = [["input": true], ["write5m": -1], ["write1h": 4], ["outputTokens": 1.25],
            ["historyModel": "/SENTINEL"], ["agentId": "other"], ["parentId": "foreign"], ["isSidechain": true],
            ["promptId": "old"], ["unownedTurn": true], ["origin": "hook"], ["promptId": NSNull()]]
        for (index, fields) in invalid.enumerated() {
            var block = usage.merging(fields) { _, new in new }
            block["requestId"] = "r\(index)"
            consume("modelBlock", state: &state, offset: Double(index + 1), extra: block)
        }
        consume("toolStart", state: &state, offset: 14, extra: ["origin": "transcript", "itemId": "c", "historyTool": "Bash", "isBackground": 1])
        consume("toolEnd", state: &state, offset: 15, extra: ["origin": "transcript", "itemId": "c"])
        state.releaseCompletedRequests(now: now.addingTimeInterval(16))
        consume("stopVerified", state: &state, offset: 17, extra: ["origin": "transcript"])
        let batch = try XCTUnwrap(state.history)
        XCTAssertFalse(batch.rows.isEmpty)
        for row in batch.rows {
            XCTAssertNil(row.project)
            guard case .state = row.fact else { return XCTFail("Ineligible block supplied a History fact") }
        }
    }
}
