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

    static func hasPriorData(appData: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: appData.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
