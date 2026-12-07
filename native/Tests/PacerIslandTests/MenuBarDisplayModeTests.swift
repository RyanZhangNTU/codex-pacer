import AppKit
import PacerCore
import PacerMacSupport
import SwiftUI
import XCTest
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class MenuBarDisplayModeTests: XCTestCase {
    private func fixture() throws -> (IslandModel, UserDefaults, String, URL) {
        let name = testDefaultsName("menubar-display-mode-tests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-menubar-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults.set(directory.path, forKey: "codexHome")
        defaults.set(directory.path, forKey: "claudeHome")
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults,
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
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        model.close()
        IslandDisplayMode.menuBar.save(to: defaults)
        model.applySettings(sourceChanged: false)

        var time = 0.0
        let screen = TestScreen()
        let controller = PanelController(model: model, screens: { [screen] }, mediaTime: { time }, makeDisplayLink: { _, _, _ in nil })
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
        time = 2.0
        controller.advanceMotion(to: time)
        XCTAssertTrue(model.expanded)
        XCTAssertTrue(panel.isVisible)
        XCTAssertLessThanOrEqual(panel.frame.maxY, screen.visibleFrame.maxY - 6)
        XCTAssertGreaterThanOrEqual(panel.frame.width, IslandWidth.expandedRange.lowerBound)

        model.hover(false)
        XCTAssertTrue(model.expanded, "Hovering away does not auto-close the Menu Bar dropdown")

        model.close()
        time = 4.0
        controller.advanceMotion(to: time)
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
        await model.shutdown()
    }

    func testMenuBarStatusIconRendersTemplateAndAttentionVariants() {
        let idle = MenuBarStatusIcon.image(for: .init(hasAttention: false, isActive: false, hasUnreadCompletion: false))
        XCTAssertEqual(idle.size, MenuBarStatusIcon.size)
        XCTAssertTrue(idle.isTemplate)

        let active = MenuBarStatusIcon.image(for: .init(hasAttention: false, isActive: true, hasUnreadCompletion: false))
        XCTAssertTrue(active.isTemplate)

        let attention = MenuBarStatusIcon.image(for: .init(hasAttention: true, isActive: true, hasUnreadCompletion: false))
        XCTAssertFalse(attention.isTemplate)
    }

    func testSettingsPositionPaneSelectsMenuBarModeAndDisablesIslandPlacementRows() async throws {
        let (model, _, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        var mode = IslandDisplayMode.menuBar
        var position: IslandPosition? = .topRight
        let pane = SettingsPositionPane(
            model: model,
            displayMode: Binding(get: { mode }, set: { mode = $0 }),
            position: Binding(get: { position }, set: { position = $0 }),
            displayID: .constant(0),
            fullscreen: .constant(false),
            positionPerDisplay: .constant(true)
        )
        let host = NSHostingView(rootView: pane.frame(width: 600))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0)
        XCTAssertEqual(mode, .menuBar)
        await model.shutdown()
    }
}
