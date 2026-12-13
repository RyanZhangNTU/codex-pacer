import XCTest
@testable import PacerCore

final class ResponsePerformanceTests: XCTestCase {
    private let thread = "019a0000-0000-7000-8000-000000000001"
    private let start = Date(timeIntervalSince1970: 1000)

    private struct LinearHistory {
        var turnID: String
        var settled: [ResponsePerformance] = []
        var latest: ResponsePerformance?
        var latency: TimeInterval?

        mutating func apply(_ sample: ResponsePerformance?, latency: TimeInterval?, responses: [ResponsePerformance] = []) {
            if self.latency == nil, let latency, latency.isFinite, latency >= 0 { self.latency = latency }
            for response in responses where response.turnID == turnID { record(response) }
            guard let sample, sample.turnID == turnID else { return }
            record(sample)
            if latest == nil || sample.supersedes(latest!) { latest = sample }
        }

        private mutating func record(_ sample: ResponsePerformance) {
            if let index = settled.firstIndex(where: { old in
                if let id = sample.responseID, let oldID = old.responseID { return id == oldID }
                return sample.startedAt == old.startedAt && sample.completedAt == old.completedAt
            }) {
                if sample.supersedes(settled[index]) { settled[index] = sample }
            } else {
                settled.append(sample)
            }
        }
    }

    private func sample(_ id: String?, ending: Double, tokens: Int, turn: String = "turn",
                        source: ResponsePerformance.Source = .requestUsage) -> ResponsePerformance {
        ResponsePerformance(responseID: id, turnID: turn, outputTokens: tokens, startedAt: start.addingTimeInterval(ending - 1),
                            completedAt: start.addingTimeInterval(ending), source: source)!
    }

    private func assertHistory(_ meter: ResponsePerformanceMeter, _ reference: LinearHistory, line: UInt = #line) {
        XCTAssertEqual(meter.settledResponses, reference.settled, line: line)
        XCTAssertEqual(meter.latest, reference.latest, line: line)
        XCTAssertEqual(meter.firstTokenLatency, reference.latency, line: line)
    }

    func testDistinctResponseMergesMatchLinearReplayAcrossTurns() {
        let a = sample("A", ending: 10, tokens: 30, source: .observedRequest)
        let b = sample("B", ending: 10, tokens: 40)
        let correctedA = sample("A", ending: 9, tokens: 50)
        let c = sample("C", ending: 20, tokens: 60)
        var meter = ResponsePerformanceMeter(), reference = LinearHistory(turnID: "turn")
        meter.start(turnID: "turn", at: start, observed: true)
        func apply(_ sample: ResponsePerformance?, latency: Double?, responses: [ResponsePerformance] = [], line: UInt = #line) {
            meter.apply(sample: sample, latency: latency, responses: responses)
            reference.apply(sample, latency: latency, responses: responses)
            assertHistory(meter, reference, line: line)
        }
        apply(b, latency: nil, responses: [a, b])
        XCTAssertEqual(meter.settledResponses.map(\.responseID), ["A", "B"], "The same window can hold different IDs")
        apply(c, latency: 2, responses: [c, correctedA])
        XCTAssertEqual(meter.settledResponses, [correctedA, b, c], "Corrections replace in their original position")
        let snapshot = meter
        meter.merge(from: snapshot)
        reference.apply(snapshot.latest, latency: snapshot.firstTokenLatency, responses: snapshot.settledResponses)
        assertHistory(meter, reference)
        apply(sample("C", ending: 21, tokens: 70), latency: 9, responses: snapshot.settledResponses)
        XCTAssertEqual(meter.firstTokenLatency, 2)

        meter.start(turnID: "next", at: start, observed: true)
        reference = LinearHistory(turnID: "next")
        meter.merge(from: snapshot)
        assertHistory(meter, reference)
        let next = sample("A", ending: 5, tokens: 80, turn: "next")
        apply(next, latency: 1, responses: [b, next])
        XCTAssertEqual(meter.settledResponses, [next])
    }

    func testDistinctResponseHistoriesMatchLinearReplayAroundIndexThreshold() {
        let minimum = ResponsePerformanceMeter.indexedReplayMinimumResponses
        for count in [minimum - 1, minimum, minimum + 1] {
            let existing = (0..<count).map { sample("response-\($0)", ending: Double($0 + 1), tokens: 10) }
            let corrected = sample("response-1", ending: 2.5, tokens: 20)
            let appended = sample("response-\(count)", ending: Double(count + 1), tokens: 30)
            let overlap = [corrected] + Array(existing.dropFirst(2)) + [appended]
            for responses in [existing, overlap] {
                var actual = ResponsePerformanceMeter(), reference = LinearHistory(turnID: "turn")
                actual.start(turnID: "turn", at: start, observed: true)
                actual.apply(sample: existing.last, latency: nil, responses: existing)
                reference.apply(existing.last, latency: nil, responses: existing)

                var incoming = ResponsePerformanceMeter()
                incoming.start(turnID: "turn", at: start, observed: true)
                incoming.apply(sample: responses.last, latency: 2, responses: responses)
                actual.merge(from: incoming)
                reference.apply(responses.last, latency: 2, responses: responses)
                assertHistory(actual, reference)
            }
        }
    }

    func testMixedAndDuplicateResponseIDsMatchLinearReplay() {
        let noID = sample(nil, ending: 10, tokens: 40, source: .runtimeUsage)
        let b20 = sample("B", ending: 20, tokens: 200)
        let b10 = sample("B", ending: 10, tokens: 100)
        let c30 = sample("C", ending: 30, tokens: 300)
        for (existing, incoming) in [([noID], [b20, b10]), ([b20], [noID, b10]),
                                      ([c30], [noID, b10]), ([c30], [b10, noID]),
                                      ([b20], [b10, b20]), ([noID, b20, b10], [c30, b20])] {
            var meter = ResponsePerformanceMeter(), reference = LinearHistory(turnID: "turn")
            meter.start(turnID: "turn", at: start, observed: true)
            for value in existing {
                meter.apply(sample: value, latency: nil)
                reference.apply(value, latency: nil)
            }
            meter.apply(sample: incoming.last, latency: 3, responses: incoming)
            reference.apply(incoming.last, latency: 3, responses: incoming)
            assertHistory(meter, reference)
        }

        func speed(_ values: ArraySlice<ResponsePerformance>) -> Double {
            Double(values.reduce(0) { $0 + $1.outputTokens }) / values.reduce(0) { $0 + $1.duration }
        }
        // Run the four-record counterexample on its own and with enough
        // distinct IDs to reach the index's duplicate check.
        for count in [0, ResponsePerformanceMeter.indexedReplayMinimumResponses] {
            let tail = (0..<count).map { sample("tail-\($0)", ending: Double(31 + $0), tokens: 100) }
            var meter = ResponsePerformanceMeter(), reference = LinearHistory(turnID: "turn")
            meter.start(turnID: "turn", at: start, observed: true)
            for value in [noID, b20, b10, c30] + tail {
                meter.apply(sample: value, latency: nil)
                reference.apply(value, latency: nil)
            }
            assertHistory(meter, reference)
            XCTAssertEqual(speed(meter.settledResponses.prefix(3)), 200)
            let copy = meter
            meter.merge(from: copy)
            reference.apply(copy.latest, latency: copy.firstTokenLatency, responses: copy.settledResponses)
            assertHistory(meter, reference)
            XCTAssertEqual(speed(meter.settledResponses.prefix(3)), 700.0 / 3)
        }
    }

    func testAdaptiveReplayMatchesLinearHistoryAfterEveryCorrection() {
        for count in [8, 23, 24, 32, 64, 111, 112, 128, 223, 224, 255, 256, 512] {
            var meter = ResponsePerformanceMeter(), reference = LinearHistory(turnID: "turn")
            meter.start(turnID: "turn", at: start, observed: true)
            func replay(_ batch: [ResponsePerformance], latency: Double? = nil, line: UInt = #line) {
                meter.apply(sample: batch.last, latency: latency, responses: batch)
                reference.apply(batch.last, latency: latency, responses: batch)
                assertHistory(meter, reference, line: line)
            }
            let anonymous = sample(nil, ending: 1, tokens: 25, source: .runtimeUsage)
            let named = sample("late", ending: 2, tokens: 50)
            let estimate = sample("estimate", ending: 3, tokens: 10, source: .observedRequest)
            let tail = (0..<(count - 3)).map {
                sample($0.isMultiple(of: 5) ? nil : "id-\($0)", ending: Double($0 + 10), tokens: 100)
            }
            let batch = [anonymous, named, estimate] + tail
            replay(batch, latency: .nan)
            replay(batch, latency: 0.25)
            replay(batch.reversed(), latency: 1)
            // An earlier anonymous match becomes a duplicate ID, then
            // the next replay must correct the first of those positions.
            replay([sample("late", ending: 1, tokens: 75), named, anonymous] + tail)
            replay(reference.settled)
            // Moving the estimate exposes its old window. Two IDs can then
            // share that window, and an anonymous probe sees the first one.
            let exact = sample("estimate", ending: 2.5, tokens: 55)
            replay([exact, sample("a", ending: 3, tokens: 4), sample("b", ending: 3, tokens: 5)] + tail)
            replay([sample(nil, ending: 3, tokens: 6), estimate] + tail +
                [sample("other", ending: 7, tokens: 10, turn: "previous")])
            replay(Array(tail.reversed()) + [sample("late", ending: 5000, tokens: 90)])
            let windows = (0..<count).map { sample(nil, ending: Double($0 + 1), tokens: 3) }
            replay(windows)
            replay(windows.reversed())
        }
    }

    private func consume(_ meter: inout ResponsePerformanceMeter, output: Int = 600, id: String = "response-1", at seconds: Double = 10) {
        meter.observeRequest(id: id, turn: "turn", output: output, reasoning: 200, at: start.addingTimeInterval(seconds))
    }
    func testFirstRequestIsSettledWithoutTwoCountersAndDuplicatesCannotChangeIt() {
        var meter = ResponsePerformanceMeter()
        meter.start(turnID: "turn", at: start, observed: true)
        meter.modelOutput(at: start.addingTimeInterval(2), textDelta: true)
        meter.modelOutput(at: start.addingTimeInterval(10), textDelta: false)
        consume(&meter)
        XCTAssertEqual(meter.latest?.tokensPerSecond, 60)
        XCTAssertEqual(meter.latest?.reasoningTokens, 200)
        XCTAssertEqual(meter.firstTokenLatency, 2)
        consume(&meter, output: 900, at: 11)
        XCTAssertEqual(meter.latest?.outputTokens, 600)
    }
    func testToolWaitAndSparseReportsDoNotContaminateResponseDuration() {
        var meter = ResponsePerformanceMeter()
        meter.start(turnID: "turn", at: start, observed: true)
        meter.modelOutput(at: start.addingTimeInterval(5), textDelta: true)
        consume(&meter, at: 5)
        meter.setWaiting(true, at: start.addingTimeInterval(5))
        meter.setWaiting(false, at: start.addingTimeInterval(305))
        meter.modelOutput(at: start.addingTimeInterval(315), textDelta: true)
        consume(&meter, id: "response-2", at: 315)
        XCTAssertEqual(meter.latest?.duration, 10)
        XCTAssertEqual(meter.latest?.tokensPerSecond, 60)
        XCTAssertEqual(meter.firstTokenLatency, 5, "TTFT belongs to the turn's first observed output")
        var legacy = GenerationRate(); legacy.start()
        legacy.observe(total: 100, at: start)
        legacy.setWaiting(true, at: start.addingTimeInterval(1))
        legacy.setWaiting(false, at: start.addingTimeInterval(301))
        legacy.observe(total: 200, at: start.addingTimeInterval(310))
        XCTAssertEqual(legacy.estimate(at: start.addingTimeInterval(310))?.value, 10)
    }
    func testAttachmentMissingTimingAndWrongTurnNeverInventPerformance() {
        var meter = ResponsePerformanceMeter()
        meter.start(turnID: "turn", at: start, observed: false)
        meter.modelOutput(at: start.addingTimeInterval(2), textDelta: true)
        consume(&meter)
        XCTAssertNil(meter.latest); XCTAssertNil(meter.firstTokenLatency)
        meter.inputBoundary(at: start.addingTimeInterval(10))
        meter.modelOutput(at: start.addingTimeInterval(20), textDelta: true)
        meter.observeRequest(id: "wrong", turn: "older", output: 600, reasoning: 200, at: start.addingTimeInterval(20))
        XCTAssertNil(meter.latest)
        consume(&meter, at: 20)
        XCTAssertEqual(meter.latest?.tokensPerSecond, 60); XCTAssertNil(meter.firstTokenLatency)
    }
    func testMetadataCompletionAndCounterReplayKeepLifecycleIndependent() throws {
        var activity = SessionActivity(id: thread, phaseAwareRate: true)
        func log(_ type: String, _ seconds: Double, _ payload: [String: Any]) throws -> Data {
            let stamp = ISO8601DateFormatter().string(from: start.addingTimeInterval(seconds))
            return try JSONSerialization.data(withJSONObject: ["timestamp": stamp, "type": type, "payload": payload])
        }
        activity.consume(try log("event_msg", 0, ["type": "task_started", "turn_id": "turn"]))
        activity.consume(try log("response_item", 10, ["type": "message", "role": "assistant", "PRIVATE": "not stored"]))
        let record: [String: Any] = ["thread_id": thread, "turn_id": "turn", "response_id": "response",
            "usage": ["output_tokens": 600, "reasoning_output_tokens": 200]]
        activity.consume(try log("token_usage_record", 10, record))
        activity.consume(try log("event_msg", 11, ["type": "task_complete", "turn_id": "turn"]))
        let ending = activity.phaseChangedAt
        activity.consume(try log("token_usage_record", 12, record))
        XCTAssertEqual(activity.responsePerformance?.tokensPerSecond, 60)
        XCTAssertEqual(activity.phase, .completed); XCTAssertEqual(activity.phaseChangedAt, ending)
        XCTAssertNil(activity.firstTokenLatency, "Log item-completion timestamps are not first-token observations")
        var inbox = CompletionInbox(); inbox.observe([activity], at: start.addingTimeInterval(12), retention: 30)
        inbox.dismiss(activity)
        inbox.observe([activity], at: start.addingTimeInterval(13), retention: 30)
        XCTAssertTrue(inbox.activities.isEmpty)
    }
    func testRuntimeUsageRequiresGeneratedEvidenceAndCachedSnapshotsAreNotNewRequests() {
        var meter = ResponsePerformanceMeter(); meter.start(turnID: "turn", at: start, observed: true)
        meter.observeRuntime(total: 1000, last: 600, reasoning: nil, at: start, cached: true)
        XCTAssertNil(meter.latest)
        meter.modelOutput(at: start.addingTimeInterval(10), textDelta: true)
        meter.observeRuntime(total: 1600, last: 600, reasoning: nil, at: start.addingTimeInterval(10.1))
        XCTAssertEqual(meter.latest?.tokensPerSecond, 60)
        meter.observeRuntime(total: 1600, last: 600, reasoning: nil, at: start.addingTimeInterval(20))
        XCTAssertEqual(meter.latest?.completedAt, start.addingTimeInterval(10))
    }
    func testExactAccountingAfterReleaseUpdatesOnlyMatchingRetainedTurn() throws {
        var stream = RuntimeEventState(sourceID: "remote-ssh-discovered:test", sourceName: "SSH")
        stream.consume(["kind": "status", "connected": true])
        func live(_ method: String, _ seconds: Double, _ fields: [String: Any] = [:]) {
            var event: [String: Any] = ["method": method, "threadId": thread, "turnId": "turn", "at": start.addingTimeInterval(seconds).timeIntervalSince1970]
            event.merge(fields) { _, new in new }; stream.consume(["kind": "runtime", "event": event])
        }
        live("turn/started", 0); live("item/agentMessage/delta", 2, ["hasText": true]); live("turn/completed", 11, ["status": "completed"])
        var inbox = CompletionInbox(); inbox.observe(stream.activities, at: start.addingTimeInterval(11), retention: 30)
        let before = try XCTUnwrap(inbox.activities.first)
        live("stream/released", 11); stream.releasePublishedState()
        func record(_ type: String, _ seconds: Double, _ payload: [String: Any]) -> [String: Any] {
            ["type": type, "timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(seconds)), "payload": payload]
        }
        let records = [record("event_msg", 0, ["type": "task_started", "turn_id": "turn"]),
            record("response_item", 10, ["type": "message", "role": "assistant"]),
            record("event_msg", 11, ["type": "task_complete", "turn_id": "turn"]),
            record("token_usage_record", 12, ["thread_id": thread, "turn_id": "turn", "response_id": "r", "usage": ["output_tokens": 600]])]
        stream.consume(["kind": "performance", "sessions": [["threadId": thread, "reset": true, "records": records]]])
        XCTAssertTrue(stream.activities.isEmpty, "Accounting cannot recreate a released task")
        inbox.updatePerformance(stream.performanceUpdates)
        let updated = try XCTUnwrap(inbox.activities.first)
        XCTAssertEqual(updated.responsePerformance?.tokensPerSecond, 60)
        XCTAssertEqual(updated.firstTokenLatency, 2); XCTAssertEqual(updated.phaseChangedAt, before.phaseChangedAt)
        XCTAssertTrue(inbox.isUnread(updated))
        var local = SessionActivity(id: thread, phaseAwareRate: true)
        for var row in records {
            if row["type"] as? String == "token_usage_record", var payload = row["payload"] as? [String: Any] {
                payload["usage"] = ["output_tokens": 3000]; row["payload"] = payload
            }
            local.consume(try JSONSerialization.data(withJSONObject: row))
        }
        XCTAssertEqual(local.responsePerformance?.outputTokens, 3000)
        inbox.updatePerformance([try XCTUnwrap(SessionPerformanceUpdate(local))])
        XCTAssertEqual(inbox.activities.first?.responsePerformance?.tokensPerSecond, 60)
        inbox.dismiss(updated); inbox.updatePerformance(stream.performanceUpdates); XCTAssertTrue(inbox.activities.isEmpty)
        inbox.observe([before], at: start.addingTimeInterval(42), retention: 30); inbox.updatePerformance(stream.performanceUpdates)
        XCTAssertTrue(inbox.activities.isEmpty, "Accounting cannot extend expiry")
    }
    func testGlobalTPSAddsRequestRatesAndKeepsFreshnessAndParticipationBoundaries() {
        func task(_ id: String, tokens: Int, duration: Double) -> SessionActivity {
            var value = SessionActivity(id: id, phaseAwareRate: true)
            let began = start.addingTimeInterval(10-duration)
            for event in [["method": "turn/started", "at": began.timeIntervalSince1970],
                          ["method": "item/agentMessage/delta", "at": start.addingTimeInterval(10).timeIntervalSince1970, "hasText": true],
                          ["method": "thread/tokenUsage/updated", "at": start.addingTimeInterval(10).timeIntervalSince1970, "outputTokens": tokens, "lastOutputTokens": tokens]] as [[String: Any]] {
                var event = event; event["threadId"] = id; event["turnId"] = "turn"; value.consumeLive(event)
            }
            return value.canonicalized()
        }
        let tasks = [task(thread, tokens: 600, duration: 10), task("019a0000-0000-7000-8000-000000000002", tokens: 600, duration: 20)]
        let large = ActivityOverview(activities: [task(thread, tokens: Int.max, duration: 10),
            task("019a0000-0000-7000-8000-000000000002", tokens: Int.max, duration: 20)], at: start.addingTimeInterval(10))
        XCTAssertTrue(large.displayedRate?.isFinite == true, "Large numeric metadata cannot overflow the cross-task sum")
        let overview = ActivityOverview(activities: tasks, at: start.addingTimeInterval(10))
        XCTAssertEqual(overview.displayedRate, 90); XCTAssertEqual(overview.tokensPerSecond, 90); XCTAssertTrue(overview.rateIsFresh)
        let older = ActivityOverview(activities: tasks, at: start.addingTimeInterval(30))
        XCTAssertEqual(older.displayedRate, 90); XCTAssertFalse(older.rateIsFresh); XCTAssertNil(older.tokensPerSecond)

        func live(_ activity: inout SessionActivity, method: String, fields: [String: Any]) {
            var data: [String: Any] = ["method": method, "threadId": activity.threadID!, "turnId": "turn", "at": start.addingTimeInterval(11).timeIntervalSince1970]
            data.merge(fields) { _, new in new }; activity.consumeLive(data)
        }
        var blocked = tasks[1]
        live(&blocked, method: "item/started", fields: ["itemId": "tool", "itemType": "commandExecution"])
        XCTAssertEqual(blocked.responsePerformance?.tokensPerSecond, 30, "Task row retains its last request")
        XCTAssertEqual(ActivityOverview(activities: [tasks[0], blocked], at: start.addingTimeInterval(11)).displayedRate, 90, "Tool waits retain the last measured rate in the displayed total")
        for (method, fields) in [("thread/status/changed", ["status": "active", "flags": ["waitingOnUserInput"]]),
                                 ("turn/completed", ["status": "completed"]),
                                 ("metadata", ["source": "guardian_review"])] as [(String, [String: Any])] {
            var excluded = tasks[1]; live(&excluded, method: method, fields: fields)
            XCTAssertEqual(ActivityOverview(activities: [tasks[0], excluded], at: start.addingTimeInterval(11)).displayedRate, 60, method)
        }
        var unmeasured = SessionActivity(id: "019a0000-0000-7000-8000-000000000003", phaseAwareRate: true)
        live(&unmeasured, method: "turn/started", fields: [:])
        let partial = ActivityOverview(activities: [tasks[0], unmeasured], at: start.addingTimeInterval(11))
        XCTAssertEqual(partial.displayedRate, 60); XCTAssertTrue(partial.rateIsFresh)
        var legacy = SessionActivity(id: "019a0000-0000-7000-8000-000000000004", phaseAwareRate: true)
        for (method, seconds, fields) in [("turn/started", 0.0, [:]),
            ("thread/tokenUsage/updated", 0.0, ["outputTokens": 0]),
            ("thread/tokenUsage/updated", 2.0, ["outputTokens": 100])] as [(String, Double, [String: Any])] {
            var data: [String: Any] = ["method": method, "threadId": legacy.threadID!, "turnId": "turn", "at": start.addingTimeInterval(seconds).timeIntervalSince1970]
            data.merge(fields) { _, new in new }; legacy.consumeLive(data)
        }
        let mixed = ActivityOverview(activities: [tasks[0], legacy], at: start.addingTimeInterval(10))
        XCTAssertEqual(mixed.displayedRate, 110, "Legacy estimates also contribute alongside settled request rates")
        XCTAssertTrue(mixed.rateIsFresh)
    }
    func testRuntimeEstimateCanUpgradeToExactRecordAndInvalidWindowsAreRejected() {
        var meter = ResponsePerformanceMeter(); meter.start(turnID: "turn", at: start, observed: true)
        meter.modelOutput(at: start.addingTimeInterval(10), textDelta: true)
        meter.observeRuntime(total: 600, last: 600, reasoning: nil, at: start.addingTimeInterval(10))
        consume(&meter, at: 11)
        XCTAssertEqual(meter.latest?.source, .requestUsage); XCTAssertEqual(meter.latest?.responseID, "response-1")
        meter.modelOutput(at: start.addingTimeInterval(20), textDelta: true)
        meter.observeRuntime(total: 1200, last: 600, reasoning: nil, at: start.addingTimeInterval(20))
        XCTAssertEqual(meter.latest?.responseID, "response-1", "Modern request records take precedence over replayed cumulative counters")
        for duration in [-1.0, 0, .infinity, 3601] {
            XCTAssertNil(ResponsePerformance(responseID: "r", turnID: "turn", outputTokens: 600,
                startedAt: start, completedAt: start.addingTimeInterval(duration), source: .requestUsage))
        }
        XCTAssertNil(ResponsePerformance(responseID: "r", turnID: "turn", outputTokens: 600, reasoningTokens: 601,
            startedAt: start, completedAt: start.addingTimeInterval(10), source: .requestUsage))
    }

    func testSameTurnReconnectRetainsKnownMetricsWithoutInventingNewTiming() {
        var value = SessionActivity(id: thread, phaseAwareRate: true)
        func event(_ method: String, _ seconds: Double, turn: String = "turn", _ fields: [String: Any] = [:]) {
            var data: [String: Any] = ["threadId": thread, "turnId": turn, "method": method, "at": start.addingTimeInterval(seconds).timeIntervalSince1970]
            data.merge(fields) { _, new in new }; value.consumeLive(data)
        }
        event("turn/started", 0); event("item/agentMessage/delta", 2, ["hasText": true])
        event("item/completed", 10, ["itemId": "answer", "itemType": "agentMessage"])
        event("thread/tokenUsage/updated", 10, ["outputTokens": 600, "lastOutputTokens": 600])
        event("turn/attached", 12)
        XCTAssertEqual(value.firstTokenLatency, 2); XCTAssertEqual(value.turnStartedAt, start)
        XCTAssertEqual(value.responsePerformance?.tokensPerSecond, 60)
        event("item/agentMessage/delta", 14, ["hasText": true])
        event("thread/tokenUsage/updated", 15, ["outputTokens": 1200, "lastOutputTokens": 600])
        XCTAssertEqual(value.responsePerformance?.completedAt, start.addingTimeInterval(10), "Reconnection cannot measure a partial request")
        event("turn/started", 20, turn: "next")
        XCTAssertNil(value.firstTokenLatency); XCTAssertNil(value.responsePerformance)
    }

    /// A turn holding for background work writes nothing: its own speed is 0 in
    /// its row and in the total, while work that runs keeps counting. A Codex for
    /// Claude run shows its speed on its own line, so its task's row leaves it out.
    func testAWaitingTurnCountsZeroAndARunsSpeedStaysOnItsOwnLine() {
        func task(_ number: Int, tokens: Int, duration: Double) -> SessionActivity {
            let id = String(format: "019a0000-0000-7000-8000-%012d", number)
            var value = SessionActivity(id: id, phaseAwareRate: true)
            for event in [["method": "turn/started", "at": start.addingTimeInterval(10 - duration).timeIntervalSince1970],
                          ["method": "item/agentMessage/delta", "at": start.addingTimeInterval(10).timeIntervalSince1970, "hasText": true],
                          ["method": "thread/tokenUsage/updated", "at": start.addingTimeInterval(10).timeIntervalSince1970,
                           "outputTokens": tokens, "lastOutputTokens": tokens]] as [[String: Any]] {
                var event = event; event["threadId"] = id; event["turnId"] = "turn"; value.consumeLive(event)
            }
            return value.canonicalized()
        }
        var primary = task(1, tokens: 600, duration: 10)
        var helper = task(2, tokens: 600, duration: 20); helper.updateParent(primary.threadID)
        var run = task(3, tokens: 600, duration: 30)
        run.codexDelegation = .init(parentID: primary.id, label: nil, mode: .task, write: false, worktree: false, status: .running,
                                    started: start, directory: FileManager.default.temporaryDirectory.appendingPathComponent("pacer-no-run"))
        let at = start.addingTimeInterval(12)
        func group() -> ActivityTaskGroup? { ActivityTaskGroup.make([primary, helper, run]).first }
        XCTAssertEqual(group()?.members.count, 3)
        XCTAssertEqual(group()?.displayedRate(at: at)?.value, 90, "The task's row adds its own threads, not the run's")
        XCTAssertEqual(ActivityOverview(groups: [group()!], at: at).displayedRate, 110, "The total counts the run once")

        primary.waitForBackground(kinds: ["subagent"], wakeups: 0, at: start.addingTimeInterval(11))
        XCTAssertEqual(primary.phase, .running)
        XCTAssertEqual(primary.displayedOutputEstimate(at: at)?.value, 0, "Waiting, the turn writes nothing")
        XCTAssertEqual(primary.displayedOutputEstimate(at: at)?.isFresh, true)
        XCTAssertFalse(primary.displayedRateIsEstimated(at: at))
        XCTAssertEqual(primary.tokensPerSecond(at: at), 0)
        XCTAssertEqual(primary.displayedOutputEstimate(at: start.addingTimeInterval(300))?.value, 0, "The last reply's speed never returns while it waits")
        XCTAssertEqual(group()?.displayedRate(at: at)?.value, 30, "The subagent it waits for still counts")
        let overview = ActivityOverview(groups: [group()!], at: at)
        XCTAssertEqual(overview.displayedRate, 50); XCTAssertEqual(overview.tokensPerSecond, 50)
        XCTAssertEqual(ActivityTaskGroup.make([primary]).first?.displayedRate(at: at)?.value, 0, "Alone, a waiting task reads 0")

        primary.resumeBackgroundWork(at: start.addingTimeInterval(13))
        XCTAssertNil(primary.currentBackgroundWait)
        XCTAssertEqual(primary.displayedOutputEstimate(at: start.addingTimeInterval(13))?.value, 60, "Woken, the turn shows its measured speed again")
    }
}
