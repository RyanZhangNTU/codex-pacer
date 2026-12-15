@testable import PacerEngineSupport
import Foundation
import XCTest
@testable import PacerCore

final class EngineShellProjectionTests: XCTestCase {
    private func envelope(_ input: CompactBarPresentation.Request) throws -> [String: Any] {
        let value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(input))
        return ["protocolVersion": 1, "id": "synthetic-projection", "method": "projectCompactBar",
                "params": ["shell": ["compact": value]]]
    }
    private func decode(_ value: [String: Any]) throws -> EngineCommand {
        try EngineCommand.decode(JSONSerialization.data(withJSONObject: value))
    }
    func testCompactQueryReturnsSharedLayoutWithoutEchoingUnknownInput() throws {
        let input = CompactBarPresentation.Request(providers: [.codex], action: .init(kind: "hide", component: "tps"))
        var wire = try envelope(input)
        wire["privateContent"] = "PRIVATE synthetic content"
        let bytes = try XCTUnwrap(EngineShellProjection.reply(decode(wire)))
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(reply["id"] as? String, "synthetic-projection")
        XCTAssertEqual(reply["protocolVersion"] as? Int, 1)
        XCTAssertEqual(reply["type"] as? String, "result")
        XCTAssertEqual(reply["ok"] as? Bool, true)
        let value = try JSONSerialization.data(withJSONObject: XCTUnwrap(reply["value"]))
        let output = try JSONDecoder().decode(CompactBarPresentation.Output.self, from: value)
        XCTAssertFalse((output.editorLeading + output.editorTrailing).contains("tps"))
        XCTAssertNoThrow(try JSONDecoder().decode(CompactIslandLayout.self, from: Data(output.layoutJSON.utf8)))
        XCTAssertNil(input.layout, "A projection edit cannot mutate the caller's saved layout")
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE synthetic content"))
    }
    func testFreshQuotaComponentRequestOmitsLegacyOptions() throws {
        var compact: [String: Any] = ["language": "en", "providers": ["deepseek"], "attached": false, "strip": false, "useQuotaComponents": true]
        func command() throws -> EngineCommand {
            try decode(["protocolVersion": 1, "id": "fresh", "method": "projectCompactBar", "params": ["shell": ["compact": compact]]])
        }
        let data = try XCTUnwrap(EngineShellProjection.reply(command()))
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let value = try XCTUnwrap(reply["value"] as? [String: Any])
        let json = try XCTUnwrap(value["configurationJSON"] as? String)
        XCTAssertEqual(CompactBarConfiguration.decode(json), .standard(enabled: [.deepseek]))
        compact.removeValue(forKey: "useQuotaComponents")
        XCTAssertThrowsError(try command())
    }

    func testTaskbarStartsFromTheMenuBarDefaultAndKeepsItsSavedLayout() throws {
        func project(_ compact: [String: Any]) throws -> CompactBarConfiguration? {
            let command = try decode(["protocolVersion": 1, "id": "taskbar", "method": "projectCompactBar",
                                      "params": ["shell": ["compact": compact, "taskbar": true]]])
            let data = try XCTUnwrap(EngineShellProjection.reply(command))
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let value = try XCTUnwrap(reply["value"] as? [String: Any])
            return (value["configurationJSON"] as? String).flatMap(CompactBarConfiguration.decode)
        }
        var compact: [String: Any] = ["language": "en", "providers": ["codex", "claude"], "attached": false, "strip": false, "useQuotaComponents": true]
        let initial = try XCTUnwrap(project(compact))
        XCTAssertEqual(initial, .menuBarStandard(enabled: [.codex, .claude]))
        XCTAssertEqual(initial.icons, .separate)
        XCTAssertFalse(initial.trailing.contains(.tps))
        compact["providers"] = [String]()
        XCTAssertEqual(try project(compact)?.quotaItems.count, 0, "With no service on, the default has no quota component")
        let saved = CompactBarConfiguration.standard(enabled: [.codex])
        compact["configuration"] = saved.json
        XCTAssertEqual(try project(compact), saved, "A saved taskbar layout is projected as it is")
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(initial.json.utf8)) as? [String: Any])
        legacy.removeValue(forKey: "icons")
        compact["configuration"] = String(decoding: try JSONSerialization.data(withJSONObject: legacy), as: UTF8.self)
        XCTAssertEqual(try project(compact)?.icons, .single, "A saved configuration without icons still uses One Icon")
    }

    func testQuotaComponentEditsRoundTripThroughTheShellProtocol() throws {
        let seed = CompactBarConfiguration.standard(enabled: [.codex])
        let id = try XCTUnwrap(seed.quotaItems.first?.rawValue)
        var request = CompactBarPresentation.Request(providers: [.codex, .claude], useQuotaComponents: true, configuration: seed.json)
        func edit(_ action: CompactBarPresentation.Action) throws -> CompactBarConfiguration {
            request.action = action
            let data = try XCTUnwrap(EngineShellProjection.reply(decode(envelope(request))))
            let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let output = try XCTUnwrap(result["value"] as? [String: Any])
            request.configuration = try XCTUnwrap(output["configurationJSON"] as? String)
            return try XCTUnwrap(request.configuration.flatMap(CompactBarConfiguration.decode))
        }
        XCTAssertEqual(try edit(.init(kind: "quota", component: id, field: "track", value: "two")).quotas[id]?.second?.provider, .claude)
        let swapped = try edit(.init(kind: "quota", component: id, offset: 0, field: "service", value: "claude"))
        XCTAssertEqual(swapped.quotas[id]?.services.map(\.provider), [.claude, .codex])
        XCTAssertEqual(try edit(.init(kind: "quota", component: id, offset: 1, field: "period", value: "5h")).quotas[id]?.second?.period, .fiveHour)
        XCTAssertEqual(try edit(.init(kind: "quota", component: id, field: "show", value: "numberOnly")).quotas[id]?.show, .numberOnly)
        XCTAssertEqual(try edit(.init(kind: "shared", field: "paceTick", value: "false")).shared.paceTick, false)
        XCTAssertEqual(try edit(.init(kind: "option", field: "multiRing", value: #""segments""#)).options.multiRing, .segments)
        XCTAssertEqual(try edit(.init(kind: "singleTask", value: "percent")).singleTask, .percent)
        for action in [CompactBarPresentation.Action(kind: "quota", component: id, field: "ringLayout", value: "single"),
                       .init(kind: "option", field: "multiRing", value: #""spiral""#), .init(kind: "option", field: "endMark", value: "1")] {
            request.action = action
            XCTAssertNil(EngineShellProjection.reply(try decode(envelope(request))), String(describing: action))
        }
    }

    func testUnknownPresentationOptionsAndOversizeCommandsAreRejected() throws {
        var wire = try envelope(.init(providers: [.codex]))
        var params = try XCTUnwrap(wire["params"] as? [String: Any])
        var shell = try XCTUnwrap(params["shell"] as? [String: Any])
        var compact = try XCTUnwrap(shell["compact"] as? [String: Any])
        var options = try XCTUnwrap(compact["options"] as? [String: Any])
        options["metric"] = "unknown"; compact["options"] = options; shell["compact"] = compact
        params["shell"] = shell; wire["params"] = params
        XCTAssertThrowsError(try decode(wire))
        XCTAssertThrowsError(try EngineCommand.decode(Data(repeating: 32, count: EngineProtocol.maximumCommandBytes + 1)))
    }
    func testMissingAndUnsupportedPresentationQueriesFailSafely() throws {
        let command = try decode(["protocolVersion": 1, "id": "synthetic", "method": "projectCompactBar"])
        XCTAssertNil(EngineShellProjection.reply(command))
        let unsupported = try decode(["protocolVersion": 1, "id": "synthetic", "method": "unknownProjection"])
        XCTAssertFalse(EngineShellProjection.methods.contains(unsupported.method))
        XCTAssertNil(EngineShellProjection.reply(unsupported))
    }
    func testPreferenceAcknowledgementBindsCompletePayloadWithoutEchoingIt() throws {
        var wire = try envelope(.init(layout: "{\"version\":9,\"leading\":[],\"trailing\":[]}", providers: [.codex]))
        wire["method"] = "validatePreferences"
        var params = try XCTUnwrap(wire["params"] as? [String: Any]), shell = try XCTUnwrap(params["shell"] as? [String: Any])
        shell["preferences"] = "{\"schemaVersion\":1,\"privateSyntheticField\":\"SYNTHETIC_NOT_ECHOED\"}"
        params["shell"] = shell; wire["params"] = params
        let data = try XCTUnwrap(EngineShellProjection.reply(decode(wire)))
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let value = try XCTUnwrap(result["value"] as? [String: Any]), digest = try XCTUnwrap(value["digest"] as? String)
        XCTAssertEqual(digest.count, 64); XCTAssertTrue(digest.allSatisfy { $0.isNumber || ("a"..."f").contains(String($0)) })
        XCTAssertNoThrow(try JSONDecoder().decode(CompactIslandLayout.self, from: Data(try XCTUnwrap(value["layoutJSON"] as? String).utf8)))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("SYNTHETIC_NOT_ECHOED"))
        shell["preferences"] = "{\"schemaVersion\":1,\"privateSyntheticField\":\"OTHER_SYNTHETIC\"}"
        params["shell"] = shell; wire["params"] = params
        let other = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(EngineShellProjection.reply(decode(wire)))) as? [String: Any])
        XCTAssertNotEqual((other["value"] as? [String: Any])?["digest"] as? String, digest)
    }
    func testPreferenceAcknowledgementAcceptsPayloadsUpToTheKeyLimit() throws {
        func reply(keys: Int) throws -> Data? {
            var object: [String: Any] = ["schemaVersion": 1]
            for index in 1..<keys { object["syntheticOption\(index)"] = index }
            var wire = try envelope(.init(providers: [.codex])); wire["method"] = "validatePreferences"
            var params = try XCTUnwrap(wire["params"] as? [String: Any]), shell = try XCTUnwrap(params["shell"] as? [String: Any])
            shell["preferences"] = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
            params["shell"] = shell; wire["params"] = params
            return EngineShellProjection.reply(try decode(wire))
        }
        XCTAssertNotNil(try reply(keys: EngineShellProjection.maximumPreferenceKeys))
        XCTAssertNil(try reply(keys: EngineShellProjection.maximumPreferenceKeys + 1))
    }
    func testMalformedOrFuturePreferenceAcknowledgementFailsWithoutChangingProjection() throws {
        for json in ["not JSON", "[]", "{}", "{\"schemaVersion\":999}"] {
            var wire = try envelope(.init(providers: [.codex])); wire["method"] = "validatePreferences"
            var params = try XCTUnwrap(wire["params"] as? [String: Any]), shell = try XCTUnwrap(params["shell"] as? [String: Any])
            shell["preferences"] = json; params["shell"] = shell; wire["params"] = params
            XCTAssertNil(EngineShellProjection.reply(try decode(wire)))
        }
    }

}
