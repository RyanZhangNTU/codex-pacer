import Foundation

/// Writes Pacer's local hook marketplace and prepares its launcher.
public enum CodexHookSetup {
    /// Codex installs a copy in its versioned cache and removes it on uninstall.
    /// Read it before writing the marketplace source, which can be stale after a failed refresh.
    static func writePlugin(home: URL, launcher: any CodexHookLauncher, storage: any ClaudeHookStorage,
                            supportsCompaction: Bool?, update: Bool) throws -> (set: CodexHookSet, cacheMatches: Bool) {
        let layout = CodexHookPlugin.Layout(home: home)
        try storage.validate(layout.cachedHooks)
        let cached = storage.exists(layout.cachedHooks) ? try storage.read(layout.cachedHooks) : nil
        // Repair a damaged installed copy conservatively. A missing cache is a fresh setup.
        let installed = cached.map { (try? CodexHookSet(installed: $0)) ?? .legacy }
        // A failed probe is no reason to replace a previously trusted full file.
        if supportsCompaction == nil && installed == .full { throw CodexClientError.invalidResponse }
        let set: CodexHookSet = supportsCompaction == true && (installed != .legacy || update) ? .full : .legacy
        try launcher.prepare(home: home)
        let files = try CodexHookPlugin.files(set: set, command: launcher.command(home: home), commandWindows: launcher.commandWindows(home: home))
        if !storage.exists(layout.root) {
            try storage.createDirectory(layout.root, permissions: 0o700)
            try storage.replace(layout.owner, with: CodexHookPlugin.ownerMarker, permissions: 0o600)
        }
        for directory in layout.directories where !storage.exists(directory) { try storage.createDirectory(directory, permissions: 0o700) }
        for file in files {
            let path = layout.root.appendingPathComponent(file.relativePath)
            if (try? storage.read(path)) != file.data { try storage.replace(path, with: file.data, permissions: 0o600) }
        }
        return (set, cached == files.last?.data)
    }
}

/// Users allow Pacer's hooks in Codex Settings under Hooks.
public enum CodexHookTrustWatch {
    public static func inputs(home: URL, launcher: URL) -> [URL] {
        let layout = CodexHookPlugin.Layout(home: home)
        let cachedVersion = layout.cachedHooks.deletingLastPathComponent().deletingLastPathComponent()
        return [trustFile(home: home), home.appendingPathComponent("hooks.json"), layout.owner, layout.marketplace,
                layout.hooks, layout.manifest, layout.cachedHooks, cachedVersion.appendingPathComponent(".codex-plugin/plugin.json"),
                launcher, CodexHookProgram.script(home: home)]
    }

    public static let settingsURL = URL(string: "codex://settings")!
    public static let interval: TimeInterval = 2
    public static func trustFile(home: URL) -> URL { home.appendingPathComponent("config.toml") }
}
