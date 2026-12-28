import Foundation
import PacerCore

enum WindowsClaudeSessions {
    static func excluded(_ home: URL, includingCloud: Bool = false,
                         userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
                         environment: [String: String] = ProcessInfo.processInfo.environment) -> Set<String> {
        let standard = userHome.appendingPathComponent(".claude")
        guard includingCloud || home.standardizedFileURL == standard.standardizedFileURL else { return [] }
        let directories = WindowsClaudeAccountBinding.locations(environment: environment).map { $0.deletingLastPathComponent() }
        let files = WindowsFileSystem()
        var ids = ClaudeDesktopRecords.remoteMirrorSessionIDs(claudeHome: home, defaultClaudeHome: standard,
            directories: directories, files: files)
        if includingCloud {
            for directory in directories { ids.formUnion(ClaudeDesktopRecords.cloudSessionIDs(directory: directory, files: files)) }
        }
        return ids
    }
}

extension ClaudeActivityMonitor {
    init(clock: @escaping @Sendable () -> Date = { Date() }, ssh: WindowsSSHServices? = nil, wsl: WindowsWSLServices? = nil,
         wslDisconnected: WindowsWSLServices.Disconnect? = nil) {
        let base = ssh?.processes ?? WindowsSSHProcessLauncher(ssh: WindowsExecutables.ssh)
        self.init(sshExecutable: ssh?.ssh ?? WindowsExecutables.ssh, processes: wsl?.launcher(base: base, disconnected: wslDisconnected) ?? base,
            fileEvents: WindowsActivityLogWatcher(), telemetryTransport: WindowsTelemetryTransport(),
            remoteMirrorSessionIDs: { WindowsClaudeSessions.excluded($0) },
            files: WindowsFileSystem(), clock: clock, sshArguments: { target in
                if target.id.hasPrefix(ConnectionSource.wslPrefix) { return wsl?.registry.arguments(target) }
                return WindowsSSHServices.arguments(target)
            }, remoteHome: { $0.id.hasPrefix(ConnectionSource.wslPrefix) ? $0.home : "~/.claude" }, maximumRemoteTargets: 16)
    }
}

extension DeepSeekActivityMonitor {
    init(clock: @escaping @Sendable () -> Date = { Date() }) {
        self.init(files: WindowsFileSystem(), fileEvents: WindowsActivityLogWatcher(),
            liveSessions: { DeepSeekSessionLocks.held($0) }, clock: clock)
    }
}
