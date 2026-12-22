import XCTest
@testable import PacerCore

final class HistoryPricingTests: XCTestCase {
    func testBoundariesWriteLifetimesSpeedAndAliases() throws {
        let pricing = try HistoryPricing.bundled()
        XCTAssertEqual(pricing.revision, "2026-12-22")
        var r = HistoryRequest(id: "1", at: 0, model: "claude-haiku-5-5", tokens: .init(input: 9000, read: 90000,
            write: 1000, write5m: 200, write1h: 800, output: 99))
        func check(_ provider: AgentProvider, _ weight: Double, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(pricing.weight(r, provider: provider).usd, weight / 1e6, accuracy: 1e-11, file: file, line: line)
        }
        check(.claude, 900 + 900 + 25 + 160 + 49.5)
        r.tokens.input = 9001
        check(.claude, 4500.5 + 4500 + 125 + 800 + 247.5)
        r.speed = .fast
        check(.claude, 4500.5 + 4500 + 125 + 800 + 247.5)
        r.model = "claude-mythos-5-2[1m]"
        check(.claude, 2 * (72008 + 18000 + 2000 + 12800 + 3960))
        r.model = "claude-fable-5-2-20261217"
        r.speed = .standard
        check(.claude, 72008 + 18000 + 2000 + 12800 + 3960)
        r.tokens.write1h = nil
        XCTAssertFalse(pricing.weight(r, provider: .claude).eligible)
        r.tokens = .init(input: 50000, read: 220000, write: 2000, output: 1000)
        r.model = "gpt-6.3-astra"; r.speed = .unspecified
        check(.codex, 52000 * 8 + 220000 * 0.4 + 40000)
        r.tokens.read = 220001
        check(.codex, 52000 * 16 + 220001 * 0.8 + 60000)
        r.speed = .fast
        check(.codex, 2 * (52000 * 16 + 220001 * 0.8 + 60000))
        r.model = "gpt-6.2-sol"
        check(.codex, 2 * (52000 * 4 + 220001 * 0.2 + 15000))
        XCTAssertFalse(pricing.weight(r, provider: .claude).eligible)
        r.model = "gpt-6.2-sol-unknown"
        XCTAssertEqual(pricing.weight(r, provider: .codex).unknown, 273001)
        XCTAssertTrue(HistoryWeight(raw: 100, unknown: 2, usd: 1).eligible)
        XCTAssertFalse(HistoryWeight(raw: 100, unknown: 3, usd: 1).eligible)
        XCTAssertTrue(HistoryWeight(raw: 100, usd: 1, incomplete: 1).eligible)
    }
    func testRejectMissingProvenanceDuplicatesAndMalformedTiers() throws {
        let path = try XCTUnwrap(L10n.sharedResourceBundle.url(forResource: "history-pricing-v1", withExtension: "json"))
        let table = try String(contentsOf: path, encoding: .utf8)
        for (key, replacement) in [
            (#""schema": 1"#, #""schema": 2"#), ("USD", "CNY"), ("perMillionTokens", "perToken"),
            ("2026-12-17", "2026-02-31"), ("platform.claude.com", "example.test"),
            (#""checked""#, #""unchecked""#), (#""fastMultiplier": 2"#, #""fastMultiplier": 0"#),
            ("claude-mythos-5-2", "claude-fable-5-2"), ("claude-mythos-5-2", "claude-fable-5-2-20260101"),
            (#""cacheRead": 0.2"#, #""cacheRead": -1"#), (#""cacheWrite1h""#, #""missing""#),
            (#""countsCache": true"#, #""countsCache": false"#), ("272000", "0"),
            (#""times": 3"#, #""times": 0"#), ("help.openai.com", "example.test"), ("support.claude.com", "example.test"),
            (#""times": 2,"#, #""times": 0,"#), (#""from": "2026"#, #""from": "2028"#), ("2027-01-04T00:00:00Z", "January 3"),
            (#""provider": "claude", "from""#, #""provider": "deepseek", "from""#),
            // Two promotions of one service can't run at once.
            (#""promotions": ["#, #""promotions": [{ "provider": "claude", "from": "2027-01-03T00:00:00Z", "until": "2027-02-01T00:00:00Z", "allowance": { "times": 2, "url": "https://support.claude.com/en", "checked": "2026-12-22" } },"#),
            (#""gpt-6.2-astra", "gpt-6.2-sol"]"#, #""gpt-6.2-astra", "gpt-6.2-luna"]"#),
            (#"["gpt-6.3-astra", "gpt-6.2-astra""#, #"["gpt-6.3-astra", "gpt-6.3-astra""#),
            (#""claude-opus-5-6", "claude-sonnet-5-6"]"#, #""claude-opus-5-6", "claude-sonnet-5-6", "claude-haiku-5-5"]"#)
        ] {
            let invalid = table.replacingOccurrences(of: key, with: replacement)
            XCTAssertNotEqual(table, invalid)
            XCTAssertThrowsError(try HistoryPricing(data: Data(invalid.utf8)), key)
        }
    }

    func testNewestModelsAndAstraSixThreeAllowance() throws {
        let pricing = try HistoryPricing.bundled()
        XCTAssertEqual(pricing.newest(.codex, at: 0).map { $0.id }, ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol"])
        XCTAssertEqual(pricing.newest(.codex, at: 0).map { $0.times }, [3, 1, 1])
        XCTAssertEqual(pricing.newest(.claude, at: 0).map { $0.id }, ["claude-fable-5-2", "claude-opus-5-6", "claude-sonnet-5-6"])
        XCTAssertEqual(pricing.newest(.claude, at: 0).map { $0.times }, [0.5, 1, 1])
        var r = HistoryRequest(id: "r", at: 0, model: "gpt-6.3-astra",
                               tokens: .init(input: 100_000, read: 0, write: 0, output: 0), scope: "a")
        // The same API price as GPT-6.2 Astra counts a third against the plan.
        let weight = pricing.weight(r, provider: .codex)
        XCTAssertEqual(weight.usd, 0.8, accuracy: 1e-9)
        XCTAssertEqual(weight.quota, 0.8 / 3, accuracy: 1e-9)
        let newest = try XCTUnwrap(pricing.newestPrices(r, provider: .codex))
        XCTAssertEqual(newest.x, 0.8, accuracy: 1e-9)
        XCTAssertEqual(newest.y, 0.8, accuracy: 1e-9)
        XCTAssertEqual(newest.z, 0.2, accuracy: 1e-9)
        r.model = "gpt-6.2-astra"
        XCTAssertEqual(pricing.weight(r, provider: .codex).quota, 0.8, accuracy: 1e-9)
        r.model = "unpriced"
        XCTAssertNil(pricing.newestPrices(r, provider: .codex))
        XCTAssertEqual(pricing.weight(r, provider: .codex).quota, 0)
    }

    func testFableAndTheHolidayPromotionChangePlanUsageButNotPrices() throws {
        let pricing = try HistoryPricing.bundled()
        // December 21, 11:30 to January 3, 16:00 Pacific Time.
        let from = 1_797_881_400_000, until = 1_799_020_800_000
        func weight(_ provider: AgentProvider, _ model: String, _ at: Int) -> HistoryWeight {
            pricing.weight(HistoryRequest(id: "r", at: at, model: model,
                tokens: .init(input: 100_000, read: 0, write: 0, output: 0), scope: "a"), provider: provider)
        }
        for (model, price, usual) in [("claude-opus-5-6", 0.4, 0.4), ("claude-haiku-5-5", 0.01, 0.01), ("claude-fable-5-2", 0.8, 1.6)] {
            for (at, share) in [(from - 1, 1.0), (from, 0.5), (until - 1, 0.5), (until, 1)] {
                let value = weight(.claude, model, at)
                XCTAssertEqual(value.usd, price, accuracy: 1e-9)
                XCTAssertEqual(value.quota, usual * share, accuracy: 1e-9)
            }
        }
        XCTAssertEqual(weight(.codex, "gpt-6.2-astra", from).quota, 0.8, accuracy: 1e-9)
        XCTAssertEqual(pricing.newest(.claude, at: from).map { $0.times }, [1, 2, 2])
        XCTAssertEqual(pricing.newest(.claude, at: until).map { $0.times }, [0.5, 1, 1])
        XCTAssertEqual(pricing.newest(.codex, at: from).map { $0.times }, [3, 1, 1])
        // Rewriting an expired cache costs the plan half as much, too.
        var r = HistoryRequest(id: "r", at: from - 1, model: "claude-opus-5-6",
                               tokens: .init(input: 0, read: 0, write: 100_000, write5m: 0, write1h: 100_000, output: 0), scope: "a")
        let usual = try XCTUnwrap(pricing.rewritePremium(r, provider: .claude, reused: 100_000))
        XCTAssertEqual(usual, 0.78, accuracy: 1e-9)
        r = HistoryRequest(id: "r", at: from, model: r.model, tokens: r.tokens, scope: "a")
        XCTAssertEqual(try XCTUnwrap(pricing.rewritePremium(r, provider: .claude, reused: 100_000)), usual / 2, accuracy: 1e-9)
    }
}
