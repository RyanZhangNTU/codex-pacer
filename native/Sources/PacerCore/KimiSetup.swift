import Foundation

/// The host supplies the command quoted for Kimi's local shell. Core owns the
/// configuration, opt-in, and bounded projection of the two asynchronous hooks.
package enum KimiSetup {
    package static let argument = "--kimi-permission-hook"
    package static func posixCommand(executable: String, home: URL) -> String {
        [executable, argument, home.path].map(CodexHookProgram.quote).joined(separator: " ")
    }
    package struct Hooks: Sendable, Equatable {
        let enabled: Bool
        let command: String
        package init(enabled: Bool, command: String) { self.enabled = enabled; self.command = command }
    }

    /// One queue covers both the module and ring switches, including a home
    /// change. Each storage instance is anchored to exactly one data directory.
    package static func sync(_ ticket: ProgressSetupQueue<LocalHarnessProgressSetup.Target>.Ticket,
                             storage: @Sendable (URL) -> any ProgressPluginStorage) async -> LocalHarnessProgressSetup.State? {
        await ticket.waitForPrevious()
        let target = ticket.target
        if let previous = ticket.previous, previous.home != target.home, let hooks = previous.kimiHooks {
            var retired = LocalHarnessProgressSetup.Target(home: previous.home, configFile: previous.configFile, reporter: previous.reporter, enabled: false)
            retired.kimiHooks = hooks
            if let problem = apply(retired, hooks: .init(enabled: false, command: hooks.command), storage: storage(previous.home)) { return problem }
        }
        guard let hooks = target.kimiHooks else { return .init(.failed) }
        return apply(target, hooks: hooks, storage: storage(target.home))
    }

    private static func apply(_ target: LocalHarnessProgressSetup.Target, hooks: Hooks, storage: any ProgressPluginStorage)
        -> LocalHarnessProgressSetup.State? {
        let home = target.home
        guard storage.isDirectory(home) else { return hooks.enabled ? .init(.missingHome) : nil }
        let managed = storage.exists(marker(home)) || storage.exists(LocalHarnessProgressSetup.addedMarker(home))
        guard hooks.enabled || managed else { return nil }
        var failed = false
        do { try configure(home: home, command: hooks.command, enabled: hooks.enabled, storage: storage) }
        catch { failed = true }
        // A damaged hook configuration must still let the user revoke the MCP server.
        do { try updateRule(home: home, enabled: target.enabled, storage: storage, checkOnly: target.enabled) }
        catch { if target.enabled { return .init(.conflict) }; failed = true }
        let setup = LocalHarnessProgressSetup.apply(target, storage: storage)
        if setup == .configured {
            do { try updateRule(home: home, enabled: true, storage: storage) }
            catch { return .init(.failed) }
        }
        if !hooks.enabled, setup == nil {
            do {
                let markers = [LocalHarnessProgressSetup.addedMarker(home), LocalHarnessProgressSetup.removedMarker(home),
                               LocalHarnessProgressSetup.reportedMarker(home)]
                for file in markers where storage.exists(file) {
                    let data = try storage.read(file)
                    let isStamp = data.count <= 32 && Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) != nil
                    if file == LocalHarnessProgressSetup.reportedMarker(home) ? data == LocalHarnessProgressSetup.on : isStamp { try storage.remove(file) }
                }
                let folder = LocalHarnessProgressSetup.flag(home).deletingLastPathComponent()
                if storage.isDirectory(folder), try storage.names(in: folder).isEmpty { try storage.removeEmptyDirectory(folder) }
            } catch { failed = true }
        }
        if failed { return .init(.failed) }
        return setup.map { .init($0, reported: LocalHarnessProgressSetup.reported(home, storage: storage)) }
    }

    private static let events = ["PermissionRequest", "PermissionResult"]
    static func directory(_ home: URL) -> URL { home.standardizedFileURL.appendingPathComponent("pacer-kimi", isDirectory: true) }
    private static func marker(_ home: URL) -> URL { directory(home).appendingPathComponent("command") }
    private static let rule = "\n<!-- Codex Pacer progress -->\n" + ProgressPrompt.ask(tool: "`mcp__pacer_progress__report_progress`") + "\n<!-- /Codex Pacer progress -->\n"

    static func updateRule(home: URL, enabled: Bool, storage: any ClaudeHookStorage, checkOnly: Bool = false) throws {
        let file = home.appendingPathComponent("AGENTS.md")
        try edit(file, storage: storage, checkOnly: checkOnly) { text in
            if text.contains(Self.rule) { return enabled ? text : text.replacingOccurrences(of: Self.rule, with: "") }
            guard !enabled || !text.contains("<!-- Codex Pacer progress -->") else { throw ClaudeHookInstaller.Failure.changedSettings }
            return enabled ? text + Self.rule : text
        }
    }

    private static func edit(_ file: URL, storage: any ClaudeHookStorage, checkOnly: Bool = false, transform: (String) throws -> String) throws {
        try storage.validate(file)
        let original = try storage.exists(file) ? storage.read(file) : nil
        guard (original?.count ?? 0) <= 1 << 20, let text = String(data: original ?? Data(), encoding: .utf8) else {
            throw ClaudeHookInstaller.Failure.invalidSettings
        }
        let next = try transform(text)
        guard !checkOnly, next != text else { return }
        try storage.validate(file)
        guard try (storage.exists(file) ? storage.read(file) : nil) == original else { throw ClaudeHookInstaller.Failure.changedSettings }
        if next.isEmpty { try storage.remove(file) }
        else { try storage.replace(file, with: Data(next.utf8), permissions: 0o600) }
    }

    /// Identify tables by parsed event and exact installed command. Removing just
    /// their statements preserves comments, unrelated tables, and multiline strings.
    private static func hooks(_ text: String, owned: Set<String>, install: String?) throws -> String {
        var parser = CodexHookTOML(text), scope: [String] = []
        var ranges: [Range<String.Index>] = [], table: [Range<String.Index>] = []
        var event: String?, command: String?, foreign = false, isHook = false
        var kept = Set<String>()
        func finish() throws {
            guard isHook, let event, events.contains(event), let command else { return }
            if command == install, !owned.contains(command) { throw ClaudeHookInstaller.Failure.changedSettings }
            guard !foreign, owned.contains(command) else { return }
            if command == install, kept.insert(event).inserted { return }
            ranges += table
        }
        while true {
            try parser.skipLayout()
            if parser.atEnd { break }
            let start = parser.position
            if parser.take("[") {
                try finish()
                event = nil; command = nil; foreign = false
                let array = parser.take("[")
                scope = try parser.keyPath()
                try parser.require("]")
                if array { try parser.require("]") }
                try parser.endStatement()
                isHook = array && scope == ["hooks"]
                if install != nil, scope.first == "hooks", !isHook { throw ClaudeHookInstaller.Failure.invalidSettings }
                table = [start..<parser.position]
            } else {
                let key = try parser.keyPath()
                try parser.require("="); parser.spaces()
                let value = try parser.value()
                try parser.endStatement()
                if install != nil, scope.isEmpty, key.first == "hooks" { throw ClaudeHookInstaller.Failure.invalidSettings }
                guard isHook else { continue }
                table.append(start..<parser.position)
                if key == ["event"], event == nil { event = try? value.string() }
                else if key == ["command"], command == nil { command = try? value.string() }
                else { foreign = true }
            }
        }
        try finish()
        var result = text
        for range in ranges.reversed() { result.removeSubrange(range) }
        if let install {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let literal = String(decoding: try encoder.encode(install), as: UTF8.self)
            for event in events where !kept.contains(event) {
                if !result.isEmpty, !result.hasSuffix("\n") { result += "\n" }
                result += "[[hooks]]\nevent = \"\(event)\"\ncommand = \(literal)\n"
            }
        }
        return result
    }

    package static func configure(home: URL, command: String, enabled: Bool, storage: any ProgressPluginStorage) throws {
        let directory = directory(home), marker = marker(home)
        try storage.validate(home); try storage.validate(directory); try storage.validate(marker)
        guard storage.isDirectory(home), enabled || storage.exists(marker) else { return }
        func valid(_ value: String) -> Bool {
            value.contains(argument) && value.utf8.count < 32768 && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
        guard valid(command) else { throw ClaudeHookInstaller.Failure.invalidSettings }
        let original = try storage.exists(marker) ? storage.read(marker) : nil
        var owned = Set<String>()
        if let original {
            guard original.count < 256 << 10, let commands = try? JSONDecoder().decode([String].self, from: original),
                  !commands.isEmpty, commands.allSatisfy(valid) else { throw ClaudeHookInstaller.Failure.changedSettings }
            owned = Set(commands)
        }
        let config = home.appendingPathComponent("config.toml")
        let update = { (text: String) in try hooks(text, owned: owned, install: enabled ? command : nil) }
        if enabled {
            try edit(config, storage: storage, checkOnly: true, transform: update)
            if !storage.isDirectory(directory) { try storage.createDirectory(directory, permissions: 0o700) }
            // Record both paths before replacing the config. A crash between
            // writes still permits removal after an app move or upgrade.
            let pending = try JSONEncoder().encode(owned.union([command]).sorted())
            if pending != original { try storage.replace(marker, with: pending, permissions: 0o600) }
            owned.insert(command)
            try edit(config, storage: storage, transform: update)
            if owned.count > 1 { try storage.replace(marker, with: JSONEncoder().encode([command]), permissions: 0o600) }
        } else {
            try edit(config, storage: storage, transform: update)
            for name in try storage.names(in: directory) where name.hasSuffix(".json") && name.count == 69 {
                let file = directory.appendingPathComponent(name)
                if validatedReceipt(file, read: storage.read) != nil { try storage.remove(file) }
            }
            try storage.remove(marker)
            if try storage.names(in: directory).isEmpty { try storage.removeEmptyDirectory(directory) }
        }
    }

    private static func validatedReceipt(_ file: URL, read: (URL) throws -> Data) -> KimiPermission? {
        guard file.pathExtension == "json", file.lastPathComponent.count == 69, let data = try? read(file), data.count <= 4096,
              let receipt = try? JSONDecoder().decode(KimiPermission.self, from: data), receipt.filename == file.lastPathComponent else { return nil }
        return receipt
    }

    static func pending(in directory: URL, files: any PlatformFileSystem) -> [KimiPermission] {
        guard files.metadata(directory)?.isDirectory == true, let entries = try? files.entries(in: directory, maximum: 1024) else { return [] }
        return entries.compactMap { validatedReceipt($0, read: { try files.readRegularFile($0, maximumBytes: 4096) }) }
    }

    package static func receive(home: URL, storage: any ClaudeHookStorage, read: () throws -> Data?) {
        var bytes = Data()
        do {
            while let chunk = try read(), !chunk.isEmpty {
                guard chunk.count <= (2 << 20) - bytes.count else { return }
                bytes.append(chunk)
            }
            receive(bytes, home: home, storage: storage)
        } catch { return }
    }

    package static func receive(_ bytes: Data, home: URL, storage: any ClaudeHookStorage, at: Date = Date()) {
        guard let (receipt, resolved) = KimiPermission.parse(bytes, at: at) else { return }
        let file = directory(home).appendingPathComponent(receipt.filename)
        do {
            for path in [home, directory(home), marker(home), file] { try storage.validate(path) }
            guard storage.exists(marker(home)) else { return }
            if resolved {
                if storage.exists(file) { try storage.remove(file) }
            } else if !storage.exists(file) {
                try storage.replace(file, with: JSONEncoder().encode(receipt), permissions: 0o600)
            }
        } catch { return }
    }
}
