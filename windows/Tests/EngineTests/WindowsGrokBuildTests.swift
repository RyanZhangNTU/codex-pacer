import Foundation
import WinSDK
import WindowsInstallerSupport
import XCTest
@testable import PacerCore
@testable import PacerEngineSupport

final class WindowsGrokBuildTests: XCTestCase {
    private func root() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Pacer 项目 & " + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testPowerShellCommand() {
        let exe = #"C:\Tools $HOME\a`b;&()\引擎.exe"#, home = #"D:\工程 $x`y;&()"#
        XCTAssertEqual(WindowsGrokBuild.command(executable: exe, folder: home), "'\(exe)' --grok-build-hook '\(home)'")
        for rejected in ["'", "\u{2018}", "\u{2019}", "\u{201a}", "\u{201b}", "\0", "\r", "\n", "\t", "\u{7f}", "\u{85}", "\u{2028}"] {
            XCTAssertNil(WindowsGrokBuild.command(executable: exe + rejected, folder: home))
            XCTAssertNil(WindowsGrokBuild.command(executable: exe, folder: home + rejected))
        }
    }

    func testOffsetReaderRejectsPastEndAndReplacement() throws {
        let dir = try root(), file = dir.appendingPathComponent("transcript"), files = WindowsFileSystem()
        let data = Data("earlier\nsuffix\n".utf8)
        try data.write(to: file)
        XCTAssertEqual(try files.readRegularFile(file, from: 8, maximumBytes: 7), Data("suffix\n".utf8))
        XCTAssertEqual(try files.readRegularFile(file, from: 15, maximumBytes: 0), Data())
        XCTAssertThrowsError(try files.readRegularFile(file, from: 16, maximumBytes: 1))
        XCTAssertThrowsError(try files.readRegularFile(file, from: 8, maximumBytes: 6))
        let replacement = dir.appendingPathComponent("new")
        try data.write(to: replacement)
        XCTAssertThrowsError(try files.readRegularFile(file, from: 8, maximumBytes: 7, currentUserOnly: false) {
            let renamed = dir.appendingPathComponent("old")
            XCTAssertTrue(MoveFileExW(WindowsFiles.wide(file), WindowsFiles.wide(renamed), 0))
            XCTAssertTrue(MoveFileExW(WindowsFiles.wide(replacement), WindowsFiles.wide(file), 0))
        })
    }

    func testOffsetReaderRejectsReparsePoint() throws {
        let dir = try root(), file = dir.appendingPathComponent("target"), link = dir.appendingPathComponent("link")
        try Data("ab".utf8).write(to: file)
        guard CreateSymbolicLinkW(WindowsFiles.wide(link), WindowsFiles.wide(file), 2) != 0 else {
            if GetLastError() == ERROR_PRIVILEGE_NOT_HELD { throw XCTSkip("A file symlink requires Developer Mode or symlink privilege") }
            return XCTFail("Could not create the fixture symlink")
        }
        XCTAssertThrowsError(try WindowsFileSystem().readRegularFile(link, from: 1, maximumBytes: 1))
    }

    func testInstalledHookReceivesDesktopPayloadAndOpensLocalWorkspace() throws {
        let root = try root(), home = root.appendingPathComponent(".cursor", isDirectory: true)
        let workspace = root.appendingPathComponent("工程", isDirectory: true)
        let transcript = home.appendingPathComponent("projects/first/agent-transcripts/session.jsonl")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        for slug in ["first", "second"] {
            let file = home.appendingPathComponent("projects/" + slug + "/agent-transcripts/session.jsonl")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("before\n".utf8).write(to: file)
        }
        let engine = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("PacerEngine.exe")
        let executable = WindowsCodexExecutableDiscovery.path(engine), folder = WindowsCodexExecutableDiscovery.path(home)
        let command = try XCTUnwrap(WindowsGrokBuild.hookCommand(executable: executable, home: home))
        let storage = WindowsProgressPluginStorage(profile: home, requiresOwnedRoot: true)
        let target = LocalHarnessProgressSetup.Target(home: home, configFile: "mcp.json", reporter: executable, enabled: true)
        XCTAssertEqual(GrokBuildSetup.apply(target, hooks: .init(enabled: true, command: command, timeout: 10), storage: storage)?.setup, .configured)
        func oppositeDrive(_ path: String) -> String {
            let drive = String(path.prefix(1))
            return (drive == drive.uppercased() ? drive.lowercased() : drive.uppercased()) + path.dropFirst()
        }
        let native = WindowsCodexExecutableDiscovery.path(workspace)
        let uriPath = "/" + oppositeDrive(native).replacingOccurrences(of: "\\", with: "/")
        let body = try JSONSerialization.data(withJSONObject: ["hook_event_name":"beforeSubmitPrompt", "conversation_id":"session",
            "generation_id":"turn", "workspace_roots":[uriPath], "transcript_path":oppositeDrive(WindowsCodexExecutableDiscovery.path(transcript)),
            "user_email":"discarded-fixture", "prompt":"discarded-fixture"])
        let payload = Data([0xef, 0xbb, 0xbf]) + body + Data("\r\n".utf8)
        func invoke(_ extra: [String]) throws -> Double {
            let child = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe(), done = DispatchSemaphore(value: 0)
            child.executableURL = engine; child.arguments = [GrokBuildSetup.argument, folder] + extra
            child.standardInput = stdin; child.standardOutput = stdout; child.standardError = stderr
            child.terminationHandler = { _ in done.signal() }
            let start = DispatchTime.now().uptimeNanoseconds
            try child.run()
            if extra.isEmpty { try stdin.fileHandleForWriting.write(contentsOf: payload) }
            try stdin.fileHandleForWriting.close()
            guard done.wait(timeout: .now() + 10) == .success else {
                child.terminate(); throw URLError(.timedOut)
            }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            XCTAssertEqual(child.terminationStatus, 0)
            XCTAssertTrue(stdout.fileHandleForReading.readDataToEndOfFile().isEmpty)
            XCTAssertTrue(stderr.fileHandleForReading.readDataToEndOfFile().isEmpty)
            return ms
        }
        let directory = GrokBuildSetup.directory(home)
        _ = try invoke(["extra"])
        XCTAssertFalse(try storage.names(in: directory).contains(where: GrokBuildEvent.isReceiptName))
        let elapsed = try invoke([])
        let receipt = try XCTUnwrap(try storage.names(in: directory).first(where: GrokBuildEvent.isReceiptName))
        let data = try storage.read(directory.appendingPathComponent(receipt))
        let event = try JSONDecoder().decode(GrokBuildEvent.self, from: data)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("discarded-fixture"))
        XCTAssertTrue(event.workspace == String(uriPath.dropFirst()))
        XCTAssertEqual(event.transcript?.components, ["first", "agent-transcripts", "session.jsonl"])
        XCTAssertEqual(event.transcript?.offset, 7)
        print(String(format: "Grok Build hook launch to exit: %.1f ms", elapsed))
        let destination = URL(fileURLWithPath: try XCTUnwrap(event.workspace), isDirectory: true)
        let app = try XCTUnwrap(WindowsHarnessApplication.forProvider(.grokBuild))
        let context = UUID().uuidString
        let plan = app.navigation(context, "session", destination)
        XCTAssertEqual(plan.kind, "application"); XCTAssertNil(plan.url)
        XCTAssertTrue(plan.workspace?.caseInsensitiveCompare(native) == .orderedSame)
        for invalid in [nil, URL(string: "cursor://chat/session"), root.appendingPathComponent("missing"), transcript] {
            XCTAssertNil(app.navigation(context, "session", invalid).workspace)
        }
    }

    func testTimeoutMigrationAndInstallerCleanup() async throws {
        let root = try root(), home = root.appendingPathComponent(".cursor", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let config = home.appendingPathComponent("hooks.json"), server = home.appendingPathComponent("mcp.json")
        let original = Data(#"{"version":1,"hooks":{"stop":[{"command":"user"}]}}"#.utf8)
        try original.write(to: config)
        let executable = #"C:\Example Tools\PacerEngine.exe"#
        let app = try XCTUnwrap(WindowsHarnessApplication.forProvider(.grokBuild))
        let command = try XCTUnwrap(WindowsGrokBuild.hookCommand(executable: executable, home: home))
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        let storage = WindowsProgressPluginStorage(profile: home, requiresOwnedRoot: true)
        func sync(_ enabled: Bool, prior: Bool = false) async throws {
            var target = LocalHarnessProgressSetup.Target(home: home, configFile: "mcp.json", reporter: executable, enabled: enabled)
            app.configureHooks(&target, enabled: enabled, reporter: executable)
            if prior { target.grokHooks = .init(enabled: enabled, command: command, timeout: 1) }
            let ticket = try XCTUnwrap(queue.request(target))
            let state = await app.sync(ticket)
            XCTAssertEqual(state?.setup, enabled ? .configured : nil)
        }
        func cleanup(_ check: Bool) throws {
            try WindowsLocalHarnessProgressCleanup.unregister(executable: executable,
                runtimeRoot: root.appendingPathComponent(WindowsCodexProgressPaths.directoryName).path, fixtureRoot: root.path, checkOnly: check)
        }
        try await sync(true, prior: true)
        try await sync(true)
        let hooks = GrokBuildConfig(data: try storage.read(config))
        for event in GrokBuildSetup.events {
            let items = try XCTUnwrap(hooks.value(["hooks", event])?.elements())
            XCTAssertEqual(items.count, event == "stop" ? 2 : 1)
            XCTAssertEqual(try items.last?.fields()["timeout"]?.integer(), 10)
            XCTAssertEqual(try items.last?.fields()["command"]?.string(limit: 65536), command)
        }
        try await sync(false)
        XCTAssertEqual(try storage.read(config), original); XCTAssertFalse(storage.exists(server))
        try await sync(true)
        let files = [config, server, GrokBuildSetup.hookMarker(home), GrokBuildSetup.directory(home).appendingPathComponent("mcp-install.json"),
                     LocalHarnessProgressSetup.flag(home)]
        let before = try files.map(storage.read)
        try cleanup(true)
        XCTAssertEqual(try files.map(storage.read), before)
        try Data("{".utf8).write(to: server)
        for check in [true, false] {
            XCTAssertThrowsError(try cleanup(check)) { XCTAssertEqual(($0 as? WindowsLocalHarnessProgressCleanup.Failure)?.exitCode, 128) }
            XCTAssertEqual(try storage.read(config), before[0])
        }
        let other = #"C:\Other\PacerEngine.exe"#
        var foreign = GrokBuildConfig(data: before[1])
        try foreign.set(["mcpServers", "pacer_progress", "command"], to: other)
        try foreign.data.write(to: server)
        var mixed = GrokBuildConfig(data: before[0])
        let otherCommand = try XCTUnwrap(WindowsGrokBuild.hookCommand(executable: other, home: home))
        try mixed.editHook(["hooks", "stop"], owned: [], install: ["command":otherCommand, "timeout":1, "failClosed":false, "loop_limit":NSNull()])
        try mixed.data.write(to: config)
        try cleanup(false)
        XCTAssertEqual(try storage.read(server), foreign.data)
        let kept = try XCTUnwrap(GrokBuildConfig(data: storage.read(config)).value(["hooks","stop"])?.elements())
        XCTAssertEqual(try kept.map { try $0.fields()["command"]?.string(limit: 65536) }, ["user", otherCommand])
        XCTAssertTrue(storage.exists(files[4]))
    }

    func testCleanupVisitsOnlySelectedAndRecordedGrokHomes() throws {
        let profile = try root(), chosen = profile.appendingPathComponent("chosen"), previous = profile.appendingPathComponent("previous")
        try FileManager.default.createDirectory(at: previous.appendingPathComponent("pacer-grok-build"), withIntermediateDirectories: true)
        let enterprise = profile.appendingPathComponent("Cursor", isDirectory: true)
        XCTAssertFalse(WindowsGrokBuild.isUserHome(enterprise, programData: WindowsCodexExecutableDiscovery.path(profile)))
        let environment = ["userprofile": WindowsCodexExecutableDiscovery.path(profile)]
        let homes = WindowsLocalHarnessProgressCleanup.hookHomes(.grokBuild, profile: profile, environment: environment, configured: chosen,
            recorded: [chosen, previous, profile.appendingPathComponent("unrelated")], fixtureRoot: "")
        XCTAssertEqual(homes.map(\.path), [profile.appendingPathComponent(".cursor"), chosen, previous].map(\.standardizedFileURL.path))
    }
}
