import Foundation
import XCTest
@testable import PacerCore
import PacerMacSupport

final class ZCodeSetupTests: XCTestCase {
    func testInstallUpdateAndRemovalKeepOriginalBytesAndUserHooks() throws {
        for prior in [nil, false, true] as [Bool?] {
            let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let cli = home.appendingPathComponent("cli"), config = cli.appendingPathComponent("config.json")
            try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: home) }
            let original = Data(("""
                {
                  "other" : [1,  2],
                  "hooks": {\(prior.map { "\"enabled\" : \($0)," } ?? "")
                    "events": {"PermissionRequest": [ { "hooks": [{"type":"command","command":"echo user"}] } ]}
                  },
                  "mcp" : {"servers" : { "existing" : {"command":"mine"} }}
                }
                """ + "\r\n").utf8)
            try original.write(to: config)
            let rules = home.appendingPathComponent("AGENTS.md"), userRule = Data("My instructions.\r\n".utf8)
            try userRule.write(to: rules)
            func apply(module: Bool, ring: Bool, path: String = "/fixture/Pacer") -> LocalHarnessProgressSetup.State? {
                let target = LocalHarnessProgressSetup.Target(home: home, configFile: "cli/config.json", reporter: path, enabled: ring)
                return ZCodeSetup.apply(target, hooks: .init(enabled: module, command: ZCodeSetup.posixCommand(executable: path, home: home)),
                                        storage: MacProgressPluginStorage(profile: home))
            }
            XCTAssertEqual(apply(module: true, ring: true)?.setup, .configured)
            let installed = try Data(contentsOf: config)
            XCTAssertEqual(apply(module: true, ring: true)?.setup, .configured)
            XCTAssertEqual(try Data(contentsOf: config), installed)
            let json = ZCodeConfig(data: installed)
            XCTAssertEqual(try json.value(["hooks","enabled"])?.boolean(), true)
            XCTAssertEqual(try json.value(["hooks","events","PermissionRequest"])?.elements().count, 2)
            let post = try XCTUnwrap(json.value(["hooks","events","PostToolUse"])?.elements().first)
            XCTAssertEqual(try post.fields()["hooks"]?.elements().first?.fields()["async"]?.boolean(), true)
            XCTAssertNil(try json.value(["hooks","events","Stop"]))
            XCTAssertNotNil(try json.value(["mcp","servers","pacer_progress"]))
            XCTAssertNil(apply(module: true, ring: false))
            XCTAssertEqual(try Data(contentsOf: rules), userRule)
            XCTAssertEqual(apply(module: true, ring: true, path: "/fixture/Moved Pacer")?.setup, .configured)
            XCTAssertNil(apply(module: false, ring: false, path: "/fixture/Moved Pacer"))
            XCTAssertEqual(try Data(contentsOf: config), original)
            XCTAssertEqual(try Data(contentsOf: rules), userRule)
            XCTAssertFalse(FileManager.default.fileExists(atPath: ZCodeSetup.directory(home).path))
        }
    }

    func testFreshHomeAndConflictingMCPEntry() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let storage = MacProgressPluginStorage(profile: home)
        func apply(_ enabled: Bool) -> LocalHarnessProgressSetup.State? {
            let target = LocalHarnessProgressSetup.Target(home: home, configFile: "cli/config.json", reporter: "/fixture/pacer", enabled: enabled)
            return ZCodeSetup.apply(target, hooks: .init(enabled: enabled, command: "pacer --zcode-hook"), storage: storage)
        }
        XCTAssertEqual(apply(true)?.setup, .configured)
        XCTAssertNil(apply(false))
        let config = home.appendingPathComponent("cli/config.json")
        XCTAssertFalse(storage.exists(config)); XCTAssertFalse(storage.exists(home.appendingPathComponent("AGENTS.md")))
        let foreign = Data(#"{"mcp":{"servers":{"pacer_progress":{"command":"user"}}}}"#.utf8)
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try foreign.write(to: config)
        XCTAssertEqual(apply(true)?.setup, .conflict)
        XCTAssertEqual(try Data(contentsOf: config), foreign)
    }
}
