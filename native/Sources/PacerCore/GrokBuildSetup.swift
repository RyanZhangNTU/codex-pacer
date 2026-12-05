import Foundation

/// The editor uses two independent user files. Keep separate ownership journals so
/// a conflict in one never prevents disabling or repairing the other.
package enum GrokBuildSetup {
    package static let argument = "--grok-build-hook"
    package struct Hooks: Equatable, Sendable {
        let enabled: Bool
        let command: String
        let timeout: Int
        /// The editor's command timeout, in seconds.
        package init(enabled: Bool, command: String, timeout: Int) {
            self.enabled = enabled
            self.command = command
            self.timeout = timeout
        }
    }

    /// The editor waits for its command. Hand stdin to a detached reader and
    /// close its output pipes immediately. No hook returns a decision or follow-up.
    package static func posixCommand(executable: String, home: URL) -> String {
        let reader = [executable, argument, home.path].map(CodexHookProgram.quote).joined(separator: " ")
        return "/bin/sh -c " + CodexHookProgram.quote("exec 3<&0; " + reader + " <&3 3<&- >/dev/null 2>&1 &")
    }

    static func directory(_ home: URL) -> URL { home.appendingPathComponent("pacer-grok-build", isDirectory: true) }
    static func hookMarker(_ home: URL) -> URL { directory(home).appendingPathComponent("hooks-install.json") }
    static let events = ["beforeSubmitPrompt", "subagentStart", "subagentStop", "stop", "afterMCPExecution"]

    private struct Record: Codable, Equatable {
        var createdFile: Bool
        var created: Set<String> = []
        var commands: Set<String> = []
    }

    package static func sync(_ ticket: ProgressSetupQueue<LocalHarnessProgressSetup.Target>.Ticket,
                             storage: @Sendable (URL) -> any ProgressPluginStorage) async -> LocalHarnessProgressSetup.State? {
        await ticket.waitForPrevious()
        if let prior = ticket.previous, prior.home != ticket.target.home, let hooks = prior.grokHooks {
            let off = LocalHarnessProgressSetup.Target(home: prior.home, configFile: "mcp.json", reporter: prior.reporter, enabled: false)
            if let issue = apply(off, hooks: .init(enabled: false, command: hooks.command, timeout: hooks.timeout),
                                 storage: storage(prior.home)) { return issue }
        }
        guard let hooks = ticket.target.grokHooks else { return .init(.failed) }
        return apply(ticket.target, hooks: hooks, storage: storage(ticket.target.home))
    }

    static func apply(_ target: LocalHarnessProgressSetup.Target, hooks: Hooks,
                      storage: any ProgressPluginStorage) -> LocalHarnessProgressSetup.State? {
        let home = target.home, folder = directory(home)
        guard storage.isDirectory(home) else { return hooks.enabled ? .init(.missingHome) : nil }
        guard hooks.enabled || storage.exists(folder) else { return nil }
        var problem: LocalHarnessProgressStatus?
        func attempt(_ work: () throws -> Void) {
            do { try work() }
            catch is ClaudeHookInstaller.Failure { problem = .conflict }
            catch { problem = .failed }
        }
        func read(_ url: URL) throws -> Data? {
            try storage.validate(url)
            return storage.exists(url) ? try storage.read(url) : nil
        }
        func write(_ url: URL, old: Data?, new: Data?) throws {
            guard old != new else { return }
            guard try read(url) == old else { throw ClaudeHookInstaller.Failure.changedSettings }
            if let new { try storage.replace(url, with: new, permissions: 0o600) }
            else { try storage.remove(url) }
        }
        func edit(file: String, journal: URL, on: Bool, command: String,
                  transform: (inout GrokBuildConfig, inout Record) throws -> Void) throws {
            let saved = try read(journal)
            guard on || saved != nil else { return }
            let url = home.appendingPathComponent(file), original = try read(url)
            var state = try saved.map { try JSONDecoder().decode(Record.self, from: $0) } ?? Record(createdFile: original == nil)
            let prior = state
            var json = GrokBuildConfig(data: original ?? Data("{}\n".utf8))
            try transform(&json, &state)
            let empty = try json.value([])?.fields().isEmpty == true
            if on {
                state.commands.insert(command)
                if !storage.isDirectory(folder) { try storage.createDirectory(folder, permissions: 0o700) }
                if saved == nil || state != prior { try write(journal, old: saved, new: JSONEncoder().encode(state)) }
            }
            try write(url, old: original, new: empty && state.createdFile ? nil : json.data)
            if !on { try write(journal, old: saved, new: nil) }
        }
        attempt {
            try edit(file: "hooks.json", journal: hookMarker(home), on: hooks.enabled, command: hooks.command) { json, record in
                if hooks.enabled {
                    try json.ensure(["version"], empty: 1, created: &record.created)
                    guard try json.value(["version"])?.integer() == 1 else { throw ClaudeHookInstaller.Failure.changedSettings }
                    try json.ensure(["hooks"], empty: [String: Any](), created: &record.created)
                }
                for event in events {
                    let path = ["hooks", event]
                    func entry(_ command: String) -> [String: Any] {
                        // Grok Build 3.33.23 skips empty stdout when failClosed is false.
                        var entry: [String: Any] = ["command": command, "failClosed": false, "timeout": hooks.timeout]
                        if event == "afterMCPExecution" { entry["matcher"] = "^MCP:report_progress$" }
                        if event == "stop" || event == "subagentStop" { entry["loop_limit"] = NSNull() }
                        return entry
                    }
                    if hooks.enabled { try json.ensure(path, empty: [String](), created: &record.created) }
                    try json.editHook(path, owned: record.commands.map(entry), install: hooks.enabled ? entry(hooks.command) : nil)
                    if !hooks.enabled { try json.prune(path, created: &record.created) }
                }
                if !hooks.enabled {
                    let addedHooks = record.created.contains("hooks")
                    try json.prune(["hooks"], created: &record.created)
                    if record.created.contains("version"), try !addedHooks || json.value(["hooks"]) == nil,
                       try json.value(["version"])?.integer() == 1 { try json.set(["version"], to: nil) }
                }
            }
        }
        let flag = LocalHarnessProgressSetup.flag(home), flags = flag.deletingLastPathComponent()
        let progressOn = hooks.enabled && target.enabled
        attempt {
            let journal = folder.appendingPathComponent("mcp-install.json")
            guard progressOn || storage.exists(journal) else { return }
            let currentFlag = try read(flag)
            guard currentFlag == nil || storage.exists(journal) else { throw ClaudeHookInstaller.Failure.changedSettings }
            guard currentFlag == nil || currentFlag == LocalHarnessProgressSetup.on else { throw ClaudeHookInstaller.Failure.changedSettings }
            if !progressOn { try write(flag, old: currentFlag, new: nil) }
            try edit(file: "mcp.json", journal: journal, on: progressOn, command: target.reporter) { json, record in
                let servers = ["mcpServers"], path = servers + [CodexProgressEvidence.server]
                func entry(_ reporter: String) -> [String: Any] { ["command": reporter, "args": target.nativeCommand.arguments] }
                if progressOn { try json.ensure(servers, empty: [String: Any](), created: &record.created) }
                if let existing = try json.value(path) {
                    if try record.commands.contains(where: { try json.equals(existing, entry($0)) }) {
                        if !progressOn { try json.set(path, to: nil) }
                        else if try !json.equals(existing, entry(target.reporter)) { try json.set(path, to: entry(target.reporter)) }
                    } else if progressOn { throw ClaudeHookInstaller.Failure.changedSettings }
                } else if progressOn { try json.set(path, to: entry(target.reporter)) }
                if !progressOn { try json.prune(servers, created: &record.created) }
            }
            if progressOn {
                if !storage.isDirectory(flags) { try storage.createDirectory(flags, permissions: 0o700) }
                try write(flag, old: currentFlag, new: LocalHarnessProgressSetup.on)
            }
        }
        if !hooks.enabled, storage.isDirectory(folder) {
            attempt {
                for name in try storage.names(in: folder) where GrokBuildEvent.isReceiptName(name) { try storage.remove(folder.appendingPathComponent(name)) }
                if try storage.names(in: folder).isEmpty { try storage.removeEmptyDirectory(folder) }
                let reported = LocalHarnessProgressSetup.reportedMarker(home)
                if try read(reported) == LocalHarnessProgressSetup.on { try storage.remove(reported) }
                if storage.isDirectory(flags), try storage.names(in: flags).isEmpty { try storage.removeEmptyDirectory(flags) }
            }
        }
        if let problem { return .init(problem) }
        return progressOn ? .init(.configured, reported: LocalHarnessProgressSetup.reported(home, storage: storage)) : nil
    }

    package static func receive(home: URL, files: any PlatformFileSystem, storage: any ProgressPluginStorage,
                                read: () throws -> Data?) {
        let at = Date(), folder = directory(home)
        do {
            guard storage.exists(hookMarker(home)) else { return }
            var data = Data()
            while let chunk = try read(), !chunk.isEmpty {
                guard data.count + chunk.count <= 2 << 20 else { return }
                data.append(chunk)
            }
            guard let event = GrokBuildEvent.decode(data, at: at, home: home, files: files) else { return }
            if event.kind == .progress {
                guard storage.exists(folder.appendingPathComponent("mcp-install.json")),
                      try storage.read(LocalHarnessProgressSetup.flag(home)) == LocalHarnessProgressSetup.on else { return }
            }
            let names = try storage.names(in: folder).filter(GrokBuildEvent.isReceiptName).sorted()
            for old in names.prefix(max(0, names.count - 511)) { try? storage.remove(folder.appendingPathComponent(old)) }
            guard storage.exists(hookMarker(home)) else { return }
            let name = "event-\(Int64(at.timeIntervalSince1970 * 1_000_000))-\(UUID().uuidString).json"
            let receipt = folder.appendingPathComponent(name)
            try storage.replace(receipt, with: JSONEncoder().encode(event), permissions: 0o600)
            if !storage.exists(hookMarker(home)) { try? storage.remove(receipt) }
        } catch { /* Observation is best effort. Never write to the editor's stdout or stderr. */ }
    }
}
