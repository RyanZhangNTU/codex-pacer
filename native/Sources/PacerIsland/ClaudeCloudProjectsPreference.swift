import Darwin
import Foundation

enum ClaudeCloudProjectsPreference {
    static let releaseDomain = "com.codexpacer.app"
    static let previewDomain = "com.codexpacer.island.preview"

    static func initialValue(releaseDefaults: [String: Any], previewDefaults: [String: Any],
                             hasPriorData: () -> Bool) -> Bool? {
        let key = IslandModel.showsClaudeCloudProjectsKey
        guard releaseDefaults[key] == nil else { return nil }
        if !releaseDefaults.isEmpty { return true }
        if let previewChoice = previewDefaults[key] as? Bool { return previewChoice }
        return !previewDefaults.isEmpty || hasPriorData()
    }

    static func hasPriorData(appData: URL, userHome: URL, environment: [String: String]) -> Bool {
        var paths = [appData, userHome.appendingPathComponent(".codex/pacer"), userHome.appendingPathComponent(".claude/pacer")]
        for key in ["CODEX_HOME", "CLAUDE_CONFIG_DIR"] {
            if let path = environment[key], !path.isEmpty {
                paths.append(URL(fileURLWithPath: (path as NSString).expandingTildeInPath).appendingPathComponent("pacer"))
            }
        }
        return paths.contains { url in
            var info = stat()
            if lstat(url.path, &info) == 0 { return true }
            return errno != ENOENT
        }
    }
}
