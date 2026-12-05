import Foundation

package enum ZCodeSetup {
    package static let argument = "--zcode-hook"
    package static func posixCommand(executable: String, home: URL) -> String {
        [executable, argument, home.path].map(CodexHookProgram.quote).joined(separator: " ")
    }
    package struct Hooks: Equatable, Sendable {
        let enabled: Bool
        let command: String
        package init(enabled: Bool, command: String) { self.enabled = enabled; self.command = command }
    }
    private struct Manifest: Codable {
        var priorEnabled: Bool?
        var createdFile: Bool
        var created: Set<String> = []
        var commands: Set<String> = []
        var reporters: Set<String> = []
        var createdRule = false
        var createdCLI = false
    }
    static func directory(_ home: URL) -> URL { home.appendingPathComponent("pacer-zcode", isDirectory: true) }
    static func manifest(_ home: URL) -> URL { directory(home).appendingPathComponent("installation.json") }
    private static let rule = "\n<!-- Codex Pacer progress -->\n" + ProgressPrompt.ask(tool: "`mcp__pacer_progress__report_progress`") + "\n<!-- /Codex Pacer progress -->\n"
    static let events = ["PermissionRequest", "PostToolUse"]
    private static func entry(_ event: String, _ command: String) -> [String: Any] {
        var group: [String: Any] = ["hooks": [["type": "command", "async": true, "command": command]]]
        if event == "PostToolUse" { group["matcher"] = CodexProgressEvidence.qualified }
        return group
    }

    package static func sync(_ ticket: ProgressSetupQueue<LocalHarnessProgressSetup.Target>.Ticket,
                             storage: @Sendable (URL) -> any ProgressPluginStorage) async -> LocalHarnessProgressSetup.State? {
        await ticket.waitForPrevious()
        if let old = ticket.previous, old.home != ticket.target.home, let hooks = old.zcodeHooks {
            let off = LocalHarnessProgressSetup.Target(home: old.home, configFile: old.configFile, reporter: old.reporter, enabled: false)
            if let error = apply(off, hooks: .init(enabled: false, command: hooks.command), storage: storage(old.home)) { return error }
        }
        guard let hooks = ticket.target.zcodeHooks else { return .init(.failed) }
        return apply(ticket.target, hooks: hooks, storage: storage(ticket.target.home))
    }

    static func apply(_ target: LocalHarnessProgressSetup.Target, hooks: Hooks, storage: any ProgressPluginStorage) -> LocalHarnessProgressSetup.State? {
        do {
            return try configure(target, hooks: hooks, storage: storage)
        } catch is ClaudeHookInstaller.Failure { return .init(.conflict) }
        catch { return .init(.failed) }
    }

    private static func configure(_ target: LocalHarnessProgressSetup.Target, hooks: Hooks,
                                  storage: any ProgressPluginStorage) throws -> LocalHarnessProgressSetup.State? {
        let home = target.home.standardizedFileURL, marker = manifest(home), folder = directory(home)
        let cli = home.appendingPathComponent("cli"), config = cli.appendingPathComponent("config.json")
        let flag = LocalHarnessProgressSetup.flag(home), progressDirectory = flag.deletingLastPathComponent()
        let instructions = home.appendingPathComponent("AGENTS.md")
        let conflict = ClaudeHookInstaller.Failure.changedSettings
        func read(_ url: URL) throws -> Data? {
            try storage.validate(url)
            return try storage.exists(url) ? storage.read(url) : nil
        }
        func replace(_ file: URL, old: Data?, new: Data?) throws {
            guard old != new else { return }
            guard try read(file) == old else { throw conflict }
            if let new { try storage.replace(file, with: new, permissions: 0o600) }
            else { try storage.remove(file) }
        }
        guard storage.isDirectory(home) else { return hooks.enabled ? .init(.missingHome) : nil }
        let saved = try read(marker)
        guard hooks.enabled || saved != nil else { return nil }
        let original = try read(config), priorRule = try read(instructions), previousFlag = try read(flag)
        guard previousFlag == nil || previousFlag == LocalHarnessProgressSetup.on else { throw conflict }
        // Revoke a cached MCP process even if a subsequent config edit conflicts.
        if !target.enabled { try replace(flag, old: previousFlag, new: nil) }
        var json = ZCodeConfig(data: original ?? Data("{}\n".utf8))
        let enabled = try json.value(["hooks","enabled"])
        guard enabled == nil || enabled?.boolean() != nil else { throw conflict }
        var state = try saved.map { try JSONDecoder().decode(Manifest.self, from: $0) }
            ?? Manifest(priorEnabled: enabled?.boolean(), createdFile: original == nil, createdRule: priorRule == nil, createdCLI: !storage.isDirectory(cli))
        let priorCommands = state.commands, priorReporters = state.reporters
        if hooks.enabled { state.commands.insert(hooks.command) }
        if target.enabled { state.reporters.insert(target.reporter) }
        guard let text = String(data: priorRule ?? Data(), encoding: .utf8) else { throw conflict }
        let hasRule = text.contains(rule)
        guard !target.enabled || hasRule || !text.contains("<!-- Codex Pacer progress -->") else { throw conflict }
        let updatedText = target.enabled ? (hasRule ? text : text + rule) : text.replacingOccurrences(of: rule, with: "")
        let newRule = updatedText.isEmpty && (priorRule == nil || state.createdRule) ? nil : Data(updatedText.utf8)
        if hooks.enabled {
            try json.ensure(["hooks"], empty: [:] as [String: Any], created: &state.created)
            try json.ensure(["hooks","events"], empty: [:] as [String: Any], created: &state.created)
            if enabled?.boolean() != true { try json.set(["hooks","enabled"], to: true) }
        }
        for event in events {
            let path = ["hooks","events",event]
            if hooks.enabled { try json.ensure(path, empty: [] as [String], created: &state.created) }
            try json.editHook(path, owned: priorCommands.map { entry(event, $0) }, install: hooks.enabled ? entry(event, hooks.command) : nil)
            if !hooks.enabled { try json.prune(path, created: &state.created) }
        }
        if !hooks.enabled {
            if enabled?.boolean() == true, state.priorEnabled != true { try json.set(["hooks","enabled"], to: state.priorEnabled) }
            try json.prune(["hooks","events"], created: &state.created)
            try json.prune(["hooks"], created: &state.created)
        }
        let servers = ["mcp","servers"], server = servers + [CodexProgressEvidence.server]
        func reporter(_ command: String) -> [String: Any] {
            ["type": "stdio", "command": command, "args": target.nativeCommand.arguments]
        }
        if target.enabled {
            try json.ensure(["mcp"], empty: [:] as [String: Any], created: &state.created)
            try json.ensure(servers, empty: [:] as [String: Any], created: &state.created)
        }
        if let existing = try json.value(server) {
            if try priorReporters.contains(where: { try json.equals(existing, reporter($0)) }) {
                if !target.enabled { try json.set(server, to: nil) }
                else if try !json.equals(existing, reporter(target.reporter)) { try json.set(server, to: reporter(target.reporter)) }
            } else if target.enabled { throw conflict }
        } else if target.enabled { try json.set(server, to: reporter(target.reporter)) }
        if !target.enabled {
            try json.prune(servers, created: &state.created)
            try json.prune(["mcp"], created: &state.created)
        }
        let emptyConfig = try json.value([])?.fields().isEmpty == true
        let newConfig = state.createdFile && emptyConfig ? nil : json.data
        if hooks.enabled {
            for dir in [folder, cli] where !storage.isDirectory(dir) { try storage.createDirectory(dir, permissions: 0o700) }
            // Journal ownership before the config write so removal can recover an interrupted upgrade.
            let encoder = JSONEncoder()
            let previousCreated = try saved.map { try JSONDecoder().decode(Manifest.self, from: $0).created }
            if saved == nil || !priorCommands.contains(hooks.command) || (target.enabled && !priorReporters.contains(target.reporter)) ||
                previousCreated != state.created {
                try replace(marker, old: saved, new: encoder.encode(state))
            }
        }
        try replace(config, old: original, new: newConfig)
        try replace(instructions, old: priorRule, new: newRule)
        if target.enabled {
            if !storage.isDirectory(progressDirectory) { try storage.createDirectory(progressDirectory, permissions: 0o700) }
            try replace(flag, old: previousFlag, new: LocalHarnessProgressSetup.on)
            return .init(.configured, reported: LocalHarnessProgressSetup.reported(home, storage: storage))
        }
        if !hooks.enabled {
            for name in try storage.names(in: folder) where ZCodeHook.isFilename(name) {
                try storage.remove(folder.appendingPathComponent(name))
            }
            if state.createdCLI, storage.isDirectory(cli), try storage.names(in: cli).isEmpty { try storage.removeEmptyDirectory(cli) }
            try storage.remove(marker)
            if try storage.names(in: folder).isEmpty { try storage.removeEmptyDirectory(folder) }
            let reported = LocalHarnessProgressSetup.reportedMarker(home)
            if try read(reported) == LocalHarnessProgressSetup.on { try storage.remove(reported) }
            if storage.isDirectory(progressDirectory), try storage.names(in: progressDirectory).isEmpty { try storage.removeEmptyDirectory(progressDirectory) }
        }
        return nil
    }

    package static func receive(home: URL, storage: any ClaudeHookStorage, read: () throws -> Data?) {
        do {
            var bytes = Data()
            while let chunk = try read(), !chunk.isEmpty {
                guard bytes.count + chunk.count <= 2 << 20 else { return }
                bytes.append(chunk)
            }
            guard let hook = ZCodeHook.parse(bytes), storage.exists(manifest(home)) else { return }
            let url = directory(home).appendingPathComponent(hook.filename)
            try storage.validate(url)
            if storage.exists(url), let old = try? JSONDecoder().decode(ZCodeHook.self, from: storage.read(url)), old.at > hook.at { return }
            try storage.replace(url, with: JSONEncoder().encode(hook), permissions: 0o600)
        } catch { return }
    }
}

struct ZCodeHook: Codable {
    let session: String
    let turn: String
    let at: Date
    let percent: Int?
    var filename: String { percent == nil ? "permission.json" : "progress.json" }
    static func isFilename(_ name: String) -> Bool { ["progress.json", "permission.json"].contains(name) }

    /// Permission receipts wake the database reader. The database also records
    /// resolution, so a late asynchronous command cannot reopen a settled call.
    static func parse(_ bytes: Data) -> Self? {
        guard let f = try? JSONFieldView.document(bytes, maximumBytes: 2 << 20)
            .fields(["hook_event_name","session_id","turnId","timestamp","tool_name","tool_response","tool_input"]),
              let session = f["session_id"]?.string(limit: 257), AgentProvider.zcode.validatedSessionID(session) != nil,
              let turn = CodexProgressEvidence.identifier(f["turnId"]?.string(limit: 257)),
              let at = f["timestamp"]?.string(limit: 64).flatMap(SessionActivity.parseDate) else { return nil }
        switch f["hook_event_name"]?.string() {
        case "PermissionRequest": return .init(session: session, turn: turn, at: at, percent: nil)
        case "PostToolUse":
            guard f["tool_name"]?.matchesStringLiteral(CodexProgressEvidence.qualified) == true,
                  CodexProgressEvidence.resultAccepted(f["tool_response"]) || CodexProgressEvidence.textReceiptAccepted(f["tool_response"]),
                  let percent = CodexProgressEvidence.percent(f["tool_input"]) else { return nil }
            return .init(session: session, turn: turn, at: at, percent: percent)
        default: return nil
        }
    }
    static func progress(for turn: ZCodeStore.Turn, home: URL, files: any PlatformFileSystem) -> Self? {
        let folder = ZCodeSetup.directory(home)
        guard files.metadata(folder)?.isDirectory == true,
              let data = try? files.readRegularFile(folder.appendingPathComponent("progress.json"), maximumBytes: 2048),
              let hook = try? JSONDecoder().decode(Self.self, from: data), hook.session == turn.session, hook.turn == turn.id,
              let percent = hook.percent, (0...100).contains(percent), hook.at >= turn.start else { return nil }
        return hook
    }
}
