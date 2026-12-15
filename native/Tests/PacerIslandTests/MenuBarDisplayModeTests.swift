import AppKit
import ObjectiveC
import PacerCore
import PacerMacSupport
import QuartzCore
import SwiftUI
import XCTest
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class MenuBarDisplayModeTests: XCTestCase {
    private func fixture(menuBarAtLaunch: Bool = false,
                         demoClock: @escaping () -> Date = { Date() }) throws -> (IslandModel, UserDefaults, String, URL) {
        let name = testDefaultsName("menubar-display-mode-tests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-menubar-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults.set(directory.path, forKey: "codexHome")
        defaults.set(directory.path, forKey: "claudeHome")
        ProviderModules(codexMode: .enabled, claudeMode: .enabled).save(to: defaults)
        if menuBarAtLaunch { IslandDisplayMode.menuBar.save(to: defaults) }
        let model = IslandModel(demo: true, initiallyExpanded: menuBarAtLaunch, demoClock: demoClock, demoArguments: nil, defaults: defaults,
            installation: .init(codexInstalled: false, claudeInstalled: false),
            historyDirectory: directory,
            completionDismissalStore: CompletionDismissalStore(fileURL: directory.appendingPathComponent("dismissals.json")))
        return (model, defaults, name, directory)
    }

    private final class TestScreen: NSScreen {
        var menuBarHeight: CGFloat = 25
        override var frame: NSRect { NSRect(x: 0, y: 0, width: 1440, height: 900) }
        override var visibleFrame: NSRect { NSRect(x: 0, y: 0, width: 1440, height: frame.height - menuBarHeight) }
        override var localizedName: String { "Test display" }
        override var safeAreaInsets: NSEdgeInsets { NSEdgeInsets() }
        override var maximumFramesPerSecond: Int { 0 }
        override var deviceDescription: [NSDeviceDescriptionKey: Any] { [:] }
        override func isEqual(_ object: Any?) -> Bool { self === object as AnyObject? }
        override var hash: Int { ObjectIdentifier(self).hashValue }
    }

    func testFailedConversationOpenReopensTheDropdownWithTheError() async throws {
        let (model, _, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let screen = TestScreen()
        let controller = PanelController(model: model, screens: { [screen] },
            makeDisplayLink: { _, _, _ in nil }, statusBar: nil)
        defer { controller.stop() }
        model.setDemoStage(.completed)
        let task = try XCTUnwrap(model.activities.first { $0.phase == .completed })
        let failed = expectation(description: "conversation open attempted")
        model.onOpenActivity = { _ in failed.fulfill(); return .failed("Synthetic open failure") }
        controller.show()
        model.open(task)
        XCTAssertFalse(model.expanded)
        await fulfillment(of: [failed], timeout: TestWait.limit)
        await Task.yield()
        XCTAssertEqual(model.navigationError, "Synthetic open failure")
        XCTAssertTrue(model.expanded)
        XCTAssertFalse(model.pinned)
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.title == "Codex Pacer" })
        XCTAssertNotNil((panel.contentView as? MenuBarPopup)?.targetFrame)
        XCTAssertTrue(model.isUnreadCompletion(task))
        await model.shutdown()
    }

    func testDisplayArrivalUsesRememberedModeOnTheFirstLayoutPass() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let screen = TestScreen()
        IslandDisplayMode.floating.save(to: defaults)
        _ = model.arrive(onDisplay: "previous", name: "Previous", hasNotch: false)
        let controller = PanelController(model: model, screens: { [screen] }, makeDisplayLink: { _, _, _ in nil },
            hardwareCameraFrame: { _ in CGRect(x: 630, y: 868, width: 180, height: 32) }, statusBar: nil)
        defer { controller.stop() }
        XCTAssertEqual(model.displayMode, .notch)
        XCTAssertTrue(model.isAttached)
        XCTAssertEqual(model.notchWidth, 180)

        _ = model.arrive(onDisplay: "previous", name: "Previous", hasNotch: false)
        var memory = IslandScreenMemory.load(from: defaults)
        memory.remember(.init(mode: .menuBar), for: DisplayIdentity.key(screen), name: screen.localizedName, at: Date())
        memory.save(to: defaults)
        controller.layout(animated: false)
        XCTAssertEqual(model.displayMode, .menuBar)
        XCTAssertTrue(model.isMenuBar)
        XCTAssertFalse(model.isAttached)
        await model.shutdown()
    }

    func testLeavingMenuBarAfterRelaunchRemembersTheExplicitPlace() async throws {
        let (model, defaults, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let screen = TestScreen(), key = DisplayIdentity.key(screen)
        var memory = IslandScreenMemory()
        // A whole second survives the saved round trip exactly.
        memory.remember(.init(mode: .notch), for: key, name: screen.localizedName, at: Date(timeIntervalSince1970: 1_800_000_000))
        memory.save(to: defaults)
        let controller = PanelController(model: model, screens: { [screen] },
            makeDisplayLink: { _, _, _ in nil }, statusBar: nil)
        defer { controller.stop() }
        XCTAssertEqual(IslandScreenMemory.load(from: defaults), memory)
        let chosen = IslandScreenMemory.Place(mode: .floating, position: .bottomRight)
        chosen.apply(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertEqual(IslandScreenMemory.Place.current(in: defaults), chosen)
        XCTAssertEqual(IslandScreenMemory.load(from: defaults).place(for: key), chosen)
        XCTAssertEqual(model.currentDisplayName, screen.localizedName)
        controller.layout(animated: false)
        XCTAssertEqual(model.sideDock, .bottomRight)
        await model.shutdown()
    }

    func testMenuBarModeHidesIslandUntilExpandedAndPositionsDropdownBelowMenuBar() async throws {
        let (model, defaults, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        XCTAssertFalse(model.expanded, "Menu Bar starts closed even with an explicit expanded launch")
        XCTAssertFalse(model.pinned)
        XCTAssertNil(defaults.object(forKey: CompactBarConfiguration.defaultsKey))

        var now = 100.0
        var displayLinks = 0
        let screen = TestScreen()
        let controller = PanelController(model: model, screens: { [screen] }, mediaTime: { now },
            makeDisplayLink: { _, _, _ in displayLinks += 1; return nil }, statusBar: nil)
        defer { controller.stop() }
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.title == "Codex Pacer" })

        XCTAssertTrue(model.isMenuBar)
        XCTAssertFalse(model.canMoveIsland)
        XCTAssertFalse(model.canHideCollapsed)
        XCTAssertFalse(panel.isVisible, "Collapsed Menu Bar mode keeps the island window hidden")

        model.hover(true)
        XCTAssertFalse(model.expanded, "Hovering does not expand Menu Bar mode")
        XCTAssertFalse(panel.isVisible)

        controller.show()
        let frame = panel.frame
        XCTAssertEqual(panel.alphaValue, 0)
        now += 0.12
        controller.advanceMotion(to: now)
        XCTAssertEqual(panel.alphaValue, 0)
        now += 0.05
        controller.advanceMotion(to: now)
        let openingAlpha = panel.alphaValue
        XCTAssertGreaterThan(openingAlpha, 0)
        XCTAssertLessThan(openingAlpha, 1)
        XCTAssertEqual(panel.frame, frame)
        XCTAssertTrue(model.expanded)
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(model.pinned, "Clicking open does not pin the dropdown")
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary), "The full-screen switch only gates alerts")
        XCTAssertLessThanOrEqual(panel.frame.maxY, screen.visibleFrame.maxY - 8)
        XCTAssertGreaterThanOrEqual(panel.frame.width, IslandWidth.expandedRange.lowerBound)

        model.hover(false)
        XCTAssertTrue(model.expanded, "Hovering away does not auto-close the Menu Bar dropdown")

        model.close()
        XCTAssertEqual(panel.alphaValue, openingAlpha)
        now += 0.02
        controller.advanceMotion(to: now)
        let closingAlpha = panel.alphaValue
        XCTAssertGreaterThan(closingAlpha, 0)
        XCTAssertLessThan(closingAlpha, openingAlpha)
        XCTAssertEqual(panel.frame, frame)
        XCTAssertGreaterThan(displayLinks, 0)
        // Interrupt the close before its completion can order out the window.
        controller.show()
        let reopened = try XCTUnwrap(panel.contentView as? MenuBarPopup)
        XCTAssertEqual(reopened.targetFrame, panel.frame)
        XCTAssertEqual(panel.alphaValue, closingAlpha)
        now += 1
        controller.advanceMotion(to: now)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.alphaValue, 1)
        model.close()
        now += 1
        controller.advanceMotion(to: now)
        XCTAssertFalse(model.expanded)
        XCTAssertFalse(panel.isVisible, "Closing Menu Bar dropdown hides the window again")

        IslandDisplayMode.floating.save(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertFalse(model.isMenuBar)
        XCTAssertTrue(panel.isVisible, "Switching back to Free Move shows the island bar")

        IslandDisplayMode.menuBar.save(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertTrue(model.isMenuBar)
        XCTAssertFalse(panel.isVisible, "Switching to Menu Bar hides the island bar")

        controller.show()
        now += 0.05
        controller.advanceMotion(to: now)
        model.close()
        IslandDisplayMode.floating.save(to: defaults)
        model.applySettings(sourceChanged: false)
        now += 1
        controller.advanceMotion(to: now)
        XCTAssertTrue(panel.isVisible, "A pending popup close cannot hide a different island mode")
        XCTAssertEqual(panel.alphaValue, 1)
        await model.shutdown()
    }

    func testCloseKeepsItsDisplayLinkThroughRepeatedMenuBarLayouts() async throws {
        final class TestLink: CADisplayLink {
            var targetTime = 0.0
            var scheduled = false
            override var targetTimestamp: CFTimeInterval { targetTime }
            override var preferredFrameRateRange: CAFrameRateRange {
                get { .default }
                set {}
            }
            override func add(to runloop: RunLoop, forMode mode: RunLoop.Mode) { scheduled = true }
            override func invalidate() { scheduled = false }
        }
        let (model, _, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let screen = TestScreen()
        var now = 100.0
        var links = [TestLink]()
        var tick: (() -> Void)?
        let controller = PanelController(model: model, screens: { [screen] }, mediaTime: { now },
            makeDisplayLink: { _, target, selector in
                let link = TestLink()
                links.append(link)
                tick = { [weak target = target as? NSObject] in
                    guard link.scheduled else { return }
                    link.targetTime = now
                    _ = target?.perform(selector, with: link)
                }
                return link
            }, statusBar: nil)
        defer { controller.stop() }
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.title == "Codex Pacer" })
        controller.show()
        now += 0.125
        tick?()
        now += 0.25
        tick?()
        XCTAssertEqual(panel.alphaValue, 1)
        let frame = panel.frame

        model.close()
        let closeLink = try XCTUnwrap(links.last)
        let closeTick = try XCTUnwrap(tick)
        let start = now
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.10 : 0.14
        var lastAlpha = panel.alphaValue
        for index in 1..<Int(ceil(duration * 120)) {
            now = start + Double(index) / 120
            model.onLayoutChange?()
            controller.layout(animated: false)
            closeTick()
            XCTAssertTrue(closeLink.scheduled)
            XCTAssertLessThan(panel.alphaValue, lastAlpha)
            XCTAssertGreaterThan(panel.alphaValue, 0)
            XCTAssertTrue(panel.isVisible)
            XCTAssertEqual(panel.frame, frame)
            lastAlpha = panel.alphaValue
        }
        now = start + duration
        closeTick()
        XCTAssertEqual(panel.alphaValue, 0)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(closeLink.scheduled)
        XCTAssertEqual(links.count, 2, "One display link for opening and one for closing")
        await model.shutdown()
    }

    func testStatusButtonKeepsSelectionAndDefersAppearanceThroughPopupFades() async throws {
        // Exercise the installed status view without registering a system item
        // or letting AppKit persist the production autosave name.
        final class Button: NSStatusBarButton {
            var mouseDowns: [NSEvent.ModifierFlags] = []
            var highlights: [Bool] = []
            var willHighlight: ((Bool) -> Void)?
            override func mouseDown(with event: NSEvent) {
                mouseDowns.append(event.modifierFlags)
            }
            override func highlight(_ flag: Bool) {
                willHighlight?(flag)
                highlights.append(flag)
                super.highlight(flag)
            }
        }
        final class Item: NSStatusItem {
            let nativeButton: Button
            let widthConstraint: NSLayoutConstraint
            @MainActor init(button: Button) {
                nativeButton = button
                widthConstraint = button.widthAnchor.constraint(equalToConstant: button.frame.width)
                super.init()
            }
            override var length: CGFloat {
                get { super.length }
                set {
                    super.length = newValue
                    MainActor.assumeIsolated {
                        widthConstraint.constant = newValue
                    }
                }
            }
            override var autosaveName: NSStatusItem.AutosaveName! { get { nil } set {} }
            override var isVisible: Bool { get { true } set {} }
            override var button: NSStatusBarButton? { nativeButton }
            override func responds(to selector: Selector!) -> Bool {
                if selector == NSSelectorFromString("setExpandedInterfaceDelegate:") { return false }
                return super.responds(to: selector)
            }
            override var view: NSView? {
                get { nil }
                set { XCTFail("The native button must remain installed") }
            }
        }
        final class Bar: NSStatusBar {
            let item: Item
            init(item: Item) {
                self.item = item
                super.init()
            }
            override var thickness: CGFloat { 24 }
            override func statusItem(withLength length: CGFloat) -> NSStatusItem {
                item.length = length
                return item
            }
            override func removeStatusItem(_ item: NSStatusItem) {}
        }
        final class StatusWindow: NSWindow {
            override var isVisible: Bool { true }
            override var occlusionState: NSWindow.OcclusionState { .visible }
        }
        func drainStatusQueue() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        let (model, _, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let button = Button(frame: CGRect(x: 0, y: 0, width: 30, height: 2))
        button.autoresizesSubviews = false
        button.translatesAutoresizingMaskIntoConstraints = false
        // macOS 27 hosts the button in a menu-bar-height slot inside a taller status window.
        let statusWindow = StatusWindow(contentRect: CGRect(x: 1134, y: 851, width: 100, height: 65),
                                        styleMask: .borderless, backing: .buffered, defer: false)
        let statusContent = NSView(frame: CGRect(x: 0, y: 16, width: 100, height: 33))
        try XCTUnwrap(statusWindow.contentView).addSubview(statusContent)
        statusContent.addSubview(button)
        let bar = Bar(item: Item(button: button))
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: statusContent.leadingAnchor),
            button.bottomAnchor.constraint(equalTo: statusContent.bottomAnchor),
            bar.item.widthConstraint
        ])
        let screen = TestScreen()
        screen.menuBarHeight = statusContent.frame.height
        var now = 100.0
        let controller = PanelController(model: model, screens: { [screen] }, mediaTime: { now },
            makeDisplayLink: { _, _, _ in nil }, statusBar: bar)
        defer { controller.stop() }
        let view = try XCTUnwrap(button.subviews.first as? MenuBarStatusView)
        XCTAssertEqual(view.frame, button.bounds)
        XCTAssertEqual(model.menuBarLight, view.isLight)
        let icon = try XCTUnwrap(view.subviews.first as? NSHostingView<MenuBarStatusContent>)
        // AppKit must lay out the registered button at full height from its constraints.
        // The nominal thickness is smaller than this display's menu bar.
        bar.item.length = 43
        statusContent.layoutSubtreeIfNeeded()
        XCTAssertEqual(button.bounds.height, screen.menuBarHeight)
        XCTAssertEqual(view.frame, button.bounds)
        XCTAssertEqual(icon.frame, view.bounds)
        XCTAssertEqual(view.accessibilityFrame().size, button.bounds.size)
        let hit = try XCTUnwrap(button.hitTest(CGPoint(x: 15, y: 12)))
        XCTAssertTrue(hit === view, "The input view must receive the press rather than the button cell")
        let panel = try XCTUnwrap(NSApp.windows.first { $0.title == "Codex Pacer" })
        let popup = try XCTUnwrap(panel.contentView as? MenuBarPopup)
        button.willHighlight = { [weak panel, weak popup] _ in
            XCTAssertEqual(popup?.isAnimating, false)
            XCTAssertEqual(panel?.isVisible, false, "Set selection before order-in and clear it after order-out")
        }
        func clickEvent(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: now,
                windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        button.appearance = NSAppearance(named: .aqua)
        await drainStatusQueue()
        XCTAssertEqual(model.menuBarItemVisible, true)
        XCTAssertEqual(model.menuBarLight, true)
        XCTAssertFalse(button.isHighlighted)

        let statusPress = view.press
        var pressTypes: [NSEvent.EventType] = []
        view.press = { if let event = $0 { pressTypes.append(event.type) } }
        hit.rightMouseDown(with: try clickEvent(.rightMouseDown))
        view.press = statusPress
        XCTAssertEqual(pressTypes, [.rightMouseDown])

        hit.mouseDown(with: try clickEvent(.leftMouseDown, modifiers: .command))
        XCTAssertEqual(button.mouseDowns, [.command])
        XCTAssertFalse(model.expanded)
        XCTAssertEqual(button.highlights, [])

        // An appearance pass already enqueued when the opening press arrives.
        button.appearance = NSAppearance(named: .darkAqua)
        hit.mouseDown(with: try clickEvent(.leftMouseDown))
        hit.mouseUp(with: try clickEvent(.leftMouseUp))
        let statusFrame = statusWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let anchored = IslandGeometry.menuBarDropdownFrame(anchor: statusFrame,
            visible: screen.visibleFrame, width: panel.frame.width, contentHeight: panel.frame.height)
        XCTAssertEqual(panel.frame, anchored)
        await drainStatusQueue()
        XCTAssertTrue(popup.isAnimating)
        XCTAssertTrue(button.isHighlighted)
        XCTAssertEqual(button.highlights, [true])
        XCTAssertEqual(button.mouseDowns, [.command])
        XCTAssertEqual(model.menuBarLight, true)
        XCTAssertEqual(icon.appearance?.name, .aqua)
        now += 0.125
        controller.advanceMotion(to: now)
        now += 0.25
        controller.advanceMotion(to: now)
        await drainStatusQueue()
        XCTAssertTrue(button.isHighlighted)
        XCTAssertEqual(model.menuBarLight, false)
        XCTAssertEqual(icon.appearance?.name, .darkAqua)

        // The closing click's release leaves selection on. Keyboard activation
        // reverses that fade and AXPress closes again.
        hit.mouseDown(with: try clickEvent(.leftMouseDown))
        hit.mouseUp(with: try clickEvent(.leftMouseUp))
        XCTAssertTrue(popup.isAnimating)
        XCTAssertFalse(model.expanded)
        XCTAssertTrue(button.isHighlighted)
        button.appearance = NSAppearance(named: .aqua)
        let oldWidth = bar.item.length
        icon.rootView.updateWidth(oldWidth + 10)
        icon.rootView.updateWidth(oldWidth + 20.5)
        now += 0.06
        controller.advanceMotion(to: now)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(button.action), to: button.target, from: button))
        XCTAssertTrue(model.expanded)
        XCTAssertTrue(view.accessibilityPerformPress())
        await drainStatusQueue()
        XCTAssertTrue(popup.isAnimating)
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(button.isHighlighted)
        XCTAssertEqual(icon.appearance?.name, .darkAqua)
        XCTAssertEqual(model.menuBarLight, false)
        XCTAssertEqual(bar.item.length, oldWidth)
        XCTAssertEqual(button.highlights, [true])
        button.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.frame, button.bounds)
        XCTAssertEqual(icon.frame, view.bounds)

        // Leave the last close to the deadline, without another display tick.
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !panel.isVisible && model.menuBarLight == true
        }, object: nil)
        await fulfillment(of: [closed], timeout: 2)
        XCTAssertFalse(button.isHighlighted)
        XCTAssertEqual(button.highlights, [true, false])
        XCTAssertEqual(icon.appearance?.name, .aqua)
        // A fractional row width rounds up so later items stay on whole points.
        XCTAssertEqual(bar.item.length, ceil(oldWidth + 20.5))
        button.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.frame, button.bounds)
        XCTAssertEqual(icon.frame, view.bounds)
        XCTAssertTrue(view.accessibilityPerformPress())
        let axAnchor = statusWindow.convertToScreen(button.convert(button.bounds, to: nil))
        XCTAssertEqual(panel.frame, IslandGeometry.menuBarDropdownFrame(anchor: axAnchor, visible: screen.visibleFrame,
            width: panel.frame.width, contentHeight: panel.frame.height))
        await model.shutdown()
    }

    func testExpandedInterfaceAppliesAppKitTransitionsAndCancelsPacerClosuresOnce() async throws {
        guard #available(macOS 27.0, *) else { throw XCTSkip("AppKit expanded interfaces require macOS 27") }
        final class Session: NSObject {
            var cancellations = 0
            @objc func cancel() { cancellations += 1 }
        }
        final class Button: NSStatusBarButton {
            override func highlight(_ flag: Bool) { XCTFail("AppKit owns the native selection") }
        }
        final class Item: NSStatusItem {
            let nativeButton: Button
            init(button: Button) {
                nativeButton = button
                super.init()
            }
            @objc var testSession: Session?
            override var button: NSStatusBarButton? { nativeButton }
            override var autosaveName: NSStatusItem.AutosaveName! { get { nil } set {} }
        }
        final class Bar: NSStatusBar {
            let item: Item
            init(item: Item) {
                self.item = item
                super.init()
            }
            override func statusItem(withLength length: CGFloat) -> NSStatusItem { item }
            override func removeStatusItem(_ item: NSStatusItem) {}
        }
        func drainStatusQueue() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        let (model, defaults, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let sessionGetter = try XCTUnwrap(class_getInstanceMethod(Item.self, #selector(getter: Item.testSession)))
        XCTAssertTrue(class_addMethod(Item.self, NSSelectorFromString("expandedInterfaceSession"),
            method_getImplementation(sessionGetter), method_getTypeEncoding(sessionGetter)))
        let item = Item(button: Button(frame: CGRect(x: 0, y: 0, width: 43, height: 24)))
        let bar = Bar(item: item)
        let screen = TestScreen()
        var now = 100.0
        let controller = PanelController(model: model, screens: { [screen] }, mediaTime: { now },
            makeDisplayLink: { _, _, _ in nil }, statusBar: bar)
        var stopped = false
        defer { if !stopped { controller.stop() } }
        let delegateKey = "expandedInterfaceDelegate"
        let delegate = try XCTUnwrap(item.value(forKey: delegateKey) as? NSObject)
        XCTAssertTrue(delegate.conforms(to: try XCTUnwrap(objc_getProtocol("NSStatusItemExpandedInterfaceDelegate"))))
        let image = try XCTUnwrap(item.button?.image, "AppKit dims the custom view on inactive menu bars only with an image")
        XCTAssertFalse(image.isTemplate)
        XCTAssertEqual(image.size, .zero)
        let beginSelector = NSSelectorFromString("statusItem:didBeginExpandedInterfaceSession:")
        let endSelector = NSSelectorFromString("statusItemDidEndExpandedInterfaceSession:animated:")
        XCTAssertTrue(delegate.responds(to: beginSelector))
        XCTAssertTrue(delegate.responds(to: endSelector))
        func begin(_ session: Session) {
            item.testSession = session
            delegate.perform(beginSelector, with: item, with: session)
        }
        func end(animated: Bool) {
            item.testSession = nil
            typealias Callback = @convention(c) (NSObject, Selector, NSStatusItem, Bool) -> Void
            let callback = unsafeBitCast(delegate.method(for: endSelector), to: Callback.self)
            callback(delegate, endSelector, item, animated)
        }
        let button = try XCTUnwrap(item.button)
        let view = try XCTUnwrap(button.subviews.first as? MenuBarStatusView)
        let panel = try XCTUnwrap(NSApp.windows.first { $0.title == "Codex Pacer" })
        let popup = try XCTUnwrap(panel.contentView as? MenuBarPopup)
        XCTAssertTrue(button.target === controller)
        XCTAssertNotNil(button.action, "Accessibility presses reach the button without a session")
        XCTAssertFalse(view.isAccessibilityElement())
        view.updateAccessibilityLabel("Codex Pacer, 2 tasks running")
        XCTAssertEqual(button.accessibilityLabel(), "Codex Pacer, 2 tasks running")
        func mouseDown(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: modifiers,
                timestamp: now, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        XCTAssertFalse(view.handlesPress(try mouseDown(.leftMouseDown)))
        XCTAssertFalse(view.handlesPress(try mouseDown(.leftMouseDown, modifiers: .command)))
        XCTAssertTrue(view.handlesPress(try mouseDown(.rightMouseDown)))
        XCTAssertTrue(view.handlesPress(try mouseDown(.leftMouseDown, modifiers: .control)))

        let first = Session()
        begin(first)
        XCTAssertTrue(model.expanded)
        XCTAssertFalse(panel.isVisible, "AppKit's callback must return before order-in")
        await drainStatusQueue()
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(popup.isAnimating)
        now += 1
        controller.advanceMotion(to: now)
        now += 1
        controller.advanceMotion(to: now)
        XCTAssertFalse(popup.isAnimating)

        model.close()
        controller.layout()
        XCTAssertEqual(first.cancellations, 1)
        XCTAssertFalse(model.expanded)
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(popup.isAnimating, "Wait for AppKit to end the session before fading")
        end(animated: true)
        XCTAssertFalse(popup.isAnimating, "AppKit's callback must return before the close fade")
        await drainStatusQueue()
        XCTAssertTrue(popup.isAnimating)
        now += 1
        controller.advanceMotion(to: now)
        XCTAssertFalse(panel.isVisible)

        let second = Session()
        begin(second)
        await drainStatusQueue()
        model.togglePin()
        XCTAssertTrue(model.pinned)
        end(animated: false)
        await drainStatusQueue()
        XCTAssertTrue(model.expanded, "Focus loss retires the session and keeps the pinned dropdown")
        XCTAssertTrue(model.pinned)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(second.cancellations, 0, "A system end must not cancel again")

        let third = Session()
        begin(third)
        XCTAssertFalse(model.expanded, "The next press closes the pinned panel that outlived its session")
        XCTAssertFalse(model.pinned)
        XCTAssertEqual(third.cancellations, 1)
        end(animated: false)
        await drainStatusQueue()
        XCTAssertFalse(panel.isVisible)

        let fourth = Session()
        begin(fourth)
        await drainStatusQueue()
        XCTAssertTrue(model.expanded, "Another press opens with a fresh session")
        XCTAssertTrue(panel.isVisible)
        end(animated: false)
        await drainStatusQueue()
        XCTAssertFalse(model.expanded)
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(fourth.cancellations, 0)

        // The test button has no status window, so AppKit reports the press as unhandled.
        _ = button.accessibilityPerformPress()
        XCTAssertTrue(model.expanded, "An accessibility press opens without a session")
        XCTAssertNil(item.testSession)
        _ = button.accessibilityPerformPress()
        XCTAssertFalse(model.expanded)
        await drainStatusQueue()
        now += 1
        controller.advanceMotion(to: now)
        XCTAssertFalse(panel.isVisible)

        controller.show()
        XCTAssertTrue(model.expanded)
        XCTAssertNil(item.testSession)
        let standalone = Session()
        begin(standalone)
        XCTAssertFalse(model.expanded, "The first native press closes a standalone panel")
        XCTAssertEqual(standalone.cancellations, 1)
        end(animated: false)
        await drainStatusQueue()

        let removed = Session()
        begin(removed)
        IslandDisplayMode.floating.save(to: defaults)
        model.applySettings(sourceChanged: false)
        await drainStatusQueue()
        XCTAssertEqual(removed.cancellations, 1)
        XCTAssertNil(item.value(forKey: delegateKey))
        XCTAssertFalse(model.expanded, "Mode changes discard an already queued session layout")
        begin(removed)
        XCTAssertFalse(model.expanded, "A removed item cannot reopen the panel")

        item.testSession = nil
        IslandDisplayMode.menuBar.save(to: defaults)
        model.applySettings(sourceChanged: false)
        let last = Session()
        begin(last)
        await drainStatusQueue()
        XCTAssertTrue(panel.isVisible)
        controller.stop()
        stopped = true
        XCTAssertEqual(last.cancellations, 1)
        XCTAssertFalse(panel.isVisible, "Quitting orders out before removing the status item")
        XCTAssertNil(item.value(forKey: delegateKey))
        await model.shutdown()
    }

    func testItemClickClosesOnlyAfterTheSessionBegan() {
        // macOS 27 can deliver the opening click to the global monitor after the session began.
        XCTAssertFalse(PanelController.clickFollowsSession(clickTime: 10, sessionBegan: nil))
        XCTAssertFalse(PanelController.clickFollowsSession(clickTime: 10, sessionBegan: 10.04))
        XCTAssertTrue(PanelController.clickFollowsSession(clickTime: 11.5, sessionBegan: 10.04))
    }

    func testPinnedSessionEndRecognizesOnlyStatusMouseDownAndEscapeKeyDown() throws {
        let statusWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 43, height: 24),
            styleMask: .borderless, backing: .buffered, defer: false)
        // Headless test windows have no WindowServer number for a synthesized event to resolve.
        final class MouseEvent: NSEvent {
            override var type: NSEvent.EventType { mouseType }
            override var window: NSWindow? { targetWindow }
            private let mouseType: NSEvent.EventType
            private let targetWindow: NSWindow?

            init(_ type: NSEvent.EventType, in window: NSWindow?) {
                mouseType = type
                targetWindow = window
                super.init()
            }

            required init?(coder: NSCoder) { nil }
        }
        func key(_ type: NSEvent.EventType, code: UInt16) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        }
        func dismisses(_ event: NSEvent?) -> Bool {
            PanelController.dismissesPinnedMenuBarPanel(event: event, statusWindow: statusWindow)
        }
        XCTAssertTrue(dismisses(MouseEvent(.leftMouseDown, in: statusWindow)))
        XCTAssertTrue(dismisses(MouseEvent(.rightMouseDown, in: statusWindow)))
        XCTAssertFalse(dismisses(MouseEvent(.leftMouseUp, in: statusWindow)))
        XCTAssertFalse(dismisses(MouseEvent(.leftMouseDown, in: nil)))
        XCTAssertTrue(dismisses(try key(.keyDown, code: 53)))
        XCTAssertFalse(dismisses(try key(.keyUp, code: 53)))
        XCTAssertFalse(dismisses(try key(.keyDown, code: 36)))
        XCTAssertFalse(dismisses(nil))
    }

    func testSingleIconFollowsTheTaskHeaderAndOnlyTheFirstPlacedQuota() async throws {
        let (model, _, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        var layout = CompactBarConfiguration.menuBarStandard(enabled: [.codex])
        layout.icons = .single
        let first = try XCTUnwrap(layout.quotaItems.first)
        let second = try XCTUnwrap(layout.addQuota(enabled: [.claude]))
        layout.warnings = [.quotaDelay]
        model.saveMenuBarLayout(layout)
        func snapshot() -> CompactBarSnapshot { model.compactBarSnapshot(menuBar: true) }
        let idle = snapshot()
        XCTAssertEqual(idle.menuBarFace?.items, [first])
        XCTAssertEqual(idle.menuBarFace?.warningDot, false)
        let label = MenuBarStatusLabel.text(model: model, snapshot: idle)
        XCTAssertTrue(label.contains(AgentProvider.codex.displayName))
        XCTAssertFalse(label.contains(AgentProvider.claude.displayName))

        layout.move(second, to: .trailing, before: first)
        model.saveMenuBarLayout(layout)
        XCTAssertEqual(snapshot().menuBarFace?.items, [second])
        model.errorMessage = "Synthetic quota failure"
        XCTAssertEqual(snapshot().menuBarFace?.warningDot, true)
        XCTAssertEqual(snapshot().menuBarFace?.items, [second])
        model.observeAttentionRequests([.init(id: "synthetic", threadID: UUID().uuidString.lowercased(),
            sourceHostID: nil, sourceName: nil, kind: .approval, detectedAt: model.now)])
        XCTAssertEqual(snapshot().activity.attention, .approval)
        XCTAssertEqual(snapshot().menuBarFace?.items, [.activity])
        XCTAssertEqual(snapshot().menuBarFace?.warningDot, true)
        model.observeAttentionRequests([])
        layout.hide(.warnings)
        model.saveMenuBarLayout(layout)
        XCTAssertFalse(snapshot().context.warnings.isEmpty)
        XCTAssertEqual(snapshot().menuBarFace?.warningDot, false)

        model.setDemoStage(.thinking)
        let busy = snapshot()
        XCTAssertGreaterThan(busy.activity.activeCount, 0)
        XCTAssertEqual(busy.menuBarFace?.items, [.activity])
        XCTAssertFalse(MenuBarStatusLabel.text(model: model, snapshot: busy).contains(AgentProvider.claude.displayName))
        var quotaOnly = layout
        quotaOnly.hide(.activity)
        let hiddenBadge = model.compactBarSnapshot(preview: quotaOnly, menuBar: true)
        XCTAssertEqual(hiddenBadge.menuBarFace?.items, [second])
        XCTAssertTrue(hiddenBadge.output.item("activity")?.visible == true, "The available but unplaced badge stays off the bar")
        model.setDemoStage(.completed)
        let running = Set(model.running.map(\.id))
        model.activities.removeAll { running.contains($0.id) }
        XCTAssertTrue(snapshot().activity.endingIsCore)
        XCTAssertEqual(snapshot().menuBarFace?.items, [.activity])
        model.saveMenuBarLayout(.init())
        XCTAssertEqual(snapshot().menuBarFace?.items, [], "An empty layout still draws the fallback mark")
        await model.shutdown()
    }

    func testSingleIconFallsBackToTheMarkWithOnlyWarningsPlaced() async throws {
        let (model, _, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        var layout = CompactBarConfiguration()
        layout.trailing = [.warnings]
        layout.warnings = [.quotaDelay]
        func face() throws -> MenuBarFace {
            try XCTUnwrap(model.compactBarSnapshot(preview: layout, menuBar: true).menuBarFace)
        }
        XCTAssertEqual(try face().items, [])
        XCTAssertFalse(try face().warningDot)
        model.errorMessage = "Synthetic quota failure"
        model.setDemoStage(.thinking)
        XCTAssertEqual(try face().items, [])
        XCTAssertTrue(try face().warningDot)
        layout.hide(.warnings)
        XCTAssertFalse(try face().warningDot)
        await model.shutdown()
    }

    func testIdleTrackSurroundsTheDotOnlyInTheMenuBar() throws {
        let idle = HeaderActivity(core: .idle, activeCount: 0, orbit: [:])
        for light in [true, false] {
            for menuBar in [true, false] {
                let badge = ActivityBadge(activity: idle, size: MenuBarItemMetrics.badge, menuBar: menuBar)
                    .environment(\.pacerPreviewPalette, PacerPalette(isLight: light))
                let renderer = ImageRenderer(content: badge)
                renderer.scale = 2
                let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                XCTAssertEqual(image.pixelsWide, 42)
                XCTAssertEqual(image.pixelsHigh, 42)
                func alpha(_ x: Int) throws -> CGFloat {
                    try XCTUnwrap(image.colorAt(x: x, y: image.pixelsHigh / 2)).alphaComponent
                }
                XCTAssertGreaterThan(try alpha(image.pixelsWide / 2), 0, "The center dot is shared")
                XCTAssertEqual(try alpha(image.pixelsWide / 4), 0, "The track stays hollow")
                XCTAssertEqual(try alpha(1), menuBar ? 0.22 : 0, accuracy: 0.02)
            }
        }
    }

    func testSeparateIconsKeepTheirPlacesAndWarningsWhenIdleOrBusy() async throws {
        let (model, defaults, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        var layout = CompactBarConfiguration.menuBarStandard(enabled: [.codex])
        let first = try XCTUnwrap(layout.quotaItems.first)
        let second = try XCTUnwrap(layout.addQuota(enabled: [.claude]))
        layout.warnings = [.quotaDelay]
        model.errorMessage = "Synthetic quota failure"
        layout.icons = .separate
        model.saveMenuBarLayout(layout)
        func checkRow() {
            let row = model.compactBarSnapshot(menuBar: true)
            XCTAssertEqual(row.menuBarFace?.items, [.activity, first, .warnings, second])
            XCTAssertEqual(row.menuBarFace?.warningDot, false)
        }
        checkRow()
        model.setDemoStage(.thinking)
        checkRow()
        layout.icons = .single
        model.saveMenuBarLayout(layout)
        XCTAssertEqual(MenuBarLayout.load(from: defaults, enabled: Set(model.enabledProviders)), layout)
        XCTAssertEqual(layout.trailing, [.activity, first, .warnings, second])
        model.activities = []
        layout.hide(first)
        layout.hide(second)
        let idle = model.compactBarSnapshot(preview: layout, menuBar: true)
        XCTAssertEqual(idle.activity.core, .idle)
        XCTAssertEqual(idle.menuBarFace?.items, [.activity])
        XCTAssertEqual(idle.menuBarFace?.warningDot, true)
        XCTAssertEqual(model.compactBarSnapshot(preview: .init(), menuBar: true).menuBarFace?.items, [])
        await model.shutdown()
    }

    func testMenuBarUsesSystemFontAndCentersQuotaInTheStatusRow() async throws {
        let (model, defaults, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        func descendant<T: NSView>(of type: T.Type, in view: NSView) -> T? {
            (view as? T) ?? view.subviews.lazy.compactMap { descendant(of: type, in: $0) }.first
        }
        var layout = model.menuBarLayout
        layout.hide(.warnings)
        layout.hide(.tps) // The quota number is the trailing edge in this measurement.
        layout.icons = .separate
        model.saveMenuBarLayout(layout)
        model.setDemoStage(.thinking)
        let quota = try XCTUnwrap(layout.quotaItems.first)
        let systemSize = NSFont.menuBarFont(ofSize: 0).pointSize
        var rowWidths: [CGFloat] = []
        for (size, slot, light) in [(CompactBarSize.small, CGFloat(22), true), (.extraLarge, 24, false)] {
            size.save(to: defaults)
            let snapshot = model.compactBarSnapshot(menuBar: true)
            XCTAssertEqual(snapshot.output.item(quota.rawValue)?.entries.count, 2)
            let host = NSHostingView(rootView: MenuBarMiniBar(model: model, snapshot: snapshot, light: light)
                .environment(\.islandLayoutProbe, true).frame(height: slot))
            let fittingSize = host.fittingSize
            host.setFrameSize(fittingSize)
            host.layoutSubtreeIfNeeded()
            rowWidths.append(fittingSize.width)
            XCTAssertEqual(fittingSize.height, slot)

            let badge = try XCTUnwrap(descendant(of: ActivityOrbitView.self, in: host))
            let badgeFrame = host.convert(badge.bounds, from: badge)
            XCTAssertEqual(badgeFrame.size, CGSize(width: 21, height: 21))
            XCTAssertEqual(badgeFrame.minX, 0, accuracy: 0.5)
            XCTAssertEqual(badgeFrame.midY, host.bounds.midY, accuracy: 0.5)
            let ring = try XCTUnwrap(descendant(of: QuotaRingsView.self, in: host))
            let ringFrame = host.convert(ring.bounds, from: ring)
            XCTAssertEqual(ringFrame.size, CGSize(width: 19, height: 19))
            XCTAssertEqual(ringFrame.minX - badgeFrame.maxX, 6, accuracy: 0.5)
            XCTAssertEqual(ringFrame.midY, host.bounds.midY, accuracy: 0.5)

            let quotaView = try XCTUnwrap(descendant(of: AlternatingQuotaView.self, in: host))
            let numberFrame = host.convert(quotaView.bounds, from: quotaView)
            XCTAssertEqual(numberFrame.minX - ringFrame.maxX, 6, accuracy: 0.5)
            XCTAssertEqual(fittingSize.width - numberFrame.maxX, 0, accuracy: 0.5)
            let readings = (quotaView.layer?.sublayers ?? []).compactMap { ($0 as? CATextLayer)?.string as? NSAttributedString }
            XCTAssertEqual(readings.count, 2)
            XCTAssertEqual(numberFrame.width, ceil(try XCTUnwrap(readings.map { $0.size().width }.max())), accuracy: 0.5)
            for text in readings {
                for index in [0, text.length - 1] {
                    let font = try XCTUnwrap(text.attribute(.font, at: index, effectiveRange: nil) as? NSFont)
                    XCTAssertEqual(font.pointSize, systemSize)
                }
            }
        }
        XCTAssertEqual(rowWidths.first, rowWidths.last, "The island size preference must not resize the menu bar item")
        await model.shutdown()
    }

    func testMenuBarBadgeInkReachesTheItemEdgesInBothModes() async throws {
        let (model, _, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        var layout = CompactBarConfiguration()
        layout.trailing = [.activity]
        for mode in [CompactBarConfiguration.Icons.single, .separate] {
            layout.icons = mode
            let snapshot = model.compactBarSnapshot(preview: layout, menuBar: true)
            XCTAssertEqual(snapshot.activity.core, .idle)
            for light in [true, false] {
                let renderer = ImageRenderer(content: MenuBarMiniBar(model: model, snapshot: snapshot, light: light))
                renderer.scale = 2
                let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                XCTAssertEqual(image.pixelsWide, 42, "21 pt badge at 2×; AppKit adds the side padding")
                let ink = (0..<image.pixelsWide).filter { x in
                    (image.colorAt(x: x, y: image.pixelsHigh / 2)?.alphaComponent ?? 0) > 0.1
                }
                XCTAssertEqual(ink.first, 0)
                XCTAssertEqual(ink.last, image.pixelsWide - 1)
            }
        }
        await model.shutdown()
    }

    func testMenuBarAlternatingQuotaReservesOnlyTheWidestActualReading() {
        let entries: [AlternatingQuotaText.Entry] = [.init(text: "7%", color: .white), .init(text: "100%", color: .white)]
        func number(_ readings: [AlternatingQuotaText.Entry], animates: Bool) -> AlternatingQuotaText {
            AlternatingQuotaText(entries: readings, animates: animates, unitSize: MenuBarItemMetrics.fontSize)
        }
        let text = number(entries, animates: false)
        let narrow = ceil(text.attributed(entries[0]).size().width)
        let wide = ceil(text.attributed(entries[1]).size().width)
        XCTAssertLessThan(narrow, wide)
        for animates in [true, false] {
            let host = NSHostingView(rootView: number(entries, animates: animates))
            XCTAssertEqual(host.fittingSize.width, wide)
            host.rootView = number(entries.reversed(), animates: animates)
            XCTAssertEqual(host.fittingSize.width, wide)
            host.rootView = number([entries[0], .init(text: "4%", color: .white)], animates: animates)
            XCTAssertEqual(host.fittingSize.width, narrow)
        }
    }

    func testHeightChangesKeepTheTopEdgeAndOnlyResizeToTheMeasuredHeights() async throws {
        let (model, _, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        final class RecordingPanel: NSPanel {
            var frames: [CGRect] = []

            // Use the synthetic work area even when the host display is shorter.
            override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
                frameRect
            }

            override func setFrame(_ frame: NSRect, display: Bool) {
                frames.append(frame)
                super.setFrame(frame, display: display)
            }
        }
        let window = RecordingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
        let popup = MenuBarPopup(model: model)
        window.contentView = popup
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let workArea = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let item = CGRect(x: 944, y: 800, width: 40, height: 24)
        let frames = [320, 475, 265].map {
            IslandGeometry.menuBarDropdownFrame(anchor: item, visible: workArea, width: 404, contentHeight: CGFloat($0))
        }
        window.frames = []
        for frame in frames {
            popup.update(frame: frame, item: item, alert: nil, animated: true, reduceMotion: false)
            XCTAssertEqual(window.frame.maxY, frame.maxY)
        }
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.frame == frames.last }, object: nil)
        await fulfillment(of: [settled], timeout: 3)
        XCTAssertEqual(window.frames, frames)
        await model.shutdown()
    }

    func testDropdownUsesAnchoredDisplayAndFitsItsWorkArea() throws {
        let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary = CGRect(x: -1280, y: 210, width: 1280, height: 800)
        let visible = CGRect(x: -1280, y: 246, width: 1280, height: 740)
        let anchor = CGRect(x: -690, y: 986, width: 100, height: 24)
        XCTAssertEqual(IslandGeometry.menuBarScreenIndex(anchor: anchor, screens: [main, secondary]), 1)
        XCTAssertNil(IslandGeometry.menuBarScreenIndex(anchor: anchor.offsetBy(dx: -1300, dy: 0), screens: [main, secondary]))
        XCTAssertNil(IslandGeometry.menuBarScreenIndex(anchor: .zero, screens: [main, secondary]))

        let frame = IslandGeometry.menuBarDropdownFrame(anchor: anchor, visible: visible, width: 404, contentHeight: 320)
        XCTAssertEqual(frame.midX, anchor.midX)
        XCTAssertEqual(frame.maxY, visible.maxY - 8)
        XCTAssertEqual(frame.height, 320)

        let right = CGRect(x: -40, y: 986, width: 30, height: 24)
        let tall = IslandGeometry.menuBarDropdownFrame(anchor: right, visible: visible, width: 680, contentHeight: 2000)
        XCTAssertEqual(tall.maxX, visible.maxX - 8)
        XCTAssertEqual(tall.minY, visible.minY + 8)
        XCTAssertEqual(tall.height, visible.height - 16)

        let left = CGRect(x: -1275, y: 960, width: 30, height: 24)
        let inset = IslandGeometry.menuBarDropdownFrame(anchor: left, visible: visible, width: 404, contentHeight: 320)
        XCTAssertEqual(inset.minX, visible.minX + 8)
        XCTAssertEqual(inset.maxY, left.minY - 6)
    }

    func testLayerAnchorTracksTheItemAfterClampingAtEitherScreenEdge() {
        let visible = CGRect(x: -1440, y: 30, width: 1440, height: 850)
        for x in [-1438, -37] {
            let item = CGRect(x: x, y: 880, width: 28, height: 24)
            let frame = IslandGeometry.menuBarDropdownFrame(anchor: item, visible: visible, width: 404, contentHeight: 320)
            let pivot = MenuBarPopupMotion.anchor(item: item, frame: frame)
            XCTAssertEqual(pivot.y, 1)
            XCTAssertEqual(frame.minX + pivot.x * frame.width, item.midX, accuracy: 0.0001)
            XCTAssertNotEqual(pivot.x, 0.5)
        }
        XCTAssertEqual(MenuBarPopupMotion.anchor(item: nil, frame: visible), CGPoint(x: 0.5, y: 1))
    }

    func testPanelAndAlertReverseFromThePresentedTransformAndReduceToAWindowFade() throws {
        let interrupted = MenuBarPopupMotion.Value(opacity: 0.43, scale: 0.977, rise: 3.5)
        for alert in [false, true] {
            let entry = MenuBarPopupMotion(opening: true, alert: alert, reduceMotion: false, presented: nil)
            XCTAssertEqual(entry.from, .init(opacity: 0, scale: alert ? 0.98 : 0.96, rise: alert ? 3 : 6))
            XCTAssertEqual(entry.duration, alert ? 0.16 : 0.20)
            let spring = try XCTUnwrap(entry.transformAnimation() as? CASpringAnimation)
            XCTAssertEqual(spring.damping, 2 * sqrt(spring.mass * spring.stiffness), accuracy: 0.0001)
            for opening in [false, true] {
                let motion = MenuBarPopupMotion(opening: opening, alert: alert, reduceMotion: false,
                    presented: .init(opacity: interrupted.opacity, transform: interrupted.transform))
                XCTAssertEqual(motion.from, interrupted)
                let animation = try XCTUnwrap(motion.transformAnimation())
                XCTAssertEqual(animation.keyPath, "transform")
                let transform = try XCTUnwrap((animation.fromValue as? NSValue)?.caTransform3DValue)
                XCTAssertTrue(CATransform3DEqualToTransform(transform, interrupted.transform))
                let fade = MenuBarPopupMotion(opening: opening, alert: alert, reduceMotion: true, presented: interrupted)
                XCTAssertEqual(fade.from, .init(opacity: interrupted.opacity))
                XCTAssertEqual(fade.to, .init(opacity: opening ? 1 : 0))
                XCTAssertNil(fade.transformAnimation())
                XCTAssertEqual(fade.opacity(at: 0), interrupted.opacity)
                let middle = fade.opacity(at: fade.duration / 2)
                XCTAssertGreaterThan(middle, min(fade.from.opacity, fade.to.opacity))
                XCTAssertLessThan(middle, max(fade.from.opacity, fade.to.opacity))
                XCTAssertEqual(fade.opacity(at: fade.duration), fade.to.opacity, accuracy: 0.0001)
            }
        }
    }

    func testCommittedOpeningStartsOnTheNextTickAndCloseCanFinishWithoutAnotherTick() async throws {
        final class RecordingPanel: NSPanel {
            var didOrderOut: ((CGFloat) -> Void)?

            override func orderOut(_ sender: Any?) {
                super.orderOut(sender)
                didOrderOut?(alphaValue)
            }
        }
        let (model, _, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        var now = 5.0
        let frame = CGRect(x: 100, y: 400, width: 404, height: 320)
        let window = RecordingPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let popup = MenuBarPopup(model: model, mediaTime: { now })
        window.contentView = popup
        popup.prepareDropdown(frame: frame)
        XCTAssertTrue(popup.isParked)
        model.setExpanded(true)
        popup.update(frame: frame, item: nil, alert: nil, animated: true, reduceMotion: false)
        XCTAssertFalse(popup.isParked)
        XCTAssertFalse(popup.openingCommitted)
        CATransaction.flush()
        // The returning content's own loops must not hold the transparent frame back.
        try await TestWait.until { popup.openingCommitted }
        XCTAssertTrue(popup.openingCommitted, "Transparent content committed")

        now += 0.050
        popup.advanceFade(to: now)
        XCTAssertEqual(window.alphaValue, 0)
        let start = now
        let motion = MenuBarPopupMotion(opening: true, alert: false, reduceMotion: false, presented: nil)
        for tick in 1...12 {
            let elapsed = Double(tick) / 60
            now = start + elapsed
            popup.advanceFade(to: now)
            XCTAssertEqual(window.alphaValue, motion.opacity(at: elapsed), accuracy: 0.005)
        }
        XCTAssertEqual(window.alphaValue, 1)
        let hidden = expectation(description: "Close deadline orders out")
        window.didOrderOut = { alpha in
            XCTAssertEqual(alpha, 0)
            hidden.fulfill()
        }
        model.close()
        popup.update(frame: nil, item: nil, alert: nil, animated: true, reduceMotion: false)
        popup.advanceFade(to: now + 0.120)
        XCTAssertGreaterThan(window.alphaValue, 0)
        await fulfillment(of: [hidden], timeout: 1)
        window.didOrderOut = nil
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(popup.isAnimating)
        XCTAssertTrue(popup.isParked, "A finished close takes the content out of the window")
        await model.shutdown()
    }

    func testClosedDropdownLeavesTheWindowAndOpensAtTheSizeItsContentNowHas() async throws {
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let (model, defaults, name, directory) = try fixture(menuBarAtLaunch: true, demoClock: { clock })
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        var now = 100.0
        let screen = TestScreen()
        let controller = PanelController(model: model, screens: { [screen] }, mediaTime: { now },
            makeDisplayLink: { _, _, _ in nil }, statusBar: nil)
        defer { controller.stop() }
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.title == "Codex Pacer" })
        let popup = try XCTUnwrap(panel.contentView as? MenuBarPopup)
        XCTAssertTrue(popup.isParked, "The dropdown prepared at launch leaves the window")

        // Queued size reports arrive on later turns.
        func reportsArrive() async throws { try await Task.sleep(nanoseconds: 300_000_000) }
        func finishMotion() { for _ in 0..<2 { now += 1; controller.advanceMotion(to: now) } }
        func restyle(_ style: ExpandedPanelOptions.RowStyle) {
            var options = ExpandedPanelOptions.load(from: defaults)
            options.rowStyle = style
            options.save(to: defaults)
            model.reloadPanelSettings()
        }
        // The first frame must already be the one the live content asks for.
        func checkOpening(_ open: () -> Void) async throws -> CGRect {
            open()
            XCTAssertFalse(popup.isParked)
            let first = panel.frame
            XCTAssertEqual(popup.targetFrame, first)
            finishMotion()
            try await reportsArrive()
            XCTAssertEqual(popup.targetFrame, first, "No correction follows the opening")
            XCTAssertEqual(panel.frame, first)
            return first
        }
        func close() {
            model.close()
            now += 0.05
            controller.advanceMotion(to: now)
            XCTAssertTrue(panel.isVisible)
            XCTAssertFalse(popup.isParked, "The closing face stays in the window")
            finishMotion()
            XCTAssertFalse(panel.isVisible)
            XCTAssertTrue(popup.isParked)
        }

        try await reportsArrive()
        let launchHeight = model.panelContentHeight
        model.setDemoStage(.thinking)
        XCTAssertGreaterThan(model.visibleActivities.count, 1)
        let twoLine = try await checkOpening { controller.show() }
        XCTAssertGreaterThan(model.panelContentHeight, launchHeight, "Tasks that arrived while parked are measured as it opens")
        close()
        let measured = model.panelContentHeight
        restyle(.oneLine)
        try await reportsArrive()
        XCTAssertEqual(model.panelContentHeight, measured, "Nothing lays out a parked dropdown")
        let oneLine = try await checkOpening { controller.show() }
        XCTAssertLessThan(oneLine.height, twoLine.height)
        XCTAssertEqual(oneLine.maxY, twoLine.maxY)

        // A reopened close continues with the face it was closing.
        model.close()
        now += 0.05
        controller.advanceMotion(to: now)
        controller.show()
        XCTAssertFalse(popup.isParked)
        XCTAssertEqual(popup.targetFrame, oneLine)
        finishMotion()
        XCTAssertEqual(panel.alphaValue, 1)
        close()

        // An alert takes the window; the dropdown behind it follows nothing until the alert lands in it.
        restyle(.twoLine)
        let alert = try XCTUnwrap(CollapseExpandPreview.sampleAlert)
        model.alert = alert
        controller.layout(animated: true)
        XCTAssertFalse(popup.isParked)
        XCTAssertNotEqual(panel.frame.size, twoLine.size)
        finishMotion()
        try await reportsArrive()
        let behindAlert = model.panelContentHeight
        restyle(.oneLine)
        try await reportsArrive()
        XCTAssertEqual(model.panelContentHeight, behindAlert, "Nothing lays out the dropdown behind an alert")
        let landed = try await checkOpening { model.setExpanded(true) }
        XCTAssertNil(model.alert)
        XCTAssertEqual(landed, oneLine)
        close()

        // A dismissed alert releases its face; the next opening builds the dropdown afresh.
        model.alert = alert
        controller.layout(animated: true)
        finishMotion()
        model.dismissAlert()
        finishMotion()
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(popup.isParked)
        restyle(.twoLine)
        let reopened = try await checkOpening { controller.show() }
        XCTAssertEqual(reopened, twoLine)
        close()
        await model.shutdown()
    }

    func testPopupFadesTheWindowWithItsShadowAndKeepsTheMaterialCarrierOpaque() async throws {
        final class RecordingPanel: NSPanel {
            var alphaAtOrderIn: CGFloat?
            var alphaAtOrderOut: CGFloat?
            var whileOrdering: (() -> Void)?

            override func orderFrontRegardless() {
                alphaAtOrderIn = alphaValue
                super.orderFrontRegardless()
                whileOrdering?()
            }

            override func orderOut(_ sender: Any?) {
                alphaAtOrderOut = alphaValue
                super.orderOut(sender)
            }
        }
        let (model, defaults, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let frame = CGRect(x: 100, y: 400, width: 404, height: 320)
        for (appearance, reduced) in [(IslandAppearance.classic, false), (.liquidGlass, false), (.liquidGlass, true)] {
            defaults.set(appearance.rawValue, forKey: "islandAppearance")
            model.applySettings(sourceChanged: false)
            let window = RecordingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = true
            var now = 10.0
            let popup = MenuBarPopup(model: model, mediaTime: { now })
            window.contentView = popup
            defer { window.close() }
            let carrierView = try XCTUnwrap(popup.subviews.first)
            let carrier = try XCTUnwrap(carrierView.layer)
            // Sample the face inside the rim, clear of text, while the window
            // itself is fading. A desktop backdrop is unavailable offscreen.
            func checkClassicFill() throws {
                guard appearance == .classic else { return }
                let host = try XCTUnwrap(carrierView.subviews.first)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let fill = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 100, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
                XCTAssertEqual(fill.alphaComponent, 1, accuracy: 0.01)
                XCTAssertLessThan(max(fill.redComponent, fill.greenComponent, fill.blueComponent), 0.02)
            }
            let alert = reduced ? try XCTUnwrap(CollapseExpandPreview.sampleAlert) : nil
            if let alert { model.alert = alert } else { model.setExpanded(true) }
            // Hold the enclosing transaction open, including the entry pose.
            // Ticks before the commit cannot consume any of the opening curve.
            window.whileOrdering = {
                popup.advanceFade(to: now + 0.016)
                popup.advanceFade(to: now + 0.033)
                XCTAssertEqual(window.alphaValue, 0)
                XCTAssertNil(carrier.animation(forKey: "menuBarPopup"))
            }
            CATransaction.begin()
            popup.update(frame: frame, item: nil, alert: alert, animated: true, reduceMotion: reduced)
            window.whileOrdering = nil
            XCTAssertEqual(window.alphaAtOrderIn, 0)
            XCTAssertEqual(window.animationBehavior, .none)
            XCTAssertTrue(window.hasShadow)
            XCTAssertEqual(carrier.opacity, 1)
            // A status-item layout can arrive without requesting a new transition.
            popup.update(frame: frame, item: nil, alert: alert, animated: false, reduceMotion: reduced)
            now += 0.119
            popup.advanceFade(to: now)
            XCTAssertEqual(window.alphaValue, 0)
            XCTAssertNil(carrier.animation(forKey: "menuBarPopup"))
            now = 10.120
            popup.advanceFade(to: now)
            XCTAssertEqual(window.alphaValue, 0, "The timeout starts a full fade")
            let animations = (carrier.animationKeys() ?? []).compactMap { carrier.animation(forKey: $0) }
            XCTAssertEqual(animations.count, reduced ? 0 : 1)
            if !reduced {
                XCTAssertEqual((animations.first as? CABasicAnimation)?.keyPath, "transform")
            }
            CATransaction.commit()
            now += 1.0 / 60
            popup.advanceFade(to: now)
            XCTAssertGreaterThan(window.alphaValue, 0)
            XCTAssertLessThan(window.alphaValue, 0.3, "The first visible frame starts near transparent")
            try checkClassicFill()
            now += 1
            popup.advanceFade(to: now)
            XCTAssertEqual(window.alphaValue, 1)
            model.close()
            popup.update(frame: nil, item: nil, alert: nil, animated: true, reduceMotion: reduced)
            let closeDeadline = now + (reduced ? 0.10 : 0.14)
            XCTAssertTrue(window.isVisible)
            XCTAssertEqual(carrier.opacity, 1, "The outgoing hosted face stays opaque until the window orders out")
            now += 0.05
            popup.advanceFade(to: now)
            XCTAssertGreaterThan(window.alphaValue, 0)
            XCTAssertLessThan(window.alphaValue, 1)
            try checkClassicFill()
            XCTAssertTrue(window.isVisible)
            now = closeDeadline - 1.0 / 60
            popup.advanceFade(to: now)
            XCTAssertGreaterThan(window.alphaValue, 0)
            XCTAssertTrue(window.isVisible)
            now = closeDeadline
            popup.advanceFade(to: now)
            XCTAssertFalse(window.isVisible)
            XCTAssertEqual(window.alphaAtOrderOut, 0)
            window.alphaAtOrderIn = nil
            popup.update(frame: frame, item: nil, alert: alert, animated: false, reduceMotion: reduced)
            XCTAssertEqual(window.alphaAtOrderIn, 0, "Even an immediate presentation orders front transparent")
            XCTAssertEqual(window.alphaValue, 1)
            window.contentView = nil
            XCTAssertEqual(window.alphaValue, 1, "The shared island window recovers its normal opacity")
            XCTAssertEqual(window.animationBehavior, .default)
        }
        await model.shutdown()
    }

    func testMenuBarLayoutRestoreKeepsCollapsedLayoutAndPlacement() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let providers = Set(model.enabledProviders)
        let standard = CompactBarConfiguration.standard(enabled: providers)
        let defaultMenu = MenuBarLayout.standard(enabled: providers)
        XCTAssertEqual(defaultMenu.icons, .separate)
        XCTAssertEqual(defaultMenu.trailing, [.activity] + Array(standard.quotaItems.prefix(1)) + [.warnings, .tps])

        var collapsed = standard
        collapsed.hide(.activity)
        collapsed.move(.firstOutput, to: .leading)
        model.saveCompactConfiguration(collapsed)
        let legacyLayout = CompactIslandLayout(leading: [.status], trailing: [.quotaGauge])
        legacyLayout.save(to: defaults)
        IslandDisplayMode.floating.save(to: defaults)
        IslandPosition.topRight.save(to: defaults)
        model.islandHideMode = .always
        model.expandMode = .click
        model.applySettings(sourceChanged: false)
        model.placeMoved(toDisplay: "display", name: "Test display")
        let savedIsland = defaults.data(forKey: CompactBarConfiguration.defaultsKey)
        let savedPositions = defaults.data(forKey: IslandScreenMemory.defaultsKey)
        IslandDisplayMode.menuBar.save(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertEqual(model.menuBarLayout, defaultMenu)

        var older = defaultMenu
        older.icons = .single
        older.hide(.tps)
        let quota = try XCTUnwrap(older.quotaItems.first)
        older.move(quota, to: .leading)
        older.move(.status, to: .leading)
        older.quotas[quota.rawValue]?.show = .numberOnly
        older.shared.paceTick = false
        defaults.set(Data(older.json.utf8), forKey: MenuBarLayout.defaultsKey)
        model.applySettings(sourceChanged: false)
        var merged = older
        merged.leading = []
        merged.trailing = [quota, .status, .activity, .warnings]
        XCTAssertEqual(model.menuBarLayout, merged)

        var edited = defaultMenu
        edited.move(.status, to: .trailing)
        edited.hide(.warnings)
        model.saveMenuBarLayout(edited)
        XCTAssertEqual(MenuBarLayout.load(from: defaults, enabled: providers), edited)
        XCTAssertEqual(model.compactLayout, collapsed)
        XCTAssertEqual(defaults.data(forKey: CompactBarConfiguration.defaultsKey), savedIsland)
        XCTAssertEqual(defaults.data(forKey: IslandScreenMemory.defaultsKey), savedPositions)

        // 4.10.0 recognizes only the three previous modes and reads the legacy layout key.
        let oldMode = defaults.string(forKey: "islandDisplayMode").flatMap { value in
            ["automatic", "notch", "floating"].contains(value) ? value : nil
        } ?? (defaults.bool(forKey: "floatingIsland") ? "floating" : "automatic")
        XCTAssertEqual(oldMode, "automatic")
        XCTAssertEqual(CompactIslandLayout.load(from: defaults), legacyLayout)
        let bytes = try XCTUnwrap(defaults.data(forKey: CompactBarConfiguration.defaultsKey))
        XCTAssertEqual(CompactBarConfiguration.decode(String(decoding: bytes, as: UTF8.self)), collapsed)

        model.saveMenuBarLayout(CompactBarConfiguration())
        XCTAssertEqual(MenuBarLayout.load(from: defaults, enabled: providers), CompactBarConfiguration())
        model.restoreMenuBarLayout(enabled: providers)
        XCTAssertEqual(model.menuBarLayout, defaultMenu)
        XCTAssertNil(defaults.object(forKey: MenuBarLayout.defaultsKey))
        defaults.set(Data("{\"version\":2}".utf8), forKey: MenuBarLayout.defaultsKey)
        XCTAssertEqual(MenuBarLayout.load(from: defaults, enabled: providers), defaultMenu)

        IslandDisplayMode.floating.save(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertEqual(model.compactLayout, collapsed)
        XCTAssertEqual(model.islandPosition, .topRight)
        XCTAssertEqual(model.islandHideMode, .always)
        XCTAssertEqual(model.expandMode, .click)
        XCTAssertEqual(defaults.string(forKey: IslandHideMode.defaultsKey), IslandHideMode.always.rawValue)
        XCTAssertEqual(defaults.string(forKey: IslandExpandMode.defaultsKey), IslandExpandMode.click.rawValue)
        await model.shutdown()
    }

    func testSettingsAndWelcomeShowRelevantRows() {
        XCTAssertEqual(PositionRow.shown(menuBar: true, attached: false, iconVisible: true),
                       [.position, .menuBarLayout, .fullscreen])
        XCTAssertEqual(PositionRow.shown(menuBar: true, attached: false, iconVisible: nil),
                       [.position, .menuBarLayout, .fullscreen])
        XCTAssertEqual(PositionRow.shown(menuBar: true, attached: false, iconVisible: false),
                       [.position, .menuBarWarning, .menuBarLayout, .fullscreen])
        XCTAssertEqual(PositionRow.shown(menuBar: false, attached: false, iconVisible: false),
                       [.position, .collapsedLayout, .reset, .display, .memory, .fullscreen])
        XCTAssertEqual(PositionRow.shown(menuBar: false, attached: true, iconVisible: nil),
                       [.position, .collapsedLayout, .display, .memory, .fullscreen])
        XCTAssertEqual(CollapseExpandRow.shown(menuBar: true), [], "Pop-ups live in Alerts & Notifications")
        XCTAssertEqual(CollapseExpandRow.shown(menuBar: false), [.hide, .expand])
        XCTAssertEqual(CollapseExpandRow.shown(menuBar: true, welcome: true), [.popups])
        XCTAssertEqual(CollapseExpandRow.shown(menuBar: false, welcome: true), [.hide, .expand, .popups])
    }

    func testMenuBarAlertsFollowItemOrFallBackToTopCentreWithFullscreenGate() throws {
        let visible = CGRect(x: 1440, y: 25, width: 1600, height: 950)
        let anchor = CGRect(x: 2540, y: 975, width: 66, height: 24)
        let size = CGSize(width: 580, height: 86)
        let attached = try XCTUnwrap(IslandAlertPlacement.menuBar(anchor: anchor, size: size, visible: visible,
                                                                fullScreen: false, showsInFullscreen: false))
        XCTAssertEqual(attached.frame.midX, anchor.midX)
        XCTAssertEqual(attached.frame.maxY, IslandGeometry.menuBarDropdownFrame(anchor: anchor, visible: visible,
            width: 404, contentHeight: 500).maxY)
        let hidden = try XCTUnwrap(IslandAlertPlacement.menuBar(anchor: nil, size: size, visible: visible,
                                                              fullScreen: false, showsInFullscreen: false))
        XCTAssertEqual(hidden.frame.midX, visible.midX)
        XCTAssertEqual(hidden.frame.maxY, visible.maxY - 8)
        XCTAssertNil(IslandAlertPlacement.menuBar(anchor: nil, size: size, visible: visible, fullScreen: true, showsInFullscreen: false))
        XCTAssertNil(IslandAlertPlacement.menuBar(anchor: anchor, size: size, visible: visible, fullScreen: true, showsInFullscreen: false))
        XCTAssertEqual(IslandAlertPlacement.menuBar(anchor: nil, size: size, visible: visible, fullScreen: true, showsInFullscreen: true), hidden)
    }

    func testAccessibilityNamesBothPeriodsAndAnnouncesTheDisplayedPaceOnce() async throws {
        let (model, _, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        model.now = now
        let data = try JSONSerialization.data(withJSONObject: ["rateLimits": [
            "primary": ["usedPercent": 20, "windowDurationMins": 300, "resetsAt": now.timeIntervalSince1970 + 9000],
            "secondary": ["usedPercent": 70, "windowDurationMins": 10080, "resetsAt": now.timeIntervalSince1970 + 302400]]])
        model.quota = try QuotaSnapshot.decode(data, capturedAt: now)
        var layout = CompactBarConfiguration.menuBarStandard(enabled: [.codex])
        let item = try XCTUnwrap(layout.quotaItems.first)
        func label() -> String {
            model.saveMenuBarLayout(layout)
            return MenuBarStatusLabel.text(model: model, snapshot: model.compactBarSnapshot(menuBar: true))
        }
        layout.quotas[item.rawValue]?.show = .ringOnly
        let rings = label()
        XCTAssertTrue(rings.contains("Codex 5 hours 80% left"), rings)
        XCTAssertTrue(rings.contains("Codex 7 days 30% left"), rings)
        layout.quotas[item.rawValue]?.show = .ringAndNumber
        layout.quotas[item.rawValue]?.number = .pace
        let pace = label()
        XCTAssertTrue(pace.contains("Codex 7 days: Pace 60%"), pace)
        XCTAssertTrue(pace.contains("Codex 5 hours 80% left"), pace)
        XCTAssertEqual(pace.components(separatedBy: "7 days").count, 2)
        layout.quotas[item.rawValue]?.show = .numberOnly
        let number = label()
        XCTAssertTrue(number.contains("Codex 7 days: Pace 60%"), number)
        XCTAssertFalse(number.contains("5 hours"))
        await model.shutdown()
    }

    func testAccessibilitySummarizesActivityAndQuotaInBothLanguages() {
        let reading = CompactRingReading.ID(provider: .codex, measure: "5h")
        for (language, expected) in [(AppLanguage.english, "Codex Pacer, 2 tasks running, 1 needs you, Codex 5 hours 43% left"),
                                     (.simplifiedChinese, "Codex Pacer，2 个任务运行中，1 个等你处理，Codex 5 小时 额度剩 43%")] {
            let quota = MenuBarStatusLabel.quotaText(reading, 42.8, language: language)
            XCTAssertEqual(MenuBarStatusLabel.text(running: 2, needsYou: 1, ended: 0, quotas: [quota], language: language), expected)
        }
        XCTAssertEqual(MenuBarStatusLabel.quotaText(reading, 60, metric: .pace, language: .simplifiedChinese), "Codex 5 小时：配速 60%")
        XCTAssertEqual(MenuBarStatusLabel.text(running: 0, needsYou: 0, ended: 0, quotas: [], language: .english), "Codex Pacer, Idle")
        XCTAssertEqual(MenuBarStatusLabel.text(running: 1, needsYou: 2, ended: 0, quotas: [], language: .english),
                       "Codex Pacer, 1 task running, 2 need you")
        XCTAssertEqual(MenuBarStatusLabel.text(running: 0, needsYou: 0, ended: 2, quotas: [], language: .english), "Codex Pacer, 2 ended")
    }
}
