import Foundation
import XCTest
import PacerMacSupport
@testable import PacerCore

final class GrokBuildSetupTests: XCTestCase {
    private var home: URL!
    private var storage: MacProgressPluginStorage { .init(profile: home) }
    private let reporter = "/Synthetic Pacer's App/Pacer"
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }
    private func apply(module: Bool = true, ring: Bool = true, path: String? = nil, timeout: Int = 1) -> LocalHarnessProgressStatus? {
        let path = path ?? reporter
        return GrokBuildSetup.apply(.init(home: home, configFile: "mcp.json", reporter: path, enabled: ring),
            hooks: .init(enabled: module, command: GrokBuildSetup.posixCommand(executable: path, home: home), timeout: timeout),
            storage: storage)?.setup
    }
    private func file(_ name: String) -> URL { home.appendingPathComponent(name) }

    func testRoundTripPreservesUserBytesThroughIdempotentInstallMoveAndRevocation() throws {
        let hooks = Data("{\r\n  \"hooks\" : { \"stop\": [ { \"command\" : \"user.sh\" } ] },\r\n  \"vendor\":123e2\r\n}\r\n".utf8)
        let mcp = Data("{\n \"mcpServers\" : { \"other\": {\"args\":[],\"command\":\"x\"} }, \"extra\": true\n}\n".utf8)
        try hooks.write(to: file("hooks.json")); try mcp.write(to: file("mcp.json"))
        XCTAssertEqual(apply(), .configured)
        let first = try Data(contentsOf: file("hooks.json"))
        XCTAssertEqual(apply(), .configured)
        XCTAssertEqual(try Data(contentsOf: file("hooks.json")), first)
        let config = try XCTUnwrap(try JSONSerialization.jsonObject(with: first) as? [String: Any])
        let groups = try XCTUnwrap(config["hooks"] as? [String: [[String: Any]]])
        XCTAssertEqual(Set(groups.keys), Set(GrokBuildSetup.events))
        XCTAssertEqual(groups["stop"]?.first?["command"] as? String, "user.sh")
        XCTAssertEqual(groups["stop"]?.count, 2)
        let server = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(contentsOf: file("mcp.json"))) as? [String: Any])?["mcpServers"] as? [String: [String: Any]])
        XCTAssertEqual(server["pacer_progress"]?["args"] as? [String], ["--task-progress-mcp", "--pacer-progress-flag", LocalHarnessProgressSetup.flag(home).path])
        XCTAssertEqual(apply(path: "/Moved/Pacer"), .configured)
        XCTAssertNil(apply(ring: false, path: "/Moved/Pacer"))
        XCTAssertEqual(try Data(contentsOf: file("mcp.json")), mcp)
        XCTAssertFalse(storage.exists(LocalHarnessProgressSetup.flag(home)))
        XCTAssertTrue(storage.exists(GrokBuildSetup.hookMarker(home)))
        XCTAssertNil(apply(module: false, ring: false))
        XCTAssertEqual(try Data(contentsOf: file("hooks.json")), hooks)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path).sorted(), ["hooks.json", "mcp.json"])
    }

    func testConflictsKeepUserServerAndCleanIndependentFiles() throws {
        let occupied = Data("{\"mcpServers\":{\"pacer_progress\":{\"command\":\"mine\"}}}".utf8)
        try occupied.write(to: file("mcp.json"))
        XCTAssertEqual(apply(), .conflict)
        XCTAssertTrue(storage.exists(file("hooks.json")))
        XCTAssertNil(apply(module: false, ring: false))
        XCTAssertEqual(try storage.read(file("mcp.json")), occupied)
        XCTAssertFalse(storage.exists(file("hooks.json")))
        try storage.remove(file("mcp.json"))
        XCTAssertEqual(apply(), .configured)
        let damaged = Data("{ not json }".utf8)
        try damaged.write(to: file("hooks.json"))
        XCTAssertNotNil(apply(module: false, ring: false))
        XCTAssertEqual(try storage.read(file("hooks.json")), damaged)
        XCTAssertFalse(storage.exists(file("mcp.json")))
        XCTAssertFalse(storage.exists(LocalHarnessProgressSetup.flag(home)))
    }

    func testLegacyJournalReplacesAndRemovesHooksAcrossTimeoutChanges() throws {
        let command = GrokBuildSetup.posixCommand(executable: reporter, home: home)
        let quoted = String(decoding: try JSONEncoder().encode(command), as: UTF8.self)
        let user = #"{ "command" : \#(quoted), "timeout" : 7, "failClosed" : true, "loop_limit" : null }"#
        let legacy = #"{"command":\#(quoted),"failClosed":false,"loop_limit":null,"timeout":1}"#
        func config(_ entries: String) -> Data { Data("{\"version\":1,\"hooks\":{\"stop\":[\(entries)]}}\r\n".utf8) }
        let hooks = file("hooks.json")
        try config(user + "," + legacy).write(to: hooks)
        // An unjournaled command is still the user's, even when only its timeout differs.
        XCTAssertEqual(apply(ring: false, timeout: 10), .conflict)
        XCTAssertEqual(try storage.read(hooks), config(user + "," + legacy))
        try storage.createDirectory(GrokBuildSetup.directory(home), permissions: 0o700)
        let journal: [String: Any] = ["createdFile": false, "created": [], "commands": [command]]
        try JSONSerialization.data(withJSONObject: journal).write(to: GrokBuildSetup.hookMarker(home))

        XCTAssertNil(apply(ring: false, timeout: 10))
        let updated = try storage.read(hooks)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: updated) as? [String: Any])
        let groups = try XCTUnwrap(json["hooks"] as? [String: [[String: Any]]])
        for event in GrokBuildSetup.events {
            XCTAssertEqual(groups[event]?.count, event == "stop" ? 2 : 1)
            XCTAssertEqual(groups[event]?.last?["timeout"] as? Int, 10)
        }
        XCTAssertNil(apply(ring: false, timeout: 10))
        XCTAssertEqual(try storage.read(hooks), updated)
        XCTAssertNil(apply(module: false, ring: false, timeout: 30))
        XCTAssertEqual(try storage.read(hooks), config(user))
    }

    func testChangedHookIsKeptAndACachedRingCannotReportAfterRevocation() throws {
        XCTAssertEqual(apply(), .configured)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: storage.read(file("hooks.json"))) as? [String: Any])
        var groups = try XCTUnwrap(json["hooks"] as? [String: [[String: Any]]])
        groups["beforeSubmitPrompt"]?[0]["timeout"] = true
        json["hooks"] = groups
        try JSONSerialization.data(withJSONObject: json).write(to: file("hooks.json"))
        XCTAssertNil(apply(ring: false))
        var input: Data? = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "afterMCPExecution", "conversation_id":"one", "generation_id":"two",
            "tool_name":"report_progress", "mcp_server_name":"pacer_progress", "tool_input":"{\"percent\":43}",
            "result_json":"{\"content\":[{\"type\":\"text\",\"text\":\"pacer-progress:accepted\"}]}"
        ])
        GrokBuildSetup.receive(home: home, files: MacFileSystem(), storage: storage) {
            defer { input = nil }
            return input
        }
        XCTAssertFalse(try storage.names(in: GrokBuildSetup.directory(home)).contains(where: GrokBuildEvent.isReceiptName))
        XCTAssertNil(apply(module: false, ring: false))
        let remaining = try XCTUnwrap(JSONSerialization.jsonObject(with: storage.read(file("hooks.json"))) as? [String: Any])
        let retained = try XCTUnwrap(remaining["hooks"] as? [String: [[String: Any]]])
        XCTAssertEqual(retained.keys.sorted(), ["beforeSubmitPrompt"])
        XCTAssertEqual(retained["beforeSubmitPrompt"]?.count, 1)
        XCTAssertEqual(retained["beforeSubmitPrompt"]?.first?["timeout"] as? Bool, true)
    }

    private func uninstall(_ executable: String, checkOnly: Bool = false) throws {
        try GrokBuildSetup.uninstall(home: home, executable: executable,
            hookCommand: GrokBuildSetup.posixCommand(executable: executable, home: home),
            storage: storage, checkOnly: checkOnly)
    }

    private func profileBytes() throws -> [String: Data] {
        var result: [String: Data] = [:]
        func visit(_ dir: URL) throws {
            for name in try storage.names(in: dir) {
                let url = dir.appendingPathComponent(name)
                if storage.isDirectory(url) { result[url.path + "/"] = Data(); try visit(url) }
                else { result[url.path] = try storage.read(url) }
            }
        }
        try visit(home)
        return result
    }

    func testUninstallRestoresUserBytesAndWaitsForTheLastInstallation() throws {
        let original = Data("{\r\n  \"hooks\": {\"stop\": [{\"command\":\"mine\"}]}\r\n}\r\n".utf8)
        try original.write(to: file("hooks.json"))
        XCTAssertEqual(apply(timeout: 1), .configured)
        let other = "/Other Pacer/engine"
        XCTAssertEqual(apply(path: other, timeout: 10), .configured)
        var input: Data? = Data(#"{"hook_event_name":"beforeSubmitPrompt","conversation_id":"session","generation_id":"turn"}"#.utf8)
        GrokBuildSetup.receive(home: home, files: MacFileSystem(), storage: storage) { defer { input = nil }; return input }
        let before = try profileBytes()
        try uninstall(reporter, checkOnly: true)
        XCTAssertEqual(try profileBytes(), before)
        try uninstall(reporter)
        for name in ["hooks.json", "mcp.json"] { XCTAssertEqual(try storage.read(file(name)), before[file(name).path]) }
        XCTAssertTrue(storage.exists(LocalHarnessProgressSetup.flag(home)))
        XCTAssertTrue(try storage.names(in: GrokBuildSetup.directory(home)).contains(where: GrokBuildEvent.isReceiptName))
        try uninstall(other)
        XCTAssertEqual(try profileBytes(), [file("hooks.json").path: original])
        try uninstall(other)
    }

    func testUninstallBlocksBothFilesOnInvalidJSONOrChangedManagedEntries() throws {
        XCTAssertEqual(apply(), .configured)
        let hooks = file("hooks.json"), mcp = file("mcp.json")
        let originalHooks = try storage.read(hooks), originalMCP = try storage.read(mcp)
        var edited = GrokBuildConfig(data: originalMCP)
        try edited.set(["mcpServers", "pacer_progress", "args"], to: ["--changed"])
        let changedHook = Data(String(decoding: originalHooks, as: UTF8.self)
            .replacingOccurrences(of: "\"failClosed\":false", with: "\"failClosed\":true").utf8)
        for (url, data) in [(hooks, Data("{".utf8)), (mcp, Data("[]".utf8)), (hooks, changedHook), (mcp, edited.data)] {
            try data.write(to: url)
            let before = try profileBytes()
            for check in [true, false] {
                XCTAssertThrowsError(try uninstall(reporter, checkOnly: check))
                XCTAssertEqual(try profileBytes(), before)
            }
            try originalHooks.write(to: hooks); try originalMCP.write(to: mcp)
        }
        try uninstall(reporter)
        XCTAssertTrue(try profileBytes().isEmpty)
    }

    func testMacPreservesDriveWorkspaceSpellingsAndUsesConversationFallback() throws {
        let transcript = file("projects/example/agent-transcripts/session.jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("line\n".utf8).write(to: transcript)
        for workspace in ["/c:/Example/项目", #"C:\Example\项目"#] {
            let data = try JSONSerialization.data(withJSONObject: ["hook_event_name": "beforeSubmitPrompt",
                "conversation_id": "session", "generation_id": "turn", "workspace_roots": [workspace],
                "transcript_path": #"c:\fixture\.cursor\projects\example\agent-transcripts\session.jsonl"#])
            let event = try XCTUnwrap(GrokBuildEvent.decode(data, at: Date(), home: home, files: MacFileSystem()))
            XCTAssertEqual(event.workspace, workspace)
            XCTAssertEqual(event.transcript?.offset, 5)
            XCTAssertEqual(event.transcript?.components, ["example", "agent-transcripts", "session.jsonl"])
        }
        let ambiguous = file("projects/other/agent-transcripts/session.jsonl")
        try FileManager.default.createDirectory(at: ambiguous.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: ambiguous)
        let changedPrefix = transcript.path.replacingOccurrences(of: "/projects/", with: "/PROJECTS/")
        XCTAssertNil(GrokBuildTranscript.capture(path: changedPrefix, home: home, conversation: "session", child: nil, files: MacFileSystem()))
    }

    func testTranscriptLookupRejectsLinksAtEveryLevelOfTheProfile() throws {
        let outside = file("outside"), profile = file("profile")
        let parts = ["projects", "project", "agent-transcripts", "conversation", "conversation.jsonl"]
        func path(_ root: URL, depth: Int) -> URL {
            parts.prefix(depth).reduce(root) { $0.appendingPathComponent($1, isDirectory: false) }
        }
        try FileManager.default.createDirectory(at: path(outside, depth: 4), withIntermediateDirectories: true)
        try Data().write(to: path(outside, depth: 5))
        for depth in 0...parts.count {
            let link = path(profile, depth: depth)
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: path(outside, depth: depth))
            for hint: String? in [nil, path(profile, depth: 5).path] {
                XCTAssertNil(GrokBuildTranscript.capture(path: hint, home: profile, conversation: "conversation",
                                                         child: nil, files: MacFileSystem()), "link depth \(depth)")
            }
            try FileManager.default.removeItem(at: profile)
        }
    }

    func testOnlyPacerCreatesAndRemovesItsFilesAndReceivesWithoutRawPayload() throws {
        XCTAssertNil(apply(module: false, ring: false))
        XCTAssertEqual(try storage.names(in: home), [])
        XCTAssertEqual(apply(), .configured)
        let input = Data("{\"hook_event_name\":\"beforeSubmitPrompt\",\"conversation_id\":\"one\",\"generation_id\":\"two\",\"prompt\":\"private-fixture\"}".utf8)
        var chunks = [Data([0xEF]), Data([0xBB, 0xBF]) + input, Data("\r\n".utf8), Data()]
        GrokBuildSetup.receive(home: home, files: MacFileSystem(), storage: storage) { chunks.removeFirst() }
        let folder = GrokBuildSetup.directory(home)
        let receipt = try XCTUnwrap(try storage.names(in: folder).first(where: GrokBuildEvent.isReceiptName))
        let bytes = try storage.read(folder.appendingPathComponent(receipt))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("private-fixture"))
        XCTAssertEqual(try JSONDecoder().decode(GrokBuildEvent.self, from: bytes).generation, "two")
        XCTAssertNil(apply(module: false, ring: false))
        XCTAssertEqual(try storage.names(in: home), [])
    }
}
