import Foundation
import WinSDK
import WindowsInstallerSupport
import XCTest
@testable import PacerCore
@testable import PacerEngineSupport

final class WindowsKimiTests: XCTestCase {
    private func home() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Kimi's 示例 " + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func instance(_ home: URL, name: String = "sample", product: String = "kimi-code-desktop",
                          host: String = "127.0.0.1", port: Int = 41234, pid: Int = 42) throws {
        let folder = home.appendingPathComponent("server/instances")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["product": product, "host": host, "port": port, "pid": pid])
            .write(to: folder.appendingPathComponent(name + ".json"))
    }

    private func service(_ home: URL) -> WindowsKimiQuota {
        let image = home.appendingPathComponent("Kimi Code.exe")
        return .init(process: { $0 == 42 ? .init(path: image, started: 87) : nil }, trusted: { $0 == image },
            ownsListener: { $0 == 42 && $1 == 41234 }, alive: { $0 == 42 && $1 == 87 },
            get: { _, _ in XCTFail("Rejected candidates must never receive a request"); return (500, Data()) })
    }
    private func expect(_ code: URLError.Code, _ host: WindowsKimiQuota, _ home: URL,
                        file: StaticString = #filePath, line: UInt = #line) async {
        ownByUser(home, file: file, line: line)
        do { _ = try await host.read(home: home); XCTFail("Unexpected success", file: file, line: line) }
        catch { XCTAssertEqual((error as? URLError)?.code, code, file: file, line: line) }
    }

    /// Kimi Code's own files belong to the user, and the quota reader accepts no
    /// other owner. An elevated runner (GitHub's Windows images) makes
    /// Administrators the owner of every file a test creates, so hand the
    /// fixture back to the user, as Kimi Code would have written it.
    private func ownByUser(_ root: URL, file: StaticString = #filePath, line: UInt = #line) {
        var token: HANDLE?
        guard OpenProcessToken(GetCurrentProcess(), DWORD(TOKEN_QUERY), &token), let token else {
            return XCTFail("Could not open the process token", file: file, line: line)
        }
        defer { _ = CloseHandle(token) }
        var size: DWORD = 0
        _ = GetTokenInformation(token, TokenUser, nil, 0, &size)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(max(size, 1)), alignment: MemoryLayout<TOKEN_USER>.alignment)
        defer { buffer.deallocate() }
        guard size > 0, GetTokenInformation(token, TokenUser, buffer, size, &size),
              let user = buffer.assumingMemoryBound(to: TOKEN_USER.self).pointee.User.Sid else {
            return XCTFail("Could not read the token user", file: file, line: line)
        }
        let items = [root] + (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
        for item in items {
            var path = WindowsLocalProfileStorage.wide(item)
            XCTAssertEqual(SetNamedSecurityInfoW(&path, SE_FILE_OBJECT, DWORD(OWNER_SECURITY_INFORMATION), user, nil, nil, nil),
                           DWORD(ERROR_SUCCESS), item.lastPathComponent, file: file, line: line)
        }
    }

    func testInstanceAndProcessChecksPrecedeTokenAccess() async throws {
        let home = try home(), host = service(home)
        try instance(home, product: "other"); await expect(.cannotConnectToHost, host, home)
        try instance(home, host: "localhost"); await expect(.cannotConnectToHost, host, home)
        try instance(home, port: 0); await expect(.cannotConnectToHost, host, home)
        try instance(home, pid: 1); await expect(.cannotConnectToHost, host, home)
        try instance(home)
        var denied = host
        denied.process = { _ in nil }; await expect(.cannotConnectToHost, denied, home)
        denied = host; denied.trusted = { _ in false }; await expect(.cannotConnectToHost, denied, home)
        denied = host; denied.ownsListener = { _, _ in false }; await expect(.cannotConnectToHost, denied, home)
        denied = host; denied.alive = { _, _ in false }; await expect(.cannotConnectToHost, denied, home)
        await expect(.userAuthenticationRequired, host, home)
        try instance(home, name: ".second"); await expect(.cannotConnectToHost, host, home)
    }

    func testInvalidTokenAndHTTPFailuresStayDistinct() async throws {
        let home = try home(), token = home.appendingPathComponent("server.token")
        try instance(home)
        var host = service(home)
        let fixture = String(repeating: "x", count: 43)
        for invalid in [String(fixture.dropLast()), "+" + fixture.dropLast(), fixture + String(repeating: " ", count: 214)] {
            try Data(invalid.utf8).write(to: token)
            await expect(.userAuthenticationRequired, host, home)
        }
        try Data((fixture + "\r\n").utf8).write(to: token)
        for status in [401, 403, 500, 302] {
            host.get = { port, value in
                XCTAssertTrue(port == 41234 && value == fixture)
                return (status, Data())
            }
            await expect(status == 401 || status == 403 ? .userAuthenticationRequired : .badServerResponse, host, home)
        }
        host.get = { _, _ in throw URLError(.timedOut) }
        await expect(.timedOut, host, home)
    }

    func testTokenReparsePointIsRejected() async throws {
        let home = try home(), target = home.appendingPathComponent("fixture"), token = home.appendingPathComponent("server.token")
        try instance(home); try Data(repeating: 65, count: 43).write(to: target)
        guard CreateSymbolicLinkW(WindowsFiles.wide(token), WindowsFiles.wide(target), 2) != 0 else {
            if GetLastError() == ERROR_PRIVILEGE_NOT_HELD { throw XCTSkip("A file symlink requires Developer Mode or symlink privilege") }
            XCTFail("Could not create the file symlink"); return
        }
        await expect(.userAuthenticationRequired, service(home), home)
    }

    func testQuotaGETUsesLoopbackWithAnIdentityBody() async throws {
        let home = try home(), server = try LoopbackHTTPServer()
        defer { server.stop() }
        try instance(home, port: Int(server.port))
        try Data(repeating: 65, count: 43).write(to: home.appendingPathComponent("server.token"))
        var host = service(home)
        host.ownsListener = { $0 == 42 && $1 == server.port }; host.get = WindowsKimiQuota().get
        ownByUser(home)
        let task = Task { try await host.read(home: home) }
        let ready = try await TestWait.until { server.opened }
        XCTAssertTrue(ready)
        server.respond(200, headers: ["Content-Length": "2"]); server.send("{}")
        let data = try await task.value
        XCTAssertEqual(data, Data("{}".utf8))
        let head = try XCTUnwrap(server.requests.first)
        XCTAssertTrue(head.hasPrefix("GET \(KimiQuota.path) HTTP/1.1\r\n"))
        XCTAssertTrue(head.lowercased().contains("\r\naccept-encoding: identity\r\n"))
        XCTAssertTrue(head.lowercased().contains("\r\nauthorization: bearer "))
    }

    func testSignatureCacheInvalidatesAfterImageReplacement() throws {
        final class Calls: @unchecked Sendable {
            private(set) var count = 0
            func check(_ url: URL) -> Bool { count += 1; return count == 2 }
        }
        let image = try home().appendingPathComponent("fixture.exe"), calls = Calls()
        let cache = WindowsKimiQuota.SignatureCache(verify: { calls.check($0) })
        try Data([0]).write(to: image)
        XCTAssertFalse(cache.accepts(image)); XCTAssertFalse(cache.accepts(image))
        try Data([1, 2]).write(to: image)
        XCTAssertTrue(cache.accepts(image)); XCTAssertTrue(cache.accepts(image))
        XCTAssertEqual(calls.count, 2)
    }

    func testNativePathQuotingAndDestinations() {
        let exe = #"C:\Pacer's 工具\Pacer Engine.exe"#, home = URL(fileURLWithPath: #"D:\Users\Kimi's 工作"#)
        XCTAssertEqual(WindowsKimiCode.hookCommand(executable: exe, home: home),
                       #"'C:\Pacer'\''s 工具\Pacer Engine.exe' --kimi-permission-hook 'D:\Users\Kimi'\''s 工作'"#)
        let context = UUID().uuidString
        let url = KimiHarness.destination(session: "from-core")
        XCTAssertEqual(WindowsKimiCode.navigation(context: context, thread: "other", destination: url).url, url?.absoluteString)
        for thread in ["sample", "sample.agent.child"] {
            XCTAssertEqual(WindowsKimiCode.navigation(context: context, thread: thread, destination: nil).url, "kimi-code://sessions/sample")
        }
        for thread: String? in [nil, "", "invalid/id"] {
            let plan = WindowsKimiCode.navigation(context: context, thread: thread, destination: nil)
            XCTAssertEqual(plan.kind, "application"); XCTAssertNil(plan.url); XCTAssertNil(plan.webURL)
        }
    }

    func testConfiguredEngineReceivesHooksAndRemovesOnlyPacerSetup() async throws {
        let home = try home(), storage = WindowsProgressPluginStorage(profile: home, requiresOwnedRoot: true)
        let engine = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("PacerEngine.exe")
        let path = WindowsCodexExecutableDiscovery.path(engine)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        let config = home.appendingPathComponent("config.toml"), mcp = home.appendingPathComponent("mcp.json")
        let agents = home.appendingPathComponent("AGENTS.md"), receipts = home.appendingPathComponent("pacer-kimi")
        try Data("# fixture\n".utf8).write(to: config); try Data("Workspace notes\n".utf8).write(to: agents)
        try Data(#"{"mcpServers":{"other":{"command":"sample"}}}"#.utf8).write(to: mcp)
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        func sync(module: Bool, ring: Bool) async -> LocalHarnessProgressSetup.State? {
            var target = LocalHarnessProgressSetup.Target(home: home, configFile: "mcp.json", reporter: path, enabled: module && ring)
            target.kimiHooks = .init(enabled: module, command: WindowsKimiCode.hookCommand(executable: path, home: home))
            let ticket = queue.request(target, force: true)!
            return await KimiSetup.sync(ticket, storage: { WindowsProgressPluginStorage(profile: $0, requiresOwnedRoot: true) })
        }
        func invoke(_ event: String?, extra: [String] = []) throws {
            let input = Pipe(), output = Pipe(), errors = Pipe(), process = Process()
            process.executableURL = engine; process.arguments = [KimiSetup.argument, WindowsCodexExecutableDiscovery.path(home)] + extra
            process.standardInput = input; process.standardOutput = output; process.standardError = errors
            try process.run()
            if let event {
                try input.fileHandleForWriting.write(contentsOf: Data("""
                    {"hook_event_name":"\(event)","agent_id":"main","session_id":"fixture","turn_id":0,"tool_call_id":"one"}
                    """.utf8))
            }
            try input.fileHandleForWriting.close()
            TestWait.whileRunning(process)
            guard !process.isRunning else { process.terminate(); XCTFail("Hook did not exit"); return }
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertTrue(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
            XCTAssertTrue(errors.fileHandleForReading.readDataToEndOfFile().isEmpty)
        }
        func servers() throws -> [String: [String: Any]] {
            try XCTUnwrap((JSONSerialization.jsonObject(with: storage.read(mcp)) as? [String: Any])?["mcpServers"] as? [String: [String: Any]])
        }
        let configured = await sync(module: true, ring: true)
        XCTAssertEqual(configured?.setup, .configured)
        let tables = String(decoding: try storage.read(config), as: UTF8.self)
        XCTAssertTrue(["PermissionRequest", "PermissionResult"].allSatisfy { tables.contains("event = \"\($0)\"") })
        let reporter = try XCTUnwrap(servers()["pacer_progress"])
        XCTAssertEqual(reporter["transport"] as? String, "stdio"); XCTAssertEqual(reporter["command"] as? String, path)
        XCTAssertEqual(reporter["args"] as? [String], ["--task-progress-mcp", "--pacer-progress-flag", LocalHarnessProgressSetup.flag(home).path])
        XCTAssertTrue(String(decoding: try storage.read(agents), as: UTF8.self).contains("mcp__pacer_progress__report_progress"))
        try invoke(nil, extra: ["unexpected"])
        try invoke("PermissionRequest")
        XCTAssertEqual(try storage.names(in: receipts).filter { $0.hasSuffix(".json") }.count, 1)
        try invoke("PermissionResult")
        XCTAssertEqual(try storage.names(in: receipts), ["command"])
        _ = await sync(module: true, ring: false)
        XCTAssertEqual(try storage.read(config), Data(tables.utf8))
        XCTAssertEqual(try storage.read(agents), Data("Workspace notes\n".utf8))
        XCTAssertEqual(Set(try servers().keys), ["other"])
        _ = await sync(module: false, ring: false)
        XCTAssertEqual(try storage.read(config), Data("# fixture\n".utf8))
        XCTAssertFalse(storage.exists(receipts))
    }

    /// Valid TOML 1.0 forms a user's Kimi configuration may contain. Neither
    /// installing nor uninstalling the hooks may reject or rewrite them.
    static let validTOML = #"""
        # Kimi settings
        default_model = "kimi-for-coding"
        literal_path = 'C:\Users\fixture\Kimi'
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

    func testValidTOMLFormsPassInstallAndUninstall() async throws {
        let fixture = CleanupFixture(root: try home())
        let home = fixture.home, config = home.appendingPathComponent("config.toml")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let original = Data(Self.validTOML.utf8)
        try original.write(to: config)
        var target = LocalHarnessProgressSetup.Target(home: home, configFile: "mcp.json", reporter: fixture.executable, enabled: true)
        target.kimiHooks = .init(enabled: true, command: fixture.command)
        var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
        let ticket = try XCTUnwrap(queue.request(target))
        let status = await KimiSetup.sync(ticket, storage: { WindowsProgressPluginStorage(profile: $0, requiresOwnedRoot: true) })
        XCTAssertEqual(status?.setup, .configured)
        let installed = try Data(contentsOf: config)
        XCTAssertTrue(installed.starts(with: original))
        XCTAssertTrue(String(decoding: installed, as: UTF8.self).contains(KimiSetup.argument))
        try fixture.run(checkOnly: true)
        XCTAssertEqual(try Data(contentsOf: config), installed)
        try fixture.run(checkOnly: false)
        XCTAssertEqual(try Data(contentsOf: config), original)
    }

    private struct CleanupFixture {
        let root: URL
        var home: URL { root.appendingPathComponent(".kimi-code", isDirectory: true) }
        var executable: String { WindowsCodexExecutableDiscovery.path(root.appendingPathComponent("Pacer 引擎.exe")) }
        var command: String { WindowsKimiCode.hookCommand(executable: executable, home: home) }
        func run(checkOnly: Bool) throws {
            try WindowsLocalHarnessProgressCleanup.unregister(executable: executable,
                runtimeRoot: root.appendingPathComponent(WindowsCodexProgressPaths.directoryName).path,
                fixtureRoot: root.path, checkOnly: checkOnly)
        }
        func install() async throws {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try Data("# Keep this comment\n[workspace]\nname = 'fixture'\n".utf8).write(to: home.appendingPathComponent("config.toml"))
            try Data("User instructions\n".utf8).write(to: home.appendingPathComponent("AGENTS.md"))
            try Data(#"{"mcpServers":{"other":{"command":"fixture"}}}"#.utf8).write(to: home.appendingPathComponent("mcp.json"))
            var target = LocalHarnessProgressSetup.Target(home: home, configFile: "mcp.json", reporter: executable, enabled: true)
            target.kimiHooks = .init(enabled: true, command: command)
            var queue = ProgressSetupQueue<LocalHarnessProgressSetup.Target>()
            let ticket = try XCTUnwrap(queue.request(target))
            let status = await KimiSetup.sync(ticket, storage: { WindowsProgressPluginStorage(profile: $0, requiresOwnedRoot: true) })
            XCTAssertEqual(status?.setup, .configured)
            KimiSetup.receive(Data(#"{"hook_event_name":"PermissionRequest","agent_id":"main","session_id":"s","turn_id":0,"tool_call_id":"one"}"#.utf8),
                              home: home, storage: WindowsProgressPluginStorage(profile: home, requiresOwnedRoot: true))
        }

        func contents() throws -> [String: Data] {
            var result: [String: Data] = [:]
            let files = WindowsFileSystem()
            func visit(_ directory: URL) throws {
                for name in try files.namesIncludingHidden(in: directory, limit: 64) {
                    let file = directory.appendingPathComponent(name)
                    if files.metadata(file)?.isDirectory == true {
                        result[file.path + "/"] = Data(); try visit(file)
                    } else { result[file.path] = try Data(contentsOf: file) }
                }
            }
            try visit(home)
            return result
        }
    }

    func testUninstallFindsKnownKimiHomesAndIsolatesQA() throws {
        let root = try home(), profile = root.appendingPathComponent("profile", isDirectory: true)
        let inherited = root.appendingPathComponent("inherited", isDirectory: true)
        let chosen = root.appendingPathComponent("chosen", isDirectory: true)
        let previous = root.appendingPathComponent("previous", isDirectory: true)
        try FileManager.default.createDirectory(at: previous.appendingPathComponent("pacer-kimi"), withIntermediateDirectories: true)
        func paths(_ fixture: String) -> [String] {
            WindowsLocalHarnessProgressCleanup.kimiHomes(profile: profile, environment: ["kimi_code_home": inherited.path],
                configured: chosen, recorded: [chosen, previous, previous, root.appendingPathComponent("workbuddy")],
                fixtureRoot: fixture).map { $0.standardizedFileURL.path }
        }
        XCTAssertEqual(paths(""), [profile.appendingPathComponent(".kimi-code"), inherited, chosen, previous].map { $0.standardizedFileURL.path })
        XCTAssertEqual(paths(root.path), [root.appendingPathComponent(".kimi-code").standardizedFileURL.path])
    }

    func testUninstallerRemovesOnlyThisInstallationsKimiEntries() async throws {
        let fixture = CleanupFixture(root: try home())
        try await fixture.install()
        let home = fixture.home, config = home.appendingPathComponent("config.toml")
        let other = WindowsKimiCode.hookCommand(executable: #"C:\Other Pacer\PacerEngine.exe"#, home: home)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
        let literal = String(decoding: try encoder.encode(other), as: UTF8.self)
        let retained = "[[hooks]]\nevent = 'PermissionRequest'\ncommand = \(literal) # another installation\n"
        var text = try String(contentsOf: config, encoding: .utf8)
        text = text.replacingOccurrences(of: "event = \"PermissionResult\"", with: "event = \"PermissionResult\" # keep inline comment")
        try Data((text + retained).utf8).write(to: config)
        let receipts = home.appendingPathComponent("pacer-kimi")
        let names = try FileManager.default.contentsOfDirectory(atPath: receipts.path)
        XCTAssertTrue(names.contains("command") && names.contains { $0.hasSuffix(".json") })
        let before = try fixture.contents()
        try fixture.run(checkOnly: true)
        XCTAssertEqual(try fixture.contents(), before)
        try fixture.run(checkOnly: false)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "# Keep this comment\n[workspace]\nname = 'fixture'\n# keep inline comment\n" + retained)
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent("AGENTS.md"), encoding: .utf8), "User instructions\n")
        let mcp = try JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent("mcp.json")))
        let servers = try XCTUnwrap((mcp as? [String: Any])?["mcpServers"] as? [String: [String: String]])
        XCTAssertEqual(servers, ["other": ["command": "fixture"]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: receipts.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("pacer-progress").path))
        let after = try fixture.contents()
        try fixture.run(checkOnly: false)
        XCTAssertEqual(try fixture.contents(), after)
    }

    func testUninstallerReportsKimiConflicts() async throws {
        let fixture = CleanupFixture(root: try home())
        try await fixture.install()
        let config = fixture.home.appendingPathComponent("config.toml"), rule = fixture.home.appendingPathComponent("AGENTS.md")
        let mcp = fixture.home.appendingPathComponent("mcp.json")
        let editedRule = Data("<!-- Codex Pacer progress -->\nUser edit\n<!-- /Codex Pacer progress -->\n".utf8)
        // Damaged files block every Kimi change in both passes.
        for (file, changed) in [(config, Data("[broken".utf8)), (mcp, Data("{".utf8))] {
            let original = try Data(contentsOf: file)
            try changed.write(to: file)
            let before = try fixture.contents()
            for check in [true, false] {
                XCTAssertThrowsError(try fixture.run(checkOnly: check)) {
                    XCTAssertEqual(($0 as? WindowsLocalHarnessProgressCleanup.Failure)?.exitCode, 32)
                }
                XCTAssertEqual(try fixture.contents(), before)
            }
            try original.write(to: file)
        }
        let buddy = fixture.root.appendingPathComponent(".workbuddy")
        try FileManager.default.createDirectory(at: buddy.appendingPathComponent("pacer-progress"), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: buddy.appendingPathComponent("mcp.json"))
        XCTAssertThrowsError(try fixture.run(checkOnly: true)) {
            XCTAssertEqual(($0 as? WindowsLocalHarnessProgressCleanup.Failure)?.exitCode, 16)
        }
        try editedRule.write(to: rule)
        let before = try fixture.contents()
        XCTAssertThrowsError(try fixture.run(checkOnly: true)) {
            XCTAssertEqual(($0 as? WindowsLocalHarnessProgressCleanup.Failure)?.exitCode, 48)
        }
        XCTAssertEqual(try fixture.contents(), before)
        // After the user continues, an edited rule stays and is reported, but the
        // hooks that would run a deleted Pacer and the server still go.
        try FileManager.default.removeItem(at: buddy)
        XCTAssertThrowsError(try fixture.run(checkOnly: false)) {
            XCTAssertEqual(($0 as? WindowsLocalHarnessProgressCleanup.Failure)?.exitCode, 32)
        }
        XCTAssertEqual(try Data(contentsOf: rule), editedRule)
        XCTAssertFalse(try String(contentsOf: config, encoding: .utf8).contains(KimiSetup.argument))
        let servers = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(contentsOf: mcp)) as? [String: Any])?["mcpServers"] as? [String: Any])
        XCTAssertEqual(Set(servers.keys), ["other"])
    }
}
