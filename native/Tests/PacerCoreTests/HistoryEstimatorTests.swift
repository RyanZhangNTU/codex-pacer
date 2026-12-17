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
    private func fixture(_ provider: AgentProvider, seed: Int, caps: [Double], missing: Bool = false) throws -> HistoryQuotaEstimator {
        // Independent price arithmetic drives the simulated server. 10-minute
        // observations arrive up to 115s late. Other devices burst twice per day.
        var samples: [HistoryQuota] = [], requests: [HistoryRequest] = []
        var state = seed
        func random(_ n: Int) -> Int { state = state * 48271 % 2147483647; return state % n }
        for (index, cap) in caps.enumerated() {
            let start = base + index * week
            var spent = 0.0
            for tick in 0..<1008 {
                let time = start + tick * 600000
                let observed = time + random(115000)
                if missing && (300...350).contains(tick) { continue }
                if tick > 0 {
                    let scale = 9 + random(3)
                    let hit = 40 + random(35)
                    func add(_ name: String, _ amount: Int, _ prices: (Double, Double, Double, Double)) {
                        let count = amount * scale
                        let read = count * hit / 100, output = count / 50
                        let write = provider == .claude ? count / 20 : 0
                        let fresh = count - read - write - output
                        let cost = Double(fresh) * prices.0 + Double(read) * prices.1 + Double(write) * prices.2 + Double(output) * prices.3
                        spent += cost / 1e6
                        requests.append(.init(id: String(requests.count), at: time - 1000, model: name,
                            tokens: .init(input: fresh, read: read, write: write, write5m: 0, write1h: write, output: output), scope: "a"))
                    }
                    if provider == .codex {
                        // Exact raw share 92.4%, 7%, 0.6%. The simulated meter
                        // charges the hidden review model at the Sol price.
                        add("gpt-6.3-astra", 924, (8, 0.4, 8, 40))
                        add("gpt-6.2-sol", 70, (2, 0.1, 2, 10))
                        add("codex-auto-review", 6, (2, 0.1, 2, 10))
                    } else {
                        add("claude-opus-5-5", 600, (4, 0.2, 8, 20))
                        add("claude-fable-5-2", 300, (8, 0.2, 16, 40))
                        add("claude-haiku-5-5", 100, (0.1, 0.01, 0.2, 0.5))
                    }
                    if (tick + seed) % 72 < 17 { spent += Double(random(80) + 30) / 1000 }
                }
                let used = min(100, (100 * spent / cap).rounded())
                samples.append(.init(provider: provider, scope: "a", window: "w", minutes: 10080, reset: start + week,
                                     at: observed, used: used, gap: missing && tick == 351))
            }
        }
        return try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests, gaps: [], pricing: .bundled(),
            calendar: calendar, now: base + caps.count * week - 1))
    }

    func testSyntheticCalibration() throws {
        var falseReductions = 0, comparisons = 0, reductions = 0
        var errors: [Double] = []
        for provider in [AgentProvider.codex, .claude] {
            var serviceErrors: [Double] = []
            for seed in 1...6 {
                let caps = [100.0, 100, 100, 95, 85]
                let result = try fixture(provider, seed: seed, caps: caps)
                XCTAssertEqual(result.cycles.count, caps.count)
                for (index, cycle) in result.cycles.enumerated() {
                    let dollars = try XCTUnwrap(cycle.point) * 100
                    serviceErrors.append(abs(dollars / caps[index] - 1) * 100)
                    if index >= 2 {
                        let from = base + index * week
                        let report = result.presentation(in: from..<(from + week), bins: [])
                        let row = try XCTUnwrap(report.cycles.last)
                        XCTAssertNotNil(row.changePercent)
                        if index == 4 { reductions += row.possibleReduction ? 1 : 0 }
                        else { comparisons += 1; falseReductions += row.possibleReduction ? 1 : 0 }
                    }
                }
            }
            print("simulation \(provider.rawValue) n=\(serviceErrors.count) meanAbsolutePercent=\(serviceErrors.reduce(0,+) / Double(serviceErrors.count)) worst=\(serviceErrors.max()!)")
            errors += serviceErrors
        }
        print("simulation meanAbsolutePercent=\(errors.reduce(0,+) / Double(errors.count)) falseReductions=\(falseReductions)/\(comparisons) detected=\(reductions)/12")
        XCTAssertEqual(falseReductions, 0); XCTAssertEqual(reductions, 12)
        XCTAssertLessThan(errors.max()!, 5)
    }

    func testMissingHoursBreakObservationsAndComparisons() throws {
        let result = try fixture(.codex, seed: 5, caps: [100, 100, 85], missing: true)
        XCTAssertTrue(result.cycles.allSatisfy { $0.hasGap && $0.change == nil })
        let empty = result.bar((base + 310 * 600000)..<(base + 320 * 600000))
        XCTAssertNil(empty.observed); XCTAssertNil(empty.other)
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
            try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests, gaps: [], pricing: .bundled(),
                                               calendar: calendar, now: base + 17 * 900000))
        }
        let series = try estimate()
        let cycle = try XCTUnwrap(series.cycles.first)
        XCTAssertEqual(try XCTUnwrap(cycle.point), 0.04, accuracy: 1e-10)
        XCTAssertEqual(cycle.members.count, 12)
        let range = base..<(base + 17 * 900000)
        let cap = try XCTUnwrap(series.presentation(in: range, bins: [range]).cycles.first)
        XCTAssertEqual(try XCTUnwrap(cap.capTokens), 1_000_000, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(cap.apiDollars), 4, accuracy: 1e-9)
        let bar = series.bar((base + 4 * 900000 - 11000)..<(base + 4 * 900000 + 1))
        XCTAssertEqual(try XCTUnwrap(bar.local), 0.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(bar.other), 0.5, accuracy: 0.001)
        let excess = series.bar((base + 6 * 900000 - 11000)..<(base + 6 * 900000 + 1))
        XCTAssertEqual(excess.local, 1); XCTAssertEqual(excess.other, 0); XCTAssertTrue(excess.partial)
        samples[7].redeemed = true
        let reset = try estimate()
        XCTAssertEqual(reset.cycles.count, 2)
        XCTAssertTrue(reset.cycles.allSatisfy { $0.interrupted && $0.change == nil })
        samples[9].used = 13
        let jumped = try estimate()
        XCTAssertTrue(jumped.cycles[1].hasGap)
        XCTAssertFalse(jumped.cycles[1].spans.contains { $0.at == samples[9].at })
        samples[15].scope = "b"; samples[16].scope = "b"
        XCTAssertNil(try estimate().cycles.last?.point)
        samples = samples.map { var sample = $0; sample.serviceWide = false; return sample }
        XCTAssertNil(HistoryQuotaEstimator(samples: samples, requests: requests, gaps: [], pricing: try .bundled(),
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
                    requests.append(.init(id: String(at), at: at, model: "gpt-6.3-astra", tokens: tokens,
                        scope: "a", origin: i == 30 ? .delegated : .direct))
                }
            }
        }
        let estimator = try XCTUnwrap(HistoryQuotaEstimator(samples: quota, requests: requests,
            gaps: [], pricing: .bundled(), calendar: calendar, now: end))
        let start = base + 2 * week
        let window = estimator.presentation(in: start..<end, bins: [])
        XCTAssertEqual(window.cycles.count, 3)
        for cycle in window.cycles {
            XCTAssertEqual(try XCTUnwrap(cycle.capTokens), 400000, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(cycle.apiDollars), 3.2, accuracy: 0.001)
            XCTAssertNotNil(cycle.apiText); XCTAssertFalse(cycle.possibleReduction)
        }
        XCTAssertEqual(try XCTUnwrap(window.cycles.last?.changePercent), 0, accuracy: 0.001)
        let dayEnd = start + HistoryShard.span
        let day = try XCTUnwrap(HistoryQuotaEstimator(samples: quota, requests: requests, gaps: [],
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
            gaps: [], pricing: .bundled(), calendar: calendar, now: end))
        XCTAssertEqual(replacement.cycles.count, 1)
        XCTAssertNil(replacement.cycles.first?.change)
        let newPlan = replacement.presentation(in: start..<end, bins: [])
        XCTAssertEqual(try XCTUnwrap(newPlan.cycles.first?.capTokens), 400000, accuracy: 0.01)
        XCTAssertNil(replacement.point(at: start - 60000, scope: "a"))
    }

    func testWeeklyWarmupExhaustionAndPriceCoverage() throws {
        var samples: [HistoryQuota] = [], requests: [HistoryRequest] = []
        for i in 0...216 {
            let at = base + i * 900000
            let points = min(100, 80 + i / 10)
            samples.append(.init(provider: .codex, scope: "a", window: "w", minutes: 10080, reset: base + week,
                                 at: at, used: Double(points), rollout: true))
            if i > 0 && i.isMultiple(of: 10) {
                requests.append(.init(id: String(i), at: at, model: "gpt-6.3-astra",
                                      tokens: .init(input: 10000, read: 0, write: 0, output: 0), scope: "a"))
            }
        }
        func report(_ end: Int) throws -> HistoryAllowance {
            let series = try XCTUnwrap(HistoryQuotaEstimator(samples: samples, requests: requests, gaps: [],
                pricing: .bundled(), calendar: calendar, now: end))
            return series.presentation(in: base..<end, bins: [base..<end])
        }
        let early = try report(base + 47 * 3600000)
        XCTAssertNil(early.cycles.first?.capTokens); XCTAssertNil(early.total.local)
        let end = base + 54 * 3600000
        let ready = try report(end)
        XCTAssertEqual(ready.exhaustedCount, 1); XCTAssertNotNil(ready.cycles.first?.apiDollars)
        requests[3].model = "unpriced"
        let partial = try report(end)
        XCTAssertNil(partial.cycles.first?.apiDollars)
        XCTAssertEqual(partial.cycles.first?.support, 18)
    }
}
