import XCTest
import PacerCore
@testable import PacerMacSupport

final class KimiSetupTests: XCTestCase {
    private func home() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-kimi-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    private func target(_ home: URL, module: Bool, ring: Bool, executable: String = "/tmp/Sample Pacer") -> LocalHarnessProgressSetup.Target {
        var target = LocalHarnessProgressSetup.Target(home: home, configFile: "mcp.json", reporter: executable, enabled: module && ring)
        target.kimiHooks = .init(enabled: module, command: KimiSetup.posixCommand(executable: executable, home: home))
        return target
    }

    func testModuleAndRingSwitchesInstallIdempotentlyAndRemoveOnlyOwnedEntries() async throws {
        let home = try home(), storage = MacProgressPluginStorage(profile: home)
        let config = home.appendingPathComponent("config.toml"), mcp = home.appendingPathComponent("mcp.json"), rule = home.appendingPathComponent("AGENTS.md")
        let original = Data("""
        # Keep this comment.
        [[hooks]]
        event = 'PermissionRequest'
        command = 'user-observer'

        [example]
        note = '''
        [[hooks]]
        command = 'inside a string'
        '''

        """.utf8)
        try original.write(to: config)
        let userRule = Data("Keep the workspace tidy.".utf8)
        try userRule.write(to: rule)
        let userMCP = Data(#"{"mcpServers":{"sample":{"command":"sample"}}}"#.utf8)
        try userMCP.write(to: mcp)
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        func sync(module: Bool, ring: Bool, executable: String = "/tmp/Sample Pacer") async -> LocalHarnessProgressSetup.State? {
            let ticket = queue.request(target(home, module: module, ring: ring, executable: executable), force: true)!
            return await KimiSetup.sync(ticket, storage: { MacProgressPluginStorage(profile: $0) })
        }
        _ = await sync(module: false, ring: true)
        XCTAssertEqual(try storage.read(config), original)
        XCTAssertEqual(try storage.read(mcp), userMCP)
        XCTAssertFalse(storage.exists(home.appendingPathComponent("pacer-kimi")))
        let enabled = await sync(module: true, ring: true)
        XCTAssertEqual(enabled?.setup, .configured)
        let installed = try storage.read(config)
        let tables = String(decoding: installed, as: UTF8.self)
        XCTAssertTrue(tables.contains("event = \"PermissionResult\""))
        XCTAssertFalse(tables.contains("PreToolUse"))
        _ = await sync(module: true, ring: true)
        XCTAssertEqual(try storage.read(config), installed)
        XCTAssertTrue(String(decoding: try storage.read(rule), as: UTF8.self).contains("mcp__pacer_progress__report_progress"))
        _ = await sync(module: true, ring: false, executable: "/tmp/Other Pacer")
        XCTAssertEqual(try storage.read(rule), userRule)
        let moved = String(decoding: try storage.read(config), as: UTF8.self)
        XCTAssertTrue(moved.hasPrefix(String(decoding: original, as: UTF8.self)))
        XCTAssertFalse(moved.contains("/tmp/Sample Pacer")); XCTAssertTrue(moved.contains("/tmp/Other Pacer"))
        let servers = try XCTUnwrap((JSONSerialization.jsonObject(with: storage.read(mcp)) as? [String: Any])?["mcpServers"] as? [String: Any])
        XCTAssertEqual(Set(servers.keys), ["sample"])
        _ = await sync(module: false, ring: false)
        XCTAssertFalse(storage.exists(home.appendingPathComponent("pacer-progress")))
        XCTAssertEqual(try storage.read(config), original)
        XCTAssertFalse(storage.exists(home.appendingPathComponent("pacer-kimi")))
    }

    func testChangingHomeRevokesHooksMCPAndInstructionsInTheOldHome() async throws {
        let old = try home(), new = try home()
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        for home in [old, new] {
            let ticket = try XCTUnwrap(queue.request(target(home, module: true, ring: true)))
            let state = await KimiSetup.sync(ticket, storage: { MacProgressPluginStorage(profile: $0) })
            XCTAssertEqual(state?.setup, .configured)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.appendingPathComponent("pacer-kimi/command").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.appendingPathComponent("AGENTS.md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: LocalHarnessProgressSetup.flag(old).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.appendingPathComponent("pacer-kimi/command").path))
    }

    func testHelperReceivesSplitInputAndUninstallPreservesForeignFile() throws {
        let home = try home(), storage = MacProgressPluginStorage(profile: home)
        let command = KimiSetup.posixCommand(executable: "/tmp/Sample", home: home)
        try KimiSetup.configure(home: home, command: command, enabled: true, storage: storage)
        let folder = home.appendingPathComponent("pacer-kimi")
        let foreign = folder.appendingPathComponent("notes.txt")
        try Data("mine".utf8).write(to: foreign)
        func send(_ event: String) {
            let bytes = Data("""
            {"hook_event_name":"\(event)","agent_id":"main","session_id":"s","turn_id":0,"tool_call_id":"tool-1","tool_input":{"secret":"do-not-copy"}}
            """.utf8)
            var chunks = [Data(bytes.prefix(24)), Data(bytes.dropFirst(24))]
            KimiSetup.receive(home: home, storage: storage) { chunks.isEmpty ? nil : chunks.removeFirst() }
        }
        send("PermissionRequest")
        let files = try storage.names(in: folder)
        let file = try XCTUnwrap(files.first { $0.hasSuffix(".json") })
        XCTAssertFalse(String(decoding: try storage.read(folder.appendingPathComponent(file)), as: UTF8.self).contains("do-not-copy"))
        send("PermissionResult")
        XCTAssertEqual(try storage.names(in: folder), ["notes.txt", "command"])
        send("PermissionRequest")
        try KimiSetup.configure(home: home, command: command, enabled: false, storage: storage)
        send("PermissionRequest")
        XCTAssertEqual(try storage.names(in: folder), ["notes.txt"])
    }

    func testMatchingButUnownedHookIsNeverAdoptedOrRemoved() throws {
        let home = try home(), storage = MacProgressPluginStorage(profile: home)
        let command = KimiSetup.posixCommand(executable: "/tmp/Pacer", home: home)
        let literal = String(decoding: try JSONEncoder().encode(command), as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
        let user = Data("[[hooks]]\nevent = 'PermissionRequest'\ncommand = \(literal)\n".utf8)
        let config = home.appendingPathComponent("config.toml")
        try user.write(to: config)
        XCTAssertThrowsError(try KimiSetup.configure(home: home, command: command, enabled: true, storage: storage))
        try KimiSetup.configure(home: home, command: command, enabled: false, storage: storage)
        XCTAssertEqual(try Data(contentsOf: config), user)
        XCTAssertFalse(storage.exists(home.appendingPathComponent("pacer-kimi")))
    }

    func testForeignMCPEntryAndSymlinkedInstructionsArePreserved() async throws {
        let home = try home(), other = try self.home()
        let foreign = Data(#"{"mcpServers":{"pacer_progress":{"type":"stdio","command":"mine","args":[]}}}"#.utf8)
        let mcp = home.appendingPathComponent("mcp.json")
        try foreign.write(to: mcp)
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        func attempt() async -> LocalHarnessProgressSetup.State? {
            let ticket = queue.request(target(home, module: true, ring: true), force: true)!
            return await KimiSetup.sync(ticket, storage: { MacProgressPluginStorage(profile: $0) })
        }
        let conflict = await attempt()
        XCTAssertEqual(conflict?.setup, .conflict)
        XCTAssertEqual(try Data(contentsOf: mcp), foreign)
        try FileManager.default.removeItem(at: mcp)
        let userFile = other.appendingPathComponent("notes")
        try Data("untouched".utf8).write(to: userFile)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("AGENTS.md"), withDestinationURL: userFile)
        let unsafe = await attempt()
        XCTAssertEqual(unsafe?.setup, .conflict)
        XCTAssertEqual(try Data(contentsOf: userFile), Data("untouched".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mcp.path))
    }

    func testUninstallPreservesOtherCommandsAndTheirReceipts() async throws {
        let home = try home(), storage = MacProgressPluginStorage(profile: home)
        let exe = "/fixture/Pacer", otherExe = "/other/Pacer"
        let command = KimiSetup.posixCommand(executable: exe, home: home)
        let other = KimiSetup.posixCommand(executable: otherExe, home: home)
        let config = home.appendingPathComponent("config.toml"), agents = home.appendingPathComponent("AGENTS.md")
        let folder = home.appendingPathComponent("pacer-kimi"), marker = folder.appendingPathComponent("command")
        let mcp = home.appendingPathComponent("mcp.json")
        let literal = String(decoding: try JSONEncoder().encode(other), as: UTF8.self)
            .replacingOccurrences(of: "\\/", with: "/")
        let original = Data("""
            # User configuration
            [[hooks]]
            event = 'PermissionResult'
            command = \(literal)

            [workspace]
            note = '''
            [[hooks]]
            # Part of the string
            '''

            """.utf8)
        try original.write(to: config)
        try Data("Workspace notes\n".utf8).write(to: agents)
        try Data(#"{"mcpServers":{"fixture":{"command":"fixture"}}}"#.utf8).write(to: mcp)
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        let ticket = try XCTUnwrap(queue.request(target(home, module: true, ring: true, executable: exe)))
        let state = await KimiSetup.sync(ticket, storage: { MacProgressPluginStorage(profile: $0) })
        XCTAssertEqual(state?.setup, .configured)
        try JSONEncoder().encode([command, other]).write(to: marker)
        KimiSetup.receive(Data(#"{"hook_event_name":"PermissionRequest","agent_id":"main","session_id":"s","turn_id":0,"tool_call_id":"t"}"#.utf8),
                          home: home, storage: storage)
        let receipt = try XCTUnwrap(storage.names(in: folder).first { $0.hasSuffix(".json") })
        func uninstall(_ path: String, checkOnly: Bool) throws {
            try KimiSetup.uninstall(home: home, executable: path, hookCommand: KimiSetup.posixCommand(executable: path, home: home),
                                    storage: storage, checkOnly: checkOnly)
        }
        let files = [config, agents, mcp, marker, folder.appendingPathComponent(receipt), LocalHarnessProgressSetup.flag(home)]
        let before = try files.map(storage.read)
        try uninstall(exe, checkOnly: true)
        XCTAssertEqual(try files.map(storage.read), before)
        try uninstall(exe, checkOnly: false)
        XCTAssertEqual(try storage.read(config), original)
        XCTAssertEqual(try storage.read(agents), Data("Workspace notes\n".utf8))
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: storage.read(marker)), [other])
        XCTAssertEqual(try storage.names(in: folder), ["command", receipt])
        let servers = try XCTUnwrap((JSONSerialization.jsonObject(with: storage.read(mcp)) as? [String: Any])?["mcpServers"] as? [String: Any])
        XCTAssertEqual(Set(servers.keys), ["fixture"])
        XCTAssertFalse(storage.exists(home.appendingPathComponent("pacer-progress")))
        try uninstall(otherExe, checkOnly: false)
        XCTAssertFalse(storage.exists(folder))
        try uninstall(otherExe, checkOnly: false)
    }

    func testBlockedUninstallLeavesEveryFileUntouched() async throws {
        let home = try home(), storage = MacProgressPluginStorage(profile: home)
        let exe = "/fixture/Pacer", command = KimiSetup.posixCommand(executable: exe, home: home)
        let config = home.appendingPathComponent("config.toml"), rule = home.appendingPathComponent("AGENTS.md")
        let marker = home.appendingPathComponent("pacer-kimi/command"), mcp = home.appendingPathComponent("mcp.json")
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        let ticket = try XCTUnwrap(queue.request(target(home, module: true, ring: true, executable: exe)))
        let state = await KimiSetup.sync(ticket, storage: { MacProgressPluginStorage(profile: $0) })
        XCTAssertEqual(state?.setup, .configured)
        let valid = try storage.read(config)
        let cases: [(URL, Data)] = [
            (config, valid + Data("[broken".utf8)),
            (config, valid + Data("timeout = 3\n".utf8)),
            (config, valid + Data("[hooks.options]\ntimeout = 3\n".utf8)),
            (config, Data("[a]\nx = 1\n[a]\ny = 2\n".utf8)),
            (config, Data("x = { a = 1, a = 2 }\n".utf8)),
            (config, Data("created = 2025-02-29T12:30:00Z\n".utf8)),
            (marker, Data("[]".utf8)), (mcp, Data("{".utf8))
        ]
        let files = [config, rule, marker, mcp, LocalHarnessProgressSetup.flag(home), LocalHarnessProgressSetup.addedMarker(home)]
        for (file, invalid) in cases {
            let original = try storage.read(file)
            try invalid.write(to: file)
            let before = try files.map(storage.read)
            for check in [true, false] {
                XCTAssertThrowsError(try KimiSetup.uninstall(home: home, executable: exe, hookCommand: command, storage: storage, checkOnly: check))
                XCTAssertEqual(try files.map(storage.read), before)
            }
            try original.write(to: file)
        }
    }

    func testValidTOMLFormsPassInstallAndUninstall() async throws {
        // Valid TOML 1.0 forms a user's configuration may contain. Neither
        // installing nor uninstalling the hooks may reject or rewrite them.
        let toml = #"""
            # Kimi settings
            default_model = "kimi-for-coding"
            literal_path = '/Users/fixture/Kimi\notes'
            quoted."dotted.key" = 'value'
            site."google.com".enabled = true
            notes = """
            Line one with "quotes"
            [[hooks]]
            event = "PermissionRequest"
            """
            raw = '''
            C:\raw\path
            '''
            escaped = "tab\tunicode\u00E9"
            when = 1979-05-27T07:32:00-08:00
            utc = 1979-05-27T07:32:00.999Z
            local = 1979-05-27 07:32:00
            day = 1979-05-27
            clock = 07:32:00.25
            numbers = [1, +2, -3, 1_000, 0x1F, 0o17, 0b101, 2.5, 6.02e23, inf, -inf, nan]
            nested = [
              [1, 2], # a comment inside an array
              ["a", 'b'],
              { name = "x", point = { x = 1, y = 2 }, dotted.key = true },
            ]
            empty_inline = {}
            empty_array = []

            [server]
            host = "127.0.0.1"
            options.timeout = 3

            [server.limits]
            max = 10

            [[providers]]
            name = "one"
            [providers.auth]
            type = "key"

            [[providers]]
            name = "two"
            [providers.auth]
            type = "token"

            [fruit]
            apple.color = "red"
            apple.taste.sweet = true

            [fruit.apple.texture]
            smooth = true

            [a.b.c]
            [a]
            d = 1

            """#
        let home = try home(), storage = MacProgressPluginStorage(profile: home)
        let exe = "/fixture/Pacer", command = KimiSetup.posixCommand(executable: exe, home: home)
        let config = home.appendingPathComponent("config.toml"), original = Data(toml.utf8)
        try original.write(to: config)
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        let ticket = try XCTUnwrap(queue.request(target(home, module: true, ring: true, executable: exe)))
        let state = await KimiSetup.sync(ticket, storage: { MacProgressPluginStorage(profile: $0) })
        XCTAssertEqual(state?.setup, .configured)
        let installed = try storage.read(config)
        XCTAssertTrue(installed.starts(with: original))
        XCTAssertTrue(String(decoding: installed, as: UTF8.self).contains(KimiSetup.argument))
        try KimiSetup.uninstall(home: home, executable: exe, hookCommand: command, storage: storage, checkOnly: true)
        XCTAssertEqual(try storage.read(config), installed)
        try KimiSetup.uninstall(home: home, executable: exe, hookCommand: command, storage: storage, checkOnly: false)
        XCTAssertEqual(try storage.read(config), original)
    }

    func testChangedRuleIsKeptAndReportedWhileHooksAndServerAreRemoved() async throws {
        for changed in ["\n<!-- Codex Pacer progress -->\nChanged\n<!-- /Codex Pacer progress -->\n", "<!-- /Codex Pacer progress -->\n"] {
            let home = try home(), storage = MacProgressPluginStorage(profile: home)
            let exe = "/fixture/Pacer", command = KimiSetup.posixCommand(executable: exe, home: home)
            let config = home.appendingPathComponent("config.toml"), rule = home.appendingPathComponent("AGENTS.md")
            let mcp = home.appendingPathComponent("mcp.json")
            var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
            let ticket = try XCTUnwrap(queue.request(target(home, module: true, ring: true, executable: exe)))
            let state = await KimiSetup.sync(ticket, storage: { MacProgressPluginStorage(profile: $0) })
            XCTAssertEqual(state?.setup, .configured)
            let edited = try storage.read(rule) + Data(changed.utf8)
            try edited.write(to: rule)
            let files = [config, rule, mcp, LocalHarnessProgressSetup.flag(home)]
            let before = try files.map(storage.read)
            XCTAssertThrowsError(try KimiSetup.uninstall(home: home, executable: exe, hookCommand: command, storage: storage, checkOnly: true))
            XCTAssertEqual(try files.map(storage.read), before)
            // The real run keeps the edited rule but must not leave hooks that run a deleted Pacer.
            XCTAssertThrowsError(try KimiSetup.uninstall(home: home, executable: exe, hookCommand: command, storage: storage, checkOnly: false))
            XCTAssertEqual(try storage.read(rule), edited)
            let hooks = (try? storage.read(config)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            XCTAssertFalse(hooks.contains(KimiSetup.argument))
            let servers = (try? JSONSerialization.jsonObject(with: storage.read(mcp)) as? [String: Any])?["mcpServers"] as? [String: Any]
            XCTAssertNil(servers?["pacer_progress"])
            XCTAssertFalse(storage.exists(home.appendingPathComponent("pacer-kimi")))
        }
    }

    func testOtherInstallationKeepsItsRunningReporterAndAnOrphanedEntryCanBeRemoved() async throws {
        let home = try home(), storage = MacProgressPluginStorage(profile: home)
        let exe = "/fixture/Pacer", otherExe = "/elsewhere/Pacer"
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        let ticket = try XCTUnwrap(queue.request(target(home, module: true, ring: true, executable: exe)))
        let state = await KimiSetup.sync(ticket, storage: { MacProgressPluginStorage(profile: $0) })
        XCTAssertEqual(state?.setup, .configured)
        let mcp = home.appendingPathComponent("mcp.json")
        let files = [mcp, home.appendingPathComponent("config.toml"), home.appendingPathComponent("AGENTS.md"),
                     home.appendingPathComponent("pacer-kimi/command"), LocalHarnessProgressSetup.flag(home)]
        let before = try files.map(storage.read)
        try KimiSetup.uninstall(home: home, executable: otherExe, hookCommand: KimiSetup.posixCommand(executable: otherExe, home: home),
                                storage: storage, checkOnly: false)
        XCTAssertEqual(try files.map(storage.read), before)
        try FileManager.default.removeItem(at: LocalHarnessProgressSetup.flag(home).deletingLastPathComponent())
        try KimiSetup.uninstall(home: home, executable: exe, hookCommand: KimiSetup.posixCommand(executable: exe, home: home),
                                storage: storage, checkOnly: false)
        let servers = try XCTUnwrap((JSONSerialization.jsonObject(with: storage.read(mcp)) as? [String: Any])?["mcpServers"] as? [String: Any])
        XCTAssertTrue(servers.isEmpty)
        XCTAssertFalse(storage.exists(home.appendingPathComponent("AGENTS.md")))
    }
}
