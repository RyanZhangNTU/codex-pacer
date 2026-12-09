import Foundation

/// The host supplies the command quoted for Kimi's local shell. Core owns the
/// configuration and bounded projection of the two asynchronous hooks.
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
    private static func hooks(_ text: String, owned: Set<String>, install: String?, uninstall: Bool = false) throws -> String {
        var parser = CodexHookTOML(text), scope: [String] = []
        var ranges: [Range<String.Index>] = [], table: [Range<String.Index>] = []
        var event: String?, command: String?, foreign = false, isHook = false
        var kept = Set<String>()
        var removingLastHook = false
        let root = TOMLTable()
        var current = root
        func statement(from start: String.Index) throws -> Range<String.Index> {
            let end = parser.position
            try parser.endStatement()
            // Leave an inline comment on its own line.
            let comment = uninstall ? text[end..<parser.position].firstIndex(of: "#") : nil
            return start..<(comment ?? parser.position)
        }
        func finish() throws {
            if isHook { removingLastHook = false }
            guard isHook, let event, events.contains(event), let command else { return }
            if command == install, !owned.contains(command) { throw ClaudeHookInstaller.Failure.changedSettings }
            let matches = uninstall ? owned.contains { $0.utf8.elementsEqual(command.utf8) } : owned.contains(command)
            guard matches else { return }
            if foreign && uninstall { throw ClaudeHookInstaller.Failure.changedSettings }
            guard !foreign else { return }
            if command == install, kept.insert(event).inserted { return }
            ranges += table
            removingLastHook = true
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
                let range = try statement(from: start)
                if uninstall, removingLastHook, scope.first == "hooks", scope.count > 1 {
                    throw ClaudeHookInstaller.Failure.changedSettings
                }
                if uninstall { current = try root.declare(scope, as: array ? .array : .table) }
                isHook = array && scope == ["hooks"]
                if install != nil, scope.first == "hooks", !isHook { throw ClaudeHookInstaller.Failure.invalidSettings }
                table = [range]
            } else {
                let key = try parser.keyPath()
                try parser.require("="); parser.spaces()
                let value: CodexHookTOML.Value
                if uninstall {
                    _ = try current.declare(key, as: .value)
                    value = try uninstallValue(&parser, in: text)
                } else { value = try parser.value() }
                let range = try statement(from: start)
                if install != nil, scope.isEmpty, key.first == "hooks" { throw ClaudeHookInstaller.Failure.invalidSettings }
                guard isHook else { continue }
                table.append(range)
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

    // Dotted keys define their parent tables. Each array element starts a fresh key space.
    private final class TOMLTable {
        enum Kind { case implicit, dotted, table, array, value }
        private var kind: Kind = .implicit
        private var children: [Data: TOMLTable] = [:]

        func declare(_ keys: [String], as kind: Kind) throws -> TOMLTable {
            var parent = self
            for component in keys.dropLast() {
                let key = Data(component.utf8)
                let child = parent.children[key] ?? TOMLTable()
                guard child.kind != .value else { throw ClaudeHookInstaller.Failure.invalidSettings }
                if kind == .value {
                    guard child.kind == .implicit || child.kind == .dotted else { throw ClaudeHookInstaller.Failure.invalidSettings }
                    child.kind = .dotted
                }
                parent.children[key] = child
                parent = child
            }
            let key = Data(keys[keys.count - 1].utf8)
            if let previous = parent.children[key] {
                if kind == .table && previous.kind == .implicit { previous.kind = .table; return previous }
                guard kind == .array && previous.kind == .array else { throw ClaudeHookInstaller.Failure.invalidSettings }
            }
            let child = TOMLTable()
            child.kind = kind; parent.children[key] = child
            return child
        }
    }

    private static func uninstallValue(_ parser: inout CodexHookTOML, in text: String, depth: Int = 0) throws -> CodexHookTOML.Value {
        guard depth < 64 else { throw ClaudeHookInstaller.Failure.invalidSettings }
        if parser.take("{") {
            let fields = TOMLTable()
            parser.spaces()
            if parser.take("}") { return .other }
            while true {
                _ = try fields.declare(parser.keyPath(), as: .value)
                try parser.require("="); parser.spaces()
                _ = try uninstallValue(&parser, in: text, depth: depth + 1)
                parser.spaces()
                if parser.take("}") { return .other }
                try parser.require(","); parser.spaces()
            }
        }
        if parser.take("[") {
            try parser.skipLayout()
            while !parser.take("]") {
                _ = try uninstallValue(&parser, in: text, depth: depth + 1)
                try parser.skipLayout()
                if parser.take("]") { break }
                try parser.require(","); try parser.skipLayout()
            }
            return .other
        }
        let start = parser.position
        let value = try parser.value()
        // The cursor checks a timestamp's delimiters. Check its field ranges
        // before accepting it as part of a file we might rewrite.
        if case .other = value, text[start].isNumber {
            let scalar = text[start..<parser.position]
            if scalar.contains(":") || (scalar.utf8.count >= 10 && scalar.dropFirst(4).first == "-") {
                try validateTimestamp(scalar)
            }
        }
        return value
    }

    private static func validateTimestamp(_ scalar: Substring) throws {
        let bytes = Array(scalar.utf8)
        func number(_ index: Int, _ count: Int = 2) -> Int {
            bytes[index..<(index + count)].reduce(0) { $0 * 10 + Int($1) - 48 }
        }
        var clock = 0
        if bytes.count >= 10, bytes[4] == 45 {
            let year = number(0, 4), month = number(5), day = number(8)
            let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
            let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            guard (1...12).contains(month), (1...days[month - 1]).contains(day) else { throw ClaudeHookInstaller.Failure.invalidSettings }
            if bytes.count == 10 { return }
            clock = 11
        }
        guard number(clock) < 24, number(clock + 3) < 60, number(clock + 6) < 60 else {
            throw ClaudeHookInstaller.Failure.invalidSettings
        }
        if let sign = bytes[(clock + 8)...].firstIndex(where: { $0 == 43 || $0 == 45 }),
           number(sign + 1) >= 24 || number(sign + 4) >= 60 { throw ClaudeHookInstaller.Failure.invalidSettings }
    }

    private static func validCommand(_ value: String) -> Bool {
        value.contains(argument) && value.utf8.count < 32768 && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func recordedCommands(_ data: Data) throws -> [String] {
        guard data.count < 256 << 10, let commands = try? JSONDecoder().decode([String].self, from: data),
              !commands.isEmpty, commands.allSatisfy(validCommand) else { throw ClaudeHookInstaller.Failure.changedSettings }
        return commands
    }

    package static func configure(home: URL, command: String, enabled: Bool, storage: any ProgressPluginStorage) throws {
        let directory = directory(home), marker = marker(home)
        try storage.validate(home); try storage.validate(directory); try storage.validate(marker)
        guard storage.isDirectory(home), enabled || storage.exists(marker) else { return }
        guard validCommand(command) else { throw ClaudeHookInstaller.Failure.invalidSettings }
        let original = try storage.exists(marker) ? storage.read(marker) : nil
        var owned = Set(try original.map(recordedCommands) ?? [])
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

    /// Run the same removal against a write buffer in both modes. The MCP
    /// remover can revoke a flag before it finishes validating its JSON.
    package static func uninstall(home: URL, executable: String, hookCommand: String, storage: any ProgressPluginStorage,
                                  checkOnly: Bool, owns: (String, [String], URL) -> Bool = { _, _, _ in false }) throws {
        try storage.validate(home)
        guard storage.exists(home) else { return }
        guard storage.isDirectory(home), validCommand(hookCommand), LocalHarnessProgressSetup.validPath(executable) else {
            throw ClaudeHookInstaller.Failure.invalidSettings
        }
        let flag = LocalHarnessProgressSetup.flag(home), progress = flag.deletingLastPathComponent()
        let files = UninstallFiles(storage, progressDirectory: progress)
        let directory = directory(home), marker = marker(home)
        try files.validate(directory); try files.validate(marker)
        let recorded = try files.exists(marker) ? recordedCommands(files.read(marker)) : []
        let remaining = recorded.filter { !$0.utf8.elementsEqual(hookCommand.utf8) }
        try edit(home.appendingPathComponent("config.toml"), storage: files) {
            try hooks($0, owned: [hookCommand], install: nil, uninstall: true)
        }
        if remaining.isEmpty, files.exists(directory) {
            for name in try storage.names(in: directory) where name.hasSuffix(".json") && name.count == 69 {
                let file = directory.appendingPathComponent(name)
                if validatedReceipt(file, read: { try files.read($0, maximumBytes: 4096) }) != nil { try files.remove(file) }
            }
            if files.exists(marker) { try files.remove(marker) }
            try files.pruneIfEmpty(directory)
        } else if remaining.count != recorded.count {
            try files.replace(marker, with: JSONEncoder().encode(remaining), permissions: 0o600)
        }
        var target = LocalHarnessProgressSetup.Target(home: home, configFile: "mcp.json", reporter: executable, enabled: false)
        target.kimiHooks = .init(enabled: false, command: hookCommand)
        try files.validate(progress)
        guard LocalHarnessProgressSetup.apply(target, storage: files, matchNativeReporter: true, owns: owns) == nil else {
            throw ClaudeHookInstaller.Failure.changedSettings
        }
        if storage.exists(progress) { try files.pruneIfEmpty(progress) }
        let anotherReporterIsActive = !remaining.isEmpty && files.exists(flag)
        // A changed rule is kept and reported. It must not also keep hooks that
        // would run a deleted Pacer, so the other removals still apply.
        var changedRule = false
        do {
            try edit(home.appendingPathComponent("AGENTS.md"), storage: files) { text in
                let next = text.replacingOccurrences(of: rule, with: "", options: .literal)
                guard !next.contains("<!-- Codex Pacer progress -->"), !next.contains("<!-- /Codex Pacer progress -->") else {
                    throw ClaudeHookInstaller.Failure.changedSettings
                }
                return anotherReporterIsActive ? text : next
            }
        } catch ClaudeHookInstaller.Failure.changedSettings { changedRule = true }
        try files.finish(checkOnly: checkOnly)
        if changedRule { throw ClaudeHookInstaller.Failure.changedSettings }
    }

    // Confined to one synchronous uninstall. Validate every proposed deletion
    // and replacement before touching any of the user's files.
    private final class UninstallFiles: ClaudeHookStorage, @unchecked Sendable {
        private let base: any ProgressPluginStorage
        private let progressDirectory: URL
        private struct Edit {
            let file: URL
            let replacement: Data?
            let permissions: UInt16
        }
        private var originals: [URL: Data] = [:]
        private var edits: [Edit] = []
        private var removed: Set<URL> = []
        private var emptyDirectories: [URL] = []

        init(_ base: any ProgressPluginStorage, progressDirectory: URL) {
            self.base = base; self.progressDirectory = progressDirectory
        }
        func validate(_ url: URL) throws { try base.validate(url) }
        func exists(_ url: URL) -> Bool {
            // Inspect mcp.json even if someone already deleted the flag folder.
            // Its files still reflect their actual existence.
            if url.standardizedFileURL.path == progressDirectory.standardizedFileURL.path { return true }
            return !removed.contains(url) && base.exists(url)
        }
        func isDirectory(_ url: URL) -> Bool { base.isDirectory(url) }
        func isReadable(_ url: URL) -> Bool { base.isReadable(url) }
        func read(_ url: URL) throws -> Data { try read(url, maximumBytes: Int.max) }
        func read(_ url: URL, maximumBytes: Int) throws -> Data {
            try validate(url)
            let data = try base.read(url)
            guard data.count <= maximumBytes else { throw ClaudeHookInstaller.Failure.invalidSettings }
            if let prior = originals[url], prior != data { throw ClaudeHookInstaller.Failure.changedSettings }
            originals[url] = data
            return data
        }
        func createDirectory(_ url: URL, permissions: UInt16) throws { throw ClaudeHookInstaller.Failure.changedSettings }
        func replace(_ url: URL, with data: Data, permissions: UInt16) throws {
            if originals[url] == nil { _ = try read(url) }
            edits.append(.init(file: url, replacement: data, permissions: permissions))
        }
        func remove(_ url: URL) throws {
            if originals[url] == nil { _ = try read(url) }
            edits.append(.init(file: url, replacement: nil, permissions: 0))
            removed.insert(url)
        }
        func pruneIfEmpty(_ directory: URL) throws {
            if try base.names(in: directory).allSatisfy({ removed.contains(directory.appendingPathComponent($0)) }) {
                emptyDirectories.append(directory)
            }
        }
        func finish(checkOnly: Bool) throws {
            func unchanged(_ file: URL) throws {
                try base.validate(file)
                guard try base.read(file) == originals[file] else { throw ClaudeHookInstaller.Failure.changedSettings }
            }
            for file in originals.keys { try unchanged(file) }
            guard !checkOnly else { return }
            for edit in edits {
                try unchanged(edit.file)
                if let data = edit.replacement { try base.replace(edit.file, with: data, permissions: edit.permissions) }
                else { try base.remove(edit.file) }
            }
            for directory in emptyDirectories where try base.names(in: directory).isEmpty {
                try base.removeEmptyDirectory(directory)
            }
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
