import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import PacerCore

final class NativeAccountReadTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let userAgent = "Fixture/1.0 (reader)"
    private func reply(_ read: NativeAccountRead, _ body: String, status: Int = 200, challenge: Bool = false) {
        read.receive(status: status, contentType: "application/json", challenge: challenge, authenticate: false, data: Data(body.utf8))
    }

    func testWalletUsesTheBrowserTokenDigestAndExistingHistoryDomain() throws {
        let read = NativeAccountRead(deepSeekToken: "fixture-token", alertBound: "4.5")
        XCTAssertEqual(read.step.path, "/api/v0/users/get_user_summary")
        XCTAssertEqual(read.step.headers?["Authorization"], "Bearer fixture-token")
        reply(read, #"{"data":{"biz_data":{"normal_wallets":[{"currency":"CNY","balance":"12.50"},{"currency":"USD","balance":100}],"bonus_wallets":[{"currency":"CNY","balance":2}],"total_available_token_estimation":"9000"}}}"#)
        let balance = try XCTUnwrap(read.step.wallet).balance(at: now)
        XCTAssertEqual(balance.total, 14.5)
        XCTAssertEqual(balance.granted, 2)
        XCTAssertEqual(balance.alertBound, 4.5)
        XCTAssertEqual(balance.tokenEstimation, 9000)
        let digest = "d07f963c2bb7a3cc74a910e51ca0075b194da412a93737881f105a55156a988f"
        XCTAssertEqual(balance.sessionFingerprint, digest)
        let salt = DeepSeekHistoryCredential(loadSalt: { Data(repeating: 7, count: 32) }, saveSalt: { _ in })
        XCTAssertEqual(salt.fingerprint(source: balance.source, identity: try XCTUnwrap(balance.sessionFingerprint)),
                       salt.fingerprint(source: .web, identity: digest))
    }

    func testDollarWalletCombinesGrantsAndUsesOnlyItsOwnAlert() throws {
        for line: String? in [nil, "2.50"] {
            let read = NativeAccountRead(deepSeekToken: "fixture-token", alertBound: "10", alertBoundUSD: line)
            reply(read, #"{"data":{"biz_data":{"normal_wallets":[{"currency":"USD","balance":"8.25"}],"bonus_wallets":[{"currency":"USD","balance":0.15}]}}}"#)
            let balance = try XCTUnwrap(read.step.wallet).balance(at: now)
            XCTAssertEqual(balance.currency, .usd)
            XCTAssertEqual(balance.total, 8.4, accuracy: 1e-9)
            XCTAssertEqual(balance.granted, 0.15)
            XCTAssertEqual(balance.alertBound, line == nil ? nil : 2.5)
        }
    }

    func testWalletReadsThroughTheQuotaTransportAndNeverFollowsALoginRedirect() async throws {
        let reader = NativeAccountRead(deepSeekToken: "fixture-token", alertBound: nil)
        let result = try await reader.read { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.absoluteString, "https://platform.deepseek.com/api/v0/users/get_user_summary")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            let redirect = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": "/login"]))
            return (Data(), redirect)
        }
        XCTAssertEqual(result.state, .browser)
        XCTAssertNil(result.headers)
    }

    func testNativeRejectionDistinguishesAuthenticationFromABlockedClient() {
        for (status, data, challenge, expected) in [
            (401, "", false, NativeAccountRead.Step.State.unauthorized),
            (403, #"{"message":"Unauthorized"}"#, false, .unauthorized),
            (200, #"{"data":{"biz_code":40003}}"#, false, .unauthorized),
            (403, #"{"message":"Forbidden"}"#, false, .browser),
            (403, "<html>verify</html>", false, .browser),
            (404, "<html>missing</html>", false, .offline),
            (200, "<html>verify</html>", false, .browser),
            (200, "{}", true, .browser),
            (200, "{}", false, .invalid)
        ] {
            let read = NativeAccountRead(deepSeekToken: "fixture-token", alertBound: nil)
            reply(read, data, status: status, challenge: challenge)
            XCTAssertEqual(read.step.state, expected)
        }
    }

    func testTransientStatusesUseTransportFailureEvenWithAChallengeOrAuthErrorBody() {
        for status in [408, 429, 500, 502, 503, 504, 599] {
            for body in ["<html>temporarily unavailable</html>", #"{"code":401}"#] {
                for challenge in [false, true] {
                    let wallet = NativeAccountRead(deepSeekToken: "fixture-token", alertBound: nil)
                    reply(wallet, body, status: status, challenge: challenge)
                    XCTAssertEqual(wallet.step.state, .offline, "HTTP \(status)")
                    let credits = NativeAccountRead(workBuddyChina: true, selectedAccount: nil, userAgent: userAgent)
                    reply(credits, body, status: status, challenge: challenge)
                    XCTAssertEqual(credits.step.path, "/billing/meter/get-user-resource-summary")
                    reply(credits, body, status: status, challenge: challenge)
                    XCTAssertEqual(credits.step.state, .offline)
                }
            }
        }
    }

    func testWorkBuddyRequiresTheExactPrintableBrowserUserAgent() {
        let invalid: [String?] = [nil, "", "a\tb", "a\u{7f}", "a\u{e9}", " a", "a ", String(repeating: "a", count: 513)]
        for agent in invalid {
            let read = NativeAccountRead(workBuddyChina: true, selectedAccount: nil, userAgent: agent)
            XCTAssertEqual(read.step.state, .browser)
            XCTAssertNil(read.step.path)
        }
        for agent in ["~", String(repeating: "a", count: 512)] {
            let read = NativeAccountRead(workBuddyChina: true, selectedAccount: nil, userAgent: agent)
            XCTAssertEqual(read.step.state, .request)
            XCTAssertTrue(read.step.headers?["User-Agent"] == agent)
        }
    }

    func testPersonalBillChoosesHighestPlanAndReconcilesBothDetailPages() throws {
        let read = NativeAccountRead(workBuddyChina: false, selectedAccount: "personal", userAgent: userAgent, now: now)
        XCTAssertEqual(read.origin.host, "www.workbuddy.ai")
        XCTAssertEqual(read.step.path, "/console/accounts")
        XCTAssertTrue(read.step.headers?["User-Agent"] == userAgent)
        reply(read, #"{"data":{"accounts":[{"type":"enterprise","enterpriseId":"team","lastLogin":"today"},{"type":"personal","uid":"personal"}]}}"#)
        XCTAssertEqual(read.step.path, "/billing/meter/get-user-resource-summary")
        XCTAssertTrue(read.step.headers?["User-Agent"] == userAgent)
        reply(read, """
        {"code":0,"data":{"IsPaidUser":true,"SubscriptionPackageCode":"TCACA_code_043_base","SubscriptionPackageName":"Plan","Packages":[
        {"CapacityUnit":"credits","PackageCode":"TCACA_code_002_basic","CycleRemainCapacity":100,"CycleTotalCapacity":100},
        {"CapacityUnit":"credits","PackageCode":"TCACA_code_043_base","CycleRemainCapacity":"60","CycleTotalCapacity":90,"CycleUsedCapacity":28,"CycleFrozenCapacity":2},
        {"CapacityUnit":"credits","PackageCode":"TCACA_code_009_extra","CycleRemainCapacity":20,"CycleTotalCapacity":40}]}}
        """)
        XCTAssertEqual(read.step.path, "/billing/meter/get-user-resource-paid-packages")
        XCTAssertEqual(read.step.parallelDetail?.path, "/billing/meter/get-user-resource-free-packages")
        XCTAssertTrue(read.step.headers?["User-Agent"] == userAgent)
        XCTAssertTrue(read.step.parallelDetail?.headers["User-Agent"] == userAgent)
        reply(read, """
        {"code":0,"data":{"TotalCount":2,"Accounts":[
        {"PackageCode":"TCACA_code_043_base","CycleEndTime":1800000600000},
        {"ResourceId":"same","PackageCode":"TCACA_code_009_extra","CycleCapacityRemainPrecise":20,"DeductionEndTime":1800001200000}]}}
        """)
        XCTAssertEqual(read.step.path, "/billing/meter/get-user-resource-free-packages")
        XCTAssertTrue(read.step.headers?["User-Agent"] == userAgent)
        reply(read, #"{"code":0,"data":{"Accounts":[{"ResourceId":"same","PackageCode":"TCACA_code_009_extra","CycleCapacityRemainPrecise":20,"DeductionEndTime":1800001200000}]}}"#)
        let credits = try XCTUnwrap(read.step.credits)
        XCTAssertEqual(credits.remaining, 80)
        XCTAssertEqual(credits.total, 130)
        XCTAssertEqual(credits.reserved, 2)
        XCTAssertEqual(credits.cycle?.used, 28)
        XCTAssertEqual(credits.cycle?.reset, 1_800_000_601)
        XCTAssertEqual(credits.expiration?.credits, 20)
        XCTAssertEqual(credits.expiration?.at, 1_800_001_200)
        XCTAssertEqual(credits.groups?.map(\.kind), [.planBase, .topUp])
    }

    func testParallelDetailTransportSendsTheBrowserUserAgent() async throws {
        let read = NativeAccountRead(workBuddyChina: true, selectedAccount: nil, userAgent: userAgent)
        reply(read, "{}")
        reply(read, """
        {"code":0,"data":{"Packages":[{"CapacityUnit":"credits","PackageCode":"TCACA_code_009_extra","CycleRemainCapacity":1,"CycleTotalCapacity":1}]}}
        """)
        XCTAssertNotNil(read.step.parallelDetail?.path)
        let result = try await read.read { [userAgent] request in
            XCTAssertTrue(request.value(forHTTPHeaderField: "User-Agent") == userAgent)
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                         headerFields: ["Content-Type": "application/json"]))
            return (Data("{}".utf8), response)
        }
        XCTAssertEqual(result.state, .ready)
    }

    func testEnterpriseUsesSelectedOrLastLoginAndKeepsARejectedBillOutOfPersonalCredits() throws {
        let list = #"{"data":{"accounts":[{"type":"personal","uid":"one"},{"enterpriseId":"team","lastLogin":"2026-11-16 09:00:00"}]}}"#
        for selected in ["team", nil] as [String?] {
            let read = NativeAccountRead(workBuddyChina: true, selectedAccount: selected, userAgent: userAgent, now: now)
            XCTAssertEqual(read.origin.host, "www.workbuddy.cn")
            reply(read, list)
            XCTAssertEqual(read.step.headers?["X-Enterprise-Id"], "team")
            XCTAssertTrue(read.step.headers?["User-Agent"] == userAgent)
            XCTAssertEqual(read.step.path, "/billing/meter/get-enterprise-user-usage")
            reply(read, #"{"code":0,"data":{"credit":250,"limitNum":1000,"exclusiveGift":{"hasGift":true,"usedCredits":50,"totalCredits":200},"cycleEndTime":"2030-01-01 00:00:00"}}"#)
            let credits = try XCTUnwrap(read.step.credits)
            XCTAssertEqual(credits.remaining, 900)
            XCTAssertEqual(credits.total, 1200)
            XCTAssertEqual(credits.cycle?.reset, 1_893_427_201)
            XCTAssertEqual(credits.groups?.map(\.kind), [.planBase, .planBonus])
        }
        let read = NativeAccountRead(workBuddyChina: true, selectedAccount: "team", userAgent: userAgent)
        reply(read, list)
        reply(read, #"{"code":"401"}"#)
        XCTAssertEqual(read.step.state, .unauthorized)
        XCTAssertNil(read.step.path)
    }
}
