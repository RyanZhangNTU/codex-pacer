import Foundation
import XCTest
@testable import PacerCore

/// Pacer's progress plugin on an SSH host: the setup program run against a
/// synthetic home, and when the monitor runs it.
final class AntigravityRemoteProgressTests: XCTestCase {
    /// A home under /var, which is a link on macOS, as on hosts whose /home is.
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-agy-progress-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Runs the shipped command as ssh would, with `home` as the host's home.
    private func run(_ enabled: Bool, home: URL) throws -> AntigravityRemoteProgress.Status? {
        let command = try XCTUnwrap(AntigravityRemoteProgress.command(enabled: enabled))
        let start = try XCTUnwrap(command.range(of: "-c '")), end = try XCTUnwrap(command.range(of: "' ", options: .backwards))
        let child = Process(), output = Pipe()
        child.executableURL = PythonFixture.executable
        child.arguments = ["-I", "-u", "-c", String(command[start.upperBound..<end.lowerBound]), String(command[end.upperBound...])]
        child.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        child.standardOutput = output
        try child.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        return AntigravityRemoteProgress.status(bytes.split(separator: 10).first.map { Data($0) } ?? Data())
    }

    func testSetupInstallsOnlyPacersPluginAndRemovesOnlyWhatItWrote() throws {
        #if !canImport(PacerMacSupport)
        throw XCTSkip("The setup program runs on Linux and macOS SSH hosts.")
        #else
        let home = try home(), config = home.appendingPathComponent(".gemini/config", isDirectory: true)
        let plugin = config.appendingPathComponent("plugins/codex-pacer", isDirectory: true)
        let flag = config.appendingPathComponent("pacer-progress/remote/enabled")
        let real = try XCTUnwrap(realpath(home.path, nil).map { pointer in defer { free(pointer) }; return String(cString: pointer) })
        // A host without Antigravity's settings folder is left as it is.
        XCTAssertEqual(try run(true, home: home), .init(configured: false, conflict: false, connection: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))

        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        XCTAssertEqual(try run(true, home: home), .init(configured: true, conflict: false, connection: nil))
        XCTAssertEqual(try Data(contentsOf: plugin.appendingPathComponent("plugin.json")), AntigravityProgressPlugin.manifest)
        XCTAssertEqual(try Data(contentsOf: plugin.appendingPathComponent("rules/AGENTS.md")), AntigravityProgressPlugin.rule)
        XCTAssertEqual(try Data(contentsOf: flag), Data("on\n".utf8))
        let mcp = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: plugin.appendingPathComponent("mcp_config.json"))) as? [String: Any])
        let server = try XCTUnwrap((mcp["mcpServers"] as? [String: Any])?["pacer_progress"] as? [String: Any])
        let args = try XCTUnwrap(server["args"] as? [String])
        XCTAssertEqual(Array(args.suffix(2)), ["--pacer-progress-flag", real + "/.gemini/config/pacer-progress/remote/enabled"])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: args[2])), try Data(contentsOf: Self.resource("codex_progress_mcp.py")))

        // Unchanged content is not rewritten.
        let stamp = try FileManager.default.attributesOfItem(atPath: plugin.appendingPathComponent("mcp_config.json").path)[.modificationDate] as? Date
        Thread.sleep(forTimeInterval: 0.02)
        XCTAssertEqual(try run(true, home: home)?.configured, true)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: plugin.appendingPathComponent("mcp_config.json").path)[.modificationDate] as? Date, stamp)

        // Antigravity's own grant and plugin switch are read, never written.
        let settings = config.appendingPathComponent("config.json")
        try Data(#"{"userSettings":{"globalPermissionGrants":{"allow":["mcp(codex-pacer_pacer_progress/report_progress)"]}}}"#.utf8).write(to: settings)
        XCTAssertEqual(try run(true, home: home)?.connection, .trusted)
        try Data(#"{"plugins":{"codex-pacer":{"enabled":false}}}"#.utf8).write(to: settings)
        XCTAssertEqual(try run(true, home: home), .init(configured: true, conflict: false, connection: .disabled))
        XCTAssertEqual(try Data(contentsOf: settings), Data(#"{"plugins":{"codex-pacer":{"enabled":false}}}"#.utf8))
        try FileManager.default.removeItem(at: settings)

        // A file someone edited is theirs: reporting stops and it stays.
        let rule = plugin.appendingPathComponent("rules/AGENTS.md")
        try Data("my own rule\n".utf8).write(to: rule)
        XCTAssertEqual(try run(true, home: home), .init(configured: false, conflict: true, connection: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: flag.path))
        XCTAssertEqual(try run(false, home: home), .init(configured: false, conflict: true, connection: nil))
        XCTAssertEqual(try Data(contentsOf: rule), Data("my own rule\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: plugin.appendingPathComponent("mcp_config.json").path))

        // Without edits, turning the ring off leaves nothing of Pacer's behind.
        try FileManager.default.removeItem(at: rule)
        XCTAssertEqual(try run(true, home: home)?.configured, true)
        XCTAssertEqual(try run(false, home: home), .init(configured: false, conflict: false, connection: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: plugin.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: config.appendingPathComponent("pacer-progress").path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: config.appendingPathComponent("plugins").path), [])

        // Someone else's codex-pacer plugin is never touched.
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: plugin.appendingPathComponent("plugin.json"))
        XCTAssertEqual(try run(true, home: home), .init(configured: false, conflict: true, connection: nil))
        XCTAssertEqual(try run(false, home: home), .init(configured: false, conflict: false, connection: nil))
        XCTAssertEqual(try Data(contentsOf: plugin.appendingPathComponent("plugin.json")), Data("{}\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: flag.path))
        #endif
    }

    private static func resource(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/PacerCore/Resources/" + name)
    }

    func testStatusRepliesAreStrict() {
        XCTAssertEqual(AntigravityRemoteProgress.status(Data(#"{"configured":true,"conflict":false,"connection":"needsTrust"}"#.utf8)),
                       .init(configured: true, conflict: false, connection: .needsTrust))
        XCTAssertNil(AntigravityRemoteProgress.status(Data(#"{"error":"unsafePath"}"#.utf8)))
        XCTAssertNil(AntigravityRemoteProgress.status(Data(#"{"configured":true,"conflict":false,"connection":"retrust"}"#.utf8)))
        XCTAssertNil(AntigravityRemoteProgress.status(Data(#"{"configured":true,"conflict":false}"#.utf8)))
        XCTAssertNotEqual(AntigravityRemoteProgress.digest(enabled: true), AntigravityRemoteProgress.digest(enabled: false))
    }
}
