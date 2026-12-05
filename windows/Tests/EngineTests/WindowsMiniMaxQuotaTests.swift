import CryptoKit
import Foundation
import FoundationNetworking
import WinSDK
import XCTest
@testable import PacerCore
@testable import PacerEngineSupport

final class WindowsMiniMaxQuotaTests: XCTestCase {
    private static let instant = Date(timeIntervalSince1970: 1_800_000_000)
    private func home() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    @discardableResult private func login(_ home: URL, region: MiniMaxQuota.Region = .en, expired: Bool = false) throws -> URL {
        let auth = home.appendingPathComponent("auth")
        let folder = auth.appendingPathComponent("prod/" + region.rawValue + "/mcode-public")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // MiniMax derives this key with Node's path.join on Windows.
        let path = home.path.replacingOccurrences(of: "/", with: "\\") + "\\auth"
        let hash = Data(SHA256.hash(data: Data((path + "\0mcode-public").utf8))).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
        let key = "com.minimax.mcode.oauth.prod." + region.rawValue + "\0" + hash
        let state: [String: Any] = ["schemaVersion": 2, "buildEnv": "prod", "region": region.rawValue, "status": "authenticated",
            "storeKind": "file", "clientId": "mcode-public", "audience": "agent-backend", "generation": 1]
        let record: [String: Any] = ["schemaVersion": 1, "generation": 1, "tokenType": "Bearer", "clientId": "mcode-public",
            "audience": "agent-backend", "scopes": ["agent.default"], "accessToken": "fixture",
            "expiresAtMs": (Self.instant.timeIntervalSince1970 + (expired ? -1 : 60)) * 1000]
        try JSONSerialization.data(withJSONObject: state).write(to: folder.appendingPathComponent("auth-state.json"))
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "records": [key: record]]).write(to: folder.appendingPathComponent("auth.json"))
        giveToUser(home)
        return folder
    }

    private func rejected(_ home: URL, reader: WindowsMiniMaxQuota? = nil, line: UInt = #line) async {
        let reader = reader ?? WindowsMiniMaxQuota(now: { Self.instant }, send: { _ in
            XCTFail("Invalid credentials reached the sender", line: line)
            throw URLError(.badURL)
        })
        do { _ = try await reader.read(home: home); XCTFail("Expected authentication to be required", line: line) }
        catch { XCTAssertEqual((error as? URLError)?.code, .userAuthenticationRequired, line: line) }
    }

    private actor Server {
        var count = 0
        func reply(_ request: URLRequest, region: MiniMaxQuota.Region) throws -> (Data, HTTPURLResponse) {
            let workspace = Data(#"{"workspace_id":12}"#.utf8)
            let routes: [MiniMaxQuota.Route] = [.identity, .workspace(user: "fixture"), .membership(user: "fixture", workspace: workspace),
                                               .remains(group: "group")]
            let responses = [#"{"userInfo":{"realUserID":"fixture"}}"#,
                #"{"workspaces":[{"workspace_type":0,"workspace_id":12,"op_group_id":"group"}]}"#,
                #"{"token_plan_tier":"Sample","opcredit_balance":"12.50","has_token_plan":true}"#,
                #"{"model_remains":[{"model_name":"general","current_interval_status":3}]}"#]
            guard routes.indices.contains(count) else { throw URLError(.badURL) }
            let expected = try MiniMaxQuota.makeRequest(routes[count], auth: .init(region: region, token: "fixture"), at: WindowsMiniMaxQuotaTests.instant)
            XCTAssertTrue(request.url?.absoluteString == expected.url.absoluteString)
            XCTAssertTrue(request.httpMethod == expected.method && request.httpBody == expected.body)
            XCTAssertTrue(request.allHTTPHeaderFields == expected.headers)
            defer { count += 1 }
            return (Data(responses[count].utf8), HTTPURLResponse(url: expected.url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    func testOneProductionLoginSendsSignedRequestsAndProjectsPlanCreditsAndUnlimitedQuota() async throws {
        for region in MiniMaxQuota.Region.allCases {
            let home = try home(), server = Server()
            let other = try login(home, region: region == .en ? .cn : .en)
            try Data(#"{"status":"anonymous"}"#.utf8).write(to: other.appendingPathComponent("auth-state.json"))
            try login(home, region: region)
            let reader = WindowsMiniMaxQuota(now: { Self.instant }, send: { try await server.reply($0, region: region) })
            let result = try await reader.read(home: home)
            let snapshot = try XCTUnwrap(result.snapshot)
            let grouped = EngineGroupedQuota(snapshot, provider: .miniMax, at: Self.instant)
            XCTAssertEqual(grouped.plan, "Sample"); XCTAssertEqual(grouped.credits, "12.50")
            XCTAssertEqual(grouped.details?.map(\.value), ["12.50", L10n.text("common.unlimited")])
            let count = await server.count
            XCTAssertEqual(count, 4)
        }
    }

    func testForwardSlashEnvironmentHomeWithTrailingSeparatorReadsNativeRecord() async throws {
        let root = try home(), server = Server()
        try login(root)
        let environment = ["MINIMAX_DATA_DIR": root.path.replacingOccurrences(of: "\\", with: "/") + "/"]
        let selected = WindowsHarnessApplication.inheritedHome(MiniMaxHarness.definition, environment: environment, userHome: root)
        let reader = WindowsMiniMaxQuota(now: { Self.instant }, send: { try await server.reply($0, region: .en) })
        let reading = try await reader.read(home: selected)
        XCTAssertNotNil(reading.snapshot)
        let count = await server.count
        XCTAssertEqual(count, 4)
    }

    func testAmbiguousAnonymousExpiredAndOversizeRecordsAreRejected() async throws {
        let home = try home()
        let en = try login(home), cn = try login(home, region: .cn)
        await rejected(home)
        for folder in [en, cn] {
            try Data(#"{"status":"anonymous"}"#.utf8).write(to: folder.appendingPathComponent("auth-state.json"))
        }
        await rejected(home)
        try login(home, expired: true)
        await rejected(home)
        for (file, limit) in [("auth-state.json", 32 << 10), ("auth.json", 64 << 10)] {
            try login(home)
            let target = en.appendingPathComponent(file)
            var bytes = try Data(contentsOf: target)
            bytes.append(Data(repeating: 32, count: limit + 1 - bytes.count))
            try bytes.write(to: target)
            await rejected(home)
        }
    }

    func testChangedLoginBeforeNextRequestAndAfterFinalReply() async throws {
        for changeAfter in [1, 4] {
            let home = try home(), folder = try login(home), server = Server()
            let reader = WindowsMiniMaxQuota(now: { Self.instant }, send: { request in
                let response = try await server.reply(request, region: .en)
                let count = await server.count
                if count == changeAfter {
                    let file = folder.appendingPathComponent("auth.json")
                    let text = try String(contentsOf: file, encoding: .utf8)
                    try Data(text.replacingOccurrences(of: "\"fixture\"", with: "\"replacement\"").utf8).write(to: file)
                }
                return response
            })
            await rejected(home, reader: reader)
            let count = await server.count
            XCTAssertEqual(count, changeAfter)
        }
    }

    func testHTTPStatusDistinguishesLoginFailureAndMissingSnapshot() async throws {
        let home = try home()
        try login(home)
        for status in [401, 403, 500] {
            let reader = WindowsMiniMaxQuota(now: { Self.instant }, send: { request in
                (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            })
            if status == 500 {
                let reading = try await reader.read(home: home)
                XCTAssertNil(reading.snapshot)
            } else { await rejected(home, reader: reader) }
        }
    }

    func testReparsePointIsRejected() async throws {
        let home = try home(), folder = try login(home)
        let file = folder.appendingPathComponent("auth.json"), target = home.appendingPathComponent("fixture.json")
        try FileManager.default.moveItem(at: file, to: target)
        guard CreateSymbolicLinkW(WindowsFiles.wide(file), WindowsFiles.wide(target), 2) != 0 else {
            if GetLastError() == ERROR_PRIVILEGE_NOT_HELD { throw XCTSkip("Creating a file symlink requires Developer Mode or symlink privilege") }
            return XCTFail("Could not create the fixture link")
        }
        await rejected(home)
    }

    func testAdministratorsOwnedRecordIsRejected() async throws {
        let home = try home(), folder = try login(home)
        let sid = UnsafeMutableRawPointer.allocate(byteCount: 68, alignment: MemoryLayout<UInt64>.alignment)
        defer { sid.deallocate() }
        var size: DWORD = 68
        guard CreateWellKnownSid(WinBuiltinAdministratorsSid, nil, sid, &size) else { return XCTFail("Missing Administrators SID") }
        var path = WindowsFiles.wide(folder.appendingPathComponent("auth.json"))
        let result = SetNamedSecurityInfoW(&path, SE_FILE_OBJECT, DWORD(OWNER_SECURITY_INFORMATION), sid, nil, nil, nil)
        if result == ERROR_PRIVILEGE_NOT_HELD || result == ERROR_ACCESS_DENIED || result == ERROR_INVALID_OWNER {
            throw XCTSkip("This token cannot assign the fixture to Administrators")
        }
        XCTAssertEqual(result, DWORD(ERROR_SUCCESS))
        await rejected(home)
    }
}
