import Foundation

/// Preserve native preview preferences when moving to the production bundle.
public enum PreferencesMigration {
    private static let marker = "migratedNativePreviewPreferences"
    private static let keys = [
        "codexExecutable", "codexHome", "monitorSSH", "floatingIsland", "islandDisplayMode",
        "islandAppearance", "showInFullscreen", "displayID",
        "compactMetric", "quotaWindowID", "completedRetentionMinutes", "systemNotifications",
        "hideProjects"
    ]

    /// Capture these inputs before the instance lock creates the data directory
    /// or any first-launch writes populate the app's preferences.
    public static func prepareMacLaunch(defaults: UserDefaults, saved: [String: Any],
                                        preview: [String: Any], hasPriorData: Bool) {
        migrate(to: defaults, from: preview)
        guard defaults.object(forKey: "islandDisplayMode") == nil else { return }
        let fresh = saved.isEmpty && preview.isEmpty && !hasPriorData
        let mode = fresh ? IslandDisplayMode.menuBar : IslandDisplayMode.load(from: defaults)
        mode.save(to: defaults)
        // A new install starts with pop-up alerts and the alert sound on; an upgrade keeps its own.
        if fresh {
            defaults.set(true, forKey: "islandAlertPopups")
            defaults.set(true, forKey: TaskAlertSoundPreferences.enabledKey)
        }
    }

    public static func migrate(to defaults: UserDefaults, from legacy: [String: Any]) {
        guard !defaults.bool(forKey: marker) else { return }
        for key in keys where defaults.object(forKey: key) == nil {
            if let value = legacy[key] { defaults.set(value, forKey: key) }
        }
        defaults.set(true, forKey: marker)
    }
}
