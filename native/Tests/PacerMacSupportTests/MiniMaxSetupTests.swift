import Foundation
import XCTest
@testable import PacerCore
@testable import PacerMacSupport

final class MiniMaxSetupTests: XCTestCase {
    func testDetectionUsesEitherDesktopSupportDirectoryAndPortableCLI() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let noApps = Dictionary(uniqueKeysWithValues: AgentProvider.allCases.map { ($0, [URL]()) })
        func detect() -> Bool {
            ProviderInstallationDetection.detect(userHome: root, environment: [:], applicationURLs: noApps,
                                                  systemBinDirectories: []).isInstalled(.miniMax)
        }
        XCTAssertFalse(detect())
        for name in ["MiniMax Agent", "MiniMax"] {
            let folder = root.appendingPathComponent("Library/Application Support/" + name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            XCTAssertTrue(detect())
            try FileManager.default.removeItem(at: folder)
        }
        let cmd = root.appendingPathComponent(".minimax-code/bin/mcode")
        try FileManager.default.createDirectory(at: cmd.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: cmd)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cmd.path)
        XCTAssertTrue(detect())
    }

    func testInstallUpgradeRemovePreserveExistingConfigRulesAndPluginsByteForByte() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let plugin = home.appendingPathComponent("plugins/user-plugin/plugin.json")
        try FileManager.default.createDirectory(at: plugin.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appendingPathComponent("mcp.json"), instructions = home.appendingPathComponent("AGENTS.md")
        let original = Data("{\r\n  \"mcpServers\": { \"other\":{\"command\":\"/some/other\"} },\r\n  \"custom\" : 9\r\n}\r\n".utf8)
        let rules = Data("User guidance\r\n".utf8), hooks = Data(#"{"hooks":{"PermissionRequest":[{"hooks":[{"type":"command","command":"user-hook"}]}]}}"#.utf8)
        try original.write(to: config); try rules.write(to: instructions); try hooks.write(to: plugin)
        func run(_ on: Bool, _ path: String) -> LocalHarnessProgressSetup.State? {
            MiniMaxSetup.apply(.init(home: home, configFile: "mcp.json", reporter: path, enabled: on), storage: MacProgressPluginStorage(profile: home))
        }
        XCTAssertEqual(run(true,"/test/one")?.setup, .configured)
        let installed = try Data(contentsOf: config)
        XCTAssertEqual(run(true,"/test/one")?.setup, .configured)
        XCTAssertEqual(try Data(contentsOf: config), installed)
        XCTAssertEqual(run(true,"/test/two")?.setup, .configured)
        let entry = try XCTUnwrap(try JSONFieldView.document(Data(contentsOf: config)).fields()["mcpServers"]?.fields()["pacer_progress"]?.fields())
        XCTAssertEqual(entry["command"]?.string(), "/test/two")
        XCTAssertTrue(try String(contentsOf: instructions, encoding: .utf8).contains(MiniMaxSetup.rule))
        XCTAssertNil(run(false,"/test/two"))
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertEqual(try Data(contentsOf: instructions), rules)
        XCTAssertEqual(try Data(contentsOf: plugin), hooks)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("pacer-progress").path))
    }

    func testFreshInstallAndHomeSwitchRemoveOnlyTheCreatedFiles() async throws {
        // Foundation can normalize an existing /private/tmp root and a new child differently.
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        let existing = b.appendingPathComponent("pacer-progress")
        for dir in [a, existing] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        func sync(_ home: URL, enabled: Bool) async throws -> LocalHarnessProgressSetup.State? {
            let target = LocalHarnessProgressSetup.Target(home: home, configFile: "mcp.json", reporter: "/fixture", enabled: enabled)
            let ticket = try XCTUnwrap(queue.request(target))
            let result = await MiniMaxSetup.sync(ticket, storage: { MacProgressPluginStorage(profile: $0) })
            XCTAssertTrue(queue.finish(ticket))
            return result
        }
        let first = try await sync(a, enabled: true)
        XCTAssertEqual(first?.setup, .configured)
        let second = try await sync(b, enabled: true)
        XCTAssertEqual(second?.setup, .configured)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: a.path), [])
        let removed = try await sync(b, enabled: false)
        XCTAssertNil(removed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: b.path), ["pacer-progress"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: existing.path), [])
    }

    func testDoesNotReplaceUnownedServerAndDoesNotFollowInstructionLinks() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let target = LocalHarnessProgressSetup.Target(home: home, configFile: "mcp.json", reporter: "/fixture", enabled: true)
        let file = home.appendingPathComponent("mcp.json")
        let foreign = Data(#"{"mcpServers":{"pacer_progress":{"command":"mine"}}}"#.utf8)
        try foreign.write(to: file)
        let storage = MacProgressPluginStorage(profile: home)
        XCTAssertEqual(MiniMaxSetup.apply(target, storage: storage)?.setup, .conflict)
        XCTAssertEqual(try Data(contentsOf: file), foreign)
        try FileManager.default.removeItem(at: file)
        let other = home.appendingPathComponent("other")
        try foreign.write(to: other)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("AGENTS.md"), withDestinationURL: other)
        XCTAssertEqual(MiniMaxSetup.apply(target, storage: storage)?.setup, .conflict)
        XCTAssertEqual(try Data(contentsOf: other), foreign)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
