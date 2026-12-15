@testable import PacerEngineSupport
import Foundation
import XCTest
@testable import PacerCore

final class EngineTaskAlertTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func command(_ method: String, _ params: [String: Any] = [:]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "id": UUID().uuidString, "method": method, "params": params])
    }

    private func frame(_ activities: [SessionActivity], _ notices: [IslandNotice], requests: [PendingAttentionRequest] = [],
                       hidden: Bool = false) throws -> EngineSnapshot {
        var inbox = CompletionInbox()
        inbox.observe(activities, at: now, retention: 1800)
        let value = EngineSnapshot(sequence: 1, demo: true, activities: activities, requests: requests, sources: [], quota: [],
            notices: notices, inbox: inbox, hideProjects: hidden, now: now)
        return try JSONDecoder().decode(EngineSnapshot.self, from: JSONEncoder().encode(value))
    }

    private func notice(_ kind: IslandNotice.Kind, _ task: SessionActivity, request: String? = nil) -> IslandNotice {
        IslandNotice(id: "notice-" + task.id, kind: kind, title: "State", detail: "Fixture",
            taskActivityID: request == nil ? task.id : nil, taskRequestID: request)
    }

    func testEndingsCarryFormattedColumnsAndRedactBeforeEncoding() throws {
        var root = try XCTUnwrap(DemoScenario.alertTasks(at: now).first)
        root.applyObservedTitle("Synthetic private project", project: nil)
        let start = now.addingTimeInterval(-192)
        root.applyRuntime(["method": "turn/completed", "threadId": try XCTUnwrap(root.threadID),
                           "turnId": "demo-turn", "status": "completed", "at": now.timeIntervalSince1970])
        let completed = notice(.completed, root)
        let visible = try XCTUnwrap(frame([root], [completed]).notices.first?.alert)
        XCTAssertEqual(visible.name, "Synthetic private project")
        XCTAssertEqual(visible.taskId, root.id)
        XCTAssertEqual(visible.app, root.provider.rawValue)
        XCTAssertEqual(visible.module, root.provider.displayName)
        XCTAssertEqual(visible.date, now.timeIntervalSince1970)
        XCTAssertEqual(visible.layout, "centered")
        XCTAssertEqual(visible.kind, "completed")
        XCTAssertEqual(visible.status, L10n.text("island_alert.completed"))
        XCTAssertEqual(visible.columns.map(\.kind), ["status", "model", "speed", "time"])
        let speed = try XCTUnwrap(visible.columns.first { $0.kind == "speed" })
        XCTAssertEqual(speed.text, ActivityTaskRowPresentation.rateText(1920.0 / 25))
        let time = try XCTUnwrap(visible.columns.first { $0.kind == "time" })
        XCTAssertEqual(time.text, L10n.text("island_alert.time.minutes_seconds", 3, 12))
        let row = ActivityTaskRowPresentation(activity: root, unread: true, at: now)
        let model = try XCTUnwrap(visible.columns.first { $0.kind == "model" })
        XCTAssertEqual(model.text, row.model)
        XCTAssertEqual(model.effort, row.effort)
        XCTAssertEqual(visible.initialSummary, [])
        XCTAssertEqual(visible.alertAnnouncement, visible.announcement)

        let hidden = try XCTUnwrap(frame([root], [completed], hidden: true).notices.first?.alert)
        XCTAssertTrue(hidden.projectsHidden)
        XCTAssertEqual(hidden.name, L10n.text("activity.hidden_name"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(hidden), as: UTF8.self).contains(visible.name))

        root.applyObservedTurn(.interrupted(failed: false), id: "demo-turn", started: start, at: now, live: true)
        let interrupted = try XCTUnwrap(frame([root], [notice(.interrupted, root)]).notices.first?.alert)
        XCTAssertEqual(interrupted.kind, "interrupted")
        XCTAssertEqual(interrupted.status, L10n.text("island_alert.interrupted"))
        root.applyObservedTurn(.interrupted(failed: true), id: "failed-turn", started: start, at: now, live: true)
        let failed = try XCTUnwrap(frame([root], [notice(.completed, root)]).notices.first?.alert)
        XCTAssertEqual(failed.kind, "interrupted")
        XCTAssertEqual(failed.status, L10n.text("activity.failed"))
        XCTAssertTrue(failed.announcement.contains(failed.status))
    }

    func testPaletteCarriesCoreInksTintsAndRuleOpacity() throws {
        let palette = try XCTUnwrap(frame([], []).alertPalette)
        for light in [false, true] {
            let tone = light ? palette.light : palette.dark
            for kind in [IslandAlertPresentation.Kind.waiting, .completed, .interrupted] {
                XCTAssertEqual(tone.tints[kind.rawValue], IslandAlertPalette.tint(kind, light: light))
            }
            let inks: [IslandAlertPalette.Ink] = [.primary, .wing, .secondary, .tertiary, .quaternary]
            XCTAssertEqual([tone.primary, tone.wing, tone.secondary, tone.tertiary, tone.quaternary],
                           inks.map { IslandAlertPalette.ink($0, light: light) })
            for summary in [false, true] {
                let rule = summary ? tone.summaryRule : tone.columnRule
                let source = IslandAlertPalette.rule(summary: summary, light: light)
                XCTAssertEqual(rule.rgb, source.rgb)
                XCTAssertEqual(rule.opacity, source.opacity)
            }
        }
    }

    func testRequestOnlyRowsAndMissingTargets() throws {
        for kind in [PendingAttentionRequest.Kind.approval, .input, .decision] {
            let request = PendingAttentionRequest(id: kind.rawValue, threadID: "00000000-0000-4000-8000-000000000001",
                sourceHostID: nil, sourceName: nil, kind: kind, detectedAt: now)
            let row = request.activity
            let values = try frame([], [notice(.waitingForInput, row, request: request.id),
                notice(.waitingForInput, row, request: "missing"), notice(.lowQuota, row)], requests: [request]).notices
            let alert = try XCTUnwrap(values[0].alert)
            XCTAssertEqual(alert.kind, "waiting")
            XCTAssertEqual(alert.taskId, row.id)
            XCTAssertEqual(alert.status, kind.label)
            XCTAssertEqual(alert.date, now.timeIntervalSince1970)
            XCTAssertEqual(alert.columns.map(\.kind), ["status"])
            XCTAssertNil(values[1].alert)
            XCTAssertNil(values[2].alert)
        }
        let request = PendingAttentionRequest(id: "fallback", threadID: "00000000-0000-4000-8000-000000000001",
            sourceHostID: nil, sourceName: nil, kind: .approval, detectedAt: now)
        var task = request.activity
        task.applyObservedTurn(.waiting(.approval), id: "turn", started: now.addingTimeInterval(-5), at: now, live: true)
        let fallback = try XCTUnwrap(frame([task], [notice(.waitingForInput, task)]).notices.first?.alert)
        XCTAssertEqual(fallback.status, request.kind.label)
        XCTAssertEqual(fallback.columns.map(\.kind), ["status", "time"])
        let legacy = try JSONDecoder().decode(EngineNotice.self, from: Data(#"{"id":"old","kind":"completed","title":"Done","detail":""}"#.utf8))
        XCTAssertNil(legacy.alert)
    }

    func testChildrenDelegationsAndInternalReviewsCannotLead() throws {
        let root = try XCTUnwrap(DemoScenario.alertTasks(at: now).first)
        var child = root, delegated = root, review = root
        child.updateParent("00000000-0000-4000-8000-000000000002")
        delegated.setCodexOrigin(.init(embedded: true, ignored: false, delegated: true))
        let thread = try XCTUnwrap(root.threadID)
        review.applyRuntime(["method": "metadata", "threadId": thread, "source": "guardianReview", "at": now.timeIntervalSince1970])
        XCTAssertTrue(review.isInternalReview)
        let request = PendingAttentionRequest(id: "request", threadID: thread, sourceHostID: nil, sourceName: nil,
                                              kind: .approval, detectedAt: now)
        for task in [child, delegated, review] {
            let result = try frame([task], [notice(.completed, task), notice(.interrupted, task),
                notice(.waitingForInput, task, request: request.id)], requests: [request])
            XCTAssertTrue(result.notices.allSatisfy { $0.alert == nil })
        }
    }

    func testNewestRequestLeadsAndSummaryExcludesItsRow() throws {
        let tasks = DemoScenario.alertTasks(at: now)
        let requests = try tasks.enumerated().map { index, task in
            PendingAttentionRequest(id: "r\(index)", threadID: try XCTUnwrap(task.threadID), sourceHostID: task.sourceHostID,
                sourceName: nil, kind: .decision, detectedAt: now.addingTimeInterval(-Double(index)))
        }
        let notices = zip(tasks, requests).map { notice(.waitingForInput, $0.0, request: $0.1.id) }
        let result = try frame(tasks, notices, requests: requests)
        let leader = try XCTUnwrap(result.notices[0].alert)
        XCTAssertEqual(leader.date, now.timeIntervalSince1970)
        XCTAssertEqual(leader.columns.map(\.kind), ["status", "model", "speed", "time"])
        XCTAssertEqual(leader.initialSummary?.map(\.count), [2])
        XCTAssertEqual(leader.initialSummary?.map(\.kind), ["waiting"])
        let group = try XCTUnwrap(leader.initialSummary?.first)
        XCTAssertEqual(group.text, L10n.text("island_alert.summary.waiting", 2))
        XCTAssertTrue(try XCTUnwrap(leader.alertAnnouncement).contains(group.text))
        XCTAssertFalse(leader.announcement.contains(group.text))
        XCTAssertTrue(result.notices.dropFirst().allSatisfy { $0.alert != nil && $0.alert?.initialSummary == nil })
    }

    func testOtherFailuresKeepTheirOwnSummaryLabel() throws {
        var tasks = DemoScenario.alertTasks(at: now)
        tasks[0].applyObservedTurn(.finished, id: "demo-turn", started: now.addingTimeInterval(-12), at: now, live: true)
        tasks[1].applyObservedTurn(.interrupted(failed: true), id: "demo-turn", started: now.addingTimeInterval(-12), at: now, live: true)
        let request = PendingAttentionRequest(id: "approval", threadID: try XCTUnwrap(tasks[2].threadID),
            sourceHostID: nil, sourceName: nil, kind: .approval, detectedAt: now)
        let groups = try XCTUnwrap(frame(tasks, [notice(.completed, tasks[0])], requests: [request])
            .notices.first?.alert?.initialSummary)
        XCTAssertEqual(groups.map(\.kind), ["waiting", "interrupted"])
        XCTAssertEqual(groups.map(\.text), [L10n.text("island_alert.summary.waiting", 1), L10n.text("island_alert.summary.failed", 1)])
    }

    private func batch(_ tasks: [SessionActivity], _ notices: [IslandNotice], requests: [PendingAttentionRequest] = []) -> EngineAlertBatch {
        var inbox = CompletionInbox()
        inbox.observe(tasks, at: now, retention: 1800)
        let presentation = ActivityTaskPresentation(activities: tasks, requests: requests, inbox: inbox, options: .init(), at: now)
        return EngineAlertBatch(notices: notices, tasks: presentation, observed: tasks, hideProjects: false, at: now)
    }

    func testSoundConsumesMutedAndCloselySpacedRequests() {
        var policy = TaskAlertSoundPolicy()
        func arrivals(_ id: String, backfill: Bool = false) -> [IslandAlertPresentation.Item] {
            let request = PendingAttentionRequest(id: id, threadID: "00000000-0000-4000-8000-000000000001",
                sourceHostID: nil, sourceName: nil, kind: .approval, detectedAt: now, isBackfill: backfill)
            return batch([], [notice(.waitingForInput, request.activity, request: id)], requests: [request]).items
        }
        let restored = arrivals("restored", backfill: true)
        XCTAssertEqual(restored.count, 1)
        XCTAssertNil(policy.consume(restored, enabled: true, uptime: 0))
        XCTAssertNil(policy.consume(arrivals("restored"), enabled: true, uptime: 4))
        XCTAssertNil(policy.consume(arrivals("muted"), enabled: false, uptime: 5))
        XCTAssertNil(policy.consume(arrivals("muted"), enabled: true, uptime: 8))
        XCTAssertNotNil(policy.consume(arrivals("first"), enabled: true, uptime: 10))
        XCTAssertNil(policy.consume(arrivals("burst"), enabled: true, uptime: 11.999))
        XCTAssertNotNil(policy.consume(arrivals("next"), enabled: true, uptime: 12))
        XCTAssertNil(policy.consume(arrivals("burst"), enabled: true, uptime: 15))
    }

    func testSubagentEndingDoesNotSound() throws {
        var child = try XCTUnwrap(DemoScenario.alertTasks(at: now).first)
        child.updateParent("00000000-0000-4000-8000-000000000002")
        child.applyObservedTurn(.finished, id: "child-turn", started: now.addingTimeInterval(-2), at: now, live: true)
        var policy = TaskAlertSoundPolicy()
        XCTAssertNil(policy.consume(batch([child], [notice(.completed, child)]).items, enabled: true, uptime: 10))
    }

    func testSetAlertTaskSelectsUpdatesAndClears() async throws {
        let arrived = expectation(description: "demo completions")
        let capture = AlertFrames()
        let date = now
        let runtime = EngineRuntime(demo: true, now: { date }, output: { bytes in
            if capture.append(bytes) { arrived.fulfill() }
        }, demoAlert: .many, demoAlertSound: true)
        _ = await runtime.receive(try command("initialize", ["enabledProviders": ["codex"], "hideProjects": true, "taskAlertSound": true]))
        await fulfillment(of: [arrived], timeout: TestWait.limit)
        XCTAssertEqual(capture.soundCount, 1)
        let notice = try XCTUnwrap(capture.lead)
        let alert = try XCTUnwrap(notice.alert)
        _ = await runtime.receive(try command("setAlertTask", ["id": alert.taskId]))
        let selected = try XCTUnwrap(capture.last)
        XCTAssertEqual(selected.alertTaskId, alert.taskId)
        XCTAssertEqual(selected.alertNoticeId, notice.id)
        XCTAssertEqual(selected.alertSummary, alert.initialSummary)
        XCTAssertEqual(selected.alertSummary?.map(\.count), [2])
        XCTAssertEqual(selected.alertAnnouncement, alert.alertAnnouncement)
        _ = await runtime.receive(try command("markAllRead", ["snapshotSequence": selected.sequence]))
        XCTAssertEqual(capture.last?.alertSummary, [])
        XCTAssertEqual(capture.last?.alertAnnouncement, alert.announcement)
        _ = await runtime.receive(try command("setAlertTask", ["id": NSNull()]))
        XCTAssertNil(capture.last?.alertTaskId)
        XCTAssertNil(capture.last?.alertSummary)
        XCTAssertNil(capture.last?.alertAnnouncement)
        XCTAssertEqual(capture.soundCount, 1, "Republishing the selected or cleared alert must stay silent")
        await runtime.stop()
    }

    func testDemoApprovalRequiresBothTheFlagAndThePreference() async throws {
        let date = now
        for (optedIn, enabled) in [(false, true), (true, false), (true, true)] {
            let capture = AlertFrames()
            let runtime = EngineRuntime(demo: true, now: { date }, output: { _ = capture.append($0) },
                                        demoAlert: .approval, demoAlertSound: optedIn)
            _ = await runtime.receive(try command("initialize", ["enabledProviders": ["codex"], "taskAlertSound": enabled]))
            let arrived = try await TestWait.until { capture.lead != nil }
            XCTAssertTrue(arrived)
            XCTAssertEqual(capture.soundCount, optedIn && enabled ? 1 : 0)
            _ = await runtime.receive(try command("configure", ["taskAlertSound": true]))
            _ = await runtime.receive(try command("refresh"))
            XCTAssertEqual(capture.soundCount, optedIn && enabled ? 1 : 0)
            await runtime.stop()
        }
    }
}

final class AlertFrames: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [EngineSnapshot] = []
    private var sounds = 0
    var soundCount: Int { lock.withLock { sounds } }
    var last: EngineSnapshot? { lock.withLock { frames.last } }
    var lead: EngineNotice? { lock.withLock { frames.flatMap(\.notices).first { $0.alert?.initialSummary != nil } } }
    func append(_ data: Data) -> Bool {
        if let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any], message["type"] as? String == "taskAlertSound" {
            lock.withLock { sounds += 1 }
            return false
        }
        guard let frame = try? JSONDecoder().decode(EngineSnapshot.self, from: data) else { return false }
        lock.withLock { frames.append(frame) }
        return frame.notices.contains { $0.alert?.initialSummary != nil }
    }
}
