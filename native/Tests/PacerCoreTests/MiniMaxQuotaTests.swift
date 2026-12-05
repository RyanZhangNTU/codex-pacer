import CryptoKit
import Foundation
import XCTest
@testable import PacerCore

final class MiniMaxQuotaTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let remains = Data(#"{"data":{"model_remains":[{"model_name":"video","current_interval_remaining_percent":99},{"model_name":"general","current_interval_total_count":40,"current_interval_usage_count":10,"remains_time":60000,"current_weekly_remaining_percent":72}]}}"#.utf8)

    func testMD5MatchesRFC1321AppendixA5() {
        let vectors = [
            ("", "d41d8cd98f00b204e9800998ecf8427e"),
            ("a", "0cc175b9c0f1b6a831c399e269772661"),
            ("abc", "900150983cd24fb0d6963f7d28e17f72"),
            ("message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
            ("abcdefghijklmnopqrstuvwxyz", "c3fcd3d76192e4007dfb496cca67e13b"),
            ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "d174ab98d277d9f5a5611c2c9f419d9f"),
            (String(repeating: "1234567890", count: 8), "57edf4a22be3c955ac49da2e2107b67a")
        ]
        for (input, expected) in vectors {
            XCTAssertEqual(CompletionDismissalStore.hex(MD5.hash(input.utf8)), expected, input)
        }
    }

    func testFullRequestsMatchOriginalMacBuilderForBothRegions() throws {
        let instant = Date(timeIntervalSince1970: 1_800_000_000.125)
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 20_700))
        let user = "u+7 &/北京"
        let workspace = Data(#"{"workspace_id":"work/北京"}"#.utf8)
        let standard = ["Authorization": "Bearer fixture", "Accept": "application/json", "Accept-Encoding": "identity"]

        func signedHeaders(yy: String, signature: String) -> [String: String] {
            var headers = standard
            headers["Content-Type"] = "application/json"
            headers["x-timestamp"] = "1800000000"
            headers["x-signature"] = signature
            headers["yy"] = yy
            return headers
        }

        // Captured before moving signing out of MacMiniMaxQuota.
        let regions: [(region: MiniMaxQuota.Region, matrix: String, plan: String, lang: String,
                       identityYY: String, workspaceYY: String, membershipYY: String)] = [
            (.en, "https://agent.minimax.io", "https://platform.minimax.io", "en",
             "e7d430923412f27f178c5c70cc34b065", "665cdabd02664cca3732595e4c9c2089", "1dc8c2467800932fdc1ebcd1a5a29737"),
            (.cn, "https://agent.minimax.cn", "https://www.minimaxi.com", "zh",
             "ad9aff8fdcdf19758521fc7bf4f50b1a", "464cf9c0b7edb4258eb15caf0c6a9efb", "f0f3e40cdbfa3a8af7c6c160e329f3df")
        ]
        for fixture in regions {
            let auth = MiniMaxQuota.Credential(region: fixture.region, token: "fixture")
            func check(_ route: MiniMaxQuota.Route, url: String, method: String, body: Data?,
                       headers: [String: String], line: UInt = #line) throws {
                let request = try MiniMaxQuota.makeRequest(route, auth: auth, at: instant, timeZone: zone)
                XCTAssertEqual(request.url.absoluteString, url, line: line)
                XCTAssertEqual(request.method, method, line: line)
                XCTAssertEqual(request.body, body, line: line)
                XCTAssertEqual(request.headers, headers, line: line)
            }
            let query = "?device_platform=web&biz_id=3&app_id=3001&version_code=22201&unix=1800000000125&timezone_offset=20700"
                + "&sys_language=\(fixture.lang)&lang=\(fixture.lang)&device_id=0&user_id="
            let suffix = "&client=desktop&region=\(fixture.region.rawValue)&is_desktop=1"
            let userQuery = query + "u+7%20%26/%E5%8C%97%E4%BA%AC" + suffix
            try check(.identity, url: fixture.matrix + "/v1/api/user/info" + query + "0" + suffix, method: "GET", body: nil,
                      headers: signedHeaders(yy: fixture.identityYY, signature: "1d6aa390eab991e912a0043707d284d8"))
            try check(.workspace(user: user), url: fixture.matrix + "/matrix/api/v1/user/get_user_extra_info" + userQuery,
                      method: "POST", body: Data("{}".utf8),
                      headers: signedHeaders(yy: fixture.workspaceYY, signature: "8831c467e8e076516af22ae8d90f9eaf"))
            try check(.membership(user: user, workspace: workspace), url: fixture.matrix + "/matrix/api/v1/commerce/get_membership_info" + userQuery,
                      method: "POST", body: workspace,
                      headers: signedHeaders(yy: fixture.membershipYY, signature: "f296e61085038fee53aa791f546e023d"))
            var groupHeaders = standard
            groupHeaders["X-Group-Id"] = "group-7"
            try check(.remains(group: "group-7"), url: fixture.plan + "/v1/api/openplatform/coding_plan/remains?business=Agent&device_platform=desktop",
                      method: "GET", body: nil, headers: groupHeaders)
        }
    }

    func testOnlyTextPoolUsesRemainingCountsAndVerifiedResets() throws {
        let result = try MiniMaxQuota.decodeWindows(remains, at: now)
        XCTAssertEqual(result.map(\.remainingPercent), [25,72])
        XCTAssertEqual(result.map(\.resetsAt), [now.addingTimeInterval(60),nil])
        let unlimited = Data(#"{"model_remains":[{"model_name":"general","current_interval_status":3}]}"#.utf8)
        let window = try XCTUnwrap(MiniMaxQuota.decodeWindows(unlimited, at: now).first)
        XCTAssertEqual(window.unlimited, true); XCTAssertNil(window.remainingPercent)
        for bad in ["{}", #"{"base_resp":{"status_code":9},"model_remains":[]}"#,
                    #"{"model_remains":[{"model_name":"video","current_interval_remaining_percent":50}]}"#,
                    #"{"model_remains":[{"model_name":"general","current_weekly_remaining_percent":105}]}"#] {
            XCTAssertThrowsError(try MiniMaxQuota.decodeWindows(Data(bad.utf8), at: now))
        }
    }

    func testCredentialIsBoundToProfileRegionLoginAndGeneration() throws {
        let home = URL(fileURLWithPath: "/fixture/profile/auth")
        let hash = Data(SHA256.hash(data: Data((home.path + "\0mcode-public").utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let state: [String: Any] = ["schemaVersion":2,"buildEnv":"prod","region":"cn","status":"authenticated","storeKind":"file",
            "clientId":"mcode-public","audience":"agent-backend","generation":4]
        let credential: [String: Any] = ["schemaVersion":1,"generation":4,"tokenType":"Bearer","clientId":"mcode-public","audience":"agent-backend",
            "scopes":["agent.default"],"expiresAtMs":(now.timeIntervalSince1970 + 30) * 1000,"accessToken":"fixture"]
        let key = "com.minimax.mcode.oauth.prod.cn\0" + hash
        let record = try JSONSerialization.data(withJSONObject: ["schemaVersion":1,"records":[key:credential]])
        func parse(_ changes: [String: Any] = [:], region: MiniMaxQuota.Region = .cn, instant: Date? = nil) throws -> MiniMaxQuota.Credential {
            try MiniMaxQuota.credential(state: JSONSerialization.data(withJSONObject: state.merging(changes) { _,v in v }),
                                        record: record, region: region, authHome: home, now: instant ?? now)
        }
        XCTAssertEqual(try parse().region.planHost, "www.minimaxi.com")
        XCTAssertThrowsError(try parse(region: .en))
        XCTAssertThrowsError(try parse(["generation":5]))
        XCTAssertThrowsError(try parse(["status":"logging_out"]))
        XCTAssertThrowsError(try parse(instant: now.addingTimeInterval(31)))
    }

    func testCredentialKeyUsesExactWindowsAuthPath() throws {
        let state = Data(#"""
            {"schemaVersion":2,"buildEnv":"prod","region":"en","status":"authenticated","storeKind":"file",
             "clientId":"mcode-public","audience":"agent-backend","generation":1}
            """#.utf8)
        // Node's SHA-256 base64url digest for the native auth path, NUL and client ID.
        let record = Data(#"""
            {"schemaVersion":1,"records":{"com.minimax.mcode.oauth.prod.en\u0000i8CJxjKQu39W8EOXgoYCPOChASZhnPEgxhoTT8R6ly4":{
             "schemaVersion":1,"generation":1,"tokenType":"Bearer","clientId":"mcode-public","audience":"agent-backend",
             "scopes":["agent.default"],"expiresAtMs":1800000060000,"accessToken":"fixture"}}}
            """#.utf8)
        let credential = try MiniMaxQuota.credential(state: state, record: record, region: .en, authPath: #"d:\MiniMax Fixture\auth"#, now: now)
        XCTAssertEqual(credential.region, .en)
        XCTAssertThrowsError(try MiniMaxQuota.credential(state: state, record: record, region: .en, authPath: "d:/MiniMax Fixture/auth", now: now)) {
            XCTAssertEqual(($0 as? URLError)?.code, .userAuthenticationRequired)
        }
    }

    func testPersonalWorkspaceSuppliesGroupAndSeparateAccountPoints() async throws {
        let snapshot = try await MiniMaxQuota.fetch(now: { self.now }) { route in
            switch route {
            case .identity: return Data(#"{"data":{"userInfo":{"realUserID":"test-user"}}}"#.utf8)
            case .workspace(let user):
                XCTAssertEqual(user, "test-user")
                return Data(#"{"data":{"workspaces":[{"workspace_type":1,"workspace_id":0},{"workspace_type":0,"workspace_id":123,"op_group_id":"fixture-group"}]}}"#.utf8)
            case .membership(_, let payload):
                XCTAssertEqual(String(decoding: payload, as: UTF8.self), #"{"workspace_id":123}"#)
                return Data(#"{"has_token_plan":true,"op_credit_summary":{"total_remaining_amount":"12.50"}}"#.utf8)
            case .remains(let group):
                XCTAssertEqual(group, "fixture-group")
                return remains
            }
        }
        XCTAssertNil(snapshot.accountScope)
        XCTAssertEqual(snapshot.credits?.amount, 12.5)
        XCTAssertEqual(snapshot.windows.count, 2)
    }

    private actor Source {
        var index = 0
        let snapshot: QuotaSnapshot
        var last: LocalHarnessQuotaState?
        init(_ snapshot: QuotaSnapshot) { self.snapshot = snapshot }
        func read() throws -> MiniMaxQuota.Reading {
            defer { index += 1 }
            switch index {
            case 0: return .init(scope: "a", snapshot: snapshot)
            case 1: return .init(scope: "a", snapshot: nil)
            case 2: return .init(scope: "b", snapshot: nil)
            default: throw URLError(.userAuthenticationRequired)
            }
        }
        func add(_ value: LocalHarnessQuotaState) { last = value }
    }
    func testFailedReadsKeepOnlySameLoginAndCaptureTime() async throws {
        let source = Source(DemoScenario.miniMaxQuota(at: now)), instant = now
        let coordinator = MiniMaxQuotaCoordinator(home: FileManager.default.temporaryDirectory, read: { _ in try await source.read() },
            clock: { instant }, output: { state, _ in await source.add(state) })
        await coordinator.refresh(expanded: true, force: true)
        await coordinator.refresh(expanded: true, force: true)
        let same = await source.last
        XCTAssertEqual(same?.snapshot?.capturedAt, now); XCTAssertNotNil(same?.error)
        await coordinator.refresh(expanded: true, force: true)
        let other = await source.last
        XCTAssertNil(other?.snapshot)
        await coordinator.refresh(expanded: true, force: true)
        let signedOut = await source.last
        XCTAssertNil(signedOut?.snapshot)
    }
}
