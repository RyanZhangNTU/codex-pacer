import Foundation

/// MiniMax waits for command hooks, including PermissionRequest, and rejects async
/// handlers. Observe its existing records; the progress reporter is the only install.
package enum MiniMaxSetup {
    private struct Manifest: Codable, Equatable {
        var reporters: Set<String>
        var createdKeys = Set<String>()
        let createdFolder: Bool
        let createdConfig: Bool
        let createdRule: Bool
    }
    static let rule = "\n<!-- Codex Pacer progress -->\n" + ProgressPrompt.ask(tool: "`mcp__pacer_progress__report_progress`") + "\n<!-- /Codex Pacer progress -->\n"

    package static func sync(_ ticket: ProgressSetupQueue<LocalHarnessProgressSetup.Target>.Ticket,
                             storage: @Sendable (URL) -> any ProgressPluginStorage) async -> LocalHarnessProgressSetup.State? {
        await ticket.waitForPrevious()
        if let old = ticket.previous, old.home != ticket.target.home {
            let off = LocalHarnessProgressSetup.Target(home: old.home, configFile: old.configFile, reporter: old.reporter, enabled: false)
            if let problem = apply(off, storage: storage(old.home)) { return problem }
        }
        return apply(ticket.target, storage: storage(ticket.target.home))
    }

    static func apply(_ target: LocalHarnessProgressSetup.Target, storage: any ProgressPluginStorage) -> LocalHarnessProgressSetup.State? {
        do { return try configure(target, storage: storage) }
        catch is ClaudeHookInstaller.Failure { return .init(.conflict) }
        catch { return .init(.failed) }
    }

    private static func configure(_ target: LocalHarnessProgressSetup.Target, storage: any ProgressPluginStorage) throws -> LocalHarnessProgressSetup.State? {
        let home = target.home.standardizedFileURL
        guard storage.isDirectory(home) else { return target.enabled ? .init(.missingHome) : nil }
        let flag = LocalHarnessProgressSetup.flag(home), folder = flag.deletingLastPathComponent()
        let marker = folder.appendingPathComponent("minimax-installation.json")
        let config = home.appendingPathComponent("mcp.json"), agents = home.appendingPathComponent("AGENTS.md")
        let conflict = ClaudeHookInstaller.Failure.changedSettings
        func read(_ url: URL) throws -> Data? {
            try storage.validate(url)
            return try storage.exists(url) ? storage.read(url) : nil
        }
        func replace(_ url: URL, _ old: Data?, _ new: Data?) throws {
            guard old != new else { return }
            guard try read(url) == old else { throw conflict }
            if let new { try storage.replace(url, with: new, permissions: 0o600) }
            else { try storage.remove(url) }
        }
        let saved = try read(marker)
        guard target.enabled || saved != nil else { return nil }
        let prior = try saved.map { try JSONDecoder().decode(Manifest.self, from: $0) }
        let priorFlag = try read(flag)
        guard priorFlag == nil || (prior != nil && priorFlag == LocalHarnessProgressSetup.on) else { throw conflict }
        if !target.enabled { try replace(flag, priorFlag, nil) }
        let reported = LocalHarnessProgressSetup.reportedMarker(home)
        if prior == nil, try read(reported) != nil { throw conflict }
        let orig = try read(config), instructions = try read(agents)
        var json = MiniMaxConfig(data: orig ?? Data("{}\n".utf8))
        var state = prior ?? .init(reporters: [], createdFolder: !storage.isDirectory(folder), createdConfig: orig == nil, createdRule: instructions == nil)
        guard var ruleText = String(data: instructions ?? Data(), encoding: .utf8) else { throw conflict }
        let marked = ruleText.contains("<!-- Codex Pacer progress -->")
        if target.enabled {
            guard !marked || (prior != nil && ruleText.contains(rule)) else { throw conflict }
            if !marked { ruleText += rule }
            guard ruleText.utf8.count <= 32 * 1024 else { throw conflict }
        } else if prior != nil, let range = ruleText.range(of: rule) { ruleText.removeSubrange(range) }

        let servers = ["mcpServers"], path = servers + [CodexProgressEvidence.server]
        func entry(_ command: String) -> [String: Any] {
            ["command": command, "type": "stdio", "args": target.nativeCommand.arguments]
        }
        if target.enabled { try json.ensure(servers, empty: [:] as [String: Any], created: &state.createdKeys) }
        if let existing = try json.value(path) {
            if try state.reporters.contains(where: { try json.equals(existing, entry($0)) }) {
                if !target.enabled { try json.set(path, to: nil) }
                else if try !json.equals(existing, entry(target.reporter)) { try json.set(path, to: entry(target.reporter)) }
            } else if target.enabled { throw conflict }
        } else if target.enabled { try json.set(path, to: entry(target.reporter)) }
        if target.enabled {
            state.reporters.insert(target.reporter)
            if !storage.isDirectory(folder) { try storage.createDirectory(folder, permissions: 0o700) }
            if state != prior { try replace(marker, saved, JSONEncoder().encode(state)) }
        } else { try json.prune(servers, created: &state.createdKeys) }
        let empty = try json.value([])?.fields().isEmpty == true
        try replace(config, orig, empty && (state.createdConfig || orig == nil) ? nil : json.data)
        try replace(agents, instructions, ruleText.isEmpty && (state.createdRule || instructions == nil) ? nil : Data(ruleText.utf8))
        if target.enabled {
            try replace(flag, priorFlag, LocalHarnessProgressSetup.on)
            return .init(.configured, reported: LocalHarnessProgressSetup.reported(home, storage: storage))
        }
        if try read(reported) == LocalHarnessProgressSetup.on { try storage.remove(reported) }
        try replace(marker, saved, nil)
        if state.createdFolder, try storage.names(in: folder).isEmpty { try storage.removeEmptyDirectory(folder) }
        return nil
    }
}
