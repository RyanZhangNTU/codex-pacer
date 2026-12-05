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

    func testLocalHarnessEndingsAndReportedApprovalsReachTheSoundPolicy() {
        let samples: [(AgentProvider, (DemoTaskStage, Date) -> HarnessActivity)] = [
            (.kimiCode, DemoScenario.kimiTask), (.zcode, DemoScenario.zcodeTask),
            (.grokBuild, DemoScenario.grokBuildTask), (.miniMax, DemoScenario.miniMaxTask)
        ]
        for (provider, sample) in samples {
            var state = ActivityApplicationState(), policy = TaskAlertSoundPolicy()
            func arrivals(_ stage: DemoTaskStage, after seconds: TimeInterval) -> [Item] {
                let date = now.addingTimeInterval(seconds)
                state.replaceHarness(provider, with: sample(stage, date))
                let update = state.reconcile(at: date, retention: 300, visibility: .init())
                let tasks = state.presentation(at: date)
                return state.alertItems(for: update.notices, tasks: tasks)
            }
            XCTAssertTrue(arrivals(.thinking, after: 0).isEmpty)
            let waiting = arrivals(.tool, after: 3)
            if provider == .grokBuild {
                XCTAssertTrue(waiting.isEmpty, "A Grok Build tool stage supplies no approval request")
            } else {
                XCTAssertEqual(waiting.map(\.kind), [.waiting], provider.rawValue)
                XCTAssertNotNil(policy.consume(waiting, enabled: true, uptime: 3), provider.rawValue)
            }
            let ended = arrivals(.completed, after: 6)
            XCTAssertEqual(ended.map(\.kind), [.completed], provider.rawValue)
            XCTAssertNotNil(policy.consume(ended, enabled: true, uptime: 6), provider.rawValue)
            XCTAssertNil(policy.consume(ended, enabled: true, uptime: 9), provider.rawValue)
        }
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

    func testCatalogHistoryAndNewlyObservedEndingGoThroughTheSameBatchRule() throws {
        var policy = TaskAlertSoundPolicy(), catalog = DurableActivityState()
        catalog.setCatalog(.init(scope: "scope", threadIDs: [thread]))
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
        let first = try item(request(id, kind: .approval))
        let second = try item(request(id, kind: .approval, offset: 4))
        XCTAssertNotNil(policy.consume([first], enabled: true, uptime: 0))
        XCTAssertNil(policy.consume([first], enabled: true, uptime: 2))
        XCTAssertNotNil(policy.consume([second], enabled: true, uptime: 4))
    }
}
