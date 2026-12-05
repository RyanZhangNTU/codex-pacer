import Foundation
import PacerCore

package enum WindowsZCode {
    static func databaseOverride(_ environment: [String: String]) -> String? {
        var aliases: [String: String] = [:]
        for key in ["ZCODE_SESSION_DB_PATH", "ZCODE_SESSION_DB"] { aliases[key] = WindowsEnvironment.value(key, in: environment) }
        return ZCodeHarness.databaseOverride(aliases)
    }

    // Node adds the outer quotes stripped by cmd /s /c.
    static func command(arguments: [String]) -> String? {
        let substitutions = #"\$\{(?:CLAUDE_CODE_SESSION_ID|(?:CLAUDE|ZCODE)_(?:PLUGIN_DATA|PLUGIN_ROOT|PROJECT_DIR|SESSION_ID|SKILL_DIR))\}"#
        var quoted: [String] = []
        for value in arguments {
            // Delayed expansion can be enabled for cmd after the hook has been installed.
            guard !value.contains("%"), !value.contains("!"), !value.contains("\""),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.union(.newlines).contains),
                  value.range(of: substitutions, options: .regularExpression) == nil else { return nil }
            // The child's argv parser consumes pairs of backslashes before a closing quote.
            let trailing = value.utf8.reversed().prefix { $0 == 92 }.count
            quoted.append("\"" + value + String(repeating: "\\", count: trailing) + "\"")
        }
        return quoted.joined(separator: " ")
    }

    package static func hookCommand(executable: String, home: URL) -> String? {
        command(arguments: [executable, ZCodeSetup.argument, WindowsCodexExecutableDiscovery.path(home)])
    }

    static func navigation(context: String, destination: URL?) -> EngineNavigationPlan {
        if let destination { return .init(context: context, provider: .zcode, url: destination) }
        return .init(applicationContext: context, provider: .zcode)
    }
}
