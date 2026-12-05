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

    private static func hookEntry(_ event: String, _ command: String, timeout: Int) -> [String: Any] {
        var entry: [String: Any] = ["command": command, "failClosed": false, "timeout": timeout]
        if event == "afterMCPExecution" { entry["matcher"] = "^MCP:report_progress$" }
        if event == "stop" || event == "subagentStop" { entry["loop_limit"] = NSNull() }
        return entry
    }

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
                    if hooks.enabled { try json.ensure(path, empty: [String](), created: &record.created) }
                    try json.editHook(path, owned: record.commands.map { hookEntry(event, $0, timeout: hooks.timeout) },
                                      install: hooks.enabled ? hookEntry(event, hooks.command, timeout: hooks.timeout) : nil)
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

    package static func uninstall(home: URL, executable: String, hookCommand: String?, storage: any ProgressPluginStorage,
                                  checkOnly: Bool) throws {
        let home = home.standardizedFileURL
        try storage.validate(home)
        guard storage.exists(home) else { return }
        guard storage.isDirectory(home), LocalHarnessProgressSetup.validPath(executable) else {
            throw ClaudeHookInstaller.Failure.invalidSettings
        }
        let files = ProgressUninstallFiles(storage), folder = directory(home)
        let conflict = ClaudeHookInstaller.Failure.changedSettings
        struct Document {
            let url: URL
            let journal: URL
            let original: Data?
            let prior: Record?
            var json: GrokBuildConfig
            var record: Record
            var owned = false
        }
        func load(_ name: String, journal: String, command: String?) throws -> Document {
            let url = home.appendingPathComponent(name), marker = folder.appendingPathComponent(journal)
            let data = try files.readIfPresent(url)
            let json = GrokBuildConfig(data: data ?? Data("{}".utf8))
            guard let root = try json.value([]), root.isObject else { throw conflict }
            try validateKeys(root)
            let prior = try files.readIfPresent(marker).map { bytes in
                try validateKeys(JSONFieldView.document(bytes, maximumBytes: 2 << 20))
                return try JSONDecoder().decode(Record.self, from: bytes)
            }
            var doc = Document(url: url, journal: marker, original: data, prior: prior, json: json,
                               record: prior ?? Record(createdFile: false))
            if let command, let saved = doc.record.commands.first(where: { $0.utf8.elementsEqual(command.utf8) }) {
                doc.record.commands.remove(saved)
                doc.owned = true
            }
            return doc
        }
        var hooks = try load("hooks.json", journal: "hooks-install.json", command: hookCommand)
        var mcp = try load("mcp.json", journal: "mcp-install.json", command: executable)
        if let command = hookCommand, let groups = try hooks.json.value(["hooks"]) {
            // Recognize an edited invocation of this installation, including one moved to another event.
            let launcher = command.range(of: argument, options: .backwards).map { command[..<$0.upperBound] }
            for (event, array) in try groups.fields() {
                for item in try array.elements(maximumCount: 512) where item.isObject {
                    guard let actual = try item.fields(["command"])["command"]?.string(limit: 65536) else { continue }
                    let matches = actual.utf8.elementsEqual(command.utf8)
                    guard matches || launcher.map({ actual.utf8.starts(with: $0.utf8) }) == true else { continue }
                    guard matches, events.contains(event), let timeout = try item.fields(["timeout"])["timeout"]?.integer(),
                          try hooks.json.equals(item, hookEntry(event, command, timeout: timeout)) else { throw conflict }
                    hooks.owned = true
                }
            }
        }
        if hooks.owned {
            if hooks.record.created.contains("version"), let version = try hooks.json.value(["version"]), version.integer() != 1 {
                throw conflict
            }
            for event in events {
                let path = ["hooks", event]
                if let command = hookCommand {
                    try hooks.json.editHook(path, owned: [hookEntry(event, command, timeout: 10)], install: nil)
                }
                try hooks.json.prune(path, created: &hooks.record.created)
            }
            let createdHooks = hooks.record.created.contains("hooks")
            try hooks.json.prune(["hooks"], created: &hooks.record.created)
            if hooks.record.commands.isEmpty, hooks.record.created.contains("version"),
               try !createdHooks || hooks.json.value(["hooks"]) == nil { try hooks.json.set(["version"], to: nil) }
        }

        let servers = ["mcpServers"], server = servers + [CodexProgressEvidence.server]
        let target = LocalHarnessProgressSetup.Target(home: home, configFile: "mcp.json", reporter: executable, enabled: false)
        var otherReporter = false
        if let value = try mcp.json.value(server) {
            let fields = try value.fields()
            if fields["command"]?.string(limit: 65536)?.utf8.elementsEqual(executable.utf8) == true {
                guard try mcp.json.equals(value, ["command": executable, "args": target.nativeCommand.arguments]) else { throw conflict }
                try mcp.json.set(server, to: nil)
                mcp.owned = true
            } else {
                if mcp.owned, fields["command"]?.string(limit: 65536) == nil { throw conflict }
                if let args = fields["args"], args.isArray {
                    let values = try args.elements()
                    otherReporter = values.count == target.nativeCommand.arguments.count &&
                        zip(values, target.nativeCommand.arguments).allSatisfy { $0.0.string(limit: 65536) == $0.1 }
                }
            }
        }
        guard hooks.owned || mcp.owned else { return }
        if mcp.owned { try mcp.json.prune(servers, created: &mcp.record.created) }
        let documents = [hooks, mcp].filter(\.owned)
        for doc in documents where doc.original != nil {
            let empty = try doc.json.value([])?.fields().isEmpty == true
            try files.stage(doc.url, doc.record.createdFile && empty ? nil : doc.json.data)
        }
        if hooks.record.commands.isEmpty, mcp.record.commands.isEmpty, !otherReporter {
            let flag = LocalHarnessProgressSetup.flag(home)
            for file in [flag, LocalHarnessProgressSetup.reportedMarker(home)] {
                if let bytes = try files.readIfPresent(file) {
                    guard bytes == LocalHarnessProgressSetup.on else { throw conflict }
                    try files.stage(file, nil)
                }
            }
            try files.pruneExistingDirectory(flag.deletingLastPathComponent())
            if storage.isDirectory(folder) {
                for name in try storage.names(in: folder) where GrokBuildEvent.isReceiptName(name) {
                    let file = folder.appendingPathComponent(name)
                    guard let data = try files.readIfPresent(file) else { throw conflict }
                    _ = try JSONDecoder().decode(GrokBuildEvent.self, from: data)
                    try files.stage(file, nil)
                }
            }
        }
        // Retain ownership evidence until all config and receipt edits have succeeded.
        for doc in documents where doc.prior != nil {
            try files.stage(doc.journal, doc.record.commands.isEmpty ? nil : JSONEncoder().encode(doc.record))
        }
        try files.pruneExistingDirectory(folder)
        try files.finish(checkOnly: checkOnly)
    }

    private static func validateKeys(_ value: JSONFieldView) throws {
        if value.isObject {
            var keys = Set<String>()
            try value.forEachField { key, child in
                guard keys.insert(key).inserted else { throw ClaudeHookInstaller.Failure.changedSettings }
                try validateKeys(child)
            }
        } else if value.isArray {
            try value.forEachElement { try validateKeys($0) }
        }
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
