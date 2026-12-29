import Foundation

/// After an update, a short note lists what changed, once. A fresh install or
/// a new line of the guide sees the welcome guide instead, which records the version
/// so the note stays quiet. A version without highlights updates silently.
public enum WhatsNew {
    public static let defaultsKey = "whatsNewVersion"

    public struct Item: Equatable, Sendable {
        /// A switch for the setting the item introduces, or a link to the page that holds it.
        public enum Control: Equatable, Sendable {
            case openAtLogin, showEmbeddedSessions, showAppButtons
            case openExpandedPanel, openCollapsedBar, openAppearance, openModules, openCollaboration, openCollapseExpand
            case useMenuBar, openNotifications
            case openOverview, openStats, openQuota
            /// The update note shows the item's detail and two steps that follow the
            /// hooks' live status: update Codex, then allow Pacer's hooks in Codex.
            /// Help & Updates lists it as an ordinary item.
            case codexHooksSetup
        }
        public let symbol: String
        public let titleKey: String
        public let detailKey: String
        public var control: Control?
    }

    public struct Release: Equatable, Sendable {
        public let version: String
        public let items: [Item]
        /// A targeted introduction uses the last confirmed note as its
        /// migration baseline. Older copies did not record launch versions.
        public var requiredSeenVersion: String? = nil
        /// The note opens only while this module is on; otherwise the version
        /// updates quietly. Help & Updates still lists it.
        public var requiredModule: AgentProvider? = nil
    }

    /// Newest first. Add a version's highlights while preparing its release;
    /// both Localizable.strings catalogs need every key.
    public static let releases = [
        Release(version: "5.0.0", items: [
            Item(symbol: "square.grid.2x2", titleKey: "whats_new.overview", detailKey: "whats_new.overview_detail", control: .openOverview),
            Item(symbol: "chart.xyaxis.line", titleKey: "whats_new.history", detailKey: "whats_new.history_detail", control: .openStats),
            Item(symbol: "gauge.with.dots.needle.50percent", titleKey: "whats_new.weekly_limit", detailKey: "whats_new.weekly_limit_detail",
                 control: .openQuota)
        ]),
        Release(version: "4.11.0", items: [
            Item(symbol: "menubar.rectangle", titleKey: "whats_new.menu_bar", detailKey: "whats_new.menu_bar_detail",
                 control: .useMenuBar),
            Item(symbol: "chart.pie", titleKey: "whats_new.quota_components", detailKey: "whats_new.quota_components_detail",
                 control: .openCollapsedBar),
            Item(symbol: "bell.badge", titleKey: "whats_new.alert_sound", detailKey: "whats_new.alert_sound_detail",
                 control: .openNotifications)
        ]),
        Release(version: "4.10.0", items: [
            Item(symbol: "rectangle.topthird.inset.filled", titleKey: "whats_new.hide_island", detailKey: "whats_new.hide_island_detail",
                 control: .openCollapseExpand),
            Item(symbol: "bell.badge", titleKey: "whats_new.task_alerts", detailKey: "whats_new.task_alerts_detail", control: .openNotifications)
        ]),
        Release(version: "4.9.0", items: [
            Item(symbol: "circle.bottomhalf.filled", titleKey: "whats_new.context_usage", detailKey: "whats_new.context_usage_detail",
                 control: .openExpandedPanel)
        ]),
        Release(version: "4.8.0", items: [
            Item(symbol: "sparkle", titleKey: "whats_new.antigravity", detailKey: "whats_new.antigravity_detail", control: .openModules),
            Item(symbol: "person.2", titleKey: "whats_new.subagent_lines", detailKey: "whats_new.subagent_lines_detail"),
            Item(symbol: "cursorarrow.rays", titleKey: "whats_new.click_to_open", detailKey: "whats_new.click_to_open_detail",
                 control: .openExpandedPanel)
        ]),
        // Codex for Claude needs the Claude module; Settings › opens Collaboration, where its guide waits.
        Release(version: "4.7.0", items: [
            Item(symbol: "arrow.triangle.branch", titleKey: "whats_new.codex_for_claude", detailKey: "whats_new.codex_for_claude_detail",
                 control: .openCollaboration)
        ], requiredModule: .claude),
        Release(version: "4.6.1", items: [
            Item(symbol: "terminal", titleKey: "whats_new.codex_hooks", detailKey: "whats_new.codex_hooks_detail", control: .codexHooksSetup)
        ], requiredModule: .codex),
        Release(version: "4.6.0", items: [
            Item(symbol: "arrow.counterclockwise", titleKey: "whats_new.banked_resets", detailKey: "whats_new.banked_resets_detail"),
            Item(symbol: "arrow.up.to.line", titleKey: "whats_new.return_top_center", detailKey: "whats_new.return_top_center_detail",
                 control: .openExpandedPanel),
            Item(symbol: "hand.raised", titleKey: "whats_new.claude_app_access", detailKey: "whats_new.claude_app_access_detail")
        ]),
        Release(version: "4.5.0", items: [
            Item(symbol: "briefcase", titleKey: "whats_new.workbuddy", detailKey: "whats_new.workbuddy_detail"),
            Item(symbol: "square.grid.2x2", titleKey: "whats_new.module_library", detailKey: "whats_new.module_library_detail", control: .openModules),
            Item(symbol: "server.rack", titleKey: "whats_new.remote_progress", detailKey: "whats_new.remote_progress_detail")
        ]),
        Release(version: "4.4.0", items: [
            Item(symbol: "slider.horizontal.3", titleKey: "whats_new.arrange_items", detailKey: "whats_new.arrange_items_detail", control: .openExpandedPanel),
            Item(symbol: "rectangle.topthird.inset.filled", titleKey: "whats_new.bar_upgrade", detailKey: "whats_new.bar_upgrade_detail", control: .openCollapsedBar),
            Item(symbol: "paintpalette", titleKey: "whats_new.fresh_look", detailKey: "whats_new.fresh_look_detail", control: .openAppearance),
            Item(symbol: "point.3.connected.trianglepath.dotted", titleKey: "whats_new.dot_tasks", detailKey: "whats_new.dot_tasks_detail")
        ]),
        Release(version: "4.3.0", items: [
            Item(symbol: "macwindow", titleKey: "whats_new.main_window", detailKey: "whats_new.main_window_detail"),
            Item(symbol: "circle.dashed", titleKey: "whats_new.progress_ring", detailKey: "whats_new.progress_ring_detail")
        ]),
        Release(version: "4.2.4", items: [
            Item(symbol: "cursorarrow.rays", titleKey: "whats_new.free_move", detailKey: "whats_new.free_move_detail"),
            Item(symbol: "person.2", titleKey: "whats_new.subagent_endings", detailKey: "whats_new.subagent_endings_detail")
        ]),
        Release(version: "4.2.0", items: [
            Item(symbol: "cloud", titleKey: "whats_new.cloud_projects", detailKey: "whats_new.cloud_projects_detail"),
            Item(symbol: "arrow.triangle.branch", titleKey: "whats_new.cloud_coordination", detailKey: "whats_new.cloud_coordination_detail")
        ]),
        Release(version: "4.1.0", items: [
            Item(symbol: "chart.pie", titleKey: "whats_new.deepseek_budget", detailKey: "whats_new.deepseek_budget_detail"),
            Item(symbol: "flame", titleKey: "whats_new.deepseek_alerts", detailKey: "whats_new.deepseek_alerts_detail"),
            Item(symbol: "clock", titleKey: "whats_new.deepseek_clock", detailKey: "whats_new.deepseek_clock_detail")
        ]),
        // 4.0 opens with the welcome guide; this entry is its record in Settings.
        Release(version: "4.0.0", items: [
            Item(symbol: "water.waves", titleKey: "whats_new.deepseek", detailKey: "whats_new.deepseek_detail"),
            Item(symbol: "clock", titleKey: "whats_new.day_dial", detailKey: "whats_new.day_dial_detail")
        ]),
        Release(version: "3.3.0", items: [
            Item(symbol: "cpu", titleKey: "whats_new.task_models", detailKey: "whats_new.task_models_detail"),
            Item(symbol: "list.bullet.rectangle", titleKey: "whats_new.task_rows", detailKey: "whats_new.task_rows_detail")
        ]),
        Release(version: "3.2.3", items: [
            Item(symbol: "circle.bottomhalf.filled", titleKey: "whats_new.split_quota", detailKey: "whats_new.split_quota_detail")
        ]),
        Release(version: "3.2.2", items: [
            Item(symbol: "macwindow", titleKey: "whats_new.app_buttons", detailKey: "whats_new.app_buttons_detail", control: .showAppButtons),
            Item(symbol: "circle.dashed", titleKey: "whats_new.dual_orbit", detailKey: "whats_new.dual_orbit_detail")
        ]),
        Release(version: "3.2.1", items: [
            Item(symbol: "checkmark.rectangle.stack", titleKey: "whats_new.mark_all_read", detailKey: "whats_new.mark_all_read_detail")
        ], requiredSeenVersion: "3.2.0"),
        Release(version: "3.2.0", items: [
            Item(symbol: "sidebar.left", titleKey: "whats_new.screen_position", detailKey: "whats_new.screen_position_detail"),
            Item(symbol: "ellipsis.bubble", titleKey: "whats_new.claude_next_step", detailKey: "whats_new.claude_next_step_detail")
        ]),
        Release(version: "3.1.2", items: [
            Item(symbol: "arrow.up.forward.app", titleKey: "whats_new.third_party_claude", detailKey: "whats_new.third_party_claude_detail",
                 control: .showEmbeddedSessions)
        ]),
        Release(version: "3.1.1", items: [
            Item(symbol: "network", titleKey: "whats_new.remote_control", detailKey: "whats_new.remote_control_detail"),
            Item(symbol: "checkmark.circle", titleKey: "whats_new.stability", detailKey: "whats_new.stability_detail")
        ]),
        Release(version: "3.1.0", items: [
            Item(symbol: "power", titleKey: "settings.open_at_login", detailKey: "whats_new.open_at_login", control: .openAtLogin),
            Item(symbol: "checkmark.circle", titleKey: "whats_new.child_endings", detailKey: "whats_new.child_endings_detail")
        ])
    ]

    /// Releases after the last version seen, up to the running one, newest
    /// first. Copies from before this note existed only see the running version.
    /// `enabledModules`, when given, leaves out a release whose module is off.
    public static func pending(current: String, defaults: UserDefaults = .standard, enabledModules: Set<AgentProvider>? = nil,
                               releases: [Release] = releases) -> [Release] {
        let seen = defaults.string(forKey: defaultsKey)
        return pending(current: current, seen: seen, enabledModules: enabledModules, releases: releases)
    }

    /// Hosts with their own preference store supply the last confirmed note.
    public static func pending(current: String, seen: String?, enabledModules: Set<AgentProvider>? = nil,
                               releases: [Release] = releases) -> [Release] {
        return releases.filter { release in
            guard !newer(release.version, than: current) else { return false }
            if let module = release.requiredModule, let enabledModules, !enabledModules.contains(module) { return false }
            if let required = release.requiredSeenVersion {
                guard let seen, seen.compare(required, options: .numeric) == .orderedSame else { return false }
            }
            guard let seen else { return release.version.compare(current, options: .numeric) == .orderedSame }
            return newer(release.version, than: seen)
        }
        .sorted { newer($0.version, than: $1.version) }
    }

    /// Every note up to the running version, newest first, for Settings; a
    /// copy without a version shows them all. Targeting does not apply here.
    public static func history(upTo current: String?, releases: [Release] = releases) -> [Release] {
        releases.filter { release in current.map { !newer(release.version, than: $0) } ?? true }
            .sorted { newer($0.version, than: $1.version) }
    }

    /// Never lowers the record, so running an older copy cannot replay notes.
    public static func markSeen(_ version: String, defaults: UserDefaults = .standard) {
        if let seen = defaults.string(forKey: defaultsKey), !newer(version, than: seen) { return }
        defaults.set(version, forKey: defaultsKey)
    }

    package static func newer(_ version: String, than other: String) -> Bool {
        version.compare(other, options: .numeric) == .orderedDescending
    }
}
