import XCTest
@testable import PacerCore

final class TaskAlertSoundPolicyTests: XCTestCase {
    private typealias Item = IslandAlertPresentation.Item
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let thread = "019a0000-0000-7000-8000-000000000001"

    private func task(_ state: SessionActivity.ObservedTurnState, turn: String = "turn", offset: Double = 0) -> SessionActivity {
        var task = SessionActivity(id: thread).canonicalized()
        task.applyObservedTurn(state, id: turn, started: now.addingTimeInterval(-10), at: now.addingTimeInterval(offset), live: true)
        return task
    }

    private func phase(_ task: SessionActivity, _ kind: IslandNotice.Kind) -> Item? {
        let row = ActivityTaskRowPresentation(activity: task, unread: true, at: now)
        return Item(notice: .init(id: "phase", kind: kind, title: "", detail: "", taskActivityID: task.id), rows: [row], requests: [])
    }

    private func request(_ id: String, kind: PendingAttentionRequest.Kind = .input, offset: Double = 0,
                         question: String? = nil, thread: String? = nil) -> PendingAttentionRequest {
        .init(id: id, threadID: thread ?? self.thread, sourceHostID: nil, sourceName: nil, kind: kind,
              detectedAt: now.addingTimeInterval(offset), questionKey: question)
    }

    private func item(_ request: PendingAttentionRequest) throws -> Item {
        var attention = AttentionPolicy()
        let notice = try XCTUnwrap(attention.requestNotices([request]).first)
        return try XCTUnwrap(Item(notice: notice, rows: [.init(activity: request.activity, unread: false, at: now)], requests: [request]))
    }

    func testEveryEndingAndWaitCanSound() throws {
        let endings: [(SessionActivity.ObservedTurnState, IslandNotice.Kind)] = [
            (.finished, .completed), (.interrupted(failed: true), .interrupted), (.interrupted(failed: false), .interrupted)]
        for (state, kind) in endings {
            var policy = TaskAlertSoundPolicy()
            let row = task(state)
            let ending = try XCTUnwrap(phase(row, kind))
            XCTAssertEqual(policy.consume([ending], enabled: true, uptime: 0), .ending(activity: row.id, turn: "turn"))
        }
        for kind in [PendingAttentionRequest.Kind.approval, .input, .decision] {
            var policy = TaskAlertSoundPolicy()
            let explicit = try item(request("call", kind: kind))
            XCTAssertEqual(policy.consume([explicit], enabled: true, uptime: 0), explicit.eventID)
        }
        var policy = TaskAlertSoundPolicy()
        let row = task(.waiting(.approval))
        let waiting = try XCTUnwrap(phase(row, .waitingForInput))
        XCTAssertEqual(policy.consume([waiting], enabled: true, uptime: 0), .waiting(activity: row.id, turn: "turn", since: now))
        XCTAssertNil(policy.consume([waiting], enabled: true, uptime: 5))
        let laterWait = try XCTUnwrap(phase(task(.waiting(.input), offset: 6), .waitingForInput))
        XCTAssertNotNil(policy.consume([laterWait], enabled: true, uptime: 6))
    }

    func testNewestFreshTaskLeadsMixedBatchAndConsumesEveryArrival() throws {
        var policy = TaskAlertSoundPolicy()
        let end = try XCTUnwrap(phase(task(.finished), .completed))
        let newest = try item(request("another", offset: 1, thread: "019a0000-0000-7000-8000-000000000002"))
        let quota = phase(task(.finished, offset: 2), .lowQuota)
        XCTAssertNil(quota)
        XCTAssertEqual(policy.consume([newest, quota, end].compactMap { $0 }, enabled: true, uptime: 1), newest.eventID)
        XCTAssertNil(policy.consume([end], enabled: true, uptime: 4))
        let next = try XCTUnwrap(phase(task(.finished, turn: "next", offset: 2), .completed))
        XCTAssertEqual(policy.consume([newest, next], enabled: true, uptime: 5), next.eventID)
        let replay = try XCTUnwrap(phase(task(.finished, turn: "next", offset: 3), .completed))
        XCTAssertNil(policy.consume([replay], enabled: true, uptime: 8))
    }

    func testRepeatedRequestAcrossSourcesAndGapDoNotQueueSounds() throws {
        var policy = TaskAlertSoundPolicy()
        let question = try item(request("log", question: "thread-turn-call"))
        let sameQuestion = try item(request("stream", offset: 1, question: "thread-turn-call"))
        XCTAssertEqual(policy.consume([question], enabled: true, uptime: 10), question.eventID)
        let tooSoon = try item(request("burst"))
        XCTAssertNil(policy.consume([tooSoon], enabled: true, uptime: 11.999))
        let next = try item(request("other"))
        XCTAssertEqual(policy.consume([next], enabled: true, uptime: 12), next.eventID)
        XCTAssertNil(policy.consume([sameQuestion, tooSoon, next], enabled: true, uptime: 20))
    }

    func testPhaseAndItsFirstExplicitRequestShareOneSoundInEitherOrder() throws {
        let activity = task(.waiting(.approval))
        let fallback = try XCTUnwrap(phase(activity, .waitingForInput))
        func explicit(_ id: String) throws -> Item {
            let call = request(id, kind: .approval, offset: 1)
            var attention = AttentionPolicy()
            let notice = try XCTUnwrap(attention.requestNotices([call]).first)
            return try XCTUnwrap(Item(notice: notice, rows: [.init(activity: activity, unread: false, at: now)], requests: [call]))
        }
        let first = try explicit("first"), next = try explicit("second")
        for pair in [[fallback, first], [first, fallback]] {
            var policy = TaskAlertSoundPolicy()
            XCTAssertNotNil(policy.consume([pair[0]], enabled: true, uptime: 0))
            XCTAssertNil(policy.consume([pair[1]], enabled: true, uptime: 3))
            XCTAssertEqual(policy.consume([next], enabled: true, uptime: 6), next.eventID)
        }
    }

    func testSetupChildrenAndSummaryUpdatesStayQuiet() throws {
        var policy = TaskAlertSoundPolicy()
        let row = task(.waiting(.input))
        let rows = [ActivityTaskRowPresentation(activity: row, unread: false, at: now)]
        let setup = IslandNotice(id: "setup", kind: .waitingForInput, title: "", detail: "")
        XCTAssertNil(Item(notice: setup, rows: rows, requests: []))
        var child = row
        child.updateParent("019a0000-0000-7000-8000-000000000002")
        XCTAssertNil(phase(child, .waitingForInput))
        let approval = request("child", kind: .approval)
        var application = ActivityApplicationState()
        application.replaceHarness(.codex, with: .init(activities: [child], requests: [approval]))
        let requestOnly = ActivityTaskPresentation(activities: [], requests: [approval], inbox: .init(), at: now)
        var attention = AttentionPolicy()
        let arrivals = application.alertItems(for: attention.requestNotices([approval]), tasks: requestOnly)
        XCTAssertTrue(arrivals.isEmpty)
        XCTAssertFalse(IslandAlertPresentation.summary(rows: rows, requests: [], excluding: "other").isEmpty)
        XCTAssertNil(policy.consume(application.alertItems(for: [], tasks: requestOnly), enabled: true, uptime: 1))
    }

    func testReconnectedHistoryIsQuietAndLaterLiveTurnSounds() throws {
        var attention = AttentionPolicy(), policy = TaskAlertSoundPolicy()
        _ = attention.activityNotices([], at: now)
        var restored = SessionActivity(id: thread, provider: .claude, sessionID: thread)
        restored.applyObservedTurn(.finished, id: "old", started: now, at: now, live: false)
        XCTAssertTrue(restored.isHistoricalCompletion)
        XCTAssertTrue(attention.activityNotices([restored], at: now).isEmpty)
        XCTAssertTrue(attention.requestNotices([request("restored").suppressingNotice()]).isEmpty)
        XCTAssertNil(policy.consume([try XCTUnwrap(phase(restored, .completed))], enabled: true, uptime: 0))
        var oldCall = request("old-call")
        oldCall.isBackfill = true
        XCTAssertNil(policy.consume([try item(oldCall)], enabled: true, uptime: 0))
        oldCall.isBackfill = false
        XCTAssertNil(policy.consume([try item(oldCall)], enabled: true, uptime: 3))
        let fresh = task(.finished, turn: "new")
        XCTAssertEqual(attention.activityNotices([fresh], at: now).count, 1)
        XCTAssertNotNil(policy.consume([try XCTUnwrap(phase(fresh, .completed))], enabled: true, uptime: 1))
    }

    func testAttachSnapshotOfAnAlreadyWaitingCodexThreadIsQuiet() throws {
        var policy = TaskAlertSoundPolicy(), row = SessionActivity(id: thread)
        row.applyRuntime(["method": "thread/observed", "threadId": thread, "status": "active",
                          "flags": ["waitingOnApproval"], "at": now.timeIntervalSince1970])
        XCTAssertEqual(row.phase, .waitingForInput)
        XCTAssertNil(policy.consume([try XCTUnwrap(phase(row, .waitingForInput))], enabled: true, uptime: 1))
        row.applyObservedTurn(.waiting(.input), id: "next", started: now, at: now.addingTimeInterval(1), live: true)
        XCTAssertNotNil(policy.consume([try XCTUnwrap(phase(row, .waitingForInput))], enabled: true, uptime: 2))
    }

    func testDotTurnBetweenEmptyCatalogAndFirstHistoryCanSound() throws {
        var policy = TaskAlertSoundPolicy(), state = DurableActivityState()
        state.setCatalog(.init(scope: "a", threadIDs: [], activeThreadIDs: [], pollStartedAt: now))
        let start = now.addingTimeInterval(1)
        let end = start.addingTimeInterval(2)
        state.setCatalog(.init(scope: "a", threadIDs: [thread], activeThreadIDs: [], pollStartedAt: now.addingTimeInterval(10)))
        let turn = DurableTurnHistory(threadID: thread, name: nil, turnID: "brief", rootTurnID: nil,
            status: .completed, startedAt: start, completedAt: end, report: nil)
        state.observe([turn], scope: "a", at: end.addingTimeInterval(10))
        let item = try XCTUnwrap(phase(try XCTUnwrap(state.activities.first), .completed))
        XCTAssertEqual(policy.consume([item], enabled: true, uptime: 15), item.eventID)

        state.setCatalog(.init(scope: "b", threadIDs: [thread], activeThreadIDs: [], pollStartedAt: end))
        state.observe([turn], scope: "b", at: end.addingTimeInterval(15))
        let prior = try XCTUnwrap(phase(try XCTUnwrap(state.activities.first), .completed))
        XCTAssertTrue(prior.isBackfill, "The new account has its own baseline")
    }

    func testCatalogHistoryAndNewlyObservedEndingGoThroughTheSameBatchRule() throws {
        var policy = TaskAlertSoundPolicy(), catalog = DurableActivityState()
        catalog.setCatalog(.init(scope: "scope", threadIDs: [thread], activeThreadIDs: [], pollStartedAt: now))
        func end(_ id: String, at time: Date) -> DurableTurnHistory {
            .init(threadID: thread, name: nil, turnID: id, rootTurnID: nil, status: .completed,
                  startedAt: time.addingTimeInterval(-1), completedAt: time, report: nil)
        }
        catalog.observe([end("prior", at: now)], scope: "scope", at: now)
        let prior = try XCTUnwrap(catalog.activities.first)
        XCTAssertNil(policy.consume([try XCTUnwrap(phase(prior, .completed))], enabled: true, uptime: 0))
        let later = now.addingTimeInterval(5)
        catalog.observe([end("new", at: later)], scope: "scope", at: later)
        let new = try XCTUnwrap(catalog.activities.first)
        XCTAssertNotNil(policy.consume([try XCTUnwrap(phase(new, .completed))], enabled: true, uptime: 5))
    }

    func testSnapshotRepairDoesNotSoundForARequestOrAnEndingMissedDuringTheGap() throws {
        var store = HarnessActivityStore(), policy = TaskAlertSoundPolicy()
        let source = HarnessSourceKey(provider: .codex, stream: "local", scope: "test")
        store.bind(.codex, generation: 1)
        XCTAssertEqual(store.accept(.init(source: source, generation: 1, sequence: 1, change: .baseline(.init()))), .accepted)
        XCTAssertEqual(store.accept(.init(source: source, generation: 1, sequence: 3, change: .delta(.init()))), .needsSnapshot)
        let restored = HarnessActivity(activities: [task(.finished)], requests: [request("missed")])
        XCTAssertEqual(store.accept(.init(source: source, generation: 1, sequence: 4, change: .snapshot(restored))), .accepted)
        let snapshot = try XCTUnwrap(store.snapshot(for: source))
        let end = try XCTUnwrap(snapshot.activities.first)
        let call = try XCTUnwrap(snapshot.requests.first)
        let arrivals = [try XCTUnwrap(phase(end, .completed)), try item(call)]
        XCTAssertNil(policy.consume(arrivals, enabled: true, uptime: 0))
    }

    func testSeparateApprovalPromptsInOneTurnCanReuseTheHookRoutingID() throws {
        var policy = TaskAlertSoundPolicy()
        let id = LocalActivityReader.approvalPrefix + thread + ":turn"
        var attention = AttentionPolicy()
        func approval(at offset: Double) throws -> Item {
            let call = request(id, kind: .approval, offset: offset)
            let notices = attention.requestNotices([call])
            XCTAssertEqual(notices.map(\.taskRequestID), [id])
            XCTAssertTrue(attention.requestNotices([call]).isEmpty)
            let row = ActivityTaskRowPresentation(activity: call.activity, unread: false, at: call.detectedAt)
            let notice = try XCTUnwrap(notices.first)
            return try XCTUnwrap(Item(notice: notice, rows: [row], requests: [call]))
        }
        let first = try approval(at: 0)
        let second = try approval(at: 4)
        XCTAssertNotNil(policy.consume([first], enabled: true, uptime: 0))
        XCTAssertNil(policy.consume([first], enabled: true, uptime: 2))
        XCTAssertNotNil(policy.consume([second], enabled: true, uptime: 4))
        XCTAssertNil(policy.consume([second], enabled: true, uptime: 6))
        let restored = request(id, kind: .approval, offset: 8)
        XCTAssertTrue(attention.requestNotices([restored.suppressingNotice()]).isEmpty)
        XCTAssertTrue(attention.requestNotices([restored]).isEmpty)
    }
}
