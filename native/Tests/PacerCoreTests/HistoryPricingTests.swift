import XCTest
@testable import PacerCore

final class HistoryPricingTests: XCTestCase {
    func testBoundariesWriteLifetimesSpeedAndAliases() throws {
        let pricing = try HistoryPricing.bundled()
        XCTAssertEqual(pricing.revision, "2026-12-21")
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
        XCTAssertFalse(HistoryWeight(raw: 100, usd: 1, incomplete: 1).eligible)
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
            (#""times": 3"#, #""times": 0"#), ("help.openai.com", "example.test"),
            (#""gpt-6.2-astra", "gpt-6.2-sol"]"#, #""gpt-6.2-astra", "gpt-6.2-luna"]"#),
            (#"["gpt-6.3-astra", "gpt-6.2-astra""#, #"["gpt-6.3-astra", "gpt-6.3-astra""#),
            (#""claude-opus-5-5", "claude-sonnet-5-5"]"#, #""claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]"#)
        ] {
            let invalid = table.replacingOccurrences(of: key, with: replacement)
            XCTAssertNotEqual(table, invalid)
            XCTAssertThrowsError(try HistoryPricing(data: Data(invalid.utf8)), key)
        }
    }

    func testNewestModelsAndAstraSixThreeAllowance() throws {
        let pricing = try HistoryPricing.bundled()
        XCTAssertEqual(pricing.newest(.codex).map { $0.id }, ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol"])
        XCTAssertEqual(pricing.newest(.codex).map { $0.times }, [3, 1, 1])
        XCTAssertEqual(pricing.newest(.claude).map { $0.id }, ["claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5"])
        XCTAssertEqual(pricing.newest(.claude).map { $0.times }, [1, 1, 1])
        var r = HistoryRequest(id: "r", at: 0, model: "gpt-6.3-astra",
                               tokens: .init(input: 100_000, read: 0, write: 0, output: 0), scope: "a")
        // The same API price as GPT-6.2 Astra counts a third against the plan.
        let weight = pricing.weight(r, provider: .codex)
        XCTAssertEqual(weight.usd, 0.8, accuracy: 1e-9)
        XCTAssertEqual(weight.quota, 0.8 / 3, accuracy: 1e-9)
        let newest = try XCTUnwrap(pricing.newestPrices(r, provider: .codex))
        XCTAssertEqual(newest.x, 0.8 / 3, accuracy: 1e-9)
        XCTAssertEqual(newest.y, 0.8, accuracy: 1e-9)
        XCTAssertEqual(newest.z, 0.2, accuracy: 1e-9)
        r.model = "gpt-6.2-astra"
        XCTAssertEqual(pricing.weight(r, provider: .codex).quota, 0.8, accuracy: 1e-9)
        r.model = "unpriced"
        XCTAssertNil(pricing.newestPrices(r, provider: .codex))
        XCTAssertEqual(pricing.weight(r, provider: .codex).quota, 0)
    }
}
