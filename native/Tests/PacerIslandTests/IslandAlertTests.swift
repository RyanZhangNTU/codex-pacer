import AppKit
import SwiftUI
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

    private func request(_ number: Int, kind: PendingAttentionRequest.Kind = .approval, detectedAt: Date = Date()) -> PendingAttentionRequest {
        .init(id: "call-\(number)", threadID: String(format: "019a0000-0000-7000-8000-%012d", number),
              sourceHostID: nil, sourceName: "Sample \(number)", kind: kind, detectedAt: detectedAt)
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
            if i == 0 { XCTAssertEqual(alert.latest.detail, L10n.text("island_alert.duration", L10n.text("duration.minutes_seconds", 3, 12))) }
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
        XCTAssertEqual(model.alert?.latest.status, PendingAttentionRequest.Kind.approval.label, "It names what the task waits for")
        var other = request(2).activity
        other.applyObservedTurn(.finished, id: "other", started: now, at: now, live: true)
        model.receiveLocalUpdate([task, other], requests: [])
        let mixed = try XCTUnwrap(model.alert)
        XCTAssertEqual(mixed.summary, [.init(kind: .waiting, count: 1)], "The earlier task moves to the summary")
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
        XCTAssertEqual(alert.latest.activity.id, requests[2].activity.id)
        XCTAssertEqual(alert.summary, [.init(kind: .waiting, count: 2)], "The newest holds the alert; the rest are counted")
        var opened: String?
        model.onOpenActivity = { activity in opened = activity.id; return .openedConversation }
        model.clickAlert()
        try await TestWait.until { opened != nil }
        XCTAssertEqual(opened, requests[2].activity.id)
        XCTAssertNil(model.alert)
        XCTAssertFalse(model.expanded)
        await model.shutdown()
    }

    func testDwellOpenedPanelStaysWhileThePointerIsOnTheAlertsPlace() async throws {
        defer { removeTestDefaults(defaultsName) }
        let model = model()
        model.close()
        var inside = true
        model.pointerInAlertArea = { inside }
        var dwells: [DispatchWorkItem] = []
        model.scheduleAlertWork = { _, work in dwells.append(work) }
        model.observeAttentionRequests([request(1)])
        model.hover(true)
        try XCTUnwrap(dwells.last).perform()
        XCTAssertTrue(model.expanded)
        XCTAssertTrue(model.alertHandoff)
        // The panel is narrower than the alert, so it opens out from under the pointer.
        model.hover(false)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(model.expanded, "Still on the alert's place, the pointer is still on the island")
        model.hover(true)
        XCTAssertFalse(model.alertHandoff, "Reaching the panel ends the hand-off")
        model.hover(false)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(model.expanded, "Leaving the panel closes it as usual")

        model.observeAttentionRequests([request(1), request(2)])
        model.hover(true)
        try XCTUnwrap(dwells.last).perform()
        XCTAssertTrue(model.expanded)
        model.hover(false)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(model.expanded)
        inside = false
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(model.expanded, "Leaving both starts the usual delay rather than closing at once")
        try await TestWait.until { !model.expanded }
        XCTAssertFalse(model.expanded, "Leaving the alert's place as well closes the panel")
        XCTAssertFalse(model.alertHandoff)
        await model.shutdown()
    }

    func testHidingProjectNamesTakesDownAnAlertThatNamesOne() async throws {
        defer { removeTestDefaults(defaultsName) }
        let model = model()
        model.close()
        model.observeAttentionRequests([request(1)])
        let shown = try XCTUnwrap(model.alert)
        XCTAssertNotEqual(shown.latest.name, L10n.text("activity.hidden_name"))
        model.applySettings(sourceChanged: false)
        XCTAssertNotNil(model.alert, "Other settings leave the alert up")

        model.defaults.set(true, forKey: "hideProjects")
        model.applySettings(sourceChanged: false)
        XCTAssertNil(model.alert, "The project name leaves the screen at once, as on Windows")

        model.observeAttentionRequests([request(1), request(2)])
        XCTAssertEqual(try XCTUnwrap(model.alert).latest.name, L10n.text("activity.hidden_name"))
        model.applySettings(sourceChanged: false)
        XCTAssertNotNil(model.alert, "An alert that already hides its name stays")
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

    func testCameraColumnsOmitMissingValuesAndWaitingShowsTheTurnSoFar() throws {
        let now = Date()
        let request = request(1, kind: .decision)
        var task = request.activity
        func item(kind: IslandNotice.Kind = .interrupted) throws -> IslandAlert.Item {
            let notice = IslandNotice(id: "test", kind: kind, title: "", detail: "", taskActivityID: task.id,
                taskRequestID: kind == .waitingForInput ? request.id : nil)
            let row = ActivityTaskRowPresentation(activity: task, unread: false, at: now)
            return try XCTUnwrap(IslandAlert.Item(notice: notice, rows: [row], requests: [request]))
        }
        let missing = try item()
        XCTAssertEqual(missing.model, task.provider.displayName, "The non-notch model fallback is preserved")
        XCTAssertEqual(missing.columns, [.status])
        task.applyObservedTurn(.interrupted(failed: true), id: "turn", started: now.addingTimeInterval(-3900),
            at: now, live: true, model: "gpt-6.1-sol")
        let modelWithoutEffort = try item()
        let modelName = ModelDisplay.name("gpt-6.1-sol", provider: .codex)
        XCTAssertEqual(modelWithoutEffort.status, L10n.text("activity.failed"))
        XCTAssertEqual(modelWithoutEffort.columns, [.status, .model(modelName, effort: nil),
            .time(L10n.text("island_alert.time.hours_minutes", 1, 5))])
        let waiting = try item(kind: .waitingForInput)
        XCTAssertEqual(waiting.status, request.kind.label)
        XCTAssertEqual(waiting.columns, [.status, .model(modelName, effort: nil),
            .time(L10n.text("island_alert.time.hours_minutes", 1, 5))], "A waiting task shows its turn so far, with no button")
    }

    func testCameraSnapshotsWeightedSettledSpeedAcrossInboxUpdates() throws {
        let now = Date(), start = now.addingTimeInterval(-192)
        var task = request(1).activity
        task.applyObservedTurn(.finished, id: "turn", started: start, at: now, live: true,
            model: "gpt-6.1-sol", effort: "high")
        var inbox = CompletionInbox()
        inbox.observe([task], at: now, retention: 60)
        func update(_ id: String, _ tokens: Int, _ begin: Double, _ end: Double, _ source: ResponsePerformance.Source) throws -> SessionPerformanceUpdate {
            let response = try XCTUnwrap(ResponsePerformance(responseID: id, turnID: "turn", outputTokens: tokens,
                startedAt: start.addingTimeInterval(begin), completedAt: start.addingTimeInterval(end), source: source))
            return try XCTUnwrap(SessionPerformanceUpdate(id: task.id, turnID: "turn", response: response,
                firstTokenLatency: nil, firstTokenReportedAt: nil))
        }
        let estimated = try update("first", 500, 0, 10, .observedRequest)
        let exact = try update("first", 600, 0, 10, .requestUsage)
        let last = try update("second", 200, 20, 25, .requestUsage)
        for update in [estimated, last, exact, last] { update.apply(to: &task) }
        inbox.updatePerformance([try XCTUnwrap(SessionPerformanceUpdate(task))])
        let notice = IslandNotice(id: "done", kind: .completed, title: "", detail: "", taskActivityID: task.id)
        func item() throws -> IslandAlert.Item {
            let rows = inbox.activities.map { ActivityTaskRowPresentation(activity: $0, unread: true, at: now) }
            return try XCTUnwrap(IslandAlert.Item(notice: notice, rows: rows, requests: []))
        }
        let snapshot = try item()
        let modelName = ModelDisplay.name("gpt-6.1-sol", provider: .codex)
        XCTAssertEqual(snapshot.columns, [.status, .model(modelName, effort: ModelDisplay.effortLabel("high")),
            .speed("53.3"), .time(L10n.text("island_alert.time.minutes_seconds", 3, 12))])
        XCTAssertEqual(snapshot.activity.responsePerformance?.tokensPerSecond, 40)
        inbox.updatePerformance([try update("third", 800, 30, 35, .requestUsage)])
        XCTAssertTrue(try item().columns.contains(.speed("80.0")))
        XCTAssertTrue(snapshot.columns.contains(.speed("53.3")))
    }

    func testCameraFallsBackToTheTaskRowSpeedWhenTheTurnHasNoSettledResponses() throws {
        let now = Date(), start = now.addingTimeInterval(-60)
        var task = request(1).activity
        task.applyObservedTurn(.finished, id: "old", started: start, at: now, live: true)
        let response = ResponsePerformance(responseID: "old-response", turnID: "old", outputTokens: 100,
            startedAt: start, completedAt: start.addingTimeInterval(5), source: .requestUsage)
        SessionPerformanceUpdate(id: task.id, turnID: "old", response: response,
            firstTokenLatency: nil, firstTokenReportedAt: nil)?.apply(to: &task)
        task.applyObservedTurn(.finished, id: "new", started: start.addingTimeInterval(12), at: now, live: true)
        let notice = IslandNotice(id: "done", kind: .completed, title: "", detail: "", taskActivityID: task.id)
        let row = ActivityTaskRowPresentation(activity: task, unread: true, at: now)
        XCTAssertEqual(row.rateText, "20.0")
        XCTAssertEqual(task.settledResponses, [])
        let item = try XCTUnwrap(IslandAlert.Item(notice: notice, rows: [row], requests: []))
        XCTAssertEqual(item.columns, [.status, .speed("20.0"), .time(L10n.text("island_alert.time.seconds", 48))])
    }

    func testCameraSummaryOrdersGroupsAndExcludesOwnReadAndChildTasks() throws {
        let now = Date()
        func row(_ number: Int, _ state: SessionActivity.ObservedTurnState, unread: Bool = true,
                 parent: String? = nil, attention: PendingAttentionRequest.Kind? = nil) -> ActivityTaskRowPresentation {
            var task = request(number).activity
            task.updateParent(parent)
            task.applyObservedTurn(state, id: "turn", started: now.addingTimeInterval(-10), at: now, live: unread)
            return ActivityTaskRowPresentation(activity: task, attention: attention, unread: unread, at: now)
        }
        let own = row(1, .finished)
        let waiting = row(2, .waiting(.approval))
        let failed = row(3, .interrupted(failed: true))
        let interrupted = row(4, .interrupted(failed: false))
        let finished = row(5, .finished)
        let read = row(6, .finished, unread: false)
        let child = row(7, .finished, parent: request(5).threadID)
        let pending = row(8, .working(.tool))
        let runningParent = row(9, .working(.tool), attention: .approval)
        let waitingChild = row(10, .waiting(.approval), parent: request(9).threadID)
        let handled = row(11, .working(.tool))
        let rows = [finished, child, read, own, failed, interrupted, waiting, pending, runningParent, waitingChild, handled]
        let groups = IslandAlert.summary(rows: rows, requests: [request(2), request(8), request(10), request(12)], excluding: own.activity.id)
        XCTAssertEqual(groups, [.init(kind: .waiting, count: 2), .init(kind: .interrupted, count: 2), .init(kind: .completed, count: 1)])
        XCTAssertEqual(groups[1].text, L10n.text("island_alert.summary.interrupted", 2))
        XCTAssertEqual(IslandAlert.summary(rows: [failed], requests: [], excluding: own.activity.id).first?.text,
                       L10n.text("island_alert.summary.failed", 1))
    }

    func testCameraShowsNewestArrivalAndUpdatesSummaryWithoutAnnouncingAgain() async throws {
        defer { removeTestDefaults(defaultsName) }
        let model = model()
        model.close()
        model.screenNotchSize = CGSize(width: 186, height: 32)
        var announcements: [String] = []
        model.onAlertAnnouncement = { announcements.append($0) }
        let older = request(1, kind: .input, detectedAt: model.now.addingTimeInterval(-1))
        let newest = request(2, kind: .decision, detectedAt: model.now)
        model.observeAttentionRequests([newest, older])
        let alert = try XCTUnwrap(model.alert)
        XCTAssertEqual(alert.latest.activity.id, newest.activity.id)
        XCTAssertEqual(alert.summary, [.init(kind: .waiting, count: 1)])
        XCTAssertEqual(announcements, [alert.announcement])
        XCTAssertTrue(announcements[0].contains(alert.latest.name))
        XCTAssertTrue(announcements[0].contains(AgentProvider.codex.displayName))
        XCTAssertTrue(announcements[0].contains(alert.summary[0].text))
        XCTAssertFalse(announcements[0].contains(older.sourceName!))
        model.observeAttentionRequests([newest])
        XCTAssertEqual(model.alert?.id, alert.id)
        XCTAssertEqual(model.alert?.summary, [])
        XCTAssertEqual(announcements.count, 1)
        await model.shutdown()
    }

    func testStatusMarkDrawsItselfOnceAndStays() async throws {
        defer { removeTestDefaults(defaultsName) }
        let model = model()
        model.close()
        let now = Date().addingTimeInterval(-0.1)
        var task = request(1).activity
        task.applyObservedTurn(.working(.thinking), id: "turn", started: now.addingTimeInterval(-30), at: now, live: true)
        model.receiveLocalUpdate([task], requests: [])
        task.applyObservedTurn(.finished, id: "turn", started: now.addingTimeInterval(-30), at: now, live: true)
        model.receiveLocalUpdate([task], requests: [])
        let completed = try XCTUnwrap(model.alert)
        XCTAssertEqual(completed.latest.kind, .completed)
        let size = IslandAlertMotion.size()
        var motion = IslandTransition(from: .resting(at: CGRect(x: 36, y: 34, width: 300, height: 38),
                                                      rest: .bar, hasBlackHeader: false),
                                      to: CGRect(origin: .zero, size: size), rest: .alert, hasBlackHeader: false, start: 0)
        // Opaque pixels in the status disc: the drawn part of the check.
        func inked(at time: Double) throws -> Int {
            let face = try XCTUnwrap(motion.sample(at: time).alert)
            let icon = IslandAlertStatusIcon(kind: completed.latest.kind, tint: completed.latest.kind.tint(light: false), face: face)
            let renderer = ImageRenderer(content: icon)
            renderer.scale = 4
            let pixels = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            return (0..<pixels.pixelsWide).reduce(0) { count, x in
                count + (0..<pixels.pixelsHigh).filter { (pixels.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.7 }.count
            }
        }
        XCTAssertEqual(try inked(at: 0.22), 0)
        let half = try inked(at: 0.33), whole = try inked(at: 0.6)
        XCTAssertGreaterThan(half, 0)
        XCTAssertGreaterThan(whole, half)
        XCTAssertEqual(try inked(at: 6), whole)
        await model.shutdown()
    }

    func testDepthCompositesAboveGlassAndPaintsAmberOnlyBelowShell() throws {
        final class Shell: NSPanel {
            var depthOrder: NSWindow.OrderingMode?
            override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode) {
                depthOrder = place
                super.addChildWindow(childWin, ordered: place)
            }
        }
        _ = NSApplication.shared
        let shell = Shell(contentRect: NSRect(x: -2000, y: 100, width: 372, height: 72),
                          styleMask: .borderless, backing: .buffered, defer: false)
        let panel = IslandAlertDepthPanel(above: shell)
        defer { shell.removeChildWindow(panel); panel.close() }
        XCTAssertEqual(shell.depthOrder, .above)
        XCTAssertTrue(panel.ignoresMouseEvents)
        let shape = UnevenRoundedRectangle(bottomLeadingRadius: 30, bottomTrailingRadius: 30)
        for light in [false, true] {
            let tint = NSColor(IslandAlert.Kind.waiting.tint(light: light))
            panel.show(shell: shell.frame, shape: shape, depth: 1, glow: 0.4, tint: tint)
            let view = try XCTUnwrap(panel.contentView)
            let width = Int(view.bounds.width), height = Int(view.bounds.height)
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            let bottom = Int(view.bounds.maxY - panel.convertFromScreen(shell.frame).minY)
            // The bitmap starts at the top. A neutral shadow can occupy the
            // space beside the shell, but every pixel of tint must be below it.
            XCTAssertFalse(stride(from: 0, to: bottom * width * 4, by: 4).contains { bytes[$0] > 0 })
            let amber = light ? (r: 181.0, g: 105.0, b: 15.0) : (r: 240.0, g: 178.0, b: 96.0)
            for x in [width / 2 - 110, width / 2, width / 2 + 110] {
                let i = ((bottom + 4) * width + x) * 4
                XCTAssertGreaterThan(bytes[i], 0)
                XCTAssertEqual(Double(bytes[i + 1]) / Double(bytes[i]), amber.g / amber.r, accuracy: 0.03)
                XCTAssertEqual(Double(bytes[i + 2]) / Double(bytes[i]), amber.b / amber.r, accuracy: 0.03)
            }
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
            XCTAssertEqual(alert.latest.kind, kind)
            XCTAssertNotNil(alert.latest.activity.modelName)
            XCTAssertNotNil(alert.latest.activity.reasoningEffort)
            XCTAssertNotNil(alert.latest.activity.turnStartedAt)
            XCTAssertEqual(alert.latest.activity.settledResponses.count, 2)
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
        model.screenNotchSize = CGSize(width: 186, height: 32)
        XCTAssertFalse(model.expanded)
        model.start()
        try await TestWait.until { model.alert != nil }
        let alert = try XCTUnwrap(model.alert)
        XCTAssertEqual(alert.latest.kind, .completed)
        XCTAssertEqual(alert.latest.name, L10n.text("demo.review_notes"))
        XCTAssertEqual(alert.summary, [.init(kind: .waiting, count: 1), .init(kind: .completed, count: 2)])
        XCTAssertTrue(alert.latest.columns.contains(.speed("76.8")))
        model.alertLanded()
        XCTAssertNil(model.alertDeadline)
        model.hover(true)
        XCTAssertNotNil(model.alertDeadline)
        model.hover(false)
        XCTAssertNil(model.alertDeadline)
        await model.shutdown()
    }
}
