import Foundation
import WindowsInstallerSupport
import XCTest
@testable import PacerCore
@testable import PacerEngineSupport

final class WindowsMiniMaxTests: XCTestCase {
    func testHomePrecedenceAndInstalledApplicationNavigation() throws {
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let primary = profile.appendingPathComponent("primary"), legacy = profile.appendingPathComponent("legacy")
        let selected = profile.appendingPathComponent("selected")
        let definition = MiniMaxHarness.definition
        var env = ["Mavis_Data_DIR": WindowsCodexExecutableDiscovery.path(legacy)]
        func resolved() -> String {
            WindowsHarnessApplication.inheritedHome(definition, environment: env, userHome: profile).path
        }
        XCTAssertEqual(resolved(), legacy.path)
        env["miNiMaX_daTa_dIr"] = WindowsCodexExecutableDiscovery.path(primary)
        XCTAssertEqual(resolved(), primary.path)
        let homes = WindowsLocalHarnessProgressCleanup.hookHomes(.miniMax, profile: profile, environment: env, configured: selected,
                                                                 recorded: [], fixtureRoot: "")
        XCTAssertEqual(homes.map(\.path), [definition.defaultHome(userHome: profile), primary, selected].map(\.path))
        env = [:]
        XCTAssertEqual(resolved(), profile.appendingPathComponent(".minimax").path)
        let app = try XCTUnwrap(WindowsHarnessApplication.forProvider(.miniMax))
        XCTAssertEqual([app.publisher] + app.additionalPublishers, ["NANONOBLE PTE. LTD.", "上海稀宇科技有限公司"])
        XCTAssertEqual(app.scheme, "minimax")
        let plan = app.navigation(UUID().uuidString, "fixture", selected)
        XCTAssertEqual(plan.kind, "application"); XCTAssertNil(plan.url); XCTAssertNil(plan.webURL); XCTAssertNil(plan.workspace)
    }

    func testSignatureCheckAcceptsEitherMiniMaxLeaf() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("MiniMax Code.exe")
        try Data().write(to: image)
        let app = try XCTUnwrap(WindowsHarnessApplication.forProvider(.miniMax))
        for (signer, accepted) in [("NANONOBLE PTE. LTD.", true), ("上海稀宇科技有限公司", true), ("MiniMax", false)] {
            let cache = WindowsPublisherSignatureCache(publisher: app.publisher, additionalPublishers: app.additionalPublishers,
                signedBy: { url, publisher in url == image && signer == publisher })
            XCTAssertEqual(cache.accepts(image), accepted)
        }
    }

    func testProgressSetupAndInstallerLeaveOtherServersAndRulesAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MiniMax 项目 " + UUID().uuidString)
        let home = MiniMaxHarness.definition.defaultHome(userHome: root)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = WindowsProgressPluginStorage(profile: home, requiresOwnedRoot: true)
        let app = try XCTUnwrap(WindowsHarnessApplication.forProvider(.miniMax))
        let executable = #"C:\Tools 项目\Pacer Engine.exe"#
        let config = home.appendingPathComponent("mcp.json"), agents = home.appendingPathComponent("AGENTS.md")
        let original = Data(#"{"mcpServers":{"user":{"command":"example"}}}"#.utf8), rules = Data("User instructions\r\n".utf8)
        let flag = LocalHarnessProgressSetup.flag(home), reported = LocalHarnessProgressSetup.reportedMarker(home)
        let marker = flag.deletingLastPathComponent().appendingPathComponent("minimax-installation.json")
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        func sync(_ on: Bool, reporter: String) async throws {
            let target = LocalHarnessProgressSetup.Target(home: home, configFile: "mcp.json", reporter: reporter, enabled: on)
            let ticket = try XCTUnwrap(queue.request(target, force: true))
            let result = await app.sync(ticket)
            XCTAssertEqual(result?.setup, on ? .configured : nil)
            XCTAssertTrue(queue.finish(ticket))
        }
        func uninstall(_ reporter: String, check: Bool = false) throws {
            try WindowsLocalHarnessProgressCleanup.unregister(executable: reporter,
                runtimeRoot: root.appendingPathComponent(WindowsCodexProgressPaths.directoryName).path, fixtureRoot: root.path, checkOnly: check)
        }
        try await sync(true, reporter: executable)
        let entry = try XCTUnwrap(MiniMaxConfig(data: storage.read(config)).value(["mcpServers", "pacer_progress"])?.fields())
        XCTAssertEqual(entry["command"]?.string(), executable)
        XCTAssertEqual(try entry["args"]?.elements().map { $0.string(limit: 65536) },
                       [TaskProgressReporter.localHarnessArgument, LocalHarnessProgressSetup.managedArgument, flag.path])
        XCTAssertTrue(try String(contentsOf: agents, encoding: .utf8).contains(MiniMaxSetup.rule))
        try await sync(false, reporter: executable)
        XCTAssertEqual(try storage.names(in: home), [])

        try original.write(to: config); try rules.write(to: agents)
        try await sync(true, reporter: executable)
        let other = #"D:\Other\PacerEngine.exe"#
        try await sync(true, reporter: other)
        XCTAssertTrue(LocalHarnessProgressSetup.markReported(home, storage: storage))
        let files = [config, agents, flag, reported, marker], before = try files.map(storage.read)
        try uninstall(executable, check: true)
        XCTAssertEqual(try files.map(storage.read), before)
        try Data("{".utf8).write(to: config)
        for check in [true, false] {
            XCTAssertThrowsError(try uninstall(executable, check: check)) {
                XCTAssertEqual(($0 as? WindowsLocalHarnessProgressCleanup.Failure)?.exitCode, 256)
            }
            XCTAssertEqual(try files.dropFirst().map(storage.read), Array(before.dropFirst()))
        }
        try before[0].write(to: config)
        try uninstall(executable)
        XCTAssertEqual(try files.dropLast().map(storage.read), Array(before.dropLast()))
        try uninstall(other)
        XCTAssertEqual(try storage.read(config), original); XCTAssertEqual(try storage.read(agents), rules)
        XCTAssertEqual(try storage.names(in: home), ["mcp.json", "AGENTS.md"])
        try storage.remove(config); try storage.remove(agents)
        try await sync(true, reporter: executable)
        try uninstall(executable)
        XCTAssertEqual(try storage.names(in: home), [])
    }
}
