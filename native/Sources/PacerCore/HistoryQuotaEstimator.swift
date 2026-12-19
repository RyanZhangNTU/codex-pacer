import Foundation

// All public quota values are percentage points, absolute times are Unix ms.
package struct HistoryCrossing: Codable, Sendable {
    package let at: Int
    package let tokensPerPoint: Double?
    package let included: Bool
}
/// Why a window ended before its deadline: a redeemed reset credit, an early
/// reset by the service, or a plan change that restarts the estimates.
package enum HistoryCycleEnd: String, Codable, Sendable { case redeemed, early, plan }

package struct HistoryCycle: Codable, Sendable {
    package let start: Int
    package let last: Int
    package let reset: Int
    package let used: Double
    package let projected: Double?
    package let exhaustedAt: Int?
    package let provisional: Bool
    package let interrupted: Bool
    package let partial: Bool
    package let coverageGap: Bool
    package let capTokens: Double?
    package let apiDollars: Double?
    package let apiText: String?
    package let changePercent: Double?
    package let possibleReduction: Bool
    package let support: Int
    package let observations: [HistoryCrossing]
    package let ended: HistoryCycleEnd?
    /// The first window on a new plan. Averages and the cap restart here.
    package let planChanged: Bool
    /// The plan the service named in this window's readings, as people know it.
    package let plan: String?
    /// The used share at the estimated API price per point, in US dollars.
    package let value: Double?
}
package struct HistoryQuotaBar: Codable, Sendable {
    package let start: Int
    package let observed: Double?
    package let local: Double?
    package let other: Double?
    package let rawLocal: Double?
    package let partial: Bool
}
/// One five-hour window: how much it used, when it ran out, and the
/// estimated share of this Mac's recorded requests.
package struct HistoryWindowUse: Codable, Sendable {
    package let start, reset: Int
    package let used: Double
    package let exhaustedAt: Int?
    package let local, other: Double?
    package let ended: HistoryCycleEnd?
    package let interrupted, partial: Bool
}
package struct HistoryAllowance: Codable, Sendable {
    package let provider: AgentProvider
    package let minutes: Int
    package let cycles: [HistoryCycle]
    package let typicalTokens: Double?
    package let exhaustedCount: Int
    package let averageUsed: Double?
    package let averageCycleCount: Int
    package let previous: HistoryQuotaBar?
    package let peakAt: Int?
    package let weeklyAverage: Double?
    package let total: HistoryQuotaBar
    package let bars: [HistoryQuotaBar]
    /// Five-hour windows of the last seven days, oldest first.
    package var windows: [HistoryWindowUse] = []
}

func historyMedian(_ numbers: [Double]) -> Double? {
    guard !numbers.isEmpty else { return nil }
    let sorted = numbers.sorted(), mid = numbers.count / 2
    return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
}
extension Int {
    var historyDate: Date { Date(timeIntervalSince1970: Double(self) / 1000) }
}

/// A quota calculation needs the price and timestamp, never the full request
/// or its tools. The same projection feeds both window lengths.
struct HistoryCharge: Sendable {
    let at: Int
    let scope: String?
    let weight: HistoryWeight

    init(_ r: HistoryRequest, provider: AgentProvider, pricing: HistoryPricing) {
        at = r.at
        scope = r.scope
        var value = pricing.weight(r, provider: provider)
        if scope == nil { value = HistoryWeight(raw: value.raw, incomplete: 1) }
        else { value.scopedRaw = value.raw }
        value.requests = 1
        if value.incomplete > 0 { value.uncertainRaw = value.raw - value.unknown }
        weight = value
    }
}

/// Prefix totals allow a crossing to be queried twice, once at each edge
/// of the time bracket. A reporting request belongs to the rise it reports.
private struct HistoryWeights {
    let times: [Int]
    var sums: [HistoryWeight] = [.init()]
    init(_ charges: [HistoryCharge], scope: String) {
        var times = [Int]()
        times.reserveCapacity(charges.count)
        sums.reserveCapacity(charges.count + 1)
        for charge in charges where charge.scope == scope || charge.scope == nil {
            times.append(charge.at)
            sums.append(sums[sums.count - 1] + charge.weight)
        }
        self.times = times
    }
    private func through(_ at: Int) -> HistoryWeight {
        var lo = 0, hi = times.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if times[mid] <= at { lo = mid + 1 } else { hi = mid }
        }
        return sums[lo]
    }
    func between(_ after: Int, _ through: Int) -> HistoryWeight {
        through > after ? self.through(through) - self.through(after) : .init()
    }
}

struct HistoryQuotaEstimator: Sendable {
    struct Step: Sendable {
        let from, at: Int
        let rise: Double
    }
    struct Span: Sendable {
        let at: Int
        let weight: HistoryWeight
    }
    struct Cycle: Sendable {
        let first: HistoryQuota
        var last: HistoryQuota
        var steps: [Step] = []
        var spans: [Span] = []
        var excluded: [Span] = []
        var interrupted = false
        var shiftedStart = false
        var ended: HistoryCycleEnd?
        var planChanged = false
        var hasGap = false
        var exhausted: Int?
        var point: Double?
        var established = false
        var change: Double?
        var members = Set<Int>()
        var reset: Int { first.reset! }
        var start: Int { reset - first.minutes * 60_000 }
        func coverageGap(at now: Int) -> Bool {
            // Interior gaps lose individual crossings, not the cumulative meter.
            let tolerance = first.minutes == 10080 ? HistoryShard.span : 3_600_000
            return now >= reset && last.used < 100 && reset - last.at > tolerance
        }
    }
    let provider: AgentProvider
    let minutes: Int
    let scope: String
    let cycles: [Cycle]
    /// Windows before the latest plan change: shown and used for attribution,
    /// never for averages, the typical cap, comparisons or the token mix.
    private let archivedCount: Int
    // Later crossings can inform attribution, but cannot turn an empty
    // historical period into a period with readings.
    let lastReadingAt: Int
    private let mix: HistoryWeight
    private let weights: HistoryWeights
    private let now: Int

    init?(samples: [HistoryQuota], requests: [HistoryRequest], gaps: [Int], pricing: HistoryPricing,
          calendar: Calendar, now: Int, through: Int? = nil) {
        guard let provider = samples.first?.provider else { return nil }
        let charges = requests.map { HistoryCharge($0, provider: provider, pricing: pricing) }.sorted { $0.at < $1.at }
        self.init(samples: samples, sortedCharges: charges, gaps: gaps, calendar: calendar, now: now, through: through)
    }

    init?(samples: [HistoryQuota], sortedCharges: [HistoryCharge], gaps: [Int],
          calendar: Calendar, now: Int, through: Int? = nil) {
        let cutoff = min(now, through ?? now)
        let usable = samples.filter { $0.serviceWide && $0.at <= now && ($0.reset ?? 0) > $0.at &&
            [300, 10080].contains($0.minutes) && (0...100).contains($0.used) }.sorted { $0.at < $1.at }
        guard let latest = usable.last(where: { $0.at <= cutoff }), let reset = latest.reset else { return nil }
        let provider = latest.provider, minutes = latest.minutes, scope = latest.scope
        self.provider = provider; self.minutes = minutes; self.scope = scope; self.now = now
        lastReadingAt = latest.at
        let weights = HistoryWeights(sortedCharges, scope: scope)
        self.weights = weights
        var list: [Cycle] = [], archived: [Cycle] = []
        var crossing: (lower: Int, upper: Int)?
        let breaks = gaps.sorted()
        var gapIndex = 0
        var plan: String?
        for q in usable where q.provider == provider && q.minutes == minutes {
            // Later readings can complete only the window already observed on
            // the selected day. Never switch the historical series to a new plan.
            if q.at > cutoff {
                guard let last = list.last?.last, let deadline = q.reset,
                      q.at < reset, q.scope == scope, q.window == latest.window, !q.redeemed,
                      abs(deadline - reset) <= 60_000, q.plan == nil || plan == nil || q.plan == plan,
                      last.used - q.used < 5 else { break }
            }
            guard q.scope == scope, q.window == latest.window else {
                list.removeAll(); archived.removeAll(); crossing = nil; plan = nil; continue
            }
            var planChange = false
            if let known = q.plan {
                if let plan, plan != known {
                    // A change inside a window ends it early; the rest of
                    // that window continues in the new plan's units.
                    if let last = list.last, q.at < last.reset - 60_000 {
                        list[list.count - 1].interrupted = true
                        list[list.count - 1].ended = .plan
                    }
                    archived += list; list.removeAll(); crossing = nil; planChange = true
                }
                plan = known
            }
            let prior = list.last?.last
            if let prior, q.at <= prior.at { continue }
            let deadline = q.reset!
            let newDeadline = list.last.map { abs($0.reset - deadline) > 60_000 } ?? true
            // A drop of five points before the deadline is an early reset,
            // whether the service starts a new window or keeps the deadline.
            let dropped = prior.map { $0.used - q.used >= 5 && q.at < $0.reset! - 60_000 } ?? false
            let early = prior.map { deadline > $0.reset! && $0.used - q.used >= 5 } ?? false
            if newDeadline || early || q.redeemed || dropped {
                let cut = prior.map { q.at < $0.reset! - 60_000 } ?? false
                let interrupted = q.redeemed || (early || dropped) && !newDeadline || cut
                if interrupted, !list.isEmpty {
                    list[list.count - 1].interrupted = true
                    list[list.count - 1].ended = q.redeemed ? .redeemed : dropped ? .early : nil
                }
                // A window that keeps the old deadline, or starts above zero,
                // is shorter than a full window.
                var next = Cycle(first: q, last: q, shiftedStart: interrupted && (q.used > 0 || !newDeadline))
                if planChange {
                    next.planChanged = true
                    next.shiftedStart = q.used > 0
                }
                list.append(next)
                crossing = nil
                continue
            }
            guard let prior else { continue }
            let i = list.count - 1
            list[i].last = q
            while gapIndex < breaks.count, breaks[gapIndex] <= prior.at { gapIndex += 1 }
            // A flat quarter-hour is compacted to its endpoints. Real missing
            // polling intervals are explicitly marked before this compaction.
            let gap = q.gap || (gapIndex < breaks.count && breaks[gapIndex] <= q.at) || q.at - prior.at > 1_200_000
            let rise = q.used - prior.used
            guard !gap, rise >= 0 else {
                list[i].hasGap = true; crossing = nil
                continue
            }
            list[i].steps.append(.init(from: prior.at, at: q.at, rise: rise))
            guard rise > 0 else { continue }
            if q.used == 100, list[i].exhausted == nil { list[i].exhausted = q.at }
            guard rise == 1 else { crossing = nil; continue }
            let lower = q.rollout ? q.at : prior.at
            if let crossing {
                let measured = weights.between(crossing.upper, q.at)
                let shifted = weights.between(crossing.lower, lower)
                if measured.eligible, shifted.eligible, abs(shifted.usd - measured.usd) <= 0.15 * measured.usd {
                    list[i].spans.append(.init(at: q.at, weight: measured))
                } else if measured.incomplete == 0 && measured.unknown <= measured.raw / 50 {
                    // Keep timing-sensitive and other-device-only observations
                    // on the scatter plot, outside the cluster calculation.
                    list[i].excluded.append(.init(at: q.at, weight: measured))
                }
            }
            crossing = (lower, q.at)
        }
        // A plan switch can preserve the same account and window IDs. Keep the
        // conversion mix and comparisons inside the surviving series.
        let mixEnd = max(cutoff, list.last?.last.at ?? cutoff)
        let recent = calendar.date(byAdding: .day, value: -14, to: mixEnd.historyDate)?.historyMS ?? mixEnd
        mix = weights.between(max(recent, (list.first?.first.at ?? mixEnd) - 1), mixEnd)
        let weekly = minutes == 10080
        archivedCount = archived.count
        list = archived + list
        var baseline: [Double] = []
        for i in list.indices {
            let cycle = list[i]
            if i > 0, abs(cycle.start - list[i - 1].reset) > 60_000 || cycle.planChanged { baseline.removeAll() }
            guard let cluster = Self.cluster(cycle.spans, weekly: weekly) else { baseline.removeAll(); continue }
            list[i].point = cluster.center
            list[i].members = cluster.members

            // Only established estimates contribute to the typical cap and comparisons.
            guard cluster.fullSupport else { baseline.removeAll(); continue }
            let age = cycle.last.at - cycle.first.at
            var dates = Set<Date>()
            if weekly {
                for step in cycle.steps {
                    dates.insert(calendar.startOfDay(for: step.at.historyDate))
                    if dates.count >= 3 { break }
                }
            }
            guard !weekly || age >= 48 * 3_600_000 && dates.count >= 3 else { baseline.removeAll(); continue }
            list[i].established = true
            let period = weights.between(cycle.first.at - 1, cycle.last.at)
            guard !cycle.interrupted, period.comparable else { baseline.removeAll(); continue }
            if baseline.count >= 2, let typical = historyMedian(Array(baseline.suffix(3))) {
                list[i].change = (cluster.center / typical - 1) * 100
            }
            baseline.append(cluster.center)
        }
        cycles = list
    }

    private static func cluster(_ spans: [Span], weekly: Bool) -> (center: Double, members: Set<Int>, fullSupport: Bool)? {
        guard !spans.isEmpty else { return nil }
        let values = spans.map(\.weight.usd)
        let order = values.indices.sorted { values[$0] > values[$1] }
        let quarter = (values.count + 3) / 4

        func highestGroup(support: Int, upperHalf: Set<Int>? = nil) -> (center: Double, members: Set<Int>)? {
            var best: (center: Double, members: Set<Int>)?
            var previousSeed: Double?
            for i in order where values[i] != previousSeed {
                let seed = values[i]
                previousSeed = seed
                let initial = values.filter { abs($0 - seed) <= seed * 0.10 }
                guard initial.count >= support, let median = historyMedian(initial) else { continue }
                // Recenter over all spans, including those below the upper half.
                let members = Set(values.indices.filter { abs(values[$0] - median) <= median * 0.10 })
                guard members.count >= support else { continue }
                if let upperHalf, members.intersection(upperHalf).count < 2 { continue }
                guard let center = historyMedian(members.map { values[$0] }),
                      let mad = historyMedian(members.map { abs(values[$0] - center) }), mad <= center * 0.06 else { continue }
                if let best, (best.center, best.members.count) >= (center, members.count) { continue }
                best = (center, members)
            }
            return best
        }

        if values.count >= (weekly ? 8 : 4), let group = highestGroup(support: max(weekly ? 4 : 3, quarter)) {
            return (group.center, group.members, true)
        }
        // A low group can reach the upper half with a single reading at the boundary.
        let upperHalf = Set(order.prefix(max(2, (values.count + 1) / 2)))
        if let group = highestGroup(support: 2, upperHalf: upperHalf) {
            return (group.center, group.members, false)
        }
        let top = order.prefix(quarter)
        guard let center = historyMedian(top.map { values[$0] }) else { return nil }
        return (center, Set(top), false)
    }

    func point(at: Int, scope: String?) -> Double? {
        guard self.scope == scope, let first = cycles.first, at >= first.first.at else { return nil }
        return cycles.last { $0.start <= at && at < $0.reset && (!$0.interrupted || $0.first.at <= at && at <= $0.last.at) }?.point
    }
    private func converted(_ dollars: Double) -> Double? {
        // Scoped partial and unpriced requests still contribute their known tokens.
        guard mix.scopedRaw > 0, mix.usd > 0 else { return nil }
        return dollars * Double(mix.scopedRaw) / mix.usd
    }
    func bar(_ range: Range<Int>) -> HistoryQuotaBar {
        var observed = 0.0, local = 0.0, covered = 0, split = true, partial = false
        for c in cycles where c.first.at < range.upperBound && c.last.at >= range.lowerBound {
            var first: Int?, last: Int?, previous: Int?
            func accumulate() {
                guard let first, let last, first < last else { return }
                let value = weights.between(first - 1, last - 1)
                covered += last - first
                guard let point = c.point, value.incomplete == 0, value.unknown <= value.raw / 50 else { split = false; return }
                local += value.usd / point; partial = partial || value.partial
            }
            for s in c.steps where s.at >= range.lowerBound && s.from < range.upperBound {
                if let previous, previous != s.from { accumulate(); first = nil; partial = true }
                if first == nil { first = max(range.lowerBound, s.from) }
                last = min(s.at + 1, range.upperBound); previous = s.at
                if range.contains(s.at) { observed += s.rise }
            }
            accumulate()
        }
        let available = covered > 0
        let shown = available && split ? min(observed, max(0, local)) : nil
        return .init(start: range.lowerBound, observed: available ? observed : nil, local: shown,
                     other: shown.map { observed - $0 }, rawLocal: shown == nil ? nil : local,
                     partial: partial || covered < range.count || (shown != nil && local > observed + 0.0001))
    }

    func windows(since: Int) -> [HistoryWindowUse] {
        guard minutes == 300 else { return [] }
        return cycles.filter { $0.reset > since && $0.first.at <= now }.map { c in
            let shown = bar(c.start..<max(c.start + 1, min(c.reset, c.last.at + 1)))
            return HistoryWindowUse(start: c.start, reset: c.reset, used: c.last.used, exhaustedAt: c.exhausted,
                                    local: shown.local, other: shown.other, ended: c.ended, interrupted: c.interrupted,
                                    partial: shown.partial || c.coverageGap(at: now))
        }
    }

    func presentation(in period: Range<Int>, bins: [Range<Int>], previous: Range<Int>? = nil,
                      monthDays: Int? = nil) -> HistoryAllowance {
        let displayed = cycles.filter { $0.first.at < period.upperBound }.suffix(8)
        let rows = displayed.map { c -> HistoryCycle in
            let live = c.reset > now && !c.interrupted
            let window = QuotaWindow(id: "", usedPercent: c.last.used, durationMinutes: minutes, resetsAt: c.reset.historyDate)
            var projected: Double?
            if live, now - c.last.at <= 600_000 {
                switch window.projection(at: now.historyDate) {
                case .remainingAtReset(let value): projected = 100 - value
                case .runsOut: projected = 100
                default: break
                }
            }
            var dots = c.spans.indices.suffix(100).map { index in
                HistoryCrossing(at: c.spans[index].at, tokensPerPoint: converted(c.spans[index].weight.usd), included: c.members.contains(index))
            }
            dots += c.excluded.suffix(100).map { HistoryCrossing(at: $0.at, tokensPerPoint: converted($0.weight.usd), included: false) }
            dots.sort { $0.at < $1.at }
            let dollars = c.point.map { $0 * 100 }
            let apiText = minutes == 10080 ? dollars.map { L10n.text("history.api.week", String(format: "%.0f", locale: L10n.locale, $0)) } : nil
            let gap = c.coverageGap(at: now)
            let change = c.change
            let partial = gap || c.interrupted || weights.between(c.first.at - 1, c.last.at).partial
            return .init(start: c.start, last: c.last.at, reset: c.reset, used: c.last.used, projected: projected,
                         exhaustedAt: c.exhausted, provisional: live, interrupted: c.interrupted, partial: partial, coverageGap: gap,
                         capTokens: dollars.flatMap(converted), apiDollars: dollars, apiText: apiText,
                         changePercent: change, possibleReduction: minutes == 10080 && (change ?? 0) < -10.000001, support: c.members.count,
                         observations: Array(dots.suffix(100)), ended: c.ended, planChanged: c.planChanged,
                         plan: (c.last.plan ?? c.first.plan).flatMap(CodexAccountState.planName),
                         value: c.point.map { $0 * c.last.used })
        }
        let finished = cycles.dropFirst(archivedCount).filter { $0.reset <= now && $0.first.at < period.upperBound && !$0.interrupted }
        let measured = finished.filter { !$0.shiftedStart && !$0.coverageGap(at: now) }.suffix(7)
        let average = measured.isEmpty ? nil : measured.map(\.last.used).reduce(0, +) / Double(measured.count)
        let typical = finished.suffix(7).filter(\.established).compactMap { $0.point.flatMap { converted($0 * 100) } }
        let total = bar(period), bars = bins.map(bar)
        let peakAt = bars.filter { ($0.observed ?? 0) > 0 }.max { ($0.observed ?? 0) < ($1.observed ?? 0) }?.start
        var weeklyAverage: Double?
        if let days = monthDays, days > 0, minutes == 10080, let observed = total.observed {
            weeklyAverage = observed * 7 / Double(days)
        }
        return .init(provider: provider, minutes: minutes, cycles: rows,
                     typicalTokens: typical.count >= 2 ? historyMedian(typical) : nil,
                     exhaustedCount: cycles.compactMap(\.exhausted).filter(period.contains).count, averageUsed: average,
                     averageCycleCount: measured.count, previous: previous.map(bar), peakAt: peakAt, weeklyAverage: weeklyAverage, total: total, bars: bars)
    }
}
