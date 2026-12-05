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

    package static func uninstall(home: URL, executable: String, storage: any ProgressPluginStorage, checkOnly: Bool) throws {
        let target = LocalHarnessProgressSetup.Target(home: home, configFile: "mcp.json", reporter: executable, enabled: false)
        let home = home.standardizedFileURL
        try storage.validate(home)
        guard storage.exists(home) else { return }
        guard storage.isDirectory(home), LocalHarnessProgressSetup.validPath(executable) else {
            throw ClaudeHookInstaller.Failure.invalidSettings
        }
        let files = ProgressUninstallFiles(storage)
        let flag = LocalHarnessProgressSetup.flag(home), folder = flag.deletingLastPathComponent()
        let marker = folder.appendingPathComponent("minimax-installation.json")
        let config = home.appendingPathComponent("mcp.json"), agents = home.appendingPathComponent("AGENTS.md")
        let conflict = ClaudeHookInstaller.Failure.changedSettings
        var manifest = try files.readIfPresent(marker).map { bytes in
            _ = try MiniMaxConfig(data: bytes).value(["reporters"])
            return try JSONDecoder().decode(Manifest.self, from: bytes)
        }
        let original = try files.readIfPresent(config)
        var json = MiniMaxConfig(data: original ?? Data("{}".utf8))
        let servers = ["mcpServers"], path = servers + [CodexProgressEvidence.server]
        let recorded = manifest?.reporters.first { $0.utf8.elementsEqual(executable.utf8) }
        if let recorded { manifest?.reporters.remove(recorded) }
        var owns = recorded != nil
        if let server = try json.value(path) {
            let command = try json.value(path + ["command"])?.string(limit: 65536)
            if command?.utf8.elementsEqual(executable.utf8) == true {
                let expected: [String: Any] = ["type": "stdio", "command": executable, "args": target.nativeCommand.arguments]
                guard try json.equals(server, expected) else { throw conflict }
                try json.set(path, to: nil)
                owns = true
            } else if owns, command == nil { throw conflict }
        }
        guard owns else { return }
        if var state = manifest {
            try json.prune(servers, created: &state.createdKeys)
            manifest = state
        }
        if original != nil {
            let empty = try json.value([])?.fields().isEmpty == true
            try files.stage(config, manifest?.createdConfig == true && empty ? nil : json.data)
        }

        let instructions = try files.readIfPresent(agents)
        guard var text = String(data: instructions ?? Data(), encoding: .utf8) else { throw conflict }
        if let range = text.range(of: rule) { text.removeSubrange(range) }
        // A partial or duplicate block needs the user's review.
        guard !text.contains("<!-- Codex Pacer progress"), !text.contains("<!-- /Codex Pacer progress") else { throw conflict }
        if let manifest, !manifest.reporters.isEmpty {
            try files.stage(marker, JSONEncoder().encode(manifest))
        } else {
            if instructions != nil { try files.stage(agents, text.isEmpty && manifest?.createdRule == true ? nil : Data(text.utf8)) }
            for file in [flag, LocalHarnessProgressSetup.reportedMarker(home)] {
                if let bytes = try files.readIfPresent(file) {
                    guard bytes == LocalHarnessProgressSetup.on else { throw conflict }
                    try files.stage(file, nil)
                }
            }
            try files.stage(marker, nil)
            if manifest?.createdFolder == true { try files.pruneExistingDirectory(folder) }
        }
        try files.finish(checkOnly: checkOnly)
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
