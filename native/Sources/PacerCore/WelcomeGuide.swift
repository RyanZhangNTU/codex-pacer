import Foundation

/// The getting-started guide appears once per major release line: on a fresh
/// install and on the first launch after upgrading from an earlier major
/// version. Closing it records the line so later updates within it stay quiet.
/// 5.0 still belongs to line 4: its update note introduces what changed, and the
/// guide's pages are the ones people on 4.x have already seen.
public enum WelcomeGuide {
    public static let defaultsKey = "welcomeGuideVersion"
    public static let currentMajor = 4

    public static func shouldShow(defaults: UserDefaults = .standard) -> Bool {
        defaults.integer(forKey: defaultsKey) < currentMajor
    }

    public static func markShown(defaults: UserDefaults = .standard) {
        defaults.set(currentMajor, forKey: defaultsKey)
    }
}
