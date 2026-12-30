import XCTest
@testable import PacerCore

final class HistoryPricingTests: XCTestCase {
    func testBoundariesWriteLifetimesSpeedAndAliases() throws {
        let pricing = try HistoryPricing.bundled()
        XCTAssertEqual(pricing.revision, "2026-12-26")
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
        XCTAssertNil(pricing.share(r, provider: .claude, point: 1).shown)
        r.tokens = .init(input: 50000, read: 220000, write: 2000, output: 1000)
        r.model = "gpt-6.3-astra"; r.speed = .unspecified
        check(.codex, 52000 * 8 + 220000 * 0.4 + 40000)
        r.tokens.read = 220001
        check(.codex, 52000 * 16 + 220001 * 0.8 + 60000)
        r.speed = .fast
        check(.codex, 2 * (52000 * 16 + 220001 * 0.8 + 60000))
        r.model = "gpt-6.2-sol"
        check(.codex, 2 * (52000 * 4 + 220001 * 0.2 + 15000))
        XCTAssertNil(pricing.share(r, provider: .claude, point: 1).shown)
        r.model = "gpt-6.2-sol-unknown"
        XCTAssertEqual(pricing.weight(r, provider: .codex).unknown, 273001)
        // A request that reported only its output doesn't hide the rest.
        r.model = "gpt-6.2-sol"; r.speed = .standard; r.tokens = .init(input: 98, read: 0, write: 0, output: 0)
        var share = pricing.share(r, provider: .codex, point: 1e-6)
        r.tokens = .init(output: 100)
        share.add(pricing.share(r, provider: .codex, point: 1e-6))
        XCTAssertNotNil(share.shown)
        share.add(.init(tokens: 2, unpriced: 2))
        XCTAssertNotNil(share.shown)
        share.add(.init(tokens: 1, unpriced: 1))
        XCTAssertNil(share.shown)
    }
    func testRejectMissingProvenanceDuplicatesAndMalformedTiers() throws {
        let path = try XCTUnwrap(L10n.sharedResourceBundle.url(forResource: "history-pricing-v1", withExtension: "json"))
        let table = try String(contentsOf: path, encoding: .utf8)
        for (key, replacement) in [
            (#""schema": 1"#, #""schema": 2"#), ("USD", "CNY"), ("perMillionTokens", "perToken"),
            ("2026-12-23", "2026-02-31"), ("platform.claude.com", "example.test"),
            ("https://developers.openai.com/api/docs/models/", "https://example.test/"),
            (#""checked""#, #""unchecked""#), (#""fastMultiplier": 2"#, #""fastMultiplier": 0"#),
            (#""ultrafastMultiplier": 3"#, #""ultrafastMultiplier": 0"#), (#""ultrafastMultiplier": 6"#, #""ultrafastMultiplier": 101"#),
            (#""fast": 2.5"#, #""fast": -1"#), (#""ultrafast": 8"#, #""ultrafast": 0"#),
            (#""ultrafast": 6"#, #""missing": 6"#), ("learn.chatgpt.com", "example.test"),
            (#"speed-multipliers", "checked": "2026-12-26"#, #"speed-multipliers", "checked": "2026-12-27"#),
            ("2027-03-01T08:00:00Z", "invalid"),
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

    func testCodexSpeedInAPIValueAndIncludedUsage() throws {
        let pricing = try HistoryPricing.bundled()
        let change = try XCTUnwrap(SessionActivity.parseDate("2027-03-01T08:00:00Z")).historyMS
        let models: [(String, Double, Double, Double, Double)] = [
            // Fast API and plan, then Ultrafast API (before March) and plan.
            ("gpt-6.3-astra", 2, 2, 1, 1), ("gpt-6.2-astra", 2, 2, 3, 6), ("gpt-6.2-sol", 2, 2, 3, 6),
            ("gpt-6.1-sol", 2, 2.5, 6, 8), ("gpt-6.1-terra", 2, 2.5, 1, 1),
            ("gpt-6-astra", 2, 2.5, 6, 8), ("gpt-6-sol", 2, 2.5, 1, 1), ("gpt-6-luna", 2, 2.5, 1, 1),
            ("gpt-5.6-sol", 2, 2, 1, 1), ("gpt-5.5", 2.5, 2.5, 1, 1), ("gpt-5-codex", 1, 1, 1, 1)
        ]
        for (model, fast, included, ultra, plan) in models {
            for input in [172_000, 172_001] {
                var r = HistoryRequest(id: "speed", at: change - 1, model: model,
                    tokens: .init(input: input, read: 100_000, write: 0, output: 100_000), speed: .standard)
                let standard = pricing.weight(r, provider: .codex)
                XCTAssertGreaterThan(standard.usd, 0, model)
                func check(_ speed: HistorySpeed, _ api: Double, _ quota: Double) {
                    r.speed = speed
                    let weight = pricing.weight(r, provider: .codex)
                    XCTAssertEqual(weight.usd, standard.usd * api, accuracy: 1e-9, model)
                    XCTAssertEqual(pricing.value(r, provider: .codex).total, weight.usd, accuracy: 1e-9, model)
                    XCTAssertEqual(weight.quota, standard.quota * quota, accuracy: 1e-9, model)
                    XCTAssertEqual(pricing.share(r, provider: .codex, point: 2).points, weight.quota / 2, accuracy: 1e-9, model)
                }
                check(.unspecified, 1, 1)
                check(.fast, fast, included)
                check(.ultrafast, ultra, plan)
                r.at = change
                check(.ultrafast, ultra == 3 ? 6 : ultra, plan)
            }
        }
        var r = HistoryRequest(id: "newest", at: change - 1, model: "gpt-6.1-sol",
            tokens: .init(input: 0, read: 0, write: 0, output: 100_000), speed: .ultrafast)
        let newest = try XCTUnwrap(pricing.newestPrices(r, provider: .codex))
        XCTAssertEqual(newest.x, 4, accuracy: 1e-9)
        XCTAssertEqual(newest.y, 24, accuracy: 1e-9)
        XCTAssertEqual(newest.z, 6, accuracy: 1e-9)
        r.model = "claude-opus-5-6"
        r.speed = .fast
        let claude = pricing.weight(r, provider: .claude)
        XCTAssertEqual(claude.usd, 4, accuracy: 1e-9)
        XCTAssertEqual(claude.quota, 0, accuracy: 1e-9)
    }

    func testClaudeFastUsesCreditsEvenWithoutAModelMultiplier() throws {
        let pricing = try HistoryPricing.bundled()
        for (model, standard, fast) in [("claude-opus-5-6", 2.0, 4.0), ("claude-sonnet-5-6", 1.0, 1.0)] {
            var r = HistoryRequest(id: "r", at: 0, model: model,
                tokens: .init(input: 0, read: 0, write: 0, output: 100_000), speed: .fast, scope: "a")
            let weight = pricing.weight(r, provider: .claude)
            XCTAssertEqual(weight.usd, fast, accuracy: 1e-9)
            XCTAssertEqual(pricing.value(r, provider: .claude).total, fast, accuracy: 1e-9)
            XCTAssertEqual(weight.quota, 0)
            XCTAssertNil(pricing.newestPrices(r, provider: .claude))
            XCTAssertEqual(pricing.share(r, provider: .claude, point: nil), .init())
            for provider in [AgentProvider.antigravity, .workbuddy] {
                XCTAssertEqual(pricing.weight(r, provider: provider).quota, fast, accuracy: 1e-9)
            }
            r.speed = .standard
            let fallback = pricing.weight(r, provider: .claude)
            XCTAssertEqual(fallback.usd, standard, accuracy: 1e-9)
            XCTAssertEqual(fallback.quota, standard, accuracy: 1e-9)
        }
    }

    func testClaudeFastRuleRequiresAnOfficialSourceAndCanChangeWithTheTable() throws {
        let path = try XCTUnwrap(L10n.sharedResourceBundle.url(forResource: "history-pricing-v1", withExtension: "json"))
        var table = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        let source = try XCTUnwrap(table.removeValue(forKey: "fastCreditsOnly") as? [String: String])
        let pricing = try HistoryPricing(data: JSONSerialization.data(withJSONObject: table))
        let r = HistoryRequest(id: "r", at: 0, model: "claude-opus-5-6",
            tokens: .init(input: 0, read: 0, write: 0, output: 100_000), speed: .fast)
        XCTAssertEqual(pricing.weight(r, provider: .claude).quota, 4, accuracy: 1e-9)
        for (key, value) in [("url", "https://example.test/fast-mode"), ("checked", nil), ("provider", "codex")] {
            var invalid = source
            invalid[key] = value
            table["fastCreditsOnly"] = invalid
            let data = try JSONSerialization.data(withJSONObject: table)
            XCTAssertThrowsError(try HistoryPricing(data: data), key)
        }
    }

    func testOlderCodexModelsKeepTheirPrices() throws {
        let pricing = try HistoryPricing.bundled()
        func dollars(_ model: String, input: Int = 0, read: Int = 0, output: Int = 0, speed: HistorySpeed = .unspecified) -> Double {
            pricing.weight(HistoryRequest(id: "r", at: 0, model: model, tokens: .init(input: input, read: read, write: 0, output: output),
                                          speed: speed, scope: "a"), provider: .codex).usd
        }
        // Dollars per 100,000 tokens of input, cached input and output.
        for (model, input, read, output) in [
            ("gpt-6.1-sol", 0.2, 0.01, 1.0), ("gpt-6.1-terra", 0.1, 0.005, 0.5), ("gpt-6-astra", 1, 0.1, 5), ("gpt-6-sol", 0.2, 0.02, 1),
            ("gpt-6-luna", 0.01, 0.001, 0.05), ("gpt-5.6-sol", 0.5, 0.05, 3), ("gpt-5.6-terra", 0.2, 0.02, 1.2), ("gpt-5.6-luna", 0.02, 0.002, 0.12),
            ("gpt-5.5", 0.5, 0.05, 3), ("gpt-5.4", 0.25, 0.025, 1.5), ("gpt-5.4-mini", 0.075, 0.0075, 0.45),
            ("gpt-5.3-codex", 0.175, 0.0175, 1.4), ("gpt-5.2", 0.175, 0.0175, 1.4), ("gpt-5.2-codex", 0.175, 0.0175, 1.4),
            ("gpt-5.1", 0.125, 0.0125, 1), ("gpt-5.1-codex-max", 0.125, 0.0125, 1), ("gpt-5.1-codex", 0.125, 0.0125, 1),
            ("gpt-5.1-codex-mini", 0.025, 0.0025, 0.2), ("gpt-5-codex", 0.125, 0.0125, 1), ("gpt-5", 0.125, 0.0125, 1)
        ] {
            XCTAssertEqual(dollars(model, input: 100_000), input, accuracy: 1e-9, model)
            XCTAssertEqual(dollars(model, read: 100_000), read, accuracy: 1e-9, model)
            XCTAssertEqual(dollars(model, output: 100_000), output, accuracy: 1e-9, model)
        }
        XCTAssertEqual(dollars("gpt-6-astra", input: 300_000, output: 100_000), 6 + 7.5, accuracy: 1e-9)
        XCTAssertEqual(dollars("gpt-5.5", output: 100_000, speed: .fast), 7.5, accuracy: 1e-9)
    }

    func testLongPromptsOnGPT61SolCostThePlanNothingExtra() throws {
        let pricing = try HistoryPricing.bundled()
        func weight(_ model: String, input: Int) -> HistoryWeight {
            pricing.weight(HistoryRequest(id: "r", at: 0, model: model, tokens: .init(input: input, read: 0, write: 0, output: 100_000),
                                          scope: "a"), provider: .codex)
        }
        XCTAssertEqual(weight("gpt-6.1-sol", input: 272_000).quota, 0.544 + 1, accuracy: 1e-9)
        XCTAssertEqual(weight("gpt-6.1-sol", input: 300_000).usd, 1.2 + 1.5, accuracy: 1e-9)
        XCTAssertEqual(weight("gpt-6.1-sol", input: 300_000).quota, 0.6 + 1, accuracy: 1e-9)
        // The other models' long prompts count in full.
        XCTAssertEqual(weight("gpt-6.2-sol", input: 300_000).quota, 1.2 + 1.5, accuracy: 1e-9)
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

    /// Antigravity and WorkBuddy offer several vendors' models.
    func testModelsOfOtherVendorsKeepTheirPrices() throws {
        let pricing = try HistoryPricing.bundled()
        func value(_ provider: AgentProvider, _ model: String, _ at: String = "2026-12-20T04:00:00Z") throws -> HistoryValue {
            let r = HistoryRequest(id: "r", at: try XCTUnwrap(ISO8601DateFormatter().date(from: at)).historyMS, model: model,
                                   tokens: .init(input: 1_000_000, read: 1_000_000, write: 0, output: 1_000_000), scope: "a")
            return pricing.value(r, provider: provider)
        }
        func dollars(_ value: HistoryValue) -> Double { value.read + value.input + value.output }
        func check(_ provider: AgentProvider, _ model: String, _ price: Double, _ at: String = "2026-12-20T04:00:00Z", line: UInt = #line) throws {
            XCTAssertEqual(try dollars(value(provider, model, at)), price, accuracy: 1e-9, model, line: line)
        }
        try check(.antigravity, "gemini-4-neon", 3 + 0.15 + 15)
        try check(.antigravity, "claude-opus-5-5", 4 + 0.2 + 20)
        try check(.workbuddy, "claude-opus-5.5", 4 + 0.2 + 20)
        try check(.workbuddyAI, "gemini-4-neon", 3 + 0.15 + 15)
        // Prices in yuan, some of which change on an announced date.
        try check(.workbuddy, "hy4", (3 + 0.15 + 9) * HistoryPricing.usdPerCNY)
        try check(.workbuddy, "hy4", (6 + 0.3 + 18) * HistoryPricing.usdPerCNY, "2026-12-31T16:00:00Z")
        try check(.antigravity, "gemini-3.8-flash", 0.75 + 0.075 + 3.75, "2027-01-01T07:59:59Z")
        try check(.antigravity, "gemini-3.8-flash", 1.5 + 0.15 + 7.5, "2027-01-01T08:00:00Z")
        // DeepSeek's models follow DeepSeek's own prices, peak hours included.
        let own = try dollars(value(.deepseek, "deepseek-flash"))
        XCTAssertGreaterThan(own, 0)
        XCTAssertEqual(own, 0.753, accuracy: 1e-12)
        try check(.deepseek, "deepseek-v4-pro", 2.662)
        try check(.deepseek, "deepseek-v4-pro", 5.324, "2026-12-21T02:00:00Z")
        try check(.workbuddy, "deepseek-v4.1-flash", own)
        // Another service's model is unknown where it isn't sold.
        for (provider, model) in [(AgentProvider.claude, "gemini-4-neon"), (.workbuddy, "gemini-9")] {
            XCTAssertEqual(try value(provider, model).unpriced, 3_000_000)
        }
    }

    func testEachAntigravityQuotaHasItsOwnNewestModels() throws {
        let pricing = try HistoryPricing.bundled()
        let gemini = HistoryQuotaMeter(.antigravity, model: "gemini-4-neon"), other = HistoryQuotaMeter(.antigravity, model: "claude-opus-5-5")
        XCTAssertEqual([gemini.group, other.group], ["gemini", "3p"])
        XCTAssertEqual(pricing.newest(gemini, at: 0).map(\.id), ["gemini-helium", "gemini-4-neon", "gemini-4-hydrogen"])
        XCTAssertEqual(pricing.newest(other, at: 0).map(\.id), ["claude-opus-5-5", "claude-sonnet-5-5"])
        let r = HistoryRequest(id: "r", at: 0, model: "claude-opus-5-5", tokens: .init(input: 1_000_000, read: 0, write: 0, output: 0), scope: "a")
        let prices = try XCTUnwrap(pricing.newestPrices(r, provider: .antigravity))
        XCTAssertEqual([prices.x, prices.y, prices.z], [4, 2, 0])
        let share = pricing.share(r, provider: .antigravity, point: 2)
        XCTAssertEqual(share, .init(points: 2, tokens: 1_000_000, group: "3p"))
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
