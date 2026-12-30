import XCTest
import PacerCore
@testable import PacerIsland
import SwiftUI
import PacerTestSupport

final class MainWindowPreferenceTests: XCTestCase {
    private func defaults() -> (UserDefaults, String) {
        let name = testDefaultsName("main-window-preferences")
        return (UserDefaults(suiteName: name)!, name)
    }

    func testStoredPagesFromTheSettingsWindowOpenWhereTheirContentMoved() throws {
        let (defaults, name) = defaults()
        defer { removeTestDefaults(name) }
        XCTAssertEqual(SettingsSelection(from: defaults).pane, .overview, "A first open lands on Overview")
        let moved: [String: SettingsPane] = ["history": .tasks, "connections": .remote, "reminders": .notifications,
                                             "whatsNew": .about, "help": .about, "showExpand": .position, "collapseExpand": .position,
                                             "appearance.position": .position]
        for (stored, pane) in moved {
            defaults.set(stored, forKey: SettingsPane.defaultsKey)
            XCTAssertEqual(SettingsSelection(from: defaults).pane, pane, stored)
        }
        let workBuddy = try XCTUnwrap(AgentProvider(rawValue: "workbuddy"))
        let services = HarnessRegistry.legacyIDs + [workBuddy]
        let pages = SettingsPane.pages(services: services)
        for pane in pages {
            defaults.set(pane.rawValue, forKey: SettingsPane.defaultsKey)
            XCTAssertEqual(SettingsSelection(from: defaults).pane, pane, "Current pages reopen as saved")
        }
        defaults.set("removed", forKey: SettingsPane.defaultsKey)
        XCTAssertEqual(SettingsSelection(from: defaults).pane, .overview)
        XCTAssertEqual(SettingsPane.groups(services: services)[0], [.overview, .tasks, .stats, .quota])
        XCTAssertEqual(SettingsPane.groups(services: services)[1], [.codex, .claude, .deepseek, SettingsPane(provider: workBuddy), .modules, .collaboration, .remote])
        XCTAssertFalse(SettingsPane.pages(services: HarnessRegistry.legacyIDs).contains(SettingsPane(provider: workBuddy)),
                       "A module the library keeps folded is not in the sidebar")
    }

    func testLayoutTabSurvivesNavigationRelaunchAndOldPaneIDs() {
        let (defaults, name) = defaults()
        defer { removeTestDefaults(name) }
        defaults.set("layout", forKey: SettingsPane.defaultsKey)
        defaults.set("unknown", forKey: SettingsLayoutTab.defaultsKey)
        XCTAssertEqual(SettingsSelection(from: defaults).layoutTab, .collapsedBar)

        for tab in SettingsLayoutTab.allCases {
            let other: SettingsLayoutTab = tab == .collapsedBar ? .expandedPanel : .collapsedBar
            defaults.set(other.rawValue, forKey: SettingsLayoutTab.defaultsKey)
            defaults.set(tab.rawValue, forKey: SettingsPane.defaultsKey)
            var selection = SettingsSelection(from: defaults)
            XCTAssertEqual(selection.pane, .layout)
            XCTAssertEqual(selection.layoutTab, tab, "A legacy pane ID explicitly chooses its editor")

            selection.open(.page(.general))
            selection.save(to: defaults)
            selection = SettingsSelection(from: defaults)
            selection.open(.page(.layout))
            XCTAssertEqual(selection.layoutTab, tab, "The sidebar remembers the editor even after leaving Layout")
            selection.open(.editor(other))
            selection.save(to: defaults)
            XCTAssertEqual(defaults.string(forKey: SettingsPane.defaultsKey), "layout")
            XCTAssertEqual(SettingsSelection(from: defaults), selection)
            XCTAssertEqual(selection.layoutTab, other)
        }
    }

    func testSettingsPaneLaunchOverridesTakePriorityOverSavedSelection() {
        let (defaults, name) = defaults()
        defer { removeTestDefaults(name) }
        defaults.set("general", forKey: SettingsPane.defaultsKey)
        defaults.set("expandedPanel", forKey: SettingsLayoutTab.defaultsKey)
        let routes: [(String, SettingsPane, SettingsLayoutTab)] = [
            ("collapsedBar", .layout, .collapsedBar), ("expandedPanel", .layout, .expandedPanel),
            ("showExpand", .position, .expandedPanel), ("collapseExpand", .position, .expandedPanel),
            ("position", .position, .expandedPanel), ("layout", .layout, .expandedPanel)
        ]
        // The argument domain is shared by every suite in this process.
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        for (value, pane, tab) in routes {
            var override = arguments
            override[SettingsPane.defaultsKey] = value
            defaults.setVolatileDomain(override, forName: UserDefaults.argumentDomain)
            let selection = SettingsSelection(from: defaults)
            XCTAssertEqual(selection.pane, pane, value)
            XCTAssertEqual(selection.layoutTab, tab, value)
        }
    }

    func testPreferenceSearchOpensThePaneAndEditorForEachRow() {
        let routes: [(SettingsDestination, [String])] = [
            (.page(.tasks), ["history.tasks"]), (.page(.stats), ["main.pane.stats"]), (.page(.quota), ["history.quota"]),
            (.page(.general), ["history.record", "history.importTitle", "history.keep"]),
            (.page(.appearance), ["appearance.glass_transparency", "appearance.accent", "appearance.bar_size"]),
            (.page(.position), PositionRow.allCases.map(\.rawValue) + ["appearance.free_move", "appearance.menu_bar", "settings.main_display", "settings.follow_pointer"]),
            (.page(.position), ["show_expand.hide", "main.panel.expand", "main.panel.expand.click", "show_expand.collapse_expand"]),
            (.page(.layout), ["layout.arrangement"]),
            (.editor(.collapsedBar), ["settings.pane.collapsed", "layout.option.single_core", "layout.quota_component.track",
                                     "layout.quota_component.outer", "common.restore_defaults"]),
            (.editor(.expandedPanel), ["settings.pane.expanded_panel", "main.panel.context_level", "main.panel.row_style",
                                      "panel.block.actions", "main.panel.restore"]),
            (.page(.notifications), ["main.notify.reset_lead", "show_expand.popups", "main.notify.alert_sound", "reminders.retention",
                                     "settings.system_notifications", "main.notify.group.task_events"]), (.page(.general), ["settings.open_at_login"])
        ]
        for (destination, keys) in routes {
            for key in keys {
                XCTAssertEqual(SettingsDestination.matches(L10n.text(key), services: []).first, destination, key)
            }
        }
        let menuBar = SettingsDestination.matches(L10n.text("appearance.menu_bar"), services: [])
        XCTAssertTrue(menuBar.contains(.page(.position)))
        XCTAssertTrue(menuBar.contains(.page(.layout)))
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

    func testHelpOpenStepFollowsTheExpandSetting() {
        XCTAssertEqual(HelpEverydayGuide.caption(0, clicks: false), L10n.text("help.use.caption.1"))
        XCTAssertEqual(HelpEverydayGuide.caption(0, clicks: true), L10n.text("help.use.caption.1.click"))
        XCTAssertNotEqual(HelpEverydayGuide.caption(0, clicks: true), HelpEverydayGuide.caption(0, clicks: false))
        XCTAssertNotEqual(L10n.text("help.use.open_detail.click"), L10n.text("help.use.open_detail"))
        XCTAssertEqual(HelpEverydayGuide.caption(1, clicks: true), L10n.text("help.use.caption.2"), "Only opening differs")
        XCTAssertEqual(HelpEverydayGuide.caption(3, clicks: true, menuBar: true), L10n.text("help.use.caption.icons"))
    }

    func testPageFadesOnlyWhileMoreThanAPointIsBelow() {
        typealias Page = CueScrollView<EmptyView>
        XCTAssertTrue(Page.hasMoreBelow(contentBottom: 1200, viewport: 660))
        XCTAssertTrue(Page.hasMoreBelow(contentBottom: 661.5, viewport: 660))
        // Scrolled to the end, or a page shorter than the window.
        XCTAssertFalse(Page.hasMoreBelow(contentBottom: 661, viewport: 660))
        XCTAssertFalse(Page.hasMoreBelow(contentBottom: 660, viewport: 660))
        XCTAssertFalse(Page.hasMoreBelow(contentBottom: 420, viewport: 660))
        XCTAssertEqual(Page.fadeHeight, 36)
    }

    func testUpdateCheckTurnsHelpToWhatsNew() {
        let release = UpdateFlow.Release(version: "9.0.0", build: "999")
        let idle = UpdateFlow()
        XCTAssertFalse(AboutTab.showsUpdate(idle))
        var checking = idle
        checking.begin(.check)
        XCTAssertTrue(AboutTab.turnsToWhatsNew(from: idle, to: checking), "A check from the menu shows its progress")
        XCTAssertTrue(AboutTab.showsUpdate(checking), "Opening the page during a check shows it")

        var found = checking
        _ = found.found(release, installable: true)
        XCTAssertTrue(AboutTab.turnsToWhatsNew(from: checking, to: found))
        var failed = checking
        failed.failed("offline")
        XCTAssertTrue(AboutTab.turnsToWhatsNew(from: checking, to: failed))

        var upToDate = checking
        upToDate.notFound()
        XCTAssertFalse(AboutTab.turnsToWhatsNew(from: checking, to: upToDate), "Help can be chosen again after the check")
        var stillFound = found
        stillFound.dismissed()
        XCTAssertFalse(AboutTab.turnsToWhatsNew(from: found, to: stillFound), "A version already shown doesn't pull the tab back")

        var scheduled = idle
        _ = scheduled.found(release, installable: true)
        XCTAssertTrue(AboutTab.turnsToWhatsNew(from: idle, to: scheduled), "A scheduled check that finds a version shows it")
    }

    func testHighlightLinksOpenThePageTheyIntroduce() {
        let links = WhatsNew.releases.flatMap(\.items).compactMap { item in item.settingsDestination.map { (item.titleKey, $0) } }
        XCTAssertEqual(links.map(\.0), ["whats_new.overview", "whats_new.history", "whats_new.weekly_limit",
                                        "whats_new.menu_bar", "whats_new.quota_components", "whats_new.alert_sound",
                                        "whats_new.hide_island", "whats_new.task_alerts", "whats_new.context_usage", "whats_new.antigravity", "whats_new.click_to_open", "whats_new.codex_for_claude",
                                        "whats_new.return_top_center", "whats_new.module_library",
                                        "whats_new.arrange_items", "whats_new.bar_upgrade", "whats_new.fresh_look",
                                        "whats_new.free_move", "whats_new.screen_position"])
        XCTAssertEqual(links.map(\.1), [.page(.overview), .page(.stats), .page(.quota),
                                       .page(.position), .editor(.collapsedBar), .page(.notifications),
                                       .page(.position), .page(.notifications), .editor(.expandedPanel), .page(.modules), .page(.position), .page(.collaboration),
                                       .editor(.expandedPanel), .page(.modules), .editor(.expandedPanel), .editor(.collapsedBar),
                                       .page(.appearance), .page(.position), .page(.position)])
        for control: WhatsNew.Item.Control in [.openAtLogin, .showEmbeddedSessions, .showAppButtons] {
            XCTAssertNil(control.settingsDestination, "A switch stays in place")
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
