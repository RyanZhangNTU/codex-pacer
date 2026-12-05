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
    private func apply(module: Bool = true, ring: Bool = true, path: String? = nil) -> LocalHarnessProgressStatus? {
        let path = path ?? reporter
        return GrokBuildSetup.apply(.init(home: home, configFile: "mcp.json", reporter: path, enabled: ring),
            hooks: .init(enabled: module, command: GrokBuildSetup.posixCommand(executable: path, home: home)), storage: storage)?.setup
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

    func testOnlyPacerCreatesAndRemovesItsFilesAndReceivesWithoutRawPayload() throws {
        XCTAssertNil(apply(module: false, ring: false))
        XCTAssertEqual(try storage.names(in: home), [])
        XCTAssertEqual(apply(), .configured)
        let input = Data("{\"hook_event_name\":\"beforeSubmitPrompt\",\"conversation_id\":\"one\",\"generation_id\":\"two\",\"prompt\":\"private-fixture\"}".utf8)
        var chunks = [input, Data()]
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
