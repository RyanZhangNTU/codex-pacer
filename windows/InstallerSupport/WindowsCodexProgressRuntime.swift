import Foundation
import PacerCore
import PacerEngineSupport

public struct WindowsCodexProgressRuntime {
    private let paths: WindowsCodexProgressPaths
    private let runtime: WindowsClaudeRuntimeStore

    public init(root: URL) {
        paths = .init(root: root)
        runtime = .init(codexProgressRoot: root)
    }

    /// - Parameter stablePath: one path across reporter updates, for local
    ///   harnesses such as WorkBuddy that trust a command by its path; Codex
    ///   gets a new path with each reporter.
    public func prepare(home: URL, package: URL, stablePath: Bool = false) throws -> CodexProgressCommand {
        let script = try Self.reporter()
        let python = try runtime.withLock { try runtime.ensure(package: package, home: home, progressReporter: script, stablePath: stablePath) }
        return paths.command(python: python, home: home)
    }

    static func reporter() throws -> Data {
        guard let resource = Bundle.module.url(forResource: "pacer-codex-progress", withExtension: "py") else {
            throw WindowsClaudeRuntimeStore.Failure.invalidRuntime
        }
        return try Data(contentsOf: resource)
    }

    /// Stop cached reporters and remove only our registration in each recorded
    /// profile. A running Codex session may still have the private runtime open.
    public func unregister(homes explicit: [URL], executable: String, checkOnly: Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 18
        var failed = false
        let homes: [URL]
        do { homes = try runtime.withLock { try runtime.homes(including: explicit) } }
        catch { homes = explicit; failed = true }
        let paths = paths
        let platform = WindowsCodexHookRuntime.platform(root: paths.root)
        for home in homes where CodexProgressSetup.wasConfigured(in: home) || WindowsDurableProgressSetup.wasConfigured(in: home) || Self.hasHooks(home) {
            let status = await CodexProgressSetup.apply(home: home, reporter: nil, storage: WindowsLocalProfileStorage(), checkOnly: checkOnly, owns: {
                paths.owns($0, home: home) || $0.isNative(named: "PacerEngine.exe", home: home)
            }) {
                (CodexClient.findExecutable(customPath: executable) ?? CodexClient.findExecutable()).map {
                    CodexClient(executable: $0, home: home, timeout: CodexClient.setupReplyTimeout)
                }
            }
            let removedDurable = await WindowsDurableProgressSetup.apply(home: home, reporter: nil, checkOnly: checkOnly, fallbackExecutable: executable)
            let removedHooks = await Self.removeHooks(home: home, executable: executable, checkOnly: checkOnly,
                                                      platform: platform, deadline: deadline)
            if status != nil || !removedDurable || !removedHooks { failed = true }
        }
        if failed { throw WindowsClaudeRuntimeStore.Failure.referenced }
    }

    /// An interrupted removal can leave the launcher after the marketplace is gone.
    static func hasHooks(_ home: URL) -> Bool {
        let layout = CodexHookPlugin.Layout(home: home)
        return [layout.root, layout.cachedHooks, WindowsCodexHookLauncher.launcher(home: home),
                CodexHookProgram.script(home: home), home.appendingPathComponent("pacer/codex-hooks/verified-v1.json")]
            .contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Uninstalls Pacer's Codex hook plugin and its launcher; a check only
    /// confirms Pacer still owns what it would remove.
    static func removeHooks(home: URL, executable: String, checkOnly: Bool, platform: any CodexHookPlatform,
                            deadline: TimeInterval) async -> Bool {
        let layout = CodexHookPlugin.Layout(home: home), storage = WindowsLocalProfileStorage()
        if checkOnly {
            guard storage.exists(layout.root) else { return true }
            guard (try? storage.validate(layout.owner)) != nil, (try? storage.read(layout.owner)) == CodexHookPlugin.ownerMarker else { return false }
            return true
        }
        var target = CodexHookTarget(home: home, enabled: false, customExecutable: executable)
        if !executable.isEmpty, platform.executable(for: target) == nil {
            target = .init(home: home, enabled: false)
        }
        guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
        let coordinator = CodexHookCoordinator(removingWith: platform, deadline: deadline)
        let update = await coordinator.reconcile(target: target, trigger: .targetChanged)
        return update?.status == .off
    }
}
