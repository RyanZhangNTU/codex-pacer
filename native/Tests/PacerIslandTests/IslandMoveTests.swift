import AppKit
import PacerMacSupport
import XCTest
@testable import PacerCore
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class IslandMoveTests: XCTestCase {
    private func fixture() throws -> (IslandModel, UserDefaults, String, URL) {
        let name = testDefaultsName("island-move-tests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-island-move-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults.set(directory.path, forKey: "codexHome")
        defaults.set(directory.path, forKey: "claudeHome")
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults,
            installation: .init(codexInstalled: false, claudeInstalled: false),
            historyDirectory: directory,
            completionDismissalStore: CompletionDismissalStore(fileURL: directory.appendingPathComponent("dismissals.json")))
        return (model, defaults, name, directory)
    }

    /// AppKit can run the panel and its drag handlers in a headless test session.
    private final class TestScreen: NSScreen {
        var secondary = false
        override var frame: NSRect { NSRect(x: secondary ? -1280 : 0, y: 0, width: 1280, height: 800) }
        override var visibleFrame: NSRect { frame }
        override var localizedName: String { secondary ? "Left" : "Test display" }
        override var safeAreaInsets: NSEdgeInsets { NSEdgeInsets() }
        override var maximumFramesPerSecond: Int { 0 }
        override var deviceDescription: [NSDeviceDescriptionKey: Any] {
            secondary ? [NSDeviceDescriptionKey("NSScreenNumber"): NSNumber(value: 987654)] : [:]
        }
        override func isEqual(_ object: Any?) -> Bool { self === object as AnyObject? }
        override var hash: Int { ObjectIdentifier(self).hashValue }
    }

    func testPointerDisplayResolution() {
        let main = TestScreen(), left = TestScreen()
        left.secondary = true
        let screens = [main, left], point = CGPoint(x: -1, y: 30)
        XCTAssertEqual(DisplayIdentity.following(point, among: screens, current: 0, held: false), left)
        XCTAssertEqual(DisplayIdentity.following(point, among: screens, current: 0, held: true), main)
        XCTAssertEqual(DisplayIdentity.following(nil, among: screens, current: 987654, held: false), left)
        XCTAssertEqual(DisplayIdentity.following(point, among: [main], current: 987654, held: true), main)
        XCTAssertEqual(DisplayIdentity.following(CGPoint(x: 300, y: main.frame.maxY), among: screens, current: 987654, held: false), main,
                       "The menu bar's top edge is still this display")
        XCTAssertNil(DisplayIdentity.following(point, among: [], current: nil, held: false))
    }

    func testFollowPointerSamplesOnlyDesktopEventsAndRestoresEachPlace() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.close()
        let main = TestScreen(), left = TestScreen()
        left.secondary = true
        var screens = [main, left]
        let here = CGPoint(x: 300, y: 400), there = CGPoint(x: -500, y: 400)
        var pointer = there, reads = 0
        let spot = IslandPlacement(edge: .bottom, x: 0.3, y: 1)
        var memory = IslandScreenMemory()
        memory.remember(.init(mode: .floating, placement: spot), for: DisplayIdentity.key(left, among: screens),
                        name: left.localizedName, at: Date())
        memory.save(to: defaults)
        let controller = PanelController(model: model, screens: { screens }, pointerLocation: { reads += 1; return pointer },
                                         makeDisplayLink: { _, _, _ in nil })
        defer { controller.stop() }
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.title == "Codex Pacer" && $0.isVisible })
        controller.followPointer()
        XCTAssertFalse(model.followsPointer)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(model.currentDisplayName, main.localizedName)
        defaults.set("followPointer", forKey: "displaySelection")
        controller.layout()
        XCTAssertEqual(model.currentDisplayName, left.localizedName)
        XCTAssertEqual(IslandPlacement.load(from: defaults), spot)
        XCTAssertLessThan(panel.frame.maxX, 0)
        pointer = here
        controller.layout()
        XCTAssertEqual(model.currentDisplayName, left.localizedName, "An ordinary layout never follows motion")
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: here, modifierFlags: [],
            timestamp: 1, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        NSApplication.shared.sendEvent(click)
        XCTAssertEqual(model.currentDisplayName, main.localizedName)
        XCTAssertGreaterThan(panel.frame.minX, 0)
        XCTAssertNil(IslandPlacement.load(from: defaults))
        let workspace = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                      NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            pointer = pointer == here ? there : here
            workspace.post(name: event, object: nil)
            let expected = pointer == here ? main : left
            try await TestWait.until { model.currentDisplayName == expected.localizedName }
            XCTAssertEqual(IslandPlacement.load(from: defaults), expected == left ? spot : nil)
        }
        pointer = there
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await TestWait.until { model.currentDisplayName == left.localizedName }
        pointer = CGPoint(x: 0, y: -100)
        controller.followPointer()
        XCTAssertEqual(model.currentDisplayName, left.localizedName)
        screens = [main]
        let before = reads
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await TestWait.until { model.currentDisplayName == main.localizedName }
        controller.followPointer()
        XCTAssertEqual(reads, before)
        defaults.set(false, forKey: IslandScreenMemory.enabledKey)
        screens = [main, left]
        pointer = there
        controller.layout(animated: false, checkPointer: true)
        XCTAssertEqual(model.currentDisplayName, left.localizedName)
        XCTAssertNil(IslandPlacement.load(from: defaults), "Both displays share the main display's place")
        XCTAssertNil(defaults.object(forKey: "displayID"))
        XCTAssertNil(defaults.object(forKey: "displayUUID"))
        await model.shutdown()
    }

    func testFollowPointerHoldsPanelDragAndAlertUntilRelease() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.close()
        IslandDisplayMode.floating.save(to: defaults)
        defaults.set("followPointer", forKey: "displaySelection")
        let main = TestScreen(), left = TestScreen()
        left.secondary = true
        let here = CGPoint(x: 300, y: 400), there = CGPoint(x: -500, y: 400)
        var pointer = here
        let controller = PanelController(model: model, screens: { [main, left] }, pointerLocation: { pointer },
                                         mediaTime: { 0 }, makeDisplayLink: { _, _, _ in nil })
        defer { controller.stop() }
        for pinned in [false, true] {
            model.pinned = pinned
            model.setExpanded(true)
            let before = model.currentDisplayName
            pointer = pointer == here ? there : here
            controller.followPointer()
            XCTAssertEqual(model.currentDisplayName, before)
            model.close()
            XCTAssertEqual(model.currentDisplayName, pointer == here ? main.localizedName : left.localizedName)
        }
        model.scheduleAlertWork = { _, _ in }
        pointer = there
        model.observeAttentionRequests([PendingAttentionRequest(id: "follow", threadID: "019a0000-0000-7000-8000-000000000001",
            sourceHostID: nil, sourceName: nil, kind: .approval, detectedAt: model.now)])
        XCTAssertEqual(model.currentDisplayName, left.localizedName)
        controller.advanceMotion(to: 1)
        XCTAssertTrue(model.alertHasLanded)
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.title == "Codex Pacer" && $0.isVisible })
        XCTAssertLessThan(panel.frame.maxX, 0)
        pointer = here
        controller.followPointer()
        XCTAssertEqual(model.currentDisplayName, left.localizedName)
        model.dismissAlert()
        XCTAssertEqual(model.currentDisplayName, main.localizedName)
        XCTAssertGreaterThan(panel.frame.minX, 0)
        pointer = there
        model.onBeginMove?(CGPoint(x: 0.5, y: 0.5))
        XCTAssertTrue(model.islandMoving)
        controller.followPointer()
        XCTAssertEqual(model.currentDisplayName, main.localizedName)
        model.onEndMoveGesture?()
        XCTAssertEqual(model.currentDisplayName, left.localizedName)
        let dropped = try XCTUnwrap(IslandPlacement.load(from: defaults))
        XCTAssertEqual(IslandScreenMemory.load(from: defaults).place(for: DisplayIdentity.key(left, among: [main, left]))?.placement, dropped)
        XCTAssertTrue(model.followsPointer)
        XCTAssertNil(defaults.object(forKey: "displayID"))
        XCTAssertNil(defaults.object(forKey: "displayUUID"))
        await model.shutdown()
    }

    func testHiddenFramesAndFeedbackKeepTheTopEdgeAndCameraCenter() {
        let bar = CGRect(x: -825, y: 240, width: 250, height: 32)
        let camera = CGRect(x: -790, y: 245, width: 181, height: 27)
        XCTAssertEqual(IslandHiddenGeometry.frame(bar: bar, edge: nil, camera: nil, feedback: false), CGRect(x: -722, y: 267.5, width: 44, height: 4.5))
        XCTAssertEqual(IslandHiddenGeometry.frame(bar: bar, edge: nil, camera: nil, feedback: true), CGRect(x: -726, y: 266, width: 52, height: 6))
        XCTAssertEqual(IslandHiddenGeometry.frame(bar: bar, edge: nil, camera: camera, feedback: false), camera)
        XCTAssertEqual(IslandHiddenGeometry.frame(bar: bar, edge: nil, camera: camera, feedback: true),
                       CGRect(x: camera.midX - 99, y: camera.maxY - 37, width: 198, height: 37))
    }

    func testPanelWindowMorphsFromHiddenToAttentionBarAndDirectlyToOpen() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.close()
        model.islandAlertPopups = false // Exercise the persistent attention bar directly.
        model.expandMode = .click
        model.islandHideMode = .always
        IslandDisplayMode.notch.save(to: defaults)
        let screen = TestScreen()
        let controller = PanelController(model: model, screens: { [screen] }, makeDisplayLink: { _, _, _ in nil })
        defer { controller.stop() }
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.title == "Codex Pacer" && $0.isVisible })
        let hidden = panel.frame
        XCTAssertEqual(hidden.width, 44)
        let approval = PendingAttentionRequest(id: "approval", threadID: "019a0000-0000-7000-8000-000000000001",
                                              sourceHostID: nil, sourceName: nil, kind: .approval, detectedAt: model.now)
        for opening in [false, true] {
            if opening { model.barClicked() } else { model.observeAttentionRequests([approval]) }
            controller.advanceMotion(to: CACurrentMediaTime() + 0.03)
            let early = panel.frame
            controller.advanceMotion(to: CACurrentMediaTime() + 2)
            XCTAssertGreaterThan(early.width, hidden.width)
            XCTAssertGreaterThan(early.height, hidden.height)
            XCTAssertEqual(early.maxY, hidden.maxY)
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                XCTAssertLessThan(early.width, panel.frame.width)
                XCTAssertLessThan(early.height, panel.frame.height)
            }
            if opening { model.close() } else { model.observeAttentionRequests([]) }
            controller.advanceMotion(to: CACurrentMediaTime() + 2)
            XCTAssertEqual(panel.frame, hidden)
        }
        await model.shutdown()
    }

    func testReplacementKeepsTheHiddenLineTimelineAndRetractsToTheAttentionBar() async throws {
        let (model, _, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.close()
        model.expandMode = .click
        model.islandHideMode = .always
        IslandDisplayMode.notch.save(to: model.defaults)
        var time = 0.0
        let screen = TestScreen()
        let controller = PanelController(model: model, screens: { [screen] }, mediaTime: { time },
                                         makeDisplayLink: { _, _, _ in nil })
        defer { controller.stop() }
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.title == "Codex Pacer" && $0.isVisible })
        let first = PendingAttentionRequest(id: "one", threadID: "019a0000-0000-7000-8000-000000000001",
            sourceHostID: nil, sourceName: nil, kind: .input, detectedAt: model.now)
        let second = PendingAttentionRequest(id: "two", threadID: "019a0000-0000-7000-8000-000000000002",
            sourceHostID: nil, sourceName: nil, kind: .approval, detectedAt: model.now.addingTimeInterval(0.1))
        model.scheduleAlertWork = { _, _ in }
        model.observeAttentionRequests([first])
        time = 0.21
        controller.advanceMotion(to: time)
        model.observeAttentionRequests([first, second])
        time = 0.28
        controller.advanceMotion(to: time)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Still the first entrance at 0.28 s, nearly full size. Restarting
            // at the second arrival would put it back near the line.
            XCTAssertGreaterThan(panel.frame.width, 340)
            XCTAssertGreaterThan(panel.frame.height, 60)
        }
        time = 1.2
        controller.advanceMotion(to: time)
        XCTAssertEqual(panel.frame.size, IslandAlertMotion.size(summary: true))
        XCTAssertEqual(panel.frame.maxY, screen.frame.maxY)
        XCTAssertEqual(model.alert?.summary, [.init(kind: .waiting, count: 1)])
        XCTAssertTrue(model.alertHasLanded)
        try XCTUnwrap(model.alertDeadline).perform()
        controller.advanceMotion(to: 2)
        XCTAssertNil(model.alert)
        XCTAssertEqual(panel.frame.height, model.topHeight)
        XCTAssertFalse(model.showsHiddenIsland)
        await model.shutdown()
    }

    func testCameraAlertStaysCenteredOnOffCenterHousingAsSummaryChanges() async throws {
        let (model, _, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.close()
        let screen = TestScreen()
        var time = 0.0
        let controller = PanelController(model: model, screens: { [screen] }, mediaTime: { time },
                                         makeDisplayLink: { _, _, _ in nil },
                                         hardwareCameraFrame: { _ in CGRect(x: 507, y: 768, width: 186, height: 32) })
        defer { controller.stop() }
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.title == "Codex Pacer" && $0.isVisible })
        let newest = PendingAttentionRequest(id: "latest", threadID: "019a0000-0000-7000-8000-000000000001",
            sourceHostID: nil, sourceName: nil, kind: .approval, detectedAt: model.now)
        let other = PendingAttentionRequest(id: "other", threadID: "019a0000-0000-7000-8000-000000000002",
            sourceHostID: nil, sourceName: nil, kind: .input, detectedAt: model.now.addingTimeInterval(-1), suppressesNotice: true)
        model.scheduleAlertWork = { _, _ in }
        model.observeAttentionRequests([newest])
        time = 1
        controller.advanceMotion(to: time)
        let base = CGRect(x: 310, y: 714, width: 580, height: 86)
        XCTAssertEqual(panel.frame, base)
        let deadline = try XCTUnwrap(model.alertDeadline)
        model.observeAttentionRequests([newest, other])
        XCTAssertEqual(panel.frame, base)
        time = 1.12
        controller.advanceMotion(to: time)
        XCTAssertEqual(panel.frame.midX, 600)
        XCTAssertEqual(panel.frame.maxY, 800)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertGreaterThan(panel.frame.height, 86)
            XCTAssertLessThan(panel.frame.height, 112)
        }
        time = 2
        controller.advanceMotion(to: time)
        XCTAssertEqual(panel.frame, CGRect(x: 310, y: 688, width: 580, height: 112))
        model.observeAttentionRequests([newest])
        time = 3
        controller.advanceMotion(to: time)
        XCTAssertEqual(panel.frame, base)
        XCTAssertTrue(model.alertDeadline === deadline)
        await model.shutdown()
    }

    func testFloatingTopCenterAlertGrowsAroundTheBarNotFromAnEdge() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.resetIslandPlacement()
        XCTAssertEqual(IslandDisplayMode.load(from: defaults), .floating)
        model.close()
        let screen = TestScreen()
        var time = 0.0
        let controller = PanelController(model: model, screens: { [screen] }, mediaTime: { time },
                                         makeDisplayLink: { _, _, _ in nil }, hardwareCameraFrame: { _ in .zero })
        defer { controller.stop() }
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.title == "Codex Pacer" && $0.isVisible })
        XCTAssertFalse(model.isAttached)
        XCTAssertNil(model.dockedEdge, "Back at the top centre, the bar floats below the top edge")
        let bar = panel.frame
        XCTAssertLessThan(bar.maxY, screen.visibleFrame.maxY)
        model.scheduleAlertWork = { _, _ in }
        model.observeAttentionRequests([PendingAttentionRequest(id: "latest", threadID: "019a0000-0000-7000-8000-000000000001",
            sourceHostID: nil, sourceName: nil, kind: .approval, detectedAt: model.now)])
        time = 1
        controller.advanceMotion(to: time)
        let size = IslandAlertMotion.size(summary: false)
        XCTAssertEqual(panel.frame.size, size)
        XCTAssertEqual(panel.frame.midX, bar.midX)
        // Grown around the bar and kept on screen, instead of hanging from a top edge it doesn't touch.
        XCTAssertEqual(panel.frame.maxY, min(screen.visibleFrame.maxY, bar.midY + size.height / 2))
        XCTAssertGreaterThan(panel.frame.maxY, bar.maxY)
        await model.shutdown()
    }

    func testHidePreferencesAndAttentionChangeTheBarLive() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.close()
        model.isAttached = true
        XCTAssertEqual(model.islandHideMode, .never)
        XCTAssertFalse(model.showsHiddenIsland)
        XCTAssertTrue(model.islandAlertPopups)
        var layouts: [Bool] = []
        model.onLayoutChange = { layouts.append(model.showsHiddenIsland) }
        model.islandHideMode = .always
        model.islandAlertPopups = false
        XCTAssertEqual(defaults.string(forKey: "islandHideMode"), "always")
        let reopened = IslandModel(demo: true, demoArguments: nil, defaults: defaults)
        XCTAssertEqual(reopened.islandHideMode, .always)
        XCTAssertFalse(reopened.islandAlertPopups)
        await reopened.shutdown()
        XCTAssertEqual(layouts, [true])
        let reply = PendingAttentionRequest(id: "reply", threadID: "019a0000-0000-7000-8000-000000000001", sourceHostID: nil, sourceName: nil,
                                            kind: .input, detectedAt: model.now)
        let approval = PendingAttentionRequest(id: "approval", threadID: "019a0000-0000-7000-8000-000000000002", sourceHostID: nil, sourceName: nil,
                                               kind: .approval, detectedAt: model.now)
        model.observeAttentionRequests([reply, approval])
        for mode in IslandHideMode.allCases {
            model.islandHideMode = mode
            XCTAssertFalse(model.showsHiddenIsland, "Attention wins in \(mode) mode")
        }
        model.observeAttentionRequests([approval])
        XCTAssertFalse(model.showsHiddenIsland)
        model.observeAttentionRequests([])
        XCTAssertEqual(layouts, [true, false, true])
        // A provider can report a waiting phase without a separate request.
        var waiting = reply.activity
        waiting.applyObservedTurn(.waiting(.input), id: "turn", started: model.now, at: model.now, live: true)
        model.applyActivityUpdate(.init(activities: [waiting], requests: [], notices: [], latestFirstOutputLatency: nil))
        XCTAssertFalse(model.showsHiddenIsland)
        let beforeSwap = layouts.count
        model.applyActivityUpdate(.init(activities: [], requests: [approval], notices: [], latestFirstOutputLatency: nil))
        XCTAssertEqual(layouts.count, beforeSwap, "Swapping attention sources keeps the full bar in place")
        model.applyActivityUpdate(.init(activities: [], requests: [], notices: [], latestFirstOutputLatency: nil))
        XCTAssertTrue(model.showsHiddenIsland)
        model.islandHideMode = .never
        XCTAssertEqual(layouts.last, false)
        XCTAssertEqual(defaults.string(forKey: "islandHideMode"), "never")
        defaults.set("future", forKey: "islandHideMode")
        XCTAssertEqual(IslandHideMode.load(from: defaults), .never)
        model.onLayoutChange = nil
        await model.shutdown()
    }

    func testIdleKeepsRunningTasksAndUnreadResultsUntilReadOrExpired() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.close()
        model.isAttached = true
        model.islandHideMode = .idle
        XCTAssertTrue(model.showsHiddenIsland)
        model.activities = [DemoScenario.claudeTask(stage: .thinking, at: model.now)]
        XCTAssertFalse(model.showsHiddenIsland)
        model.islandHideMode = .always
        XCTAssertTrue(model.showsHiddenIsland)
        model.isAttached = false
        XCTAssertFalse(model.showsHiddenIsland)
        model.islandHideMode = .idle
        model.activities = []
        XCTAssertFalse(model.showsHiddenIsland)
        model.isAttached = true
        let ended = DemoScenario.claudeTask(stage: .completed, at: model.now)
        model.completionInbox.observe([ended], at: model.now, retention: model.completedRetention)
        model.activities = [ended]
        XCTAssertTrue(model.isUnreadCompletion(ended))
        XCTAssertFalse(model.showsHiddenIsland)
        model.markAllRead()
        XCTAssertTrue(model.showsHiddenIsland)

        defaults.set(5, forKey: "completedRetentionMinutes")
        let expiring = DemoScenario.tasks(stage: .completed, at: Date().addingTimeInterval(-299)).first!
        model.completionInbox.observe([expiring], at: model.now, retention: model.completedRetention)
        model.activities = [expiring]
        XCTAssertFalse(model.showsHiddenIsland)
        let hidAtExpiry = try await TestWait.until { model.showsHiddenIsland }
        XCTAssertTrue(hidAtExpiry)
        XCTAssertFalse(model.isUnreadCompletion(expiring))
        await model.shutdown()
    }

    func testHiddenHoverFeedbackCancelsOnExitAndClickModePins() async throws {
        let (model, _, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.close()
        model.isAttached = true
        model.islandHideMode = .always
        model.hover(true)
        XCTAssertFalse(model.expanded)
        XCTAssertTrue(model.hiddenHoverFeedback)
        model.hover(false)
        XCTAssertFalse(model.hiddenHoverFeedback)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(model.showsHiddenIsland, "A quick pass never opens the panel")
        model.hover(true)
        model.expandMode = .click
        XCTAssertFalse(model.hiddenHoverFeedback)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(model.expanded)
        model.expandMode = .hover
        let entered = ContinuousClock.now
        model.hover(true)
        try await TestWait.until { model.expanded }
        XCTAssertGreaterThanOrEqual(entered.duration(to: .now), .milliseconds(400))
        XCTAssertTrue(model.expanded)
        XCTAssertFalse(model.showsHiddenIsland)
        XCTAssertFalse(model.pinned)
        XCTAssertFalse(model.hiddenHoverFeedback)
        model.close()
        model.expandMode = .click
        model.hover(true)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(model.showsHiddenIsland)
        model.barClicked()
        XCTAssertTrue(model.pinned && model.expanded)
        model.barClicked()
        XCTAssertTrue(model.showsHiddenIsland)
        await model.shutdown()
    }

    func testAMoveHoldsHoverAndTheClickThatEndsItDoesNotPin() async throws {
        let (model, _, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.close()
        model.hover(true)
        XCTAssertTrue(model.expanded)
        model.setIslandMoving(true)
        model.hover(false)
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertTrue(model.expanded, "Leaving during a move must not start the collapse timer")
        model.setExpanded(false)
        model.hover(true)
        XCTAssertFalse(model.expanded, "Hover does not open the island while it moves")
        model.barClicked()
        XCTAssertFalse(model.pinned)
        model.setIslandMoving(false)
        model.barClicked()
        XCTAssertFalse(model.pinned, "The mouse-up that ends a drag is not a click")
        try await Task.sleep(nanoseconds: 400_000_000)
        model.barClicked()
        XCTAssertTrue(model.pinned)
        await model.shutdown()
    }

    func testClickModePinsUntilTheBarIsClickedAgain() async throws {
        let (model, _, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.expandMode = .click
        let request = PendingAttentionRequest(id: "question", threadID: "019a0000-0000-7000-8000-000000000001",
            sourceHostID: nil, sourceName: nil, kind: .input, detectedAt: model.now)
        model.observeAttentionRequests([request])
        XCTAssertTrue(model.canOpen(request.activity))
        model.onOpenActivity = { _ in XCTFail("In click mode the activity badge opens the panel"); return .openedConversation }
        model.close()
        model.hover(true)
        XCTAssertFalse(model.expanded)
        var focused = false
        model.onFocusRequested = { focused = true }
        model.barClicked(.activity)
        XCTAssertTrue(model.expanded && model.pinned && focused)
        model.hover(false)
        try await Task.sleep(nanoseconds: 550_000_000)
        XCTAssertTrue(model.expanded && model.pinned)
        model.barClicked()
        XCTAssertFalse(model.expanded)
        XCTAssertFalse(model.pinned)

        model.setExpanded(true)
        model.hover(false)
        model.hover(true)
        try await Task.sleep(nanoseconds: 550_000_000)
        XCTAssertTrue(model.expanded, "Returning to an automatically opened panel cancels its pending close")
        XCTAssertFalse(model.pinned)
        model.hover(false)
        try await TestWait.until { !model.expanded }
        XCTAssertFalse(model.expanded)
        await model.shutdown()
    }

    func testLocalClickFollowsTheWindowAttachmentBackToTheIsland() {
        func window() -> NSWindow {
            NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        }
        let island = window(), preview = window(), settings = window(), popover = window(), child = window()
        func outside(_ target: NSWindow?) -> Bool {
            PanelController.isOutsideIsland(target, panel: island, preview: preview)
        }
        popover.parent = island
        child.parent = popover
        XCTAssertFalse(outside(island))
        XCTAssertFalse(outside(child))
        XCTAssertFalse(outside(preview))
        XCTAssertFalse(outside(nil))
        XCTAssertTrue(outside(settings))
        popover.parent = settings
        XCTAssertTrue(outside(child))
        let menu = window()
        menu.level = .popUpMenu
        XCTAssertFalse(outside(menu))
    }

    func testHoverIsTheDefaultAndUnpinningStillWaitsForHoverExit() async throws {
        let (model, _, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(model.expandMode, .hover)
        model.close()
        model.hover(true)
        XCTAssertTrue(model.expanded)
        XCTAssertFalse(model.pinned)
        model.barClicked()
        XCTAssertTrue(model.pinned)
        model.barClicked()
        XCTAssertFalse(model.pinned)
        XCTAssertTrue(model.expanded)
        model.hover(false)
        XCTAssertTrue(model.expanded)
        try await TestWait.until { !model.expanded }
        XCTAssertFalse(model.expanded)
        await model.shutdown()
    }

    func testOnlyAFloatingIslandMovesAndReturnToTopCenterForgetsThePlace() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.isAttached = true
        XCTAssertFalse(model.canMoveIsland, "The notch island stays put")
        model.isAttached = false
        XCTAssertTrue(model.canMoveIsland)
        // Settings' button and the panel's share one rule: there must be a place to leave.
        XCTAssertFalse(model.canResetIslandPlacement, "Already at the top center")
        IslandPosition.topRight.save(to: defaults)
        XCTAssertTrue(model.canResetIslandPlacement, "A corner returns to the center")
        IslandPosition.center.save(to: defaults)

        IslandPlacement(edge: .right, x: 1, y: 0.4).save(to: defaults)
        XCTAssertTrue(model.canResetIslandPlacement, "A dragged place returns to the center")
        IslandPosition.bottomLeft.save(to: defaults)
        IslandDisplayMode.automatic.save(to: defaults)
        var layouts = 0
        model.onLayoutChange = { layouts += 1 }
        let revision = model.placementRevision
        model.resetIslandPlacement()
        XCTAssertNil(IslandPlacement.load(from: defaults))
        XCTAssertEqual(IslandPosition.saved(in: defaults), .center)
        XCTAssertEqual(IslandDisplayMode.load(from: defaults), .floating)
        XCTAssertEqual(model.placementRevision, revision + 1, "An open Settings window rereads the place")
        XCTAssertEqual(layouts, 1)
        XCTAssertFalse(model.canResetIslandPlacement, "Nothing left to return from")
        await model.shutdown()
    }

    func testADragIsCancelledOnlyWhenItsMouseUpStaysLost() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        IslandDisplayMode.floating.save(to: defaults)
        let reading = ClaudeQuotaState(context: 0, connectionContext: "synthetic", enabled: true, webAvailable: true,
            refreshing: true, snapshot: try XCTUnwrap(model.fullQuota(.claude)), history: model.providerHistory(.claude),
            error: nil, warning: nil, failure: nil, source: .webSession, organizations: [], lastAttempt: model.now,
            failureCount: 0, successCount: 1)
        model.applyClaudeQuota(reading)
        model.updateMeasuredContentHeight(420)
        let screens = NSScreen.screens.isEmpty ? [TestScreen()] : NSScreen.screens
        let controller = PanelController(model: model, screens: { screens }, makeDisplayLink: { _, _, _ in nil })
        defer { controller.stop() }
        // No button is held here, as just after a release whose mouse-up is still queued.
        model.onBeginMove?(CGPoint(x: 0.5, y: 0.5))
        XCTAssertTrue(model.islandMoving)
        model.applyClaudeQuota(reading)
        // Only the repeated callback should arm recovery, not a later SwiftUI measurement.
        let layout = model.onLayoutChange
        model.onLayoutChange = nil
        XCTAssertTrue(model.islandMoving, "A layout before the queued mouse-up must not drop the drop")
        try await TestWait.until { !model.islandMoving }
        model.onLayoutChange = layout
        XCTAssertFalse(model.islandMoving, "A mouse-up that never arrives ends the move")
        XCTAssertNil(IslandPlacement.load(from: defaults), "and nothing is saved")
        // A saved hide preference leaves the draggable bar at full size.
        model.close()
        model.islandHideMode = .always
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.title == "Codex Pacer" && $0.isVisible })
        XCTAssertGreaterThan(panel.frame.height, 6)
        model.onBeginMove?(CGPoint(x: 0.75, y: 0.5))
        XCTAssertTrue(model.islandMoving)
        model.onEndMoveGesture?()
        XCTAssertFalse(model.islandMoving)
        let dropped = try XCTUnwrap(IslandPlacement.load(from: defaults))
        // Dropped against an edge, the bar folds into that edge's line; a free bar stays whole.
        XCTAssertEqual(model.showsHiddenIsland, dropped.edge != .free)
        await model.shutdown()
    }
}
