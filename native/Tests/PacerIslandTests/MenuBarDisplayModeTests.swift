import AppKit
import PacerCore
import PacerMacSupport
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

        var time = 0.0
        let screen = TestScreen()
        let controller = PanelController(model: model, screens: { [screen] }, mediaTime: { time }, makeDisplayLink: { _, _, _ in nil }, statusBar: nil)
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
        XCTAssertFalse(model.pinned, "Clicking open does not pin the dropdown")
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary), "The full-screen switch only gates alerts")
        XCTAssertLessThanOrEqual(panel.frame.maxY, screen.visibleFrame.maxY - 8)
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

        var edited = defaultMenu
        edited.move(.status, to: .leading)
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
