import Foundation
import XCTest
@testable import PacerCore

final class CodexHookReportTests: XCTestCase {
    private let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-home", isDirectory: true)
    private var paths: CodexHookPathRule { HookProfile(home: cwd, set: .legacy).paths }

    private func row(_ key: String, trust: String = "trusted") -> [String: Any] {
        ["pluginId": CodexHookPlugin.id, "key": key, "enabled": true, "currentHash": "fixture", "trustStatus": trust]
    }

    private var rows: [[String: Any]] { CodexHookSet.legacy.stateKeys.map { row($0) } }

    private func scope(_ hooks: [[String: Any]], errors: [Any] = []) -> [String: Any] {
        ["cwd": cwd.path, "hooks": hooks, "errors": errors]
    }

    private func decode(_ scopes: [[String: Any]], truncated: Bool = false) throws -> CodexHookReport {
        let bytes = try JSONSerialization.data(withJSONObject: ["data": scopes, "truncated": truncated])
        return try CodexClient.decodeHookReport(bytes, home: cwd, paths: paths)
    }

    func testOnlyTheRequestedScopeAndPluginContributeRows() throws {
        var foreign = rows[0]
        foreign["pluginId"] = "another-plugin"
        foreign["key"] = "another-key"
        let report = try decode([["cwd": "/other"], ["cwd": "/elsewhere", "hooks": [], "errors": ["other"]],
                                 scope([foreign] + Array(rows.reversed()))])
        XCTAssertTrue(report.scopeFound)
        XCTAssertEqual(report.rows.map(\.key), Array(CodexHookSet.legacy.stateKeys.reversed()))
        XCTAssertEqual(report.rows.first?.currentHash, "fixture")
        XCTAssertEqual(report.errorCount, 0)
        XCTAssertEqual(report.classify(expected: .legacy), .running)
        XCTAssertEqual(report.classify(expected: .full), .missing)
        let absent = try decode([["cwd": "/other", "hooks": rows, "errors": []]])
        XCTAssertFalse(absent.scopeFound)
        XCTAssertEqual(absent.classify(expected: .legacy), .inconclusive)
    }

    func testErrorsMissingRowsDuplicatesAndTruncationCannotConfirmFailure() throws {
        let error = try decode([scope([], errors: [["message": "fixture"]])])
        XCTAssertEqual(error.errorCount, 1)
        XCTAssertEqual(error.classify(expected: .legacy), .inconclusive)
        let partial = Array(rows.dropLast())
        XCTAssertEqual(try decode([scope(partial, errors: [1])]).classify(expected: .legacy), .inconclusive)
        XCTAssertEqual(try decode([scope(partial)]).classify(expected: .legacy), .missing)
        XCTAssertEqual(try decode([scope(rows + [rows[0]])]).classify(expected: .legacy), .inconclusive)
        XCTAssertEqual(try decode([scope(partial + [rows[0]])]).classify(expected: .legacy), .inconclusive)
        XCTAssertEqual(try decode([scope(rows), scope([])]).classify(expected: .legacy), .inconclusive)
        XCTAssertEqual(try decode([scope(rows)], truncated: true).classify(expected: .legacy), .inconclusive)
        XCTAssertEqual(try decode([["cwd": cwd.path, "hooks": rows]]).classify(expected: .legacy), .inconclusive)
        XCTAssertThrowsError(try CodexClient.decodeHookReport(Data(#"{"data":["#.utf8), home: cwd, paths: paths))
    }

    func testExplicitPendingRowsAndUnknownOrAbsentFields() throws {
        var pending = rows
        pending[0]["enabled"] = false
        pending[1]["trustStatus"] = "modified"
        pending[2]["trustStatus"] = "untrusted"
        XCTAssertEqual(try decode([scope(pending)]).classify(expected: .legacy), .needsApproval(count: 3))
        for field in ["key", "enabled", "trustStatus", "currentHash", "pluginId"] {
            var incomplete = pending
            incomplete[3].removeValue(forKey: field)
            XCTAssertEqual(try decode([scope(incomplete)]).classify(expected: .legacy), .inconclusive, field)
        }
        pending[3]["trustStatus"] = "managed"
        XCTAssertEqual(try decode([scope(pending)]).classify(expected: .legacy), .inconclusive)
    }

    func testPendingCompactionHooksCountOnlyForTheFullSet() throws {
        let keys = CodexHookSet.full.stateKeys.filter { !CodexHookSet.legacy.stateKeys.contains($0) }
        let report = try decode([scope(keys.map { row($0, trust: "modified") } + rows)])
        XCTAssertEqual(report.classify(expected: .full), .needsApproval(count: 2))
        XCTAssertEqual(report.classify(expected: .legacy), .running)
    }

    func testFailureEncodingHasSixFieldsAndOnlyWhitelistedMethodsAndCodes() throws {
        for number in [-32601, -32603, -32600, -32602, -32700, -32000, 401] {
            let error = CodexClientError.server(method: "private-method", code: number, message: "private-message")
            let failure = CodexHookFailure(stage: .hooksList, error: error, elapsed: 0.125, attempt: 2)
            let bytes = try JSONEncoder().encode(failure)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(Set(json.keys), ["stage", "category", "method", "code", "elapsedMs", "attempt"])
            XCTAssertEqual(json["stage"] as? String, "hooksList")
            XCTAssertEqual(json["method"] as? String, "hooks/list")
            XCTAssertEqual(json["elapsedMs"] as? Int, 125)
            XCTAssertEqual(json["attempt"] as? Int, 2)
            if number == 401 { XCTAssertEqual(json["code"] as? String, "other") }
            else { XCTAssertEqual(json["code"] as? Int, number) }
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("private"))
            XCTAssertEqual(try JSONDecoder().decode(CodexHookFailure.self, from: bytes), failure)
        }
        let row = ModuleMonitoring.codex(executableFound: true, hooks: .checking, sessions: 0, opensCodex: true)
        XCTAssertEqual(row.state, .settingUp)
        XCTAssertFalse(row.needsUser)
        XCTAssertNil(row.action)
    }
}
