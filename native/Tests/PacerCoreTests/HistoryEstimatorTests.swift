import XCTest
@testable import PacerCore

final class HistoryEstimatorTests: XCTestCase {
    private let week = 7 * HistoryShard.span
    private let base = 1_797_206_400_000
    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }
    /// `fine`: the meter reports fractions of a percent, as Antigravity's can.
    private func fixture(_ meter: HistoryQuotaMeter, seed: Int, caps: [Double], missing: Bool = false, sleep: Bool = false,
                         fine: Bool = false) throws -> HistoryQuotaEstimator {
        let provider = meter.provider
        // Independent price arithmetic drives the simulated server. 10-minute
        // observations arrive up to 115s late. Other devices burst twice per day.
        var samples: [HistoryQuota] = [], requests: [HistoryRequest] = []
        var state = seed
        func random(_ n: Int) -> Int { state = state * 48271 % 2147483647; return state % n }
        for (index, cap) in caps.enumerated() {
            let start = base + index * week
            var spent = 0.0
            for tick in 0..<1008 {
                // Keep identical daily traffic and delays. In the sleep run
                // the same 144 readings happen over 16 waking hours.
                let time = start + (tick / 144) * HistoryShard.span + (tick % 144) * (sleep ? 400000 : 600000)
                let observed = time + random(115000)
                if missing && (300...350).contains(tick) { continue }
                if tick > 0 {
                    // In Claude's 2026 holiday promotion usage counts half,
                    // and this user does twice as much.
                    let holiday = provider == .claude && (1_797_881_400_000..<1_799_020_800_000).contains(time - 1000)
                    let scale = (9 + random(3)) * (holiday ? 2 : 1)
                    let hit = 40 + random(35)
                    func add(_ name: String, _ amount: Int, _ prices: (Double, Double, Double, Double)) {
                        let count = amount * scale
                        let read = count * hit / 100, output = count / 50
                        let write = provider == .claude ? count / 20 : 0
                        let counts = provider != .antigravity || name.hasPrefix("gemini") == (meter.group == "gemini")
                        let fresh = count - read - write - output
                        let cost = Double(fresh) * prices.0 + Double(read) * prices.1 + Double(write) * prices.2 + Double(output) * prices.3
                        // Fable counts double against a Claude plan.
                        if counts { spent += cost / 1e6 * (name.contains("fable") ? 2 : 1) / (holiday ? 2 : 1) }
                        requests.append(.init(id: String(requests.count), at: time - 1000, model: name,
                            tokens: .init(input: fresh, read: read, write: write, write5m: 0, write1h: write, output: output), scope: "a"))
                    }
                    if provider == .codex {
                        // Exact raw share 92.4%, 7%, 0.6%. The simulated meter
                        // charges the hidden review model at the Sol price.
                        add("gpt-6.2-astra", 924, (8, 0.4, 8, 40))
                        add("gpt-6.2-sol", 70, (2, 0.1, 2, 10))
                        add("codex-auto-review", 6, (2, 0.1, 2, 10))
                    } else if provider == .antigravity {
                        // Both quotas fill at once, each from its own models.
                        add("gemini-4-neon", 1250, (3, 0.15, 3, 15))
                        add("gemini-4-carbon", 500, (4, 0.2, 4, 20))
                        add("claude-opus-5-5", 1000, (4, 0.2, 4, 20))
                    } else {
                        add("claude-opus-5-5", 600, (4, 0.2, 8, 20))
                        add("claude-fable-5-2", 300, (8, 0.2, 16, 40))
                        add("claude-haiku-5-5", 100, (0.1, 0.01, 0.2, 0.5))
                    }
                    if (tick + seed) % 72 < 17 { spent += Double(random(80) + 30) / 1000 * (provider == .antigravity ? cap / 100 : 1) }
                }
                let used = min(100, fine ? 100 * spent / cap : (100 * spent / cap).rounded())
                samples.append(.init(provider: provider, scope: "a", window: "w", minutes: 10080, reset: start + week,
                                     at: observed, used: used, group: meter.group, gap: missing && tick == 351 || sleep && start == base + week && tick == 60))
            }
        }
        return try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests, pricing: .bundled(),
            calendar: calendar, now: base + caps.count * week - 1))
    }

    func testSyntheticCalibration() throws { try simulate(sleep: false) }
    func testNightlySleepAndRestart() throws { try simulate(sleep: true) }

    private func simulate(sleep: Bool) throws {
        var eligible = 0, falseReductions = 0, comparisons = 0, reductions = 0
        var errors: [Double] = []
        for provider in [HistoryQuotaMeter.codex, .claude] {
            var serviceErrors: [Double] = []
            for seed in 1...6 {
                let caps = [100.0, 100, 100, 95, 85]
                let result = try fixture(provider, seed: seed, caps: caps, sleep: sleep)
                XCTAssertEqual(result.cycles.count, caps.count)
                for (index, cycle) in result.cycles.enumerated() {
                    let dollars = try XCTUnwrap(cycle.point) * 100
                    serviceErrors.append(abs(dollars / caps[index] - 1) * 100)
                    if index >= 2 {
                        let from = base + index * week
                        let report = result.presentation(in: from..<(from + week), bins: [])
                        let row = try XCTUnwrap(report.cycles.last)
                        if row.changePercent != nil { eligible += 1 }
                        if index == 4 { reductions += row.possibleReduction ? 1 : 0 }
                        else { comparisons += 1; falseReductions += row.possibleReduction ? 1 : 0 }
                    }
                }
            }
            print("simulation sleep=\(sleep) \(provider.name) n=\(serviceErrors.count) meanAbsolutePercent=\(serviceErrors.reduce(0,+) / Double(serviceErrors.count)) worst=\(serviceErrors.max()!)")
            errors += serviceErrors
        }
        print("simulation sleep=\(sleep) meanAbsolutePercent=\(errors.reduce(0,+) / Double(errors.count)) falseReductions=\(falseReductions)/\(comparisons) eligible=\(eligible)/36 detected=\(reductions)/12")
        XCTAssertEqual(eligible, 36)
        XCTAssertEqual(falseReductions, 0); XCTAssertEqual(reductions, 12)
        XCTAssertLessThan(errors.max()!, 5)
    }

    func testAntigravityCrossingsSurviveARestart() throws {
        let id = String(repeating: "a", count: 22)
        let samples = [5, 6, 100 * (1 - 0.93), 7.1, 7.9999, 8].enumerated().map { i, used in
            HistoryQuota(provider: .antigravity, scope: id, window: id, minutes: 10080, reset: base + week,
                         at: base + i * 1000, used: used, group: "gemini")
        }
        let stored = try HistoryShard.encode(.init(quota: samples), base: base)
        for readings in [samples, try HistoryShard.decode(stored, base: base).quota] {
            let estimate = try XCTUnwrap(HistoryQuotaEstimator(samples: readings, requests: [], pricing: .bundled(),
                calendar: calendar, now: base + 6000))
            XCTAssertEqual(estimate.cycles.first?.observations.map(\.at), [base + 2000, base + 5000])
            XCTAssertEqual(estimate.cycles.first?.observations.map(\.points), [1, 1])
        }
    }

    /// Each of Antigravity's quotas gets its own limit from its own models,
    /// whether the meter moves in whole percents or in fractions.
    func testAntigravitysTwoQuotasAreEstimatedApart() throws {
        for (group, cap) in [("gemini", 60.0), ("3p", 40.0)] {
            for fine in [false, true] {
                for seed in 1...4 {
                    let meter = HistoryQuotaMeter(.antigravity, group: group), caps = [cap, cap, cap * 0.85]
                    let result = try fixture(meter, seed: seed, caps: caps, sleep: true, fine: fine)
                    XCTAssertEqual(result.meter, meter)
                    for (cycle, cap) in zip(result.cycles, caps) {
                        XCTAssertEqual(try XCTUnwrap(cycle.point) * 100 / cap, 1, accuracy: 0.05, "\(group) \(fine) \(seed)")
                    }
                    let end = base + caps.count * week, report = result.presentation(in: end - week..<end, bins: [])
                    XCTAssertEqual(report.cycles.last?.possibleReduction, true)
                    XCTAssertEqual(report.meter, meter)
                    XCTAssertEqual(report.models.map(\.model), try HistoryPricing.bundled().newest(meter, at: end).map(\.id))
                    XCTAssertTrue(report.models.allSatisfy { $0.tokens > 0 })
                }
            }
        }
    }

    // Each cycle starts with a one-point rise, then one rise per request and
    // additional rises with no local requests. Output tokens have a flat rate.
    private func allowance(_ cycles: [[Int]], provider: AgentProvider = .codex, minutes: Int = 10080, liveTicks: Int? = nil,
                           model: (Int) -> String = { _ in "gpt-6.2-astra" }) throws -> HistoryAllowance {
        let duration = minutes * 60_000
        var samples = [HistoryQuota](), requests = [HistoryRequest]()
        for (index, counts) in cycles.enumerated() {
            let start = base + index * duration
            for i in 0...min(192, minutes / 15 - 1) {
                let at = start + i * 900_000
                samples.append(.init(provider: provider, scope: "a", window: "w", minutes: minutes,
                                     reset: start + duration, at: at, used: Double(min(i, 20)), rollout: true))
                if counts.indices.contains(i - 2) {
                    requests.append(.init(id: String(at), at: at, model: model(index),
                        tokens: .init(input: 0, read: 0, write: 0, output: counts[i - 2]), scope: "a"))
                }
            }
        }
        let end = base + cycles.count * duration
        let now = liveTicks.map { end - duration + $0 * 900_000 } ?? end
        let estimator = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests,
            pricing: .bundled(), calendar: calendar, now: now))
        return estimator.presentation(in: base..<(now + 1), bins: [])
    }
    /// The helper's limits in Astra 6.2 output tokens, at $40 per million.
    private func tokens(_ dollars: Double?) throws -> Double { try XCTUnwrap(dollars) * 25_000 }

    func testUltrafastUsesThePlanRateForBothWindowsAndTheAPIRateForValue() throws {
        for minutes in [300, 10080] {
            var samples = [HistoryQuota](), requests = [HistoryRequest]()
            for i in 0...10 {
                let at = base + i * 900_000
                samples.append(.init(provider: .codex, scope: "a", window: "w", minutes: minutes,
                                     reset: base + minutes * 60_000, at: at, used: Double(i)))
                guard i > 0 else { continue }
                // Each costs one point. During the promotion the Ultrafast requests cost half as many API dollars.
                let ultra = i.isMultiple(of: 2)
                requests.append(.init(id: String(i), at: at, model: "gpt-6.2-astra",
                    tokens: .init(input: 0, read: 0, write: 0, output: ultra ? 1000 : 6000),
                    speed: ultra ? .ultrafast : .standard, scope: "a"))
            }
            let end = base + 9_000_001
            let estimate = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests,
                pricing: .bundled(), calendar: calendar, now: end))
            let cycle = try XCTUnwrap(estimate.presentation(in: base..<end, bins: []).cycles.last)
            XCTAssertEqual(try XCTUnwrap(cycle.apiDollars), 24, accuracy: 1e-9)
            XCTAssertEqual(try XCTUnwrap(cycle.value), 1.8, accuracy: 1e-9)
            XCTAssertEqual(try XCTUnwrap(estimate.bar(base..<end).local), 10, accuracy: 1e-9)
        }
    }

    func testClaudeFastLeavesTheLimitAndNewestModelMixAlone() throws {
        for minutes in [300, 10080] {
            let end = base + minutes * 60_000, ticks = minutes / 10
            let perPoint = ticks / 10
            var samples = [HistoryQuota](), standard = [HistoryRequest](), fast = [HistoryRequest]()
            // Ten points over the window. Each Standard reply costs $0.20.
            for i in 0..<ticks {
                let at = base + i * 600_000
                samples.append(.init(provider: .claude, scope: "a", window: "w", minutes: minutes,
                                     reset: end, at: at, used: Double((i + 1) / perPoint)))
                guard (i + 1).isMultiple(of: perPoint) else { continue }
                standard.append(.init(id: "s\(i)", at: at - 700_000, model: "claude-opus-5-6",
                    tokens: .init(input: 0, read: 0, write: 0, output: 10_000), speed: .standard, scope: "a"))
                fast.append(.init(id: "f\(i)", at: at, model: "claude-fable-5-2",
                    tokens: .init(input: 0, read: 100_000, write: 0, output: 100), speed: .fast, scope: "a"))
                fast.append(.init(id: "u\(i)", at: at, model: "unknown",
                    tokens: .init(input: 50_000, read: 0, write: 0, output: 0), speed: .fast, scope: "a"))
                fast.append(.init(id: "p\(i)", at: at, tokens: .init(output: 100), speed: .fast, partial: true))
            }
            func report(_ requests: [HistoryRequest]) throws -> HistoryAllowance {
                let estimate = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests,
                    pricing: .bundled(), calendar: calendar, now: end))
                return estimate.presentation(in: base..<(end - 600_000 + 1), bins: [])
            }
            let original = try report(standard), mixed = try report(standard + fast)
            let before = try XCTUnwrap(original.cycles.last), after = try XCTUnwrap(mixed.cycles.last)
            XCTAssertEqual(try XCTUnwrap(before.apiDollars), 20, accuracy: 1e-9)
            XCTAssertEqual(after.apiDollars, before.apiDollars)
            XCTAssertEqual(after.value, before.value)
            XCTAssertEqual(after.support, before.support)
            XCTAssertFalse(after.partial)
            XCTAssertFalse(mixed.total.partial)
            XCTAssertEqual(mixed.total.local, original.total.local)
            XCTAssertEqual(original.models.count, 3)
            XCTAssertEqual(mixed.models, original.models)
        }
    }

    func testWeeklyEstimateUsesSparseLocalSpansAmongEmptyRises() throws {
        for inputs in [[1000], [980, 1020], [970, 990, 1010, 1030]] {
            let report = try allowance([inputs], liveTicks: inputs.count == 1 ? 20 : 192)
            let row = try XCTUnwrap(report.cycles.last)
            XCTAssertEqual(try tokens(row.apiDollars), 100_000, accuracy: 0.01)
            XCTAssertEqual(row.support, inputs.count)
            XCTAssertEqual(row.observations.filter(\.included).count, inputs.count)
            XCTAssertEqual(row.observations.filter { $0.dollarsPerPoint == 0 }.count, 19 - inputs.count)
            XCTAssertNil(row.changePercent)
            XCTAssertFalse(row.possibleReduction)
        }
        let empty = try XCTUnwrap(allowance([[]]).cycles.last)
        XCTAssertNil(empty.apiDollars)
        XCTAssertEqual(empty.support, 0)
    }

    func testGroupSpreadOverTheToleranceCentersOnItsMedian() throws {
        // Every seed recenters to all five stretches, whose median is 1070.
        let report = try allowance([[1000, 1050, 1070, 1140, 1150]])
        let row = try XCTUnwrap(report.cycles.last)
        XCTAssertEqual(try tokens(row.apiDollars), 107_000, accuracy: 0.01)
        XCTAssertEqual(row.support, 5)
        XCTAssertEqual(row.observations.filter(\.included).count, 5)
    }

    func testTopQuarterIgnoresLowGroupsInSparseWeeks() throws {
        // Astra output costs $40 per million tokens.
        func tokens(_ dollars: [Double]) -> [Int] { dollars.map { Int(($0 * 25_000).rounded()) } }
        let report = try allowance([
            tokens([2.23, 3.76]),
            tokens([0.29, 0.29, 0.34, 2.20, 6.72, 10.12, 14.68])
        ])
        let previous = try XCTUnwrap(report.cycles.first)
        XCTAssertEqual(try XCTUnwrap(previous.apiDollars) / 100, 3.76, accuracy: 1e-9)
        XCTAssertEqual(previous.support, 1)
        let current = try XCTUnwrap(report.cycles.last)
        XCTAssertEqual(try XCTUnwrap(current.apiDollars) / 100, 12.40, accuracy: 1e-9)
        XCTAssertEqual(current.support, 2)
        XCTAssertEqual(current.observations.filter(\.included).map { ($0.dollarsPerPoint * 25_000).rounded() },
                       [253_000, 367_000])
        XCTAssertNil(report.typicalDollars)

        let low = try allowance([tokens([0.3, 0.3, 0.31, 0.29, 10, 14])])
        let row = try XCTUnwrap(low.cycles.last)
        XCTAssertEqual(try XCTUnwrap(row.apiDollars) / 100, 12, accuracy: 1e-9)
        XCTAssertEqual(row.support, 2)
    }

    func testHighAgreementExcludesOutlierAndOutranksALargerLowGroup() throws {
        let sparse = try allowance([[100, 1000, 1010, 1020, 5000]])
        let row = try XCTUnwrap(sparse.cycles.last)
        XCTAssertEqual(try tokens(row.apiDollars), 101_000, accuracy: 0.01)
        XCTAssertEqual(row.observations.prefix(5).map(\.included), [false, true, true, true, false])

        // Other devices only lower a stretch's price, so four agreeing low
        // stretches lose to the agreeing pair at the top.
        let full = try allowance([[300, 300, 310, 290, 4000, 8000, 10000, 10200]])
        let top = try XCTUnwrap(full.cycles.last)
        XCTAssertEqual(try tokens(top.apiDollars), 1_010_000, accuracy: 0.01)
        XCTAssertEqual(top.support, 2)
    }

    func testThinWeekTakesTheRecentLevelAndKeepsComparisons() throws {
        let a = Array(repeating: 1000, count: 8), b = Array(repeating: 1200, count: 8)
        // Too few stretches, or no group holding a quarter of them: the week
        // shows the level the recent weeks agree on, and is not compared.
        for thin in [[500, 500, 500, 500], [200, 200, 200, 500, 500, 500, 800, 800]] {
            let report = try allowance([a, b, thin, a, b])
            let row = report.cycles[2]
            XCTAssertEqual(try tokens(row.apiDollars), 120_000, accuracy: 0.01)
            XCTAssertEqual(row.support, 8)
            XCTAssertEqual(row.observations.filter { $0.dollarsPerPoint > 0 }.count, thin.count)
            XCTAssertEqual(row.observations.filter(\.included).count, 0)
            XCTAssertNil(row.changePercent)
            // Later weeks still compare with the weeks before the thin one.
            XCTAssertEqual(try XCTUnwrap(report.cycles[3].changePercent), -100.0 / 11, accuracy: 1e-9)
            XCTAssertEqual(try XCTUnwrap(report.cycles[4].changePercent), 20, accuracy: 1e-9)
            XCTAssertTrue(report.cycles.allSatisfy { !$0.possibleReduction })
            XCTAssertEqual(try tokens(report.typicalDollars), 110_000, accuracy: 0.01)
        }
        let young = try XCTUnwrap(allowance([a, b, Array(repeating: 500, count: 8)], liveTicks: 191).cycles.last)
        XCTAssertNotNil(young.apiDollars)
        XCTAssertNil(young.changePercent)
        XCTAssertFalse(young.possibleReduction)
    }

    func testFiveHourWindowsShareTheRecentLevel() throws {
        let full = Array(repeating: 1000, count: 4)
        let report = try allowance([full, [500], [600, 600, 600], [200, 200, 1000, 600]], minutes: 300)
        // Only the first window decides alone. The others take the level the
        // last seven days agree on, which the last window's 1000 joins.
        XCTAssertEqual(report.cycles.map(\.support), [4, 4, 4, 5])
        XCTAssertTrue(report.cycles.allSatisfy { $0.apiDollars.map { abs($0 * 25_000 - 100_000) < 0.01 } == true })
        XCTAssertEqual(report.cycles.map { $0.observations.filter(\.included).count }, [4, 0, 0, 1])
        XCTAssertNil(report.typicalDollars)
        XCTAssertTrue(report.cycles.allSatisfy { $0.changePercent == nil })
        // Without agreement anywhere, a window keeps its own provisional guess.
        let lone = try allowance([[500], [200, 900]], minutes: 300)
        XCTAssertEqual(lone.cycles.map(\.support), [1, 1])
        XCTAssertEqual(try tokens(lone.cycles[0].apiDollars), 50_000, accuracy: 0.01)
        XCTAssertEqual(try tokens(lone.cycles[1].apiDollars), 90_000, accuracy: 0.01)
    }

    func testModelTokensUsePricedScopedRequestsOverTwoWeeks() throws {
        var samples: [HistoryQuota] = [], requests: [HistoryRequest] = []
        for i in 0..<100 {
            let start = base + i / 50 * week
            let at = start + i % 50 * 900_000
            samples.append(.init(provider: .codex, scope: "a", window: "w", minutes: 10080,
                                 reset: start + week, at: at, used: Double(i % 50), rollout: true))
            let partial = (11..<31).contains(i)
            let model = i == 31 ? "codex-auto-review" : partial ? "gpt-6.2-sol" : "gpt-6.2-astra"
            requests.append(.init(id: String(i), at: at, model: model,
                tokens: .init(input: i == 31 ? 4000 : 1000, read: 0, write: 0, output: 0),
                scope: i < 11 ? nil : "a", partial: partial))
        }
        let end = base + 2 * week
        let estimator = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests,
            pricing: .bundled(), calendar: calendar, now: end - 1))
        let report = estimator.presentation(in: base..<end, bins: [])
        // Neither half-day week decides alone, so the second shares the first's stretches.
        XCTAssertEqual(report.cycles.map(\.support), [18, 66])
        // Unverified and mostly unpriced stretches have no dot. Partial Sol
        // stretches show at their lower price, outside the group.
        XCTAssertEqual(report.cycles.map(\.observations.count), [38, 48])
        for row in report.cycles {
            XCTAssertEqual(try XCTUnwrap(row.apiDollars), 0.80, accuracy: 1e-9)
            for dot in row.observations where dot.included {
                XCTAssertEqual(dot.dollarsPerPoint, 0.008, accuracy: 1e-12)
            }
        }
        XCTAssertEqual(report.cycles.map { $0.observations.filter(\.included).count }, [18, 48])
        // Skip 11 unscoped requests and the unpriced review. The remaining
        // 88,000 input tokens cost $0.704 on Astra and $0.176 on Sol, and
        // Astra 6.3 goes three times as far against the plan.
        XCTAssertEqual(report.models.map(\.model), ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol"])
        XCTAssertEqual(report.models.map(\.times), [3, 1, 1])
        for (row, expected) in zip(report.models, [300_000.0, 100_000, 400_000]) {
            XCTAssertEqual(row.tokens, expected, accuracy: 0.01)
        }
    }

    func testMissingHoursBreakOnlyCrossingChains() throws {
        let result = try fixture(.codex, seed: 5, caps: [100, 100, 85], missing: true)
        XCTAssertTrue(result.cycles.allSatisfy { $0.hasGap })
        let report = result.presentation(in: base..<(base + 3 * week), bins: [])
        XCTAssertTrue(try XCTUnwrap(report.cycles.last).possibleReduction)
        XCTAssertNotNil(report.averageUsed); XCTAssertNotNil(report.typicalDollars)
        XCTAssertEqual(report.averageCycleCount, 2)
        XCTAssertTrue(report.cycles.allSatisfy { !$0.coverageGap })
        let empty = result.bar((base + 310 * 600000)..<(base + 320 * 600000))
        XCTAssertNil(empty.observed); XCTAssertNil(empty.other)
    }

    func testDeadlineShiftsPreserveNewLiveWindowAndPlanStartsFresh() throws {
        for (shift, from, to, plan) in [(224_640_000, 72, 57, "prolite"), (46_800_000, 9, 8, "prolite"),
                                       (46_800_000, 9, 0, "pro")] {
            let deadline = base + week + shift
            let at = base + 4 * HistoryShard.span
            var samples = [HistoryQuota(provider: .codex, scope: "a", window: "w", minutes: 10080,
                reset: base + week, at: at - 60000, used: Double(from), plan: "prolite")]
            var requests: [HistoryRequest] = []
            for i in 0...200 {
                let t = at + i * 900000
                samples.append(.init(provider: .codex, scope: "a", window: plan == "pro" ? "new" : "w",
                    minutes: 10080, reset: deadline, at: t, used: Double(to + i / 10), rollout: true, plan: plan))
                requests.append(.init(id: String(i), at: t, model: "gpt-6.2-astra",
                    tokens: .init(input: 1000, read: 0, write: 0, output: 0), scope: i == 20 ? nil : "a", partial: i == 40))
            }
            let now = at + 200 * 900000
            func view(_ time: Int) throws -> HistoryAllowance {
                let e = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests,
                    pricing: .bundled(), calendar: calendar, now: time))
                return e.presentation(in: base..<(time + 1), bins: [])
            }
            let page = try view(now)
            XCTAssertEqual(page.cycles.count, plan == "pro" ? 1 : 2)
            if plan != "pro" { XCTAssertTrue(page.cycles[0].interrupted) }
            let live = try XCTUnwrap(page.cycles.last)
            XCTAssertTrue(live.provisional); XCTAssertNotNil(live.projected); XCTAssertNotNil(live.apiDollars)
            XCTAssertFalse(live.interrupted); XCTAssertFalse(live.possibleReduction)
            XCTAssertNil(live.changePercent); XCTAssertNil(page.averageUsed)
            XCTAssertEqual(page.averageCycleCount, 0)
            if plan != "pro" { XCTAssertNil(try view(deadline).averageUsed) }
        }
    }

    // Readings every quarter hour from `from` to `to` at a rising percentage.
    private func climb(_ from: Int, _ to: Int, start: Double, end: Double, reset: Int, minutes: Int = 10080,
                       redeemedFirst: Bool = false, plan: String? = nil) -> [HistoryQuota] {
        let steps = max(1, (to - from) / 900_000)
        return (0...steps).map { i in
            HistoryQuota(provider: .codex, scope: "a", window: "w", minutes: minutes, reset: reset,
                         at: from + i * 900_000, used: (start + (end - start) * Double(i) / Double(steps)).rounded(),
                         redeemed: redeemedFirst && i == 0, plan: plan)
        }
    }

    func testEarlyResetsAndRedeemedCreditsEndTheirWindow() throws {
        let day = HistoryShard.span
        // Same deadline: the service clears usage but keeps the window. The
        // shortened remainder does not count toward the average.
        var samples = climb(base, base + 3 * day, start: 0, end: 60, reset: base + week)
        samples += climb(base + 3 * day + 3_600_000, base + week - 3_600_000, start: 0, end: 20, reset: base + week)
        samples += climb(base + week + 3_600_000, base + 2 * week - 3_600_000, start: 1, end: 40, reset: base + 2 * week)
        var now = base + 2 * week
        var e = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: [], pricing: .bundled(),
                                                    calendar: calendar, now: now))
        var view = e.presentation(in: base..<now, bins: [base..<(base + week)])
        XCTAssertEqual(view.cycles.count, 3)
        XCTAssertEqual(view.cycles[0].ended, .early)
        XCTAssertTrue(view.cycles[0].interrupted)
        XCTAssertEqual(view.cycles[0].used, 60)
        XCTAssertNil(view.cycles[1].ended)
        XCTAssertEqual(view.averageCycleCount, 1)
        XCTAssertEqual(try XCTUnwrap(view.averageUsed), 40, accuracy: 1e-9)
        // The week's observed use adds both parts; the drop is not a rise.
        XCTAssertEqual(try XCTUnwrap(view.bars.first?.observed), 80, accuracy: 1e-9)

        // A new deadline from zero is a full window that counts once finished.
        samples = climb(base, base + 3 * day, start: 0, end: 60, reset: base + week)
        let fresh = base + 3 * day + 3_600_000
        samples += climb(fresh, fresh + week - 3_600_000, start: 0, end: 30, reset: fresh + week)
        now = fresh + week
        e = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: [], pricing: .bundled(),
                                                calendar: calendar, now: now))
        view = e.presentation(in: base..<now, bins: [])
        XCTAssertEqual(view.cycles.map(\.ended), [.early, nil])
        XCTAssertEqual(view.averageCycleCount, 1)
        XCTAssertEqual(try XCTUnwrap(view.averageUsed), 30, accuracy: 1e-9)

        // A redeemed reset credit names its own reason, even without a drop.
        samples = climb(base, base + 2 * day, start: 0, end: 100, reset: base + week)
        samples += climb(base + 2 * day + 3_600_000, base + 4 * day, start: 100, end: 100, reset: base + week, redeemedFirst: true)
        now = base + 4 * day
        e = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: [], pricing: .bundled(),
                                                calendar: calendar, now: now))
        view = e.presentation(in: base..<now, bins: [])
        XCTAssertEqual(view.cycles.map(\.ended), [.redeemed, nil])
        XCTAssertEqual(view.cycles.first?.exhaustedAt, base + 2 * day)
    }

    func testPlanChangeKeepsEarlierWindowsAndRestartsAverages() throws {
        var samples: [HistoryQuota] = []
        for i in 0..<3 {
            let start = base + i * week
            samples += climb(start, start + week - 3_600_000, start: 0, end: Double(50 + 10 * i), reset: start + week, plan: "plus")
        }
        let change = base + 3 * week
        samples += climb(change, change + 2 * HistoryShard.span, start: 0, end: 30, reset: change + week, plan: "plus")
        samples += climb(change + 2 * HistoryShard.span + 3_600_000, change + week - 3_600_000, start: 10, end: 20,
                         reset: change + week, plan: "pro")
        samples += climb(change + week, change + 2 * week - 3_600_000, start: 0, end: 25, reset: change + 2 * week, plan: "pro")
        let now = change + 2 * week
        let e = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: [], pricing: .bundled(),
                                                    calendar: calendar, now: now))
        let view = e.presentation(in: base..<now, bins: [])
        XCTAssertEqual(view.cycles.count, 6)
        XCTAssertEqual(view.cycles.map(\.planChanged), [false, false, false, false, true, false])
        XCTAssertEqual(view.cycles[3].ended, .plan)
        // Only the full window after the change counts.
        XCTAssertEqual(view.averageCycleCount, 1)
        XCTAssertEqual(try XCTUnwrap(view.averageUsed), 25, accuracy: 1e-9)
    }

    func testFiveHourWindowsOfTheLastWeek() throws {
        let hour = 3_600_000
        var samples: [HistoryQuota] = []
        for i in 0..<4 {
            let start = base + i * 6 * hour
            samples += climb(start, start + 4 * hour, start: 0, end: i == 1 ? 100 : 40, reset: start + 5 * hour, minutes: 300)
        }
        let now = base + 24 * hour
        let e = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: [], pricing: .bundled(),
                                                    calendar: calendar, now: now))
        let windows = e.windows(since: now - 7 * HistoryShard.span)
        XCTAssertEqual(windows.map(\.start), (0..<4).map { base + $0 * 6 * hour })
        XCTAssertEqual(windows.map(\.used), [40, 100, 40, 40])
        XCTAssertEqual(windows[1].exhaustedAt, base + 6 * hour + 4 * hour)
        XCTAssertNil(windows[0].exhaustedAt)
        XCTAssertTrue(e.windows(since: now).isEmpty)
    }

    func testAverageCountUsesAtMostSevenEligibleCycles() throws {
        var samples: [HistoryQuota] = []
        for i in 1...9 {
            let reset = base + i * week
            samples.append(.init(provider: .codex, scope: "a", window: "weekly", minutes: 10080,
                                 reset: reset, at: reset - 60000, used: Double(i)))
            let series = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: [],
                pricing: .bundled(), calendar: calendar, now: reset))
            let view = series.presentation(in: base..<reset, bins: [])
            XCTAssertEqual(view.averageCycleCount, min(7, i))
            XCTAssertEqual(try XCTUnwrap(view.averageUsed), Double(max(1, i - 6) + i) / 2, accuracy: 1e-9)
        }
    }

    func testAverageUsesLastReadingWithinOneDayOrExhaustion() throws {
        let usages = [17.0, 55, 100, 20]
        var samples: [HistoryQuota] = []
        for i in usages.indices {
            let end = base + (i + 1) * week
            let lag = [24,25,48,8][i] * 3_600_000
            samples.append(.init(provider: .codex, scope: "a", window: "weekly", minutes: 10080,
                                 reset: end, at: end - lag, used: usages[i]))
        }
        let now = base + 4 * week
        let e = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: [], pricing: .bundled(),
                                                    calendar: calendar, now: now))
        let report = e.presentation(in: base..<now, bins: [])
        XCTAssertEqual(report.cycles.map(\.coverageGap), [false, true, false, false])
        XCTAssertEqual(try XCTUnwrap(report.averageUsed), 137.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(report.averageCycleCount, 3)
    }

    func testFiveHourCrossingsCoverageAndOutlier() throws {
        var samples: [HistoryQuota] = [], requests: [HistoryRequest] = []
        for i in 0...16 {
            let at = base + i * 900000
            samples.append(.init(provider: .claude, scope: "a", window: "h", minutes: 300, reset: base + 18_000_000,
                                 at: at, used: Double(i), rollout: true))
            if i > 0 {
                let input = i == 6 ? 80000 : i == 4 || i == 10 ? 5000 : 10000
                requests.append(.init(id: String(i), at: at - 10000, model: "claude-opus-5-5",
                                      tokens: .init(input: input, read: 0, write: 0, output: 0), scope: "a"))
            }
        }
        func estimate() throws -> HistoryQuotaEstimator {
            try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests, pricing: .bundled(),
                                               calendar: calendar, now: base + 17 * 900000))
        }
        let series = try estimate()
        let cycle = try XCTUnwrap(series.cycles.first)
        XCTAssertEqual(try XCTUnwrap(cycle.point), 0.04, accuracy: 1e-10)
        XCTAssertEqual(cycle.members.count, 12)
        let range = base..<(base + 17 * 900000)
        let view = series.presentation(in: range, bins: [range])
        let cap = try XCTUnwrap(view.cycles.first)
        XCTAssertEqual(try XCTUnwrap(cap.apiDollars), 4, accuracy: 1e-9)
        // $4 holds a million Opus input tokens and twice as many on Sonnet.
        // Fable costs twice as much and counts double, so a quarter as many.
        XCTAssertEqual(view.models.map(\.model), ["claude-fable-5-2", "claude-opus-5-6", "claude-sonnet-5-6"])
        for (row, expected) in zip(view.models, [250_000.0, 1_000_000, 2_000_000]) {
            XCTAssertEqual(row.tokens, expected, accuracy: 0.01)
        }
        let bar = series.bar((base + 4 * 900000 - 11000)..<(base + 4 * 900000 + 1))
        XCTAssertEqual(try XCTUnwrap(bar.local), 0.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(bar.other), 0.5, accuracy: 0.001)
        let excess = series.bar((base + 6 * 900000 - 11000)..<(base + 6 * 900000 + 1))
        XCTAssertEqual(excess.local, 1); XCTAssertEqual(excess.other, 0); XCTAssertTrue(excess.partial)
        samples[7].redeemed = true
        let reset = try estimate()
        XCTAssertEqual(reset.cycles.count, 2)
        XCTAssertTrue(reset.cycles[0].interrupted); XCTAssertFalse(reset.cycles[1].interrupted)
        XCTAssertTrue(reset.cycles.allSatisfy { $0.change == nil })
        // A jump in one short interval spans five points; the drop after it
        // starts a new chain.
        samples[9].used = 13
        let jumped = try estimate()
        XCTAssertTrue(jumped.cycles[1].hasGap)
        let jump = try XCTUnwrap(jumped.cycles[1].observations.first { $0.at == samples[9].at })
        XCTAssertEqual(jump.points, 5)
        XCTAssertEqual(try XCTUnwrap(jumped.cycles[1].point), 0.04, accuracy: 1e-10)
        XCTAssertFalse(jumped.cycles[1].observations.contains { $0.at == samples[10].at || $0.at == samples[11].at })
        samples[15].scope = "b"; samples[16].scope = "b"
        XCTAssertNil(try estimate().cycles.last?.point)
        samples = samples.map { var sample = $0; sample.serviceWide = false; return sample }
        XCTAssertNil(HistoryQuotaEstimator(samples: samples, requests: requests, pricing: try .bundled(),
                                           calendar: calendar, now: range.upperBound))
    }

    func testMixIsSharedAcrossCyclesAndDelegatedUsageChangesLocalSplit() throws {
        let end = base + 3 * week - 1
        var quota: [HistoryQuota] = [], requests: [HistoryRequest] = []
        // The first week uses nearly double the tokens for the same cost.
        // The remaining two weeks define the common 14-day display mix.
        for cycle in 0..<3 {
            for i in 0..<672 {
                let at = base + cycle * week + i * 900_000
                quota.append(.init(provider: .codex, scope: "a", window: "w", minutes: 10080,
                    reset: base + (cycle + 1) * week, at: at, used: Double(i / 10), rollout: true))
                if i > 0 && i.isMultiple(of: 10) {
                    let tokens = cycle == 0 ? HistoryTokens(input: 3800, read: 4000, write: 0, output: 0)
                                            : HistoryTokens(input: 4000, read: 0, write: 0, output: 0)
                    requests.append(.init(id: String(at), at: at, model: "gpt-6.2-astra", tokens: tokens,
                        scope: "a", origin: i == 30 ? .delegated : .direct))
                }
            }
        }
        let estimator = try XCTUnwrap(HistoryQuotaEstimator(samples: quota, requests: requests,
            pricing: .bundled(), calendar: calendar, now: end))
        let start = base + 2 * week
        let window = estimator.presentation(in: start..<end, bins: [])
        XCTAssertEqual(window.cycles.count, 3)
        for cycle in window.cycles {
            XCTAssertEqual(try XCTUnwrap(cycle.apiDollars), 3.2, accuracy: 0.001)
            XCTAssertFalse(cycle.possibleReduction)
        }
        // Only the last two weeks' input tokens convert the limit: $8 per
        // million on Astra, a third of that for Astra 6.3, $2 on Sol.
        let dollars = try XCTUnwrap(window.cycles.last?.apiDollars)
        XCTAssertEqual(window.models.count, 3)
        for (row, price) in zip(window.models, [8.0 / 3, 8, 2]) {
            XCTAssertEqual(row.tokens, dollars / price * 1e6, accuracy: 0.01)
        }
        XCTAssertEqual(try XCTUnwrap(window.cycles.last?.changePercent), 0, accuracy: 0.001)
        let dayEnd = start + HistoryShard.span
        let day = try XCTUnwrap(HistoryQuotaEstimator(samples: quota, requests: requests,
            pricing: .bundled(), calendar: calendar, now: end, through: dayEnd - 1))
        XCTAssertEqual(try XCTUnwrap(day.bar(start..<dayEnd).local), 9, accuracy: 0.001)
        XCTAssertEqual(day.bar(start..<dayEnd).observed, 9)
        let attributed = estimator.bar((start + 30 * 900000)..<(start + 31 * 900000))
        XCTAssertEqual(try XCTUnwrap(attributed.local), 1, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(attributed.other), 0, accuracy: 0.001)
        var mixed = quota
        for i in 1344..<mixed.count { mixed[i].plan = "changed" }
        // A plan change must be established on both sides of the boundary.
        for i in 0..<1344 { mixed[i].plan = "initial" }
        // More than 2% unknown on the previous plan must not hide the new estimate.
        requests.append(.init(id: "otherPlan", at: start - 60000, model: "unpriced",
                              tokens: .init(input: 500000, read: 0, write: 0, output: 0), scope: "a"))
        let replacement = try XCTUnwrap(HistoryQuotaEstimator(samples: mixed, requests: requests,
            pricing: .bundled(), calendar: calendar, now: end))
        // Earlier windows stay for display and attribution; at a rollover
        // they end normally and the new plan's estimates start fresh.
        XCTAssertEqual(replacement.cycles.count, 3)
        XCTAssertEqual(replacement.cycles.map(\.planChanged), [false, false, true])
        XCTAssertEqual(replacement.cycles.map(\.interrupted), [false, false, false])
        XCTAssertNil(replacement.cycles.last?.change)
        let newPlan = replacement.presentation(in: start..<end, bins: [])
        XCTAssertEqual(try XCTUnwrap(newPlan.cycles.last?.apiDollars), 3.2, accuracy: 0.001)
        XCTAssertNil(newPlan.cycles.last?.changePercent)
        XCTAssertNotNil(replacement.point(at: start - 60000, scope: "a"))
    }

    func testEarlyWeeklyEstimateExhaustionAndPriceCoverage() throws {
        var samples: [HistoryQuota] = [], requests: [HistoryRequest] = []
        for i in 0...216 {
            let at = base + i * 900000
            let points = min(100, 80 + i / 10)
            samples.append(.init(provider: .codex, scope: "a", window: "w", minutes: 10080, reset: base + week,
                                 at: at, used: Double(points), rollout: true))
            if i > 0 && i.isMultiple(of: 10) {
                requests.append(.init(id: String(i), at: at, model: "gpt-6.2-astra",
                                      tokens: .init(input: 10000, read: 0, write: 0, output: 0), scope: "a"))
            }
        }
        func report(_ end: Int) throws -> HistoryAllowance {
            let series = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests,
                pricing: .bundled(), calendar: calendar, now: end))
            return series.presentation(in: base..<end, bins: [base..<end])
        }
        let early = try report(base + 47 * 3600000)
        XCTAssertEqual(try XCTUnwrap(early.cycles.first?.apiDollars), 8, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(early.total.local), 18, accuracy: 0.001)
        let end = base + 54 * 3600000
        let ready = try report(end)
        XCTAssertEqual(ready.exhaustedCount, 1); XCTAssertNotNil(ready.cycles.first?.apiDollars)
        requests[3].model = "unpriced"
        let partial = try report(end)
        XCTAssertEqual(try XCTUnwrap(partial.cycles.first?.apiDollars), 8, accuracy: 1e-9)
        // The unpriced request is left out of the conversion to tokens.
        XCTAssertEqual(try XCTUnwrap(partial.models.dropFirst().first?.tokens), 1_000_000, accuracy: 0.01)
        XCTAssertEqual(partial.cycles.first?.support, 18)
    }
}

extension HistoryEstimatorTests {
    func testUnverifiedRequestOfUnknownSizeCountsLikeAnotherDevice() throws {
        for minutes in [300, 10080] {
            // Read just before and just after each rise.
            let samples = (0...4).flatMap { i in
                (i == 0 ? [0] : [-10_000, 0]).map { shift in
                    HistoryQuota(provider: .codex, scope: "active", window: "w", minutes: minutes,
                        reset: base + minutes * 60_000, at: base + i * 60_000 + shift, used: Double(shift < 0 ? i - 1 : i))
                }
            }
            let requests = (1...4).map { base + $0 * 60_000 - 20_000 }.map {
                HistoryRequest(id: String($0), at: $0, model: "gpt-6.2-astra",
                               tokens: .init(input: 1000, read: 0, write: 0, output: 0), scope: "active")
            }
            for edge in [1, 2] {
                let unknown = HistoryRequest(id: "unknown", at: base + edge * 60_000, tokens: .init())
                let estimator = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests + [unknown],
                    pricing: .bundled(), calendar: calendar, now: base + 300_000))
                // It can only lower a stretch's price, so no stretch is lost.
                let cycle = try XCTUnwrap(estimator.cycles.first)
                XCTAssertEqual(cycle.observations.filter(\.usable).count, 3)
                XCTAssertNotNil(cycle.point)
                let bar = estimator.bar(base..<(base + 300_000))
                XCTAssertEqual(bar.observed, 4)
                XCTAssertEqual(try XCTUnwrap(bar.local), 4, accuracy: 1e-9)
                XCTAssertEqual(try XCTUnwrap(bar.other), 0, accuracy: 1e-9)
                XCTAssertTrue(bar.partial)
                XCTAssertNil(estimator.point(at: base + 120_000, scope: nil))
                XCTAssertNil(estimator.point(at: base + 120_000, scope: "other"))
            }
        }
    }
}

extension HistoryEstimatorTests {
    private func series(_ samples: [HistoryQuota], _ requests: [HistoryRequest] = [], now: Int? = nil) throws -> HistoryQuotaEstimator {
        try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests, pricing: .bundled(),
                                            calendar: calendar, now: now ?? (samples.map(\.at).max() ?? base) + 1))
    }

    /// Pages that read a few days take each window's price from the estimate
    /// that read them all.
    func testSharedPricesFindTheirWindowAndStaySteady() throws {
        let day = HistoryShard.span, hour = 3_600_000
        func window(_ start: Int, reset: Int, dollars: Double) -> (samples: [HistoryQuota], requests: [HistoryRequest]) {
            let times = (0...20).map { start + $0 * 900_000 }
            return (times.enumerated().map { .init(provider: .claude, scope: "a", window: "w", minutes: 10080, reset: reset,
                                                   at: $1, used: Double($0), rollout: true) },
                    times.dropFirst(2).map { .init(id: String($0), at: $0, model: "claude-opus-5-5",
                                                   tokens: .init(input: Int(dollars * 250_000), read: 0, write: 0, output: 0), scope: "a") })
        }
        func estimate(_ last: Double) throws -> HistoryQuotaEstimator {
            // The first window ends early and leaves its deadline to the second.
            let all = [window(base, reset: base + week, dollars: 1), window(base + 2 * day, reset: base + week, dollars: 1.5),
                       window(base + week, reset: base + 2 * week, dollars: last)]
            return try series(all.flatMap(\.samples), all.flatMap(\.requests))
        }
        func points(_ prices: HistoryPrices) -> [Double] { prices.windows.map { ($0.dollars * 1_000).rounded() / 1_000 } }
        let prices = HistoryPrices([try estimate(2)])
        XCTAssertEqual(points(prices), [1, 1.5, 2])

        for (start, dollars) in [(base, 1), (base + 2 * day, 1.5)] {
            let few = Array(window(start, reset: base + week, dollars: 1).samples.prefix(6))
            var part = try series(few)
            XCTAssertNil(part.cycles.first?.point)
            part.adopt(prices)
            XCTAssertEqual(try XCTUnwrap(part.cycles.first?.point), dollars, accuracy: 0.001)
            XCTAssertEqual(part.latest?.scope, "a")
            var other = try series(few.map { .init(provider: .claude, scope: "b", window: "w", minutes: 10080, reset: base + week, at: $0.at, used: $0.used) })
            other.adopt(prices)
            XCTAssertNil(other.cycles.first?.point)
        }
        // A small move leaves every share as it was.
        XCTAssertEqual(HistoryPrices([try estimate(2.008)], keeping: prices), prices)
        XCTAssertEqual(points(HistoryPrices([try estimate(2.02)], keeping: prices)), [1, 1.5, 2.02])
        // A day depends only on the windows it touches.
        XCTAssertEqual(points(prices.during(base + 2 * day + hour..<base + 3 * day)), [1.5])
        XCTAssertEqual(points(prices.during(base + week - hour..<base + week + hour)), [1.5, 2])
        XCTAssertEqual(points(prices.during(base + week + day..<base + week + 2 * day)), [2])
    }

    func testCrossingsChainAcrossReadingGaps() throws {
        // Readings stop while the Mac sleeps, but the meter keeps counting, so
        // the next clear crossing pairs with the last one before the night.
        let hour = 3_600_000
        var samples: [HistoryQuota] = [], requests: [HistoryRequest] = []
        func read(_ at: Int, _ used: Double) {
            samples.append(.init(provider: .claude, scope: "a", window: "w", minutes: 10080, reset: base + week, at: at, used: used))
        }
        // Opus input costs $4 per million tokens.
        func spend(_ at: Int, _ dollars: Double, scope: String? = "a") {
            requests.append(.init(id: String(requests.count), at: at, model: "claude-opus-5-5",
                                  tokens: .init(input: Int(dollars * 250_000), read: 0, write: 0, output: 0), scope: scope))
        }
        read(base, 10); spend(base + 30_000, 1); read(base + 60_000, 11)
        spend(base + hour, 10); read(base + hour + 60_000, 11)
        // Eight hours without readings, then two points in one long interval.
        spend(base + 9 * hour, 10); read(base + 9 * hour + 60_000, 13)
        spend(base + 9 * hour + 120_000, 1); read(base + 9 * hour + 180_000, 14)
        let cycle = try XCTUnwrap(series(samples, requests).cycles.first)
        XCTAssertTrue(cycle.hasGap)
        XCTAssertEqual(cycle.observations.count, 1)
        let stretch = try XCTUnwrap(cycle.observations.first)
        XCTAssertEqual(stretch.points, 3)
        XCTAssertEqual(stretch.value, 7, accuracy: 1e-9)
        XCTAssertTrue(stretch.usable)
        XCTAssertEqual(try XCTUnwrap(cycle.point), 7, accuracy: 1e-9)
    }

    func testARiseThatNobodyWatchedIsSpreadOverWhenItWasUsed() throws {
        let hour = 3_600_000, minute = 60_000
        var samples: [HistoryQuota] = [], requests: [HistoryRequest] = []
        func read(_ at: Int, _ used: Double) {
            samples.append(.init(provider: .claude, scope: "a", window: "w", minutes: 10080, reset: base + week, at: at, used: used))
        }
        func spend(_ at: Int, _ dollars: Double) {
            requests.append(.init(id: String(requests.count), at: at, model: "claude-opus-5-5",
                                  tokens: .init(input: Int(dollars * 250_000), read: 0, write: 0, output: 0), scope: "a"))
        }
        // A dollar buys a point. The lid closes at two, a server works on, and another device joins in.
        read(base, 82)
        for i in 1...12 { spend(base + i * 10 * minute - 90_000, 1); read(base + i * 10 * minute - minute, Double(82 + i)) }
        spend(base + 4 * hour + 10 * minute, 1.5); spend(base + 7 * hour + 10 * minute, 3)
        let wake = base + 10 * hour - minute
        read(wake, 100)
        let night = (2..<10).map { base + $0 * hour..<base + ($0 + 1) * hour }
        var result = try series(samples, requests)
        XCTAssertEqual(try XCTUnwrap(result.cycles.first?.point), 1, accuracy: 1e-9)
        XCTAssertEqual(result.cycles.first?.exhausted, wake)
        let bars = result.bars(night)
        for (bar, local) in zip(bars, [0, 0, 1.5, 0, 0, 3, 0, 0]) {
            XCTAssertEqual(try XCTUnwrap(bar.local), local, accuracy: 1e-9)
            XCTAssertEqual(try XCTUnwrap(bar.other), 1.5 / 8, accuracy: 0.01, "Nobody knows when")
        }
        let closed = base + 2 * hour - minute + 1, whole = result.bar(closed..<(wake + 1))
        XCTAssertEqual(try XCTUnwrap(whole.observed), 6, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(whole.local), 4.5, accuracy: 1e-9); XCTAssertFalse(whole.partial)
        // A day that ends within the night has its own part of it.
        let evening = base + 6 * hour
        result = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests, pricing: .bundled(),
                                                     calendar: calendar, now: wake + 1, through: evening - 1))
        let early = result.bar(closed..<evening), late = result.bar(evening..<(wake + 1))
        XCTAssertEqual(try XCTUnwrap(early.local), 1.5, accuracy: 1e-9); XCTAssertEqual(try XCTUnwrap(late.local), 3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(early.observed) + XCTUnwrap(late.observed), 6, accuracy: 1e-9)
        // Some of the usage may be missing, so the rise says nothing of who used it.
        samples[samples.count - 1].gap = true
        XCTAssertTrue(try series(samples, requests).bars(night).dropFirst().allSatisfy { $0.observed == nil })
    }

    func testOtherWindowsAndUnusedDeadlinesKeepOneSeries() throws {
        let day = HistoryShard.span
        // An older build marked a model's own weekly window as service-wide.
        var samples = climb(base, base + 2 * day, start: 0, end: 20, reset: base + week)
        samples += climb(base + 450_000, base + day, start: 0, end: 30, reset: base + week).map {
            var reading = $0; reading.window = "opus"; return reading
        }
        let both = try series(samples)
        XCTAssertEqual(both.cycles.count, 1)
        XCTAssertEqual(both.cycles[0].first.at, base)
        XCTAssertEqual(both.cycles[0].last.used, 20)

        // After an early reset, an unused window names a deadline a week from
        // each reading. It becomes one window once something uses it.
        samples = climb(base, base + 3 * day, start: 0, end: 60, reset: base + week)
        let idle = base + 3 * day + 3_600_000
        for i in 0..<10 {
            let at = idle + i * 120_000
            samples.append(.init(provider: .codex, scope: "a", window: "w", minutes: 10080, reset: at + week, at: at, used: 0))
        }
        let used = idle + 30 * 120_000
        samples += climb(used, used + day, start: 0, end: 10, reset: used + week)
        let moved = try series(samples)
        XCTAssertEqual(moved.cycles.count, 2)
        XCTAssertEqual(moved.cycles[0].ended, .early)
        XCTAssertEqual(moved.cycles[1].reset, used + week)
        XCTAssertFalse(moved.cycles[1].interrupted)
        XCTAssertEqual(moved.cycles[1].last.used, 10)
    }

    func testUnverifiedTokensCountLikeAnotherDevice() throws {
        var samples: [HistoryQuota] = [], requests: [HistoryRequest] = []
        for i in 0...4 {
            let at = base + i * 60_000
            samples.append(.init(provider: .codex, scope: "a", window: "w", minutes: 10080, reset: base + week,
                                 at: at, used: Double(i), rollout: true))
            guard i > 0 else { continue }
            // Astra input costs $8 per million tokens.
            requests.append(.init(id: "local\(i)", at: at, model: "gpt-6.2-astra",
                                  tokens: .init(input: 1000, read: 0, write: 0, output: 0), scope: "a"))
            // An SSH host's requests: 40% of the second stretch, 60% of the third.
            if i == 3 || i == 4 {
                requests.append(.init(id: "ssh\(i)", at: at, model: "gpt-6.2-astra",
                                      tokens: .init(input: i == 3 ? 667 : 1500, read: 0, write: 0, output: 0)))
            }
        }
        let cycle = try XCTUnwrap(series(samples, requests).cycles.first)
        XCTAssertEqual(cycle.observations.map(\.shown), [true, true, false])
        // The shown stretch keeps only this Mac's verified price.
        XCTAssertEqual(cycle.observations[1].value, 0.008, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(cycle.point), 0.008, accuracy: 1e-12)
    }

    func testWeeklyReductionStartsTheLevelAfresh() throws {
        let a = Array(repeating: 1000, count: 8), low = Array(repeating: 700, count: 8)
        let report = try allowance([a, a, low, low, [300]])
        XCTAssertEqual(try XCTUnwrap(report.cycles[2].changePercent), -30, accuracy: 1e-9)
        XCTAssertTrue(report.cycles[2].possibleReduction)
        // The next week compares only with weeks since the drop.
        XCTAssertNil(report.cycles[3].changePercent)
        XCTAssertFalse(report.cycles[3].possibleReduction)
        // A thin week after it takes the lower level.
        XCTAssertEqual(try tokens(report.cycles[4].apiDollars), 70_000, accuracy: 0.01)
        XCTAssertEqual(report.cycles[4].support, 16)
    }

    func testAstraSixThreeCountsAtAThirdOfItsPrice() throws {
        // OpenAI gives GPT-6.3 Astra three times the plan usage of GPT-6.2
        // Astra at the same API price, so a 6.3 week spends three times the
        // tokens on the same limit and is not a raised one.
        let older = Array(repeating: 1000, count: 8), newer = Array(repeating: 3000, count: 8)
        let report = try allowance([older, newer, older, newer],
                                   model: { $0.isMultiple(of: 2) ? "gpt-6.2-astra" : "gpt-6.3-astra" })
        for row in report.cycles {
            XCTAssertEqual(try tokens(row.apiDollars), 100_000, accuracy: 0.01)
            XCTAssertFalse(row.possibleReduction)
        }
        XCTAssertEqual(try XCTUnwrap(report.cycles.last?.changePercent), 0, accuracy: 1e-9)
        // What each week used is still worth its API price.
        XCTAssertEqual(report.cycles.map { (($0.value ?? 0) * 100).rounded() / 100 }, [0.8, 2.4, 0.8, 2.4])
        XCTAssertEqual(report.models.count, 3)
        for (row, expected) in zip(report.models, [300_000.0, 100_000, 400_000]) {
            XCTAssertEqual(row.tokens, expected, accuracy: 0.01)
        }
    }

    func testAPromotionThatHalvesUsageIsNotAChangedLimit() throws {
        // The third week, December 28 to January 4, lies in Claude's holiday
        // promotion: the same points hold twice the tokens.
        let usual = Array(repeating: 1000, count: 8), holiday = Array(repeating: 2000, count: 8)
        func weeks(_ cycles: [[Int]], liveTicks: Int? = nil) throws -> HistoryAllowance {
            try allowance(cycles, provider: .claude, liveTicks: liveTicks) { _ in "claude-opus-5-6" }
        }
        let after = try weeks([usual, usual, holiday, usual])
        for row in after.cycles {
            XCTAssertEqual(try XCTUnwrap(row.apiDollars), 2, accuracy: 1e-9)
            XCTAssertFalse(row.possibleReduction)
        }
        XCTAssertEqual(try XCTUnwrap(after.cycles.last?.changePercent), 0, accuracy: 1e-9)
        // What the holiday week used is worth twice as much at API prices.
        XCTAssertEqual(after.cycles.map { (($0.value ?? 0) * 100).rounded() / 100 }, [0.4, 0.4, 0.8, 0.4])
        // The limit holds twice the tokens only while the promotion runs.
        let during = try weeks([usual, usual, holiday], liveTicks: 192)
        XCTAssertEqual(during.models.map(\.model), ["claude-fable-5-2", "claude-opus-5-6", "claude-sonnet-5-6"])
        XCTAssertEqual(during.models.map(\.times), [1, 2, 2])
        XCTAssertEqual(after.models.map(\.times), [0.5, 1, 1])
        for (row, expected) in zip(during.models, [50_000.0, 200_000, 400_000]) { XCTAssertEqual(row.tokens, expected, accuracy: 0.01) }
        for (row, expected) in zip(after.models, [25_000.0, 100_000, 200_000]) { XCTAssertEqual(row.tokens, expected, accuracy: 0.01) }
    }

    func testFiveHourLimitWhenAPointPassesBetweenReadings() throws {
        // Readings come every five minutes and the meter counts a request up
        // to 90 seconds late, so in a busy window single points say little
        // about the price. Only this Mac uses the plan, at $7 a point.
        var errors: [Double] = [], others: [Double] = []
        for seed in 1...12 {
            var state = seed
            func random(_ n: Int) -> Int { state = state * 48271 % 2147483647; return state % n }
            var samples: [HistoryQuota] = [], requests: [HistoryRequest] = []
            for window in 0..<8 {
                let start = base + window * 18_000_000, average = [14, 28, 56, 84][random(4)] * 350_000 / 600
                var counted: [(at: Int, tokens: Int)] = []
                for i in 0..<600 {
                    let at = start + i * 30_000 + random(30_000), tokens = average * (20 + random(161)) / 100
                    requests.append(.init(id: String(requests.count), at: at, model: "claude-opus-5-5",
                                          tokens: .init(input: 0, read: 0, write: 0, output: tokens), scope: "a"))
                    counted.append((at + random(90_000), tokens))
                }
                counted.sort { $0.at < $1.at }
                var spent = 0, next = 0
                for i in 0..<60 {
                    let at = start + i * 300_000 + random(20_000)
                    while next < counted.count, counted[next].at <= at { spent += counted[next].tokens; next += 1 }
                    samples.append(.init(provider: .claude, scope: "a", window: "h", minutes: 300, reset: start + 18_000_000,
                                         at: at, used: min(100, (Double(spent) / 350_000).rounded())))
                }
            }
            let estimator = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests,
                pricing: .bundled(), calendar: calendar, now: base + 8 * 18_000_000 - 1))
            for cycle in estimator.cycles.suffix(4) { errors.append(abs(try XCTUnwrap(cycle.point) / 7 - 1) * 100) }
            for window in estimator.windows(since: base + 4 * 18_000_000) { others.append(try XCTUnwrap(window.other) / window.used * 100) }
        }
        let mean = errors.reduce(0, +) / Double(errors.count), share = others.reduce(0, +) / Double(others.count)
        print("simulation five-hour n=\(errors.count) meanAbsolutePercent=\(mean) worst=\(errors.max()!) otherDevices=\(share) worst=\(others.max()!)")
        XCTAssertLessThan(mean, 5); XCTAssertLessThan(errors.max()!, 15)
        // None of it is another device's use.
        XCTAssertLessThan(share, 5); XCTAssertLessThan(others.max()!, 15)
    }

    func testAFewHigherStretchesDecideAWeekButNotFiveHours() throws {
        // Over a week the two highest are what this Mac used alone. In a
        // five-hour window they are more likely chance.
        let counts = [940, 970, 1000, 1030, 1060, 1200, 1230]
        let week = try XCTUnwrap(allowance([counts], liveTicks: 192).cycles.last)
        XCTAssertEqual(try tokens(week.apiDollars), 121_500, accuracy: 0.01)
        XCTAssertEqual(week.support, 2)
        let short = try XCTUnwrap(allowance([counts], minutes: 300).cycles.last)
        XCTAssertEqual(try tokens(short.apiDollars), 100_000, accuracy: 0.01)
        XCTAssertEqual(short.support, 5)
    }

    func testEachRiseIsSplitByAllUsageSinceTheLastOne() throws {
        // The meter moves once an hour, and this Mac's usage falls in the
        // quarter hours between. In the fourth hour another device used half
        // the point, in the sixth all of it. The seventh hour's extra usage
        // is reported with the eighth's.
        let shares = [1, 1, 1, 0.5, 1, 0, 1.3, 0.7, 1, 1], quarter = 900_000
        let samples = (0...(4 * shares.count)).map { i in
            HistoryQuota(provider: .claude, scope: "a", window: "w", minutes: 10080, reset: base + week,
                         at: base + i * quarter, used: Double(i / 4), rollout: true)
        }
        let requests = shares.indices.flatMap { hour in (0..<4).map { part -> HistoryRequest in
            HistoryRequest(id: "\(hour)-\(part)", at: base + (4 * hour + part) * quarter + 60_000, model: "claude-opus-5-5",
                           tokens: .init(input: 0, read: 0, write: 0, output: Int(shares[hour] * 250)), scope: "a")
        } }
        let estimator = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests,
            pricing: .bundled(), calendar: calendar, now: base + (4 * shares.count + 1) * quarter))
        let bins = (0...(4 * shares.count)).map { (base + $0 * quarter)..<(base + ($0 + 1) * quarter) }
        let view = estimator.presentation(in: base..<bins.last!.upperBound, bins: bins)
        let rises = view.bars.filter { ($0.observed ?? 0) > 0 }
        XCTAssertEqual(rises.map(\.start), shares.indices.map { base + 4 * ($0 + 1) * quarter })
        for (bar, local) in zip(rises, [1, 1, 1, 0.5, 1, 0, 1, 1, 1, 1]) {
            XCTAssertEqual(try XCTUnwrap(bar.local), local, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(bar.other), 1 - local, accuracy: 0.01)
        }
        // The legend's shares are those of the bars.
        XCTAssertEqual(view.total.observed, 10)
        XCTAssertEqual(try XCTUnwrap(view.total.local), rises.compactMap(\.local).reduce(0, +), accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(view.total.other), rises.compactMap(\.other).reduce(0, +), accuracy: 1e-9)
        // A period that starts between two rises still counts what the first reports.
        let late = estimator.bar((base + 7 * quarter)..<(base + 9 * quarter))
        XCTAssertEqual(late.observed, 1)
        XCTAssertEqual(try XCTUnwrap(late.local), 1, accuracy: 0.01)
    }

    func testFableIsNotTakenForAnotherDevice() throws {
        // Ten points of Opus, then ten of Fable, which costs twice as much
        // per token and counts double again: a quarter of the tokens a point.
        var samples: [HistoryQuota] = [], requests: [HistoryRequest] = []
        for i in 0...20 {
            let at = base + i * 900_000
            samples.append(.init(provider: .claude, scope: "a", window: "w", minutes: 10080, reset: base + week,
                                 at: at, used: Double(i), rollout: true))
            guard i > 0 else { continue }
            requests.append(.init(id: String(i), at: at, model: i <= 10 ? "claude-opus-5-5" : "claude-fable-5-2",
                tokens: .init(input: 0, read: 0, write: 0, output: i <= 10 ? 1000 : 250), scope: "a"))
        }
        let estimator = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests,
            pricing: .bundled(), calendar: calendar, now: base + 21 * 900_000))
        let day = estimator.bar(base..<(base + HistoryShard.span))
        XCTAssertEqual(try XCTUnwrap(day.observed), 20, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(day.local), 20, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(day.other), 0, accuracy: 1e-9)
    }
}
