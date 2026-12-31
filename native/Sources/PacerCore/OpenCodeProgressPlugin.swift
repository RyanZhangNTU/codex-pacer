import Foundation

/// Installs Pacer's OpenCode V2 server plugin and its TUI companion in the
/// user's global OpenCode config directory. OpenCode discovers them from
/// `plugins/<dir>/index.js` and `plugins/<dir>/tui.js` automatically; no
/// package install or restart command is run by Pacer.
struct OpenCodeProgressPlugin {
    enum Failure: Error { case conflict, failed }

    static let folder = "codex-pacer"
    static let ownedName = "index.js"
    static let tuiName = "tui.js"
    static let markerName = ".pacer-owned"
    static let ownedNames: Set<String> = [ownedName, tuiName, markerName]

    let profile: URL
    let home: URL
    let enabled: Bool
    let storage: any ProgressPluginStorage

    init(profile: URL, home: URL, enabled: Bool, storage: any ProgressPluginStorage) {
        // Match the host storage's own standardization (macOS may spell the
        // same temporary folder as /var or /private/var).
        self.profile = profile.standardizedFileURL
        self.home = home
        self.enabled = enabled
        self.storage = storage
    }

    private var plugins: URL { profile.appendingPathComponent(".config/opencode/plugins", isDirectory: true) }
    private var plugin: URL { plugins.appendingPathComponent(Self.folder, isDirectory: true) }
    private var file: URL { plugin.appendingPathComponent(Self.ownedName) }
    private var tuiFile: URL { plugin.appendingPathComponent(Self.tuiName) }
    private var marker: URL { plugin.appendingPathComponent(Self.markerName) }

    private func resource(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: "js"),
              let data = try? Data(contentsOf: url), data.count > 0, data.count < 256 * 1024 else { throw Failure.failed }
        return data
    }

    private func validateDirectory(_ url: URL) throws {
        guard storage.exists(url) else { return }
        try storage.validate(url)
        if !storage.isDirectory(url) { throw Failure.conflict }
    }

    private func ensureDirectory(_ url: URL) throws {
        try validateDirectory(url)
        if !storage.exists(url) { try storage.createDirectory(url, permissions: 0o700) }
    }

    private func stamp() -> Date? {
        guard (try? storage.validate(marker)) != nil, storage.exists(marker),
              let data = try? storage.read(marker), data.count <= 32,
              let seconds = Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    private func writeMarkerIfNeeded() throws {
        if stamp() != nil { return }
        let seconds = Int(Date().timeIntervalSince1970)
        try storage.replace(marker, with: Data(String(seconds).utf8), permissions: 0o600)
    }

    func sync() -> LocalHarnessProgressSetup.State {
        do {
            guard enabled else { return try revoke() }
            let data = try resource("opencode-progress")
            let tuiData = try resource("opencode-tui")
            try ensureDirectory(profile)
            let config = profile.appendingPathComponent(".config", isDirectory: true)
            try ensureDirectory(config)
            try ensureDirectory(config.appendingPathComponent("opencode", isDirectory: true))
            try ensureDirectory(plugins)
            try validateDirectory(plugin)
            if storage.exists(plugin) {
                let names = try storage.names(in: plugin)
                if !names.isEmpty {
                    // A same-named folder is ours only when our ownership
                    // marker is present; a user's own codex-pacer plugin is
                    // never overwritten.
                    guard names.contains(Self.markerName), names.isSubset(of: Self.ownedNames) else { throw Failure.conflict }
                }
            } else {
                try storage.createDirectory(plugin, permissions: 0o700)
            }
            if let existing = try? storage.read(file), existing == data {
                try writeMarkerIfNeeded()
            } else {
                try storage.replace(file, with: data, permissions: 0o600)
                if stamp() == nil { try storage.replace(marker, with: Data(String(Int(Date().timeIntervalSince1970)).utf8), permissions: 0o600) }
            }
            if let existing = try? storage.read(tuiFile), existing == tuiData {
                // The companion is already current.
            } else {
                try storage.replace(tuiFile, with: tuiData, permissions: 0o600)
            }
            return LocalHarnessProgressSetup.State(.configured, connection: .trusted,
                reported: LocalHarnessProgressSetup.reported(home, storage: storage),
                addedAt: stamp(), removedAt: nil)
        } catch Failure.conflict {
            return LocalHarnessProgressSetup.State(.conflict)
        } catch {
            return LocalHarnessProgressSetup.State(.failed)
        }
    }

    private func revoke() throws -> LocalHarnessProgressSetup.State {
        try validateDirectory(plugin)
        guard storage.exists(plugin) else {
            return LocalHarnessProgressSetup.State(.configured, connection: .disabled,
                reported: LocalHarnessProgressSetup.reported(home, storage: storage), addedAt: nil, removedAt: Date())
        }
        let names = try storage.names(in: plugin)
        guard names.contains(Self.markerName), names.isSubset(of: Self.ownedNames) else { throw Failure.conflict }
        if storage.exists(file) { try storage.remove(file) }
        if storage.exists(tuiFile) { try storage.remove(tuiFile) }
        if storage.exists(marker) { try storage.remove(marker) }
        if try storage.names(in: plugin).isEmpty { try storage.removeEmptyDirectory(plugin) }
        return LocalHarnessProgressSetup.State(.configured, connection: .disabled,
            reported: LocalHarnessProgressSetup.reported(home, storage: storage), addedAt: nil, removedAt: Date())
    }
}
