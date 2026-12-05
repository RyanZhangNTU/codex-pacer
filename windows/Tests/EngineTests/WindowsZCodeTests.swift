import Foundation
import FoundationNetworking
import WinSDK
import WindowsInstallerSupport
import XCTest
@testable import PacerCore
@testable import PacerEngineSupport

final class WindowsZCodeTests: XCTestCase {
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Pacer's 示例 & (test) " + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testCmdCommandAndWorkspacePlans() throws {
        let exe = #"C:\Pacer's 工具\Engine.exe"#, profile = #"D:\Example A^&|<>()"#
        XCTAssertEqual(WindowsZCode.command(arguments: [exe, ZCodeSetup.argument, profile]),
                       #""C:\Pacer's 工具\Engine.exe" "--zcode-hook" "D:\Example A^&|<>()""#)
        XCTAssertEqual(WindowsZCode.command(arguments: [#"C:\"#]), #""C:\\""#)
        for invalid in ["%PATH%", "!PATH!", "\u{2028}", "\"", "\r", "\n", "\0", "\t", "\u{7f}", "${ZCODE_PROJECT_DIR}", "${CLAUDE_SESSION_ID}"] {
            XCTAssertNil(WindowsZCode.command(arguments: [exe + invalid, ZCodeSetup.argument, profile]))
            XCTAssertNil(WindowsZCode.command(arguments: [exe, ZCodeSetup.argument, profile + invalid]))
        }
        let context = UUID().uuidString
        let url = try XCTUnwrap(ZCodeHarness.destination(workspace: #"C:\Example + 资料"#))
        let plan = WindowsZCode.navigation(context: context, destination: url)
        XCTAssertEqual(plan.url, url.absoluteString); XCTAssertEqual(plan.provider, "zcode")
        let app = WindowsZCode.navigation(context: context, destination: ZCodeHarness.destination(workspace: "relative"))
        XCTAssertEqual(app.kind, "application"); XCTAssertNil(app.url)
        XCTAssertEqual(WindowsZCode.databaseOverride(["zcode_session_db": "one", "ZCODE_SESSION_DB_PATH": "two"]), "")
        XCTAssertEqual(WindowsZCode.databaseOverride(["zcode_session_db_path": profile]), profile)
    }

    func testConfiguredCommandReceivesAsyncHookAndUninstallerRestoresProfile() async throws {
        let root = try root(), home = root.appendingPathComponent(".zcode", isDirectory: true)
        let config = home.appendingPathComponent("cli/config.json"), agents = home.appendingPathComponent("AGENTS.md")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data(#"{"hooks":{"enabled":false},"mcp":{"servers":{"fixture":{"command":"other"}}}}"#.utf8)
        try original.write(to: config)
        let engine = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("PacerEngine.exe")
        let executable = WindowsCodexExecutableDiscovery.path(engine)
        let command = try XCTUnwrap(WindowsZCode.hookCommand(executable: executable, home: home))
        let flag = LocalHarnessProgressSetup.flag(home), receipt = home.appendingPathComponent("pacer-zcode/permission.json")
        let storage = WindowsProgressPluginStorage(profile: home, requiresOwnedRoot: true)
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        func sync(_ module: Bool, _ ring: Bool) async throws {
            var target = LocalHarnessProgressSetup.Target(home: home, configFile: "cli/config.json", reporter: executable, enabled: ring)
            target.zcodeHooks = .init(enabled: module, command: command)
            let ticket = try XCTUnwrap(queue.request(target))
            let result = await ZCodeSetup.sync(ticket, storage: { WindowsProgressPluginStorage(profile: $0, requiresOwnedRoot: true) })
            XCTAssertEqual(result?.setup, ring ? .configured : nil)
        }
        func cleanup(_ checkOnly: Bool) throws {
            try WindowsLocalHarnessProgressCleanup.unregister(executable: executable,
                runtimeRoot: root.appendingPathComponent(WindowsCodexProgressPaths.directoryName).path, fixtureRoot: root.path, checkOnly: checkOnly)
        }
        try await sync(true, true)
        let installed = try storage.read(config)
        let json = ZCodeConfig(data: installed)
        XCTAssertEqual(try json.value(["hooks","enabled"])?.boolean(), true)
        for event in ["PermissionRequest", "PostToolUse"] {
            let hook = try XCTUnwrap(json.value(["hooks","events",event])?.elements().first?.fields()["hooks"]?.elements().first)
            XCTAssertEqual(try hook.fields()["command"]?.string(limit: 65536), command)
            XCTAssertEqual(try hook.fields()["async"]?.boolean(), true)
        }
        let server = try XCTUnwrap(json.value(["mcp","servers","pacer_progress"])?.fields())
        XCTAssertEqual(server["command"]?.string(limit: 65536), executable)
        XCTAssertEqual(try server["args"]?.elements().compactMap { $0.string(limit: 65536) },
                       ["--task-progress-mcp", "--pacer-progress-flag", flag.path])
        XCTAssertTrue(storage.exists(agents))
        // Supply the exact command line Node passes to CreateProcess. Python's string
        // form preserves cmd's outer quotes instead of reserializing them as CRT argv.
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["PACER_TEST_PYTHON"])
        func invoke(_ line: String) throws {
            let input = Pipe(), output = Pipe(), errors = Pipe(), process = Process()
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = ["-I", "-c", #"import os,subprocess,sys; sys.exit(subprocess.call('"'+os.environ['ComSpec']+'" /d /s /c "'+sys.argv[1]+'"'))"#, line]
            process.standardInput = input; process.standardOutput = output; process.standardError = errors
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: Data(#"{"hook_event_name":"PermissionRequest","session_id":"fixture","turnId":"turn","timestamp":"2026-01-02T03:04:05Z"}"#.utf8))
            try input.fileHandleForWriting.close()
            TestWait.whileRunning(process)
            guard !process.isRunning else { process.terminate(); XCTFail("ZCode hook timed out"); return }
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertTrue(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
            XCTAssertTrue(errors.fileHandleForReading.readDataToEndOfFile().isEmpty)
        }
        try invoke(command + " extra"); XCTAssertFalse(storage.exists(receipt))
        try invoke(command); XCTAssertTrue(storage.exists(receipt))
        try await sync(true, false)
        XCTAssertTrue(try String(decoding: storage.read(config), as: UTF8.self).contains(ZCodeSetup.argument))
        XCTAssertFalse(storage.exists(flag)); XCTAssertFalse(storage.exists(agents))
        try await sync(false, false)
        XCTAssertEqual(try storage.read(config), original); XCTAssertFalse(storage.exists(receipt))
        try await sync(true, true)
        let marker = home.appendingPathComponent("pacer-zcode/installation.json")
        let files = [config, agents, marker, flag]
        let before = try files.map(storage.read)
        try cleanup(true)
        XCTAssertEqual(try files.map(storage.read), before)
        try Data("{".utf8).write(to: config)
        for checkOnly in [true, false] {
            XCTAssertThrowsError(try cleanup(checkOnly)) { XCTAssertEqual(($0 as? WindowsLocalHarnessProgressCleanup.Failure)?.exitCode, 64) }
            XCTAssertEqual(try files.dropFirst().map(storage.read), Array(before.dropFirst()))
        }
        try before[0].write(to: config)
        let otherExe = #"C:\Other Pacer\Engine.exe"#
        let otherCommand = try XCTUnwrap(WindowsZCode.hookCommand(executable: otherExe, home: home))
        var foreign = ZCodeConfig(data: before[0])
        try foreign.editHook(["hooks","events","PermissionRequest"], owned: [],
                             install: ["hooks":[["type":"command","async":true,"command":otherCommand]]])
        try foreign.set(["mcp","servers","pacer_progress","command"], to: otherExe)
        try foreign.data.write(to: config)
        try cleanup(false)
        let after = ZCodeConfig(data: try storage.read(config))
        XCTAssertEqual(try after.value(["mcp","servers","pacer_progress","command"])?.string(), otherExe)
        let hooks = try XCTUnwrap(after.value(["hooks","events","PermissionRequest"])?.elements())
        XCTAssertEqual(hooks.count, 1)
        XCTAssertEqual(try hooks.first?.fields()["hooks"]?.elements().first?.fields()["command"]?.string(limit: 65536), otherCommand)
        XCTAssertTrue(storage.exists(flag))
    }

    func testCleanupEnumeratesSelectedInheritedAndRecordedZCodeHomes() throws {
        let root = try root(), chosen = root.appendingPathComponent("chosen"), inherited = root.appendingPathComponent("inherited")
        let previous = root.appendingPathComponent("previous")
        try FileManager.default.createDirectory(at: previous.appendingPathComponent("pacer-zcode"), withIntermediateDirectories: true)
        func homes(_ fixture: String) -> [String] {
            WindowsLocalHarnessProgressCleanup.hookHomes(.zcode, profile: root, environment: ["zcode_config_dir": inherited.path],
                configured: chosen, recorded: [chosen, previous, root.appendingPathComponent("unrelated")], fixtureRoot: fixture).map(\.path)
        }
        XCTAssertEqual(homes(""), [root.appendingPathComponent(".zcode"), inherited, chosen, previous].map(\.standardizedFileURL.path))
        XCTAssertEqual(homes(chosen.path), [chosen.appendingPathComponent(".zcode").standardizedFileURL.path])
    }

    func testQuotaUsesOwnedFileOfficialOriginAndRechecksAccount() async throws {
        let user = try root(), home = ZCodeHarness.definition.defaultHome(userHome: user)
        let base = user.appendingPathComponent("alternate desktop"), v2 = base.appendingPathComponent(".zcode/v2")
        try FileManager.default.createDirectory(at: v2, withIntermediateDirectories: true)
        let file = v2.appendingPathComponent("provider_config.json")
        func fixture(_ key: String, origin: String = "https://api.z.ai") throws -> Data {
            try JSONSerialization.data(withJSONObject: ["schemaVersion":1,"config":["providerConfigRules":["providerRules":[
                ["providerId":"plan","enabled":true,"templateId":"zai-api","config":["access":["apiKey":key],"api":["baseUrl":origin]]]
            ]]]])
        }
        let first = try fixture("fixture.one"), replacement = try fixture("fixture.two")
        try first.write(to: file)
        let environment = ["zcode_data_base_dir": WindowsCodexExecutableDiscovery.path(base)]
        func read(_ status: Int, home selected: URL? = nil, rotate: Bool = false, expectRequest: Bool = true) async throws -> ZCodeQuota.Reading {
            let quota = WindowsZCodeQuota(userHome: user, environment: environment, get: { request in
                XCTAssertTrue(expectRequest, "An untrusted credential reached the transport")
                XCTAssertEqual(request.url?.absoluteString, "https://api.z.ai/api/monitor/usage/quota/limit")
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "fixture.one")
                if rotate { try replacement.write(to: file) }
                if status == 0 { throw URLError(.timedOut) }
                return (Data("fixture response".utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            })
            // ZCode's own configuration belongs to the user; the quota reader accepts no other owner.
            giveToUser(user)
            return try await quota.read(home: selected ?? home)
        }
        let good = try await read(200)
        XCTAssertNotNil(good.body)
        for status in [0, 302, 429, 502] {
            let transient = try await read(status)
            XCTAssertNil(transient.body); XCTAssertEqual(transient.scope, good.scope)
        }
        func rejects(_ operation: () async throws -> ZCodeQuota.Reading) async {
            do { _ = try await operation(); XCTFail("Expected authentication failure") }
            catch { XCTAssertEqual((error as? URLError)?.code, .userAuthenticationRequired) }
        }
        for status in [401, 403] { await rejects { try await read(status) } }
        await rejects { try await read(200, rotate: true) }
        let selected = user.appendingPathComponent("selected")
        await rejects { try await read(200, home: selected, expectRequest: false) }
        let selectedV2 = selected.appendingPathComponent("v2")
        try FileManager.default.createDirectory(at: selectedV2, withIntermediateDirectories: true)
        try first.write(to: selectedV2.appendingPathComponent("provider_config.json"))
        let chosen = try await read(200, home: selected)
        XCTAssertEqual(chosen.scope, good.scope); XCTAssertNotNil(chosen.body)
        try fixture("fixture.one", origin: "https://other.invalid").write(to: file)
        await rejects { try await read(200, expectRequest: false) }
        try first.write(to: file)
        let hardLink = v2.appendingPathComponent("another-link")
        XCTAssertTrue(CreateHardLinkW(WindowsFiles.wide(hardLink), WindowsFiles.wide(file), nil))
        await rejects { try await read(200, expectRequest: false) }
        try FileManager.default.removeItem(at: hardLink)
    }
}
