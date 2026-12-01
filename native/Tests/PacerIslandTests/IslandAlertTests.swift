import AppKit
import XCTest
@testable import PacerCore
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class IslandAlertTests: XCTestCase {
    private lazy var defaultsName = testDefaultsName("island-alert")
    private func model(arguments: [String]? = nil) -> IslandModel {
        let defaults = UserDefaults(suiteName: defaultsName)!
        let folder = URL(fileURLWithPath: defaultsName).deletingLastPathComponent()
        defaults.set(folder.path, forKey: "codexHome")
        defaults.set(folder.path, forKey: "claudeHome")
        return IslandModel(demo: true, demoArguments: arguments, defaults: defaults,
                           installation: .init(codexInstalled: true, claudeInstalled: true), historyDirectory: folder)
    }

    private func request(_ number: Int, kind: PendingAttentionRequest.Kind = .approval) -> PendingAttentionRequest {
        .init(id: "call-\(number)", threadID: String(format: "019a0000-0000-7000-8000-%012d", number),
              sourceHostID: nil, sourceName: "Sample \(number)", kind: kind, detectedAt: Date())
    }

    func testConfirmedMainTaskEndingsOnlyAndAnnouncementOnce() async throws {
        defer { removeTestDefaults(defaultsName) }
        let model = model()
        model.close()
        XCTAssertFalse(model.defaults.bool(forKey: "systemNotifications"))
        var announced: [String] = []
        model.onAlertAnnouncement = { announced.append($0) }
        let now = Date().addingTimeInterval(-0.1)
        var history = request(1).activity
        history.applyObservedTurn(.finished, id: "old", started: now, at: now, live: false)
        model.receiveLocalUpdate([history], requests: [])
        XCTAssertNil(model.alert)

        var family = DemoScenario.subagentTasks(stage: .thinking, at: now)
        model.receiveLocalUpdate(family, requests: [])
        let child = family[1]
        let childRequest = PendingAttentionRequest(id: "child-request", threadID: try XCTUnwrap(child.threadID),
            sourceHostID: nil, sourceName: nil, kind: .approval, detectedAt: now)
        model.receiveLocalUpdate(family, requests: [childRequest])
        XCTAssertNil(model.alert)
        for i in 1..<family.count {
            family[i].applyObservedTurn(.finished, id: "demo-turn", started: now, at: now, live: true)
        }
        model.receiveLocalUpdate(family, requests: [])
        XCTAssertNil(model.alert)
        for (i, state) in [SessionActivity.ObservedTurnState.finished, .interrupted(failed: false), .interrupted(failed: true)].enumerated() {
            var task = request(i + 10).activity
            task.applyObservedTurn(.working(.thinking), id: "turn", started: now.addingTimeInterval(-192), at: now, live: true)
            model.receiveLocalUpdate([task], requests: [])
            task.applyObservedTurn(state, id: "turn", started: now.addingTimeInterval(-192), at: now, live: true)
            model.receiveLocalUpdate([task], requests: [])
            let alert = try XCTUnwrap(model.alert)
            XCTAssertEqual(alert.latest.activity.id, task.id)
            XCTAssertEqual(alert.latest.kind, i == 0 ? .completed : .interrupted)
            if i == 0 { XCTAssertEqual(alert.subtitle, L10n.text("island_alert.duration", L10n.text("duration.minutes_seconds", 3, 12))) }
            model.receiveLocalUpdate([task], requests: [])
            XCTAssertEqual(announced.count, i + 1)
            model.dismissAlert()
        }
        await model.shutdown()
    }

    func testWaitingPhaseWithoutAnExplicitRequestAndMixedReplacements() async throws {
        defer { removeTestDefaults(defaultsName) }
        let model = model()
        model.close()
        let now = Date().addingTimeInterval(-0.1)
        var task = request(1).activity
        task.applyObservedTurn(.working(.thinking), id: "turn", started: now, at: now, live: true)
        model.receiveLocalUpdate([task], requests: [])
        task.applyObservedTurn(.waiting(.approval), id: "turn", started: now, at: now, live: true)
        model.receiveLocalUpdate([task], requests: [])
        XCTAssertEqual(model.alert?.latest.kind, .waiting)
        XCTAssertEqual(model.alert?.subtitle, PendingAttentionRequest.Kind.approval.label)
        var other = request(2).activity
        other.applyObservedTurn(.finished, id: "other", started: now, at: now, live: true)
        model.receiveLocalUpdate([task, other], requests: [])
        let mixed = try XCTUnwrap(model.alert)
        XCTAssertEqual(mixed.title, L10n.text("island_alert.count.mixed", 2))
        XCTAssertEqual(mixed.latest.activity.id, other.id)
        XCTAssertEqual(mixed.latest.detail, L10n.text("island_alert.duration", L10n.text("duration.seconds", 0)))
        await model.shutdown()
    }

    func testSettingOpenPanelAndSuppressedRequestsStillAdvanceNoticeBaseline() async {
        defer { removeTestDefaults(defaultsName) }
        let model = model()
        let reply = request(1, kind: .input)
        model.observeAttentionRequests([reply])
        XCTAssertNil(model.alert)
        model.close()
        model.observeAttentionRequests([reply])
        XCTAssertNil(model.alert)
        model.islandAlertPopups = false
        model.observeAttentionRequests([request(2)])
        model.islandAlertPopups = true
        model.observeAttentionRequests([request(2)])
        XCTAssertNil(model.alert)
        model.observeAttentionRequests([request(3).suppressingNotice()])
        XCTAssertNil(model.alert)
        model.observeAttentionRequests([request(4, kind: .input)])
        XCTAssertEqual(model.alert?.latest.kind, .waiting)
        model.islandAlertPopups = false
        XCTAssertNil(model.alert)
        await model.shutdown()
    }

    func testNewestReplacesContentAndClickOpensItsConversation() async throws {
        defer { removeTestDefaults(defaultsName) }
        let model = model()
        model.close()
        let requests = (1...3).map { request($0) }
        model.observeAttentionRequests(Array(requests.prefix(1)))
        model.alertLanded()
        let firstDeadline = try XCTUnwrap(model.alertDeadline)
        model.observeAttentionRequests(requests)
        let alert = try XCTUnwrap(model.alert)
        XCTAssertTrue(model.alertHasLanded)
        XCTAssertTrue(firstDeadline.isCancelled)
        XCTAssertEqual(alert.items.count, 3)
        XCTAssertEqual(alert.latest.activity.id, requests[2].activity.id)
        XCTAssertEqual(alert.title, L10n.text("island_alert.count.waiting", 3))
        XCTAssertEqual(alert.subtitle, alert.items.reversed().map(\.name).joined(separator: " · "))
        var opened: String?
        model.onOpenActivity = { activity in opened = activity.id; return .openedConversation }
        model.clickAlert()
        try await TestWait.until { opened != nil }
        XCTAssertEqual(opened, requests[2].activity.id)
        XCTAssertNil(model.alert)
        XCTAssertFalse(model.expanded)
        await model.shutdown()
    }

    func testLandingHoverExitAndAttentionRestUseSingleDeadlines() async throws {
        defer { removeTestDefaults(defaultsName) }
        let model = model()
        model.close()
        model.isAttached = true
        model.islandHideMode = .always
        XCTAssertTrue(model.showsHiddenIsland)
        var delays: [Double] = []
        model.scheduleAlertWork = { seconds, _ in delays.append(seconds) }
        model.observeAttentionRequests([request(1)])
        XCTAssertTrue(delays.isEmpty)
        model.alertLanded()
        model.alertLanded()
        let retract = try XCTUnwrap(model.alertDeadline)
        XCTAssertEqual(delays, [5])
        model.hover(true)
        XCTAssertTrue(retract.isCancelled)
        let dwell = try XCTUnwrap(model.alertDeadline)
        model.hover(false)
        XCTAssertTrue(dwell.isCancelled)
        XCTAssertEqual(delays, [5, 0.4, 1.5])
        model.alertDeadline?.perform()
        XCTAssertNil(model.alert)
        XCTAssertFalse(model.showsHiddenIsland)
        XCTAssertFalse(model.expanded)
        XCTAssertEqual(model.pendingInputRequests.first?.kind, .approval)
        model.observeAttentionRequests([])
        XCTAssertTrue(model.showsHiddenIsland)
        await model.shutdown()
    }

    func testDwellInClickModeOpensPanelAtNewestTaskOnLaterPage() async {
        defer { removeTestDefaults(defaultsName) }
        let model = model()
        model.close()
        model.expandMode = .click
        model.scheduleAlertWork = { _, _ in }
        let requests = (1...7).map { request($0) }
        model.observeAttentionRequests(requests)
        model.hover(true)
        model.alertDeadline?.perform()
        XCTAssertTrue(model.expanded)
        XCTAssertNil(model.alert)
        XCTAssertEqual(model.alertTaskID, requests.last?.activity.id)
        XCTAssertEqual(model.alertTaskPage, 2)
        model.close()
        XCTAssertNil(model.alertTaskID)
        await model.shutdown()
    }

    func testMaterialFollowsTheSelectedDisplay() {
        for material in IslandAppearance.allCases {
            XCTAssertEqual(material.alertMaterial(camera: false), material)
            XCTAssertEqual(material.alertMaterial(camera: true), .classic)
            XCTAssertEqual(material.alertMaterial(camera: false).isLight, material == .liquidGlassLight)
        }
    }

    func testSingleDemoArgumentsShowTheSelectedTaskState() async throws {
        defer { removeTestDefaults(defaultsName) }
        for (argument, kind) in [("completed", IslandAlert.Kind.completed), ("interrupted", .interrupted), ("approval", .waiting)] {
            let model = model(arguments: ["--demo", "--demo-alert", argument])
            model.isAttached = true
            model.islandHideMode = .always
            model.start()
            try await TestWait.until { model.alert != nil }
            let alert = try XCTUnwrap(model.alert)
            XCTAssertEqual(alert.items.count, 1)
            XCTAssertEqual(alert.latest.kind, kind)
            XCTAssertTrue(model.visibleActivities.contains { $0.id == alert.latest.activity.id })
            model.dismissAlert()
            XCTAssertEqual(model.showsHiddenIsland, kind != .waiting)
            await model.shutdown()
        }
    }

    func testDemoManyLandsWithThreeActualTasksAndHoldsOnlyDismissal() async throws {
        defer { removeTestDefaults(defaultsName) }
        XCTAssertNil(DemoAlert(arguments: ["--demo-alert"]))
        XCTAssertNil(DemoAlert(arguments: ["--demo-alert", "unexpected"]))
        let model = model(arguments: ["--demo", "--demo-alert", "many", "--demo-alert-hold"])
        XCTAssertFalse(model.expanded)
        model.start()
        try await TestWait.until { model.alert != nil }
        let alert = try XCTUnwrap(model.alert)
        XCTAssertEqual(alert.items.count, 3)
        XCTAssertTrue(alert.items.allSatisfy { $0.kind == .completed && $0.activity.phase == .completed })
        XCTAssertEqual(alert.title, L10n.text("island_alert.count.completed", 3))
        model.alertLanded()
        XCTAssertNil(model.alertDeadline)
        model.hover(true)
        XCTAssertNotNil(model.alertDeadline)
        model.hover(false)
        XCTAssertNil(model.alertDeadline)
        await model.shutdown()
    }
}
