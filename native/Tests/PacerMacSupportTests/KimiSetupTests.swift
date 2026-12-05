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
}
