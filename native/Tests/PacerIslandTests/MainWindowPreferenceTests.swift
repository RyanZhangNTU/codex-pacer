import XCTest
import PacerCore
@testable import PacerIsland
import PacerTestSupport

final class MainWindowPreferenceTests: XCTestCase {
    private func defaults() -> (UserDefaults, String) {
        let name = testDefaultsName("main-window-preferences")
        return (UserDefaults(suiteName: name)!, name)
    }

    func testStoredPagesFromTheSettingsWindowOpenWhereTheirContentMoved() throws {
        let (defaults, name) = defaults()
        defer { removeTestDefaults(name) }
        XCTAssertEqual(SettingsPane.load(from: defaults), .overview, "A first open lands on Overview")
        let moved: [String: SettingsPane] = ["connections": .remote, "reminders": .notifications,
                                             "whatsNew": .about, "help": .about]
        for (stored, pane) in moved {
            defaults.set(stored, forKey: SettingsPane.defaultsKey)
            XCTAssertEqual(SettingsPane.load(from: defaults), pane, stored)
        }
        let workBuddy = try XCTUnwrap(AgentProvider(rawValue: "workbuddy"))
        let services = HarnessRegistry.legacyIDs + [workBuddy]
        let pages = SettingsPane.pages(services: services)
        for pane in pages {
            defaults.set(pane.rawValue, forKey: SettingsPane.defaultsKey)
            XCTAssertEqual(SettingsPane.load(from: defaults), pane, "Current pages reopen as saved")
        }
        defaults.set("removed", forKey: SettingsPane.defaultsKey)
        XCTAssertEqual(SettingsPane.load(from: defaults), .overview)
        XCTAssertEqual(SettingsPane.groups(services: services)[1], [.codex, .claude, .deepseek, SettingsPane(provider: workBuddy), .modules, .collaboration, .remote])
        XCTAssertFalse(SettingsPane.pages(services: HarnessRegistry.legacyIDs).contains(SettingsPane(provider: workBuddy)),
                       "A module the library keeps folded is not in the sidebar")
    }

    func testAboutKeepsTheHelpTabForAnOldHelpPage() {
        let (defaults, name) = defaults()
        defer { removeTestDefaults(name) }
        XCTAssertEqual(AboutTab.load(from: defaults), .whatsNew)
        defaults.set("help", forKey: SettingsPane.defaultsKey)
        XCTAssertEqual(AboutTab.load(from: defaults), .help, "The old Help page opens on its tab")
        defaults.set(AboutTab.whatsNew.rawValue, forKey: AboutTab.defaultsKey)
        XCTAssertEqual(AboutTab.load(from: defaults), .whatsNew, "A chosen tab wins over the old page")
    }

    func testHighlightLinksOpenThePageTheyIntroduce() {
        let links = WhatsNew.releases.flatMap(\.items).compactMap { item in item.control?.settingsPane.map { (item.titleKey, $0) } }
        XCTAssertEqual(links.map(\.0), ["whats_new.context_usage", "whats_new.antigravity", "whats_new.click_to_open", "whats_new.codex_for_claude",
                                        "whats_new.return_top_center", "whats_new.module_library",
                                        "whats_new.arrange_items", "whats_new.bar_upgrade", "whats_new.fresh_look"])
        XCTAssertEqual(links.map(\.1), [.expandedPanel, .modules, .expandedPanel, .collaboration, .expandedPanel, .modules, .expandedPanel, .collapsedBar, .appearance],
                       "4.9.0 opens Expanded Panel for context usage; 4.8.0 opens the Module Library for Antigravity and Expanded Panel for click to open; 4.7.0 opens Collaboration, where its guide waits")
        for control: WhatsNew.Item.Control in [.openAtLogin, .showEmbeddedSessions, .showAppButtons] {
            XCTAssertNil(control.settingsPane, "A switch stays in place")
        }
    }

    func testDockIconFollowsTheWindowOnlyByDefault() {
        let (defaults, name) = defaults()
        defer { removeTestDefaults(name) }
        XCTAssertEqual(DockIconPreference.load(from: defaults), .whileOpen)
        XCTAssertEqual(DockIconPreference.allCases.map { [$0.showsIcon(windowOpen: false), $0.showsIcon(windowOpen: true)] },
                       [[false, true], [true, true], [false, false]])
        DockIconPreference.never.save(to: defaults)
        XCTAssertEqual(DockIconPreference.load(from: defaults), .never)
        defaults.set("removed", forKey: DockIconPreference.defaultsKey)
        XCTAssertEqual(DockIconPreference.load(from: defaults), .whileOpen)
    }

    @MainActor
    func testIslandExpandModeSurvivesReopeningAndFallsBackToHover() {
        let (defaults, name) = defaults()
        defer { removeTestDefaults(name) }
        func reopen() -> IslandModel { IslandModel(demo: true, demoArguments: nil, defaults: defaults) }
        let model = reopen()
        XCTAssertEqual(model.expandMode, .hover)
        for mode in [IslandExpandMode.click, .hover] {
            model.expandMode = mode
            XCTAssertEqual(defaults.string(forKey: "islandExpandMode"), mode.rawValue)
            XCTAssertEqual(reopen().expandMode, mode)
        }
        defaults.set("future", forKey: "islandExpandMode")
        XCTAssertEqual(reopen().expandMode, .hover)
        XCTAssertEqual(defaults.string(forKey: "islandExpandMode"), "future")
    }
}
