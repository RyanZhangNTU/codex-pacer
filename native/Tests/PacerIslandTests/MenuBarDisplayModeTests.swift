import AppKit
import PacerCore
import PacerMacSupport
import QuartzCore
import SwiftUI
import XCTest
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class MenuBarDisplayModeTests: XCTestCase {
    private func fixture(menuBarAtLaunch: Bool = false) throws -> (IslandModel, UserDefaults, String, URL) {
        let name = testDefaultsName("menubar-display-mode-tests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-menubar-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults.set(directory.path, forKey: "codexHome")
        defaults.set(directory.path, forKey: "claudeHome")
        ProviderModules(codexMode: .enabled, claudeMode: .enabled).save(to: defaults)
        if menuBarAtLaunch { IslandDisplayMode.menuBar.save(to: defaults) }
        let model = IslandModel(demo: true, initiallyExpanded: menuBarAtLaunch, demoArguments: nil, defaults: defaults,
            installation: .init(codexInstalled: false, claudeInstalled: false),
            historyDirectory: directory,
            completionDismissalStore: CompletionDismissalStore(fileURL: directory.appendingPathComponent("dismissals.json")))
        return (model, defaults, name, directory)
    }

    private final class TestScreen: NSScreen {
        override var frame: NSRect { NSRect(x: 0, y: 0, width: 1440, height: 900) }
        override var visibleFrame: NSRect { NSRect(x: 0, y: 0, width: 1440, height: 875) }
        override var localizedName: String { "Test display" }
        override var safeAreaInsets: NSEdgeInsets { NSEdgeInsets() }
        override var maximumFramesPerSecond: Int { 0 }
        override var deviceDescription: [NSDeviceDescriptionKey: Any] { [:] }
        override func isEqual(_ object: Any?) -> Bool { self === object as AnyObject? }
        override var hash: Int { ObjectIdentifier(self).hashValue }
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
        final class Item: NSStatusItem {
            override var autosaveName: NSStatusItem.AutosaveName! { get { nil } set {} }
        }
        final class Bar: NSStatusBar {
            let item = Item()
            override var thickness: CGFloat { 24 }
            override func statusItem(withLength length: CGFloat) -> NSStatusItem {
                item.length = length
                return item
            }
            override func removeStatusItem(_ item: NSStatusItem) {}
        }
        func drainStatusQueue() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        let (model, _, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let bar = Bar()
        let screen = TestScreen()
        var now = 100.0
        let controller = PanelController(model: model, screens: { [screen] }, mediaTime: { now },
            makeDisplayLink: { _, _, _ in nil }, statusBar: bar)
        defer { controller.stop() }
        let button = try XCTUnwrap(bar.item.view as? MenuBarStatusButton)
        XCTAssertEqual(model.menuBarLight, button.isLight)
        let icon = try XCTUnwrap(button.subviews.first as? NSHostingView<MenuBarStatusContent>)
        let panel = try XCTUnwrap(NSApp.windows.first { $0.title == "Codex Pacer" })
        let popup = try XCTUnwrap(panel.contentView as? MenuBarPopup)
        func clickEvent(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: now,
                windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        button.appearance = NSAppearance(named: .aqua)
        await drainStatusQueue()
        XCTAssertEqual(model.menuBarLight, true)
        XCTAssertFalse(button.isHighlighted)

        // An appearance pass already enqueued when the opening press arrives.
        button.appearance = NSAppearance(named: .darkAqua)
        button.mouseDown(with: try clickEvent(.leftMouseDown))
        button.mouseUp(with: try clickEvent(.leftMouseUp))
        await drainStatusQueue()
        XCTAssertTrue(popup.isAnimating)
        XCTAssertTrue(button.isHighlighted)
        XCTAssertNotNil(button.layer?.backgroundColor)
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

        // AXPress closes, keyboard activation reverses, then AXPress closes
        // again. Only the last close can release the highlight.
        XCTAssertTrue(button.accessibilityPerformPress())
        button.appearance = NSAppearance(named: .aqua)
        let oldWidth = bar.item.length
        icon.rootView.updateWidth(oldWidth + 10)
        icon.rootView.updateWidth(oldWidth + 20)
        now += 0.06
        controller.advanceMotion(to: now)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(bar.item.action), to: bar.item.target, from: bar.item))
        XCTAssertTrue(model.expanded)
        XCTAssertTrue(button.accessibilityPerformPress())
        await drainStatusQueue()
        XCTAssertTrue(popup.isAnimating)
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(button.isHighlighted)
        XCTAssertEqual(icon.appearance?.name, .darkAqua)
        XCTAssertEqual(model.menuBarLight, false)
        XCTAssertEqual(bar.item.length, oldWidth)

        // Leave the last close to the deadline, without another display tick.
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !panel.isVisible && model.menuBarLight == true
        }, object: nil)
        await fulfillment(of: [closed], timeout: 2)
        XCTAssertFalse(button.isHighlighted)
        XCTAssertNil(button.layer?.backgroundColor)
        XCTAssertEqual(icon.appearance?.name, .aqua)
        XCTAssertEqual(bar.item.length, oldWidth + 20)
        await model.shutdown()
    }

    func testHeightChangesKeepTheTopEdgeAndOnlyResizeToTheMeasuredHeights() async throws {
        let (model, _, name, directory) = try fixture(menuBarAtLaunch: true)
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        final class RecordingPanel: NSPanel {
            var frames: [CGRect] = []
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
        model.setExpanded(true)
        let committed = expectation(description: "Transparent content committed")
        CATransaction.begin()
        CATransaction.setCompletionBlock { committed.fulfill() }
        popup.update(frame: frame, item: nil, alert: nil, animated: true, reduceMotion: false)
        CATransaction.commit()
        CATransaction.flush()
        await fulfillment(of: [committed], timeout: 2)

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
        let defaultMenu = CompactBarConfiguration.menuBarStandard(enabled: providers)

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
        XCTAssertEqual(PositionRow.shown(menuBar: true, attached: false, iconVisible: false),
                       [.position, .menuBarLayout, .fullscreen, .menuBarWarning])
        XCTAssertEqual(PositionRow.shown(menuBar: false, attached: false, iconVisible: false),
                       [.position, .reset, .display, .memory, .fullscreen])
        XCTAssertEqual(PositionRow.shown(menuBar: false, attached: true, iconVisible: nil),
                       [.position, .display, .memory, .fullscreen])
        XCTAssertEqual(CollapseExpandRow.shown(menuBar: true), [.popups, .retention])
        XCTAssertEqual(CollapseExpandRow.shown(menuBar: false), [.hide, .expand, .popups, .retention])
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

    func testAccessibilitySummarizesActivityAndQuotaInBothLanguages() {
        for (language, expected) in [(AppLanguage.english, "Codex Pacer, 2 tasks running, 1 needs you, Codex 43% left"),
                                     (.simplifiedChinese, "Codex Pacer，2 个任务运行中，1 个等你处理，Codex 额度剩 43%")] {
            let quota = MenuBarStatusLabel.quotaText(.codex, 42.8, language: language)
            XCTAssertEqual(MenuBarStatusLabel.text(running: 2, needsYou: 1, ended: 0, quotas: [quota], language: language), expected)
        }
        XCTAssertEqual(MenuBarStatusLabel.text(running: 0, needsYou: 0, ended: 0, quotas: [], language: .english), "Codex Pacer, Idle")
        XCTAssertEqual(MenuBarStatusLabel.text(running: 1, needsYou: 2, ended: 0, quotas: [], language: .english),
                       "Codex Pacer, 1 task running, 2 need you")
        XCTAssertEqual(MenuBarStatusLabel.text(running: 0, needsYou: 0, ended: 2, quotas: [], language: .english), "Codex Pacer, 2 ended")
    }
}
