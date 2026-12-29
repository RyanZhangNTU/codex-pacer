import Foundation
import PacerCore

enum SettingsLayoutTab: String, CaseIterable {
    case collapsedBar, expandedPanel
    static let defaultsKey = "settingsLayoutTab"

    var title: String {
        L10n.text(self == .collapsedBar ? "settings.pane.collapsed" : "settings.pane.expanded_panel")
    }

    func title(menuBar: Bool) -> String {
        menuBar && self == .collapsedBar ? L10n.text("appearance.menu_bar") : title
    }

    var hint: String {
        L10n.text(self == .collapsedBar ? "main.collapsed.subtitle" : "main.panel.subtitle")
    }

    /// A short bar for the collapsed island, a taller block for the open panel.
    var symbol: String {
        self == .collapsedBar ? "rectangle.topthird.inset.filled" : "rectangle.tophalf.inset.filled"
    }
}

/// A sidebar click on Layout keeps its last tab. Links to an editor select it explicitly.
enum SettingsDestination: Hashable {
    case page(SettingsPane)
    case editor(SettingsLayoutTab)

    var pane: SettingsPane {
        switch self {
        case .page(let pane): pane
        case .editor: .layout
        }
    }

    var title: String {
        switch self {
        case .page(let pane): pane.title
        case .editor(let tab): tab.title
        }
    }

    init?(stored value: String) {
        if let tab = SettingsLayoutTab(rawValue: value) {
            self = .editor(tab)
            return
        }
        switch value {
        case "history": self = .page(.tasks)
        case "showExpand", "collapseExpand": self = .page(.position)
        case "appearance.position": self = .page(.position)
        case "connections": self = .page(.remote)
        case "reminders": self = .page(.notifications)
        case "whatsNew", "help": self = .page(.about)
        default:
            guard let pane = SettingsPane(rawValue: value) else { return nil }
            self = .page(pane)
        }
    }

    static func matches(_ query: String, services: [AgentProvider]) -> [Self] {
        guard !query.isEmpty else { return [] }
        var exact: [Self] = [], partial: [Self] = []
        for pane in SettingsPane.pages(services: services) {
            let destinations: [Self] = pane == .layout ? [.page(pane)] + SettingsLayoutTab.allCases.map(Self.editor) : [.page(pane)]
            for destination in destinations {
                let labels = [destination.title] + destination.searchLabels
                if labels.contains(where: { $0.localizedCaseInsensitiveCompare(query) == .orderedSame }) {
                    exact.append(destination)
                } else if labels.contains(where: { $0.localizedCaseInsensitiveContains(query) }) {
                    partial.append(destination)
                }
            }
        }
        return exact + partial
    }

    private var searchLabels: [String] {
        var keys: [String]
        var labels: [String] = []
        switch self {
        case .editor(.collapsedBar):
            keys = ["main.search.collapsedBar", "common.restore_defaults", "main.collapsed.components", "main.collapsed.selected",
                    "layout.option.single_core", "layout.option.multi_ring", "layout.option.multi_core", "layout.option.end_mark",
                    "layout.option.status_show", "layout.option.status_width", "layout.option.rate_measure", "layout.option.first_output",
                    "layout.option.pace_tick", "layout.option.low_color", "layout.option.clock_show",
                    "layout.option.warning_style", "layout.option.warning_limit", "main.collapsed.warnings_choose",
                    "layout.quota_component", "layout.quota_component.track", "layout.quota_component.outer",
                    "layout.quota_component.inner", "layout.quota_component.number", "layout.quota_component.source",
                    "settings.remaining_quota", "quota.pace"]
            labels += CompactIslandLayout.Component.allCases.compactMap { CompactBarConfiguration.Item(rawValue: $0.rawValue)?.label }
            labels += CompactIslandLayout.Group.allCases.map(\.label)
            labels += CompactIslandLayout.Lane.allCases.map(\.label)
        case .editor(.expandedPanel):
            keys = ["main.search.expandedPanel", "main.panel.restore", "main.panel.blocks", "main.panel.selected", "panel.group.panel",
                    "panel.block.actions", "main.panel.page_size", "main.panel.row_style", "main.panel.fields", "main.panel.context_level",
                    "settings.hide_projects", "main.panel.dial", "main.panel.peak", "main.panel.budget_link", "main.panel.spend_tasks",
                    "main.panel.elsewhere", "main.panel.week_line", "credits.option.center", "harness.account.connection",
                    "panel.action.apps", "panel.action.markRead", "panel.action.pin", "panel.action.recenter", "panel.action.settings",
                    "main.panel.periods", "main.panel.pace_tick", "main.panel.codex_resets", "main.panel.style", "main.panel.arrange",
                    "main.panel.details"]
            labels += ExpandedPanelLayout.Block.allCases.map(\.label)
            labels += ExpandedPanelLayout.Group.allCases.map(\.label)
            labels += ExpandedPanelOptions.RowField.allCases.map(\.label)
            keys += ExpandedPanelOptions.RowField.allCases.map { "panel.chip." + $0.rawValue }
        case .page(.appearance):
            keys = ["main.search.appearance_look", "appearance.theme", "appearance.material", "appearance.glass_transparency",
                    "appearance.accent", "appearance.bar_size"]
        case .page(.position):
            keys = PositionRow.allCases.map(\.rawValue) + ["main.search.position", "appearance.free_move", "appearance.free_move_detail",
                                                          "appearance.menu_bar", "appearance.menu_bar_detail", "settings.main_display", "settings.follow_pointer",
                                                          "show_expand.collapse_expand", "show_expand.hide", "main.panel.expand",
                                                          "show_expand.never", "show_expand.idle", "show_expand.always",
                                                          "main.panel.expand.hover", "main.panel.expand.click"]
        case .page(.layout):
            keys = ["appearance.menu_bar"]
        case .page(.notifications):
            keys = ["main.search.notifications", "main.notify.group.task_events", "show_expand.popups", "settings.system_notifications",
                    "main.notify.alert_sound", "main.notify.sound", "reminders.retention",
                    "main.notify.reset_expiry", "main.notify.reset_lead", "main.notify.low_balance", "main.notify.spike", "main.notify.budget",
                    "credits.reminder.low", "credits.reminder.expiry_title", "main.notify.low_credits"]
            labels += [CompactIslandLayout.Warning.fiveHour, .quotaDelay, .ssh].map(\.label)
        case .page(.general):
            keys = ["main.search.general", "settings.open_at_login", "settings.login_item_approval", "main.dock", "language.label",
                    "language.restart_hint", "settings.hide_projects", "history.record", "history.importTitle", "history.keep", "history.remove"]
        case .page(let pane):
            if let provider = pane.provider, !HarnessRegistry.legacyIDs.contains(provider) {
                keys = ["main.search.local_harness"]
            } else {
                keys = ["main.search." + pane.rawValue]
            }
        }
        return labels + keys.map { L10n.text($0) }
    }
}

struct SettingsSelection: Equatable {
    var pane: SettingsPane
    var layoutTab: SettingsLayoutTab

    init(from defaults: UserDefaults = .standard) {
        let stored = defaults.string(forKey: SettingsPane.defaultsKey).flatMap(SettingsDestination.init(stored:))
        pane = stored?.pane ?? .overview
        if case .editor(let tab) = stored {
            layoutTab = tab
        } else {
            layoutTab = defaults.string(forKey: SettingsLayoutTab.defaultsKey).flatMap(SettingsLayoutTab.init(rawValue:)) ?? .collapsedBar
        }
    }

    var destination: SettingsDestination {
        pane == .layout ? .editor(layoutTab) : .page(pane)
    }

    mutating func open(_ destination: SettingsDestination) {
        pane = destination.pane
        if case .editor(let tab) = destination { layoutTab = tab }
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(layoutTab.rawValue, forKey: SettingsLayoutTab.defaultsKey)
        defaults.set(pane.rawValue, forKey: SettingsPane.defaultsKey)
    }
}
