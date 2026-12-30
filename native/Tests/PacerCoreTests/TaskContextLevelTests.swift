import XCTest
@testable import PacerCore

final class TaskContextLevelTests: XCTestCase {
    private let session = "00000000-0000-4000-8000-000000000015"
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    func testCodexRecomputedCountSurvivesCompactionCompletionAndTurnEnding() {
        var task = SessionActivity(id: session, sessionID: session)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func consume(_ type: String, _ payload: [String: Any], atMS offset: Int) {
            let timestamp = formatter.string(from: epoch.addingTimeInterval(Double(offset) / 1000))
            task.consume(["type": type, "timestamp": timestamp, "payload": payload])
        }
        func tokenCount(_ used: Int, atMS offset: Int) {
            consume("event_msg", ["type": "token_count", "info": ["last_token_usage": ["total_tokens": used],
                "total_token_usage": ["total_tokens": 200_000], "model_context_window": 112_000]], atMS: offset)
        }

        consume("event_msg", ["type": "task_started", "turn_id": "turn"], atMS: -202_000)
        tokenCount(76_000, atMS: -201_215)
        XCTAssertEqual(task.contextLevel?.usedTokens, 76_000)
        consume("token_usage_record", ["response_id": "response", "thread_id": session, "turn_id": "turn",
            "usage": ["output_tokens": 24]], atMS: -4)
        consume("compacted", [:], atMS: 0)
        XCTAssertNil(task.contextLevel)
        consume("world_state", [:], atMS: 0)
        consume("turn_context", ["turn_id": "turn"], atMS: 0)
        consume("event_msg", ["type": "thread_settings_applied", "thread_id": session, "turn_id": "turn"], atMS: 0)
        tokenCount(32_000, atMS: 2)
        let recomputed = task.contextLevel
        XCTAssertEqual(recomputed?.fraction, 0.20)
        let epochMS = Int(epoch.timeIntervalSince1970) * 1000
        consume("event_msg", ["type": "item_completed", "thread_id": session, "turn_id": "turn",
            "item": ["id": "item", "type": "ContextCompaction"], "started_at_ms": epochMS - 201_212,
            "completed_at_ms": epochMS + 2], atMS: 3)
        XCTAssertEqual(task.phase, .running)
        XCTAssertEqual(task.contextLevel, recomputed)
        consume("response_item", ["type": "custom_tool_call"], atMS: 9_794)
        consume("event_msg", ["type": "task_complete", "turn_id": "turn"], atMS: 9_795)
        XCTAssertEqual(task.phase, .completed)
        XCTAssertEqual(task.contextLevel, recomputed)
    }

    func testWindowValidationAndCodexComplementOfRoundedRemaining() {
        func fraction(_ used: Int, _ capacity: Int) -> Double? {
            TaskContextLevel(used: used, capacity: capacity, at: epoch, codex: true)?.fraction
        }
        XCTAssertNil(fraction(-1, 12_001))
        XCTAssertNil(fraction(1, 0))
        XCTAssertEqual(fraction(0, 12_000), 1)
        XCTAssertEqual(fraction(11_999, 12_200), 0)
        XCTAssertEqual(fraction(12_101, 12_200), 0.50)
        XCTAssertEqual(fraction(13_000, 12_200), 1)
        XCTAssertEqual(TaskContextLevel(used: 105, capacity: 100, at: epoch)?.fraction, 1)
        for invalid: Any in [true, 0.3, 2.0, "100", -1] { XCTAssertNil(TaskContextLevel.count(invalid)) }
    }

    func testClaudeCapacityByFamilyAndSessionSetting() {
        for model in ["claude-fable-5", "claude-opus-4-7", "claude-opus-5-1", "claude-sonnet-5",
                      "claude-haiku-5-5", "claude-haiku-6", "sonnet[1m]"] {
            XCTAssertEqual(TaskContextLevel.claudeCapacity(model: model, extended: false), 1_000_000, model)
        }
        for model in ["claude-sonnet-4-6", "claude-opus-4-6-20260101", "claude-haiku-5-4", "unknown"] {
            XCTAssertEqual(TaskContextLevel.claudeCapacity(model: model, extended: false), 200_000, model)
        }
    }

    func testClaudeCompactWindowFollowsEnvironmentThenModelThenDefaultSettings() throws {
        let opus = "claude-opus-5-5"
        XCTAssertEqual(ClaudeCompactWindow().window(model: opus, limit: 1_000_000), 400_000)
        XCTAssertEqual(ClaudeCompactWindow().window(model: "claude-sonnet-4-6", limit: 200_000), 200_000)
        let settings = try XCTUnwrap(ClaudeCompactWindow(["default": 300_000, "models": [opus: 250_000, "claude-sonnet-5": "auto",
            "claude-haiku-5-5": 99_999, "claude-fable-5": "200k"]]))
        for spelling in [opus, "claude-opus-5-5-20261101", "claude-opus-5-5[1m]", "us.anthropic.claude-opus-5-5-v1:0",
                         "anthropic.claude-opus-5-5-20261101-v2", "claude-opus-5-5@20261101"] {
            XCTAssertEqual(settings.window(model: spelling, limit: 1_000_000), 250_000, spelling)
        }
        XCTAssertEqual(settings.window(model: "claude-sonnet-5", limit: 1_000_000), 400_000, "A model on auto ignores the default")
        XCTAssertEqual(settings.window(model: "claude-haiku-5-5", limit: 1_000_000), 300_000, "Invalid sizes are ignored")
        XCTAssertEqual(settings.window(model: "claude-sonnet-4-6", limit: 200_000), 200_000, "Never above the model window")
        var env = settings; env.env = 350_000
        XCTAssertEqual(env.window(model: opus, limit: 1_000_000), 350_000)
        XCTAssertNil(try XCTUnwrap(ClaudeCompactWindow(["off": true, "env": 350_000])).window(model: opus, limit: 1_000_000))
        XCTAssertNil(ClaudeCompactWindow("off"))
        XCTAssertEqual(ClaudeCompactWindow(["env": true, "default": 50_000, "no1m": true, "pct": true]),
                       ClaudeCompactWindow(off: false, no1M: true, lowered: true))
    }

    func testClaudeRingFillsTowardTheAutoCompactWindow() throws {
        var state = ClaudeActivityState()
        let opus = "claude-opus-5-5"
        func window(_ descriptor: [String: Any], _ seconds: Int) {
            let row: [String: Any] = ["kind": "metadata", "origin": "hook", "sessionId": session, "promptId": "turn",
                "compactWindow": descriptor, "at": epoch.addingTimeInterval(Double(seconds)).timeIntervalSince1970]
            state.consume(ClaudeActivityRecord.encode(row)!, now: epoch.addingTimeInterval(1_000))
        }
        func transcript(_ raw: [String: Any], _ seconds: Int) {
            var row = raw
            row["timestamp"] = ISO8601DateFormatter().string(from: epoch.addingTimeInterval(Double(seconds)))
            row["sessionId"] = session
            for data in ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(row)!, sessionID: session) {
                state.consume(data, now: epoch.addingTimeInterval(1_000))
            }
        }
        func usage(_ used: Int, _ seconds: Int, model: String = opus) {
            transcript(["type": "assistant", "message": ["role": "assistant", "model": model,
                "usage": ["input_tokens": used, "output_tokens": 0]]], seconds)
        }
        func compacted(_ before: Int, _ seconds: Int, trigger: String = "auto", precomputed: Bool = false) {
            var counts: [String: Any] = ["trigger": trigger, "preTokens": before, "postTokens": 20_000]
            if precomputed { counts["precomputed"] = true }
            transcript(["type": "system", "subtype": "compact_boundary", "compactMetadata": counts], seconds)
        }
        func capacity() -> Int? { state.activities.first?.contextLevel?.capacityTokens }

        usage(200_000, 1)
        XCTAssertEqual(state.activities.first?.contextLevel?.fraction, 0.5)
        window(["models": [opus: 250_000]], 2)
        XCTAssertEqual(state.activities.first?.contextLevel?.fraction, 0.8, "A setting read later applies to the shown reading")
        window(["off": true], 3)
        XCTAssertEqual(capacity(), 1_000_000, "Without auto-compaction the model window is the limit")
        window(["no1m": true], 4)
        XCTAssertEqual(capacity(), 200_000)
        window([:], 5)
        compacted(367_000, 6)
        XCTAssertEqual(capacity(), 400_000, "Compacting near 400K confirms the auto window")
        usage(450_000, 7)
        XCTAssertEqual(capacity(), 1_000_000, "Grown past the window without compacting there")
        compacted(480_000, 8)
        XCTAssertEqual(capacity(), 500_000, "A live auto-compaction shows the window Claude really uses")
        compacted(250_000, 9, precomputed: true)
        compacted(150_000, 10, trigger: "manual")
        XCTAssertEqual(capacity(), 500_000, "Precomputed and manual compactions say nothing about the window")
        usage(30_000, 11, model: "claude-sonnet-5")
        XCTAssertEqual(capacity(), 400_000, "A learned window belongs to its model")
        window(["pct": true], 12)
        compacted(200_000, 13)
        XCTAssertEqual(capacity(), 400_000, "A lowered trigger is not a smaller window")
        window(["env": 300_000], 14)
        compacted(267_000, 15)
        XCTAssertEqual(capacity(), 300_000)
    }

    func testClaudeCompactWindowUpdatesSurviveReconcileMerges() throws {
        var claude = ClaudeActivityState(), app = ActivityApplicationState()
        let opus = "claude-opus-5-5"
        func hook(_ kind: String, _ seconds: Int, extra: [String: Any] = [:]) {
            var row: [String: Any] = ["kind": kind, "origin": "hook", "sessionId": session, "promptId": "turn",
                "at": epoch.addingTimeInterval(Double(seconds)).timeIntervalSince1970]
            row.merge(extra) { _, value in value }
            claude.consume(ClaudeActivityRecord.encode(row)!, now: epoch.addingTimeInterval(Double(seconds)))
        }
        func transcript(_ raw: [String: Any], _ seconds: Int) {
            var row = raw
            row["timestamp"] = ISO8601DateFormatter().string(from: epoch.addingTimeInterval(Double(seconds)))
            row["sessionId"] = session
            for data in ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(row)!, sessionID: session) {
                claude.consume(data, now: epoch.addingTimeInterval(Double(seconds)))
            }
        }
        func reconcile(_ seconds: Int) -> Int? {
            let now = epoch.addingTimeInterval(Double(seconds))
            app.replaceHarness(.claude, with: .init(activities: claude.activities, requests: claude.attention))
            app.reconcile(at: now, retention: 300, visibility: ActivityVisibilityOptions())
            return app.presentation(at: now).rows.first?.contextLevel?.capacityTokens
        }

        hook("prompt", 1)
        transcript(["type": "assistant", "message": ["role": "assistant", "model": opus,
            "usage": ["input_tokens": 450_000, "output_tokens": 0]]], 2)
        XCTAssertEqual(reconcile(2), 1_000_000, "Usage past 400K expands the ring to the model window")

        transcript(["type": "system", "subtype": "compact_boundary",
            "compactMetadata": ["trigger": "auto", "preTokens": 480_000, "postTokens": 20_000]], 3)
        XCTAssertEqual(reconcile(3), 500_000, "Live auto-compaction clears pastWindow across reconcile merges")

        let beforeChanges = app
        hook("metadata", 4, extra: ["compactWindow": ["env": 300_000]])
        XCTAssertEqual(reconcile(4), 300_000, "A changed compactWindow clears stale learnedWindow across reconcile merges")

        hook("metadata", 5, extra: ["compactWindow": [:]])
        XCTAssertEqual(reconcile(5), 400_000, "Returning to the default compactWindow must not revive pre-change learnedWindow")

        // The hook spool can deliver both changes in one application refresh.
        app = beforeChanges
        XCTAssertEqual(reconcile(5), 400_000, "A round trip between refreshes must discard the old 500K estimate")
        XCTAssertEqual(reconcile(6), 400_000)
    }

    func testTaskContextStateMergePreservesWindowInvariantsInBothDirections() throws {
        let opus = "claude-opus-5-5"
        let env300k = try XCTUnwrap(ClaudeCompactWindow(["env": 300_000]))
        let models300k = try XCTUnwrap(ClaudeCompactWindow(["models": [opus: 300_000]]))
        func at(_ seconds: Int) -> Date { epoch.addingTimeInterval(Double(seconds)) }

        // 1. Live auto-compaction clears pastWindow in both merge orders.
        var past = TaskContextState()
        past.measureClaude(used: 450_000, model: opus, at: at(7))
        XCTAssertEqual(past.claudeCapacity(model: opus), 1_000_000)

        var learned = past
        learned.measureClaude(used: 20_000, model: opus, afterCompaction: true, preTokens: 480_000, autoCompact: true, at: at(8))
        XCTAssertEqual(learned.claudeCapacity(model: opus), 500_000)

        var newerIntoOlder = past
        newerIntoOlder.merge(learned)
        var olderIntoNewer = learned
        olderIntoNewer.merge(past)
        XCTAssertEqual(newerIntoOlder.claudeCapacity(model: opus), 500_000)
        XCTAssertEqual(olderIntoNewer.claudeCapacity(model: opus), 500_000)
        XCTAssertEqual(newerIntoOlder, olderIntoNewer)

        // 2. A newer compactWindow change clears prior learnedWindow and pastWindow in both merge orders.
        var beforeChange = past
        beforeChange.setCompactWindow(ClaudeCompactWindow(), at: at(5))
        beforeChange.measureClaude(used: 20_000, model: opus, afterCompaction: true, preTokens: 480_000, autoCompact: true, at: at(8))
        beforeChange.measureClaude(used: 550_000, model: opus, at: at(9))
        XCTAssertEqual(beforeChange.claudeCapacity(model: opus), 1_000_000)

        var afterChange = beforeChange
        afterChange.setCompactWindow(env300k, at: at(14))
        XCTAssertEqual(afterChange.claudeCapacity(model: opus), 300_000)

        var changeForward = afterChange
        changeForward.merge(beforeChange)
        var changeBackward = beforeChange
        changeBackward.merge(afterChange)
        XCTAssertEqual(changeForward.claudeCapacity(model: opus), 300_000)
        XCTAssertEqual(changeBackward.claudeCapacity(model: opus), 300_000)
        XCTAssertEqual(changeForward, changeBackward)

        var restored = afterChange
        restored.setCompactWindow(ClaudeCompactWindow(), at: at(15))
        restored.setCompactWindow(ClaudeCompactWindow(), at: at(16))
        var oldFirst = beforeChange, newFirst = restored
        oldFirst.merge(restored)
        newFirst.merge(beforeChange)
        XCTAssertEqual(oldFirst.claudeCapacity(model: opus), 400_000, "Clear both the learned capacity and the exceeded flag")
        XCTAssertEqual(newFirst, oldFirst)
        newFirst.measureClaude(used: 20_000, model: opus, afterCompaction: true, preTokens: 270_000, autoCompact: true, at: at(17))
        newFirst.merge(restored)
        XCTAssertEqual(newFirst.claudeCapacity(model: opus), 300_000, "A later measurement can teach the window again")

        // 2b. Even when pastWindow was never set, changing compactWindow must not revive a stale learnedWindow.
        var learnedOnly = TaskContextState()
        learnedOnly.setCompactWindow(ClaudeCompactWindow(), at: at(5))
        learnedOnly.measureClaude(used: 20_000, model: opus, afterCompaction: true, preTokens: 267_000, autoCompact: true, at: at(8))
        XCTAssertEqual(learnedOnly.claudeCapacity(model: opus), 300_000)

        var env350k = learnedOnly
        env350k.setCompactWindow(try XCTUnwrap(ClaudeCompactWindow(["env": 350_000])), at: at(14))
        var learnedForward = env350k
        learnedForward.merge(learnedOnly)
        var learnedBackward = learnedOnly
        learnedBackward.merge(env350k)
        XCTAssertEqual(learnedForward.claudeCapacity(model: opus), 350_000)
        XCTAssertEqual(learnedBackward.claudeCapacity(model: opus), 350_000)
        XCTAssertEqual(learnedForward, learnedBackward)

        // 3. A hook-only compactWindow change merged with a transcript-only state clears stale learned/past state in both orders.
        var hookOnly = TaskContextState()
        hookOnly.setCompactWindow(try XCTUnwrap(ClaudeCompactWindow(["env": 250_000])), at: at(15))
        var crossForward = hookOnly
        crossForward.merge(beforeChange)
        var crossBackward = beforeChange
        crossBackward.merge(hookOnly)
        XCTAssertEqual(crossForward.level?.capacityTokens, 250_000)
        XCTAssertEqual(crossBackward.level?.capacityTokens, 250_000)
        XCTAssertEqual(crossForward, crossBackward)

        // 4. Refreshing the same compactWindow preserves an existing learnedWindow in both orders.
        var refreshedHook = TaskContextState()
        refreshedHook.setCompactWindow(ClaudeCompactWindow(), at: at(12))
        var refreshForward = learned
        refreshForward.merge(refreshedHook)
        var refreshBackward = refreshedHook
        refreshBackward.merge(learned)
        XCTAssertEqual(refreshForward.claudeCapacity(model: opus), 500_000)
        XCTAssertEqual(refreshBackward.claudeCapacity(model: opus), 500_000)
        XCTAssertEqual(refreshForward, refreshBackward)

        // 5. Initial hook metadata replayed before earlier transcript lines still allows transcript measurements.
        var replay = TaskContextState()
        replay.setCompactWindow(models300k, at: at(20))
        replay.measureClaude(used: 350_000, model: opus, at: at(10))
        XCTAssertEqual(replay.claudeCapacity(model: opus), 1_000_000)
        replay.measureClaude(used: 20_000, model: opus, afterCompaction: true, preTokens: 380_000, autoCompact: true, at: at(11))
        XCTAssertEqual(replay.claudeCapacity(model: opus), 400_000)

        // 6. Merging a state with itself is idempotent.
        var idempotent = changeForward
        idempotent.merge(changeForward)
        XCTAssertEqual(idempotent, changeForward)
    }

    func testClaudeMergesTranscriptAndHooksWithoutChangingLifecycle() throws {
        var state = ClaudeActivityState()
        func hook(_ kind: String, _ seconds: Int, turn: String = "turn", model: String? = nil) {
            var row: [String: Any] = ["kind": kind, "origin": "hook", "sessionId": session,
                "promptId": turn, "at": epoch.addingTimeInterval(Double(seconds)).timeIntervalSince1970]
            row["model"] = model
            state.consume(ClaudeActivityRecord.encode(row)!, now: epoch.addingTimeInterval(100))
        }
        func transcript(_ raw: [String: Any], _ seconds: Int) {
            var row = raw
            row["timestamp"] = ISO8601DateFormatter().string(from: epoch.addingTimeInterval(Double(seconds)))
            row["sessionId"] = session
            for data in ClaudeActivityRecord.transcript(ClaudeActivityRecord.encode(row)!, sessionID: session) {
                state.consume(data, now: epoch.addingTimeInterval(100))
            }
        }
        func usage(_ model: String, _ input: Int, side: Bool = false, at: Int) {
            transcript(["type": "assistant", "isSidechain": side, "message": ["role": "assistant", "model": model,
                "usage": ["input_tokens": input, "cache_creation_input_tokens": 20,
                          "cache_read_input_tokens": 40, "output_tokens": 4]]], at)
        }
        hook("metadata", 0, model: "sonnet[1m]")
        hook("prompt", 1)
        usage("claude-sonnet-4-6", 100, at: 2)
        let first = try XCTUnwrap(state.activities.first?.contextLevel)
        XCTAssertEqual(first.usedTokens, 164)
        XCTAssertEqual(first.capacityTokens, 400_000, "A 1M session fills toward Claude's auto-compact window")
        usage("<synthetic>", 500, at: 3)
        usage("claude-sonnet-5", 900, side: true, at: 4)
        XCTAssertEqual(state.activities.first?.contextLevel, first)
        hook("preCompact", 5)
        let pre = try XCTUnwrap(state.activities.first)
        let since = epoch.addingTimeInterval(5)
        XCTAssertEqual(pre.compactingSince(at: since.addingTimeInterval(599)), since)
        XCTAssertNil(pre.compactingSince(at: since.addingTimeInterval(600)))
        let row = ActivityTaskRowPresentation(activity: pre, unread: false, at: since)
        XCTAssertTrue(row.isCompacting)
        XCTAssertEqual(row.status, L10n.text("activity.compacting_context"))
        XCTAssertEqual(row.contextAccessibilityValue, row.status)
        var off = TaskPresentationOptions()
        off.showContextLevel = false
        let hidden = ActivityTaskRowPresentation(activity: pre, unread: false, options: off, at: since)
        XCTAssertNil(hidden.contextLevel)
        XCTAssertEqual(hidden.status, row.status)
        hook("postCompact", 9)
        XCTAssertNil(state.activities.first?.contextLevel)
        XCTAssertNil(state.activities.first?.compactingSince(at: epoch.addingTimeInterval(10)))
        transcript(["type": "system", "subtype": "compact_boundary", "compactMetadata": ["postTokens": 100, "preTokens": 164]], 8)
        usage("claude-sonnet-4-6", 500, at: 7)
        XCTAssertEqual(state.activities.first?.contextLevel?.usedTokens, 100, "Spool replay precedes transcript replay")
        hook("preCompact", 12)
        XCTAssertEqual(state.activities.first?.contextLevel?.usedTokens, 100)
        transcript(["type": "system", "subtype": "compact_boundary", "compactMetadata": ["postTokens": 77]], 14)
        XCTAssertNil(state.activities.first?.compactingSince(at: epoch.addingTimeInterval(15)))
        hook("preCompact", 16)
        hook("prompt", 20, turn: "next")
        XCTAssertNil(state.activities.first?.compactingSince(at: epoch.addingTimeInterval(20)))
        hook("metadata", 21, model: "sonnet")
        usage("claude-sonnet-4-6", 200_001, at: 22)
        usage("claude-sonnet-4-6", 42, at: 23)
        XCTAssertEqual(state.activities.first?.contextLevel?.capacityTokens, 400_000, "Past 200K the session is a 1M one")
    }

    func testClaudeManualCompactBetweenTurnsShowsOnTheEndedTask() throws {
        var state = ClaudeActivityState()
        func hook(_ kind: String, _ seconds: Int, turn: String, extra: [String: Any] = [:]) {
            var row: [String: Any] = ["kind": kind, "origin": "hook", "sessionId": session, "itemId": "attention",
                "promptId": turn, "at": epoch.addingTimeInterval(Double(seconds)).timeIntervalSince1970]
            row.merge(extra) { $1 }
            state.consume(ClaudeActivityRecord.encode(row)!, now: epoch.addingTimeInterval(Double(seconds)))
        }
        func compacting(at seconds: Int) -> Date? {
            state.activities.first?.compactingSince(at: epoch.addingTimeInterval(Double(seconds)))
        }
        hook("prompt", 5, turn: "first")
        hook("preCompact", 3, turn: "earlier")
        XCTAssertNil(compacting(at: 6), "An earlier request's late row does not compact this one")
        hook("stopRequested", 10, turn: "first", extra: ["agents": 0])
        hook("waiting", 10, turn: "first")
        // /compact typed after the reply runs under a prompt id of its own.
        hook("preCompact", 300, turn: "compact")
        XCTAssertEqual(compacting(at: 301), epoch.addingTimeInterval(300))
        let row = ActivityTaskRowPresentation(activity: try XCTUnwrap(state.activities.first), unread: false,
                                              at: epoch.addingTimeInterval(301))
        XCTAssertEqual(row.status, L10n.text("activity.compacting_context"))
        hook("postCompact", 380, turn: "compact")
        XCTAssertNil(compacting(at: 381))
        hook("preCompact", 400, turn: "compact")
        hook("prompt", 401, turn: "next")
        XCTAssertNil(compacting(at: 402), "The next request ends a compaction whose PostCompact was lost")
    }

    func testClaudeChildUsesItsOwnModelUsageAndCompactionBoundary() throws {
        var state = ClaudeActivityState()
        let child = "child"
        func consume(_ row: [String: Any], at offset: Double) throws {
            var record = row
            record["at"] = epoch.addingTimeInterval(offset).timeIntervalSince1970
            state.consume(try XCTUnwrap(ClaudeActivityRecord.encode(record)), now: epoch.addingTimeInterval(15))
        }
        func transcript(agent: String?, used: Int, at offset: Double) throws {
            var raw: [String: Any] = ["type": "assistant", "sessionId": session, "isSidechain": true,
                "timestamp": ISO8601DateFormatter().string(from: epoch.addingTimeInterval(offset)),
                "message": ["model": "claude-sonnet-4-6", "usage": ["input_tokens": used, "output_tokens": 4]]]
            raw["agentId"] = agent
            for data in ClaudeActivityRecord.transcript(try XCTUnwrap(ClaudeActivityRecord.encode(raw)), sessionID: child, parentID: session) {
                state.consume(data, now: epoch.addingTimeInterval(15))
            }
        }
        let routing: [String: Any] = ["origin": "hook", "parentId": session, "sessionId": child, "promptId": "turn"]
        try consume(["kind": "metadata", "origin": "hook", "sessionId": session, "model": "sonnet[1m]"], at: 0)
        try consume(routing.merging(["kind": "subagentStart"]) { _, new in new }, at: 1)
        try transcript(agent: "agent-child", used: 90_000, at: 2)
        try transcript(agent: nil, used: 120_000, at: 3)
        try transcript(agent: "sibling", used: 140_000, at: 4)
        func childActivity() throws -> SessionActivity { try XCTUnwrap(state.activities.first { $0.threadID == child }) }
        XCTAssertEqual(try childActivity().contextLevel?.usedTokens, 90_004)
        XCTAssertEqual(try childActivity().contextLevel?.capacityTokens, 200_000)
        try consume(routing.merging(["kind": "preCompact"]) { _, new in new }, at: 5)
        XCTAssertNotNil(try childActivity().compactingSince(at: epoch.addingTimeInterval(6)))
        try consume(routing.merging(["kind": "postCompact"]) { _, new in new }, at: 7)
        XCTAssertNil(try childActivity().contextLevel)
        try transcript(agent: child, used: 12_000, at: 8)
        XCTAssertEqual(try childActivity().contextLevel?.usedTokens, 12_004)
        XCTAssertNil(state.activities.first { $0.threadID == session }?.contextLevel)
    }

    func testRowRetainsItsOwnEndedLevelAndHidesItForAttention() throws {
        var root = SessionActivity(id: session, sessionID: session)
        root.consume(["type": "event_msg", "timestamp": "2027-01-15T08:00:00Z",
                      "payload": ["type": "task_started", "turn_id": "turn"]])
        root.context.measure(TaskContextLevel(used: 64, capacity: 100, at: epoch))
        let value = try XCTUnwrap(root.contextLevel)
        XCTAssertEqual(value.accessibilityValue, L10n.text("activity.context_used", 64))
        let waiting = ActivityTaskRowPresentation(activity: root, attention: .approval, unread: false, at: epoch)
        XCTAssertNil(waiting.contextLevel)
        root.consume(["type": "event_msg", "timestamp": "2027-01-15T08:00:02Z",
                      "payload": ["type": "task_complete", "turn_id": "turn"]])
        let group = try XCTUnwrap(ActivityTaskGroup.make([root]).first)
        XCTAssertEqual(group.contextLevel, value)
        let row = ActivityTaskRowPresentation(activity: root, group: group, unread: true, at: epoch.addingTimeInterval(2))
        XCTAssertEqual(row.phase, .completed)
        XCTAssertEqual(row.contextLevel, value)
        root.updateParent("00000000-0000-4000-8000-000000000099")
        XCTAssertEqual(root.contextLevel, value)
        var options = ExpandedPanelOptions.decode("{}")
        XCTAssertTrue(options.showContextLevel)
        options.showContextLevel = false
        XCTAssertFalse(ExpandedPanelOptions.decode(options.json).showContextLevel)
    }
}
