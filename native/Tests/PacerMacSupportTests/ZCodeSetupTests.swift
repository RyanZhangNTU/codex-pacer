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

    private struct Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let executable = "/Applications/Fixture Pacer"
        var storage: MacProgressPluginStorage { .init(profile: home) }
        var config: URL { home.appendingPathComponent("cli/config.json") }
        var rule: URL { home.appendingPathComponent("AGENTS.md") }
        func install(_ path: String) -> LocalHarnessProgressSetup.State? {
            let target = LocalHarnessProgressSetup.Target(home: home, configFile: "cli/config.json", reporter: path, enabled: true)
            return ZCodeSetup.apply(target, hooks: .init(enabled: true, command: ZCodeSetup.posixCommand(executable: path, home: home)), storage: storage)
        }
        func uninstall(_ path: String, checkOnly: Bool = false) throws {
            try ZCodeSetup.uninstall(home: home, executable: path, hookCommand: ZCodeSetup.posixCommand(executable: path, home: home),
                                     storage: storage, checkOnly: checkOnly)
        }
        func files() throws -> [String: Data] {
            var result: [String: Data] = [:]
            func walk(_ directory: URL) throws {
                for name in try storage.names(in: directory) {
                    let file = directory.appendingPathComponent(name)
                    if storage.isDirectory(file) { result[file.path + "/"] = Data(); try walk(file) }
                    else { result[file.path] = try storage.read(file) }
                }
            }
            try walk(home)
            return result
        }
    }

    func testUninstallRestoresEachPriorSwitchAndPreflightLeavesBytesAlone() throws {
        for prior in [nil, false, true] as [Bool?] {
            let f = Fixture()
            try FileManager.default.createDirectory(at: f.config.deletingLastPathComponent(), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: f.home) }
            let original = Data(("{\n  \"other\": [1, 2], \"hooks\": {" + (prior.map { "\"enabled\":\($0)" } ?? "") + "}\n}\r\n").utf8)
            try original.write(to: f.config)
            XCTAssertEqual(f.install(f.executable)?.setup, .configured)
            let installed = try f.files()
            try f.uninstall(f.executable, checkOnly: true)
            XCTAssertEqual(try f.files(), installed)
            try f.uninstall(f.executable)
            XCTAssertEqual(try f.files(), [f.config.deletingLastPathComponent().path + "/": Data(), f.config.path: original])
            try f.uninstall(f.executable)
        }
    }

    func testInvalidJSONAndModifiedHookOrServerBlockAllEdits() throws {
        let f = Fixture()
        try FileManager.default.createDirectory(at: f.home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: f.home) }
        XCTAssertEqual(f.install(f.executable)?.setup, .configured)
        let installed = try f.storage.read(f.config)
        var badHook = ZCodeConfig(data: installed), badServer = ZCodeConfig(data: installed)
        let command = ZCodeSetup.posixCommand(executable: f.executable, home: f.home)
        try badHook.set(["hooks","events","PermissionRequest"], to: [["hooks":[["type":"command","async":false,"command":command]]]])
        try badServer.set(["mcp","servers","pacer_progress","args"], to: ["changed"])
        for changed in [Data("{".utf8), badHook.data, badServer.data] {
            try changed.write(to: f.config)
            let before = try f.files()
            for check in [true, false] {
                XCTAssertThrowsError(try f.uninstall(f.executable, checkOnly: check))
                XCTAssertEqual(try f.files(), before)
            }
        }
    }

    func testUninstallKeepsTheOtherRecordedInstallationAndItsLiveFlag() throws {
        let f = Fixture(), other = "/Applications/Another Pacer"
        try FileManager.default.createDirectory(at: f.home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: f.home) }
        XCTAssertEqual(f.install(f.executable)?.setup, .configured)
        XCTAssertEqual(f.install(other)?.setup, .configured)
        let config = try f.storage.read(f.config), rule = try f.storage.read(f.rule)
        try f.uninstall(f.executable)
        XCTAssertEqual(try f.storage.read(f.config), config)
        XCTAssertEqual(try f.storage.read(f.rule), rule)
        XCTAssertEqual(try f.storage.read(LocalHarnessProgressSetup.flag(f.home)), LocalHarnessProgressSetup.on)
        try f.uninstall(other)
        XCTAssertTrue(try f.files().isEmpty)
    }

    func testEditedRuleSurvivesWhileExecutableEntriesAndReceiptsAreRetired() throws {
        let f = Fixture()
        try FileManager.default.createDirectory(at: f.home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: f.home) }
        XCTAssertEqual(f.install(f.executable)?.setup, .configured)
        let edited = Data("User notes\n<!-- Codex Pacer progress -->\nChanged\n<!-- /Codex Pacer progress -->\n".utf8)
        try edited.write(to: f.rule)
        var input: Data? = Data(#"{"hook_event_name":"PermissionRequest","session_id":"fixture","turnId":"turn","timestamp":"2026-01-02T03:04:05Z"}"#.utf8)
        ZCodeSetup.receive(home: f.home, storage: f.storage) { defer { input = nil }; return input }
        let before = try f.files()
        XCTAssertTrue(before.keys.contains(where: { $0.hasSuffix("/permission.json") }))
        for check in [true, false] {
            XCTAssertThrowsError(try f.uninstall(f.executable, checkOnly: check)) {
                XCTAssertEqual($0 as? ClaudeHookInstaller.Failure, .changedSettings)
            }
            XCTAssertEqual(try f.files(), check ? before : [f.rule.path: edited])
        }
    }
}
