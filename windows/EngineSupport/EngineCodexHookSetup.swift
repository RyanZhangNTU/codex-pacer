import Foundation
import PacerCore

/// Codex task tracking as Settings and the collapsed bar show it (`CodexHookStatus`).
struct EngineCodexHooks: Codable, Equatable, Sendable {
    /// `off`, `settingUp`, `notInstalled`, `needsApproval`, `running`, `needsCodexUpdate` or `installFailed`.
    let state: String
    /// For `needsApproval`: how many installed hooks still need approval.
    var pending: Int?
    /// A healthy seven-hook installation can be updated from Settings.
    var checksOnSettingsOpen: Bool? = true
    var updateAvailable = false
    /// How many hooks the installed plugin holds (7 legacy, 9 with compaction), for the approval guide.
    var hookCount: Int?
    /// Codex Desktop can open the settings for a pending approval or offer its own update.
    var opensSettings: Bool?

    static let settingUp = EngineCodexHooks(state: "settingUp")
    init(state: String, pending: Int? = nil) { self.state = state; self.pending = pending }
    init(_ status: CodexHookStatus, updateAvailable: Bool, opensSettings: Bool, hookCount: Int? = nil) {
        switch status {
        case .off: self.init(state: "off")
        case .checking: self.init(state: "settingUp")
        case .notInstalled: self.init(state: "notInstalled")
        case .needsApproval(let count): self.init(state: "needsApproval", pending: count)
        case .running: self.init(state: "running")
        case .needsCodexUpdate: self.init(state: "needsCodexUpdate")
        case .installFailed: self.init(state: "installFailed")
        }
        self.updateAvailable = updateAvailable
        self.hookCount = hookCount
        if opensSettings, pending != nil || status == .needsCodexUpdate {
            self.opensSettings = true
        }
    }
}

struct EngineCodexHookServices: Sendable {
    let platform: any CodexHookPlatform
    var makeCoordinator: @Sendable (any CodexHookPlatform) -> CodexHookCoordinator = { CodexHookCoordinator(platform: $0) }
    var fileChanges: @Sendable (URL) -> AsyncStream<CodexHookTrigger> = { WindowsHookFileEvents.changes(home: $0) }
    /// Marks the one notice asking to allow Pacer's hooks in Codex as sent; nil sends none.
    /// The Mac keeps the same fact in its `codexHooksApprovalNotified` preference.
    var noticeMarker: URL? = nil
    /// Whether Codex Desktop is installed, so Settings can open its settings with the guide.
    var opensSettings: @Sendable () -> Bool = { false }
    /// Whether the Codex CLI (the custom path, or one found) exists; Codex's
    /// Status row says Not Found with Rescan otherwise.
    var findsExecutable: @Sendable (_ executable: String) -> Bool = { _ in true }

    static func live(platform: any CodexHookPlatform) -> Self {
        Self(platform: platform, fileChanges: { home in
            WindowsHookFileEvents.changes(home: home, policy: (platform as? WindowsCodexHookPlatform)?.policyFilesForWatching() ?? [])
        }, noticeMarker: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodexPacer/Notifications/codex-hooks-approval-v1"),
        opensSettings: { !WindowsCodexExecutableDiscovery.packageLocations().isEmpty },
        findsExecutable: { WindowsCodexExecutableDiscovery.hookExecutable(customPath: $0) != nil })
    }
}

/// Runs PacerInstallerHooks next to the engine, which owns the bundled Python
/// runtime and writes the Windows hook bootstrap during installation or repair.
enum EngineInstallerHooks {
    /// Refuses a runtime root inside the installation, which an update replaces.
    static func run(_ arguments: [String], runtimeRoot: URL, timeout: Double = 8) async -> Data? {
        let engine = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let install = engine.deletingLastPathComponent().deletingLastPathComponent().path.lowercased()
        let root = runtimeRoot.path.lowercased()
        guard root != install, !root.hasPrefix(install + "/") else { return nil }
        let helper = engine.deletingLastPathComponent().appendingPathComponent("PacerInstallerHooks.exe")
        return await WindowsSubprocess.capture(executable: helper, arguments: arguments, timeout: timeout, limit: 8192)
    }
}
