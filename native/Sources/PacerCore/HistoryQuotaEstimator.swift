import Foundation

// All public quota values are percentage points, absolute times are Unix ms.
package struct HistoryCrossing: Codable, Sendable {
    package let at: Int
    /// API dollars per point as plan usage counts them.
    package let dollarsPerPoint: Double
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
    /// The estimated limit in API dollars as plan usage counts them: at API
    /// prices for most models, less for one with extra included usage.
    package let apiDollars: Double?
    package let changePercent: Double?
    package let possibleReduction: Bool
    package let support: Int
    package let observations: [HistoryCrossing]
    package let ended: HistoryCycleEnd?
    /// The first window on a new plan. Averages and the cap restart here.
    package let planChanged: Bool
    /// What the used share cost at API prices, at this window's own model mix.
    package let value: Double?
}
package struct HistoryQuotaBar: Codable, Sendable {
    package let start: Int
    package let observed: Double?
    package let local: Double?
    package let other: Double?
    package let partial: Bool
    var undivided: Double?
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
/// What the latest limit holds in one of the service's newest models, at the
/// recent mix of token types. `times` is the model's included plan usage
/// relative to its API price at the latest reading, promotions included.
package struct HistoryModelCap: Codable, Sendable, Equatable {
    package let model: String
    package let times: Double
    package let tokens: Double
}
package struct HistoryAllowance: Codable, Sendable {
    package let provider: AgentProvider
    /// Which of the service's quotas it is, for one with several.
    package var group: String?
    package let minutes: Int
    package let cycles: [HistoryCycle]
    /// The latest window's limit in each of the newest models, newest first.
    package let models: [HistoryModelCap]
    package let typicalDollars: Double?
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
    package var meter: HistoryQuotaMeter { .init(provider, group: group) }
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
    /// Prices used to convert the limit to tokens of the newest models.
    /// Only scoped, priced requests against the plan contribute.
    let newest: SIMD3<Double>

    init(_ r: HistoryRequest, provider: AgentProvider, pricing: HistoryPricing) {
        at = r.at
        scope = r.scope
        // The cycle's API value also depends on the mix of requests against the plan.
        if pricing.creditsOnly(r, provider: provider) {
            weight = .init()
            newest = .zero
            return
        }
        var value = pricing.weight(r, provider: provider)
        if scope == nil { value = HistoryWeight(raw: value.raw, incomplete: 1) }
        else { value.scopedRaw = value.raw }
        value.requests = 1
        weight = value
        newest = scope == nil ? .zero : pricing.newestPrices(r, provider: provider) ?? .zero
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
        /// Nobody read the meter for a while, as during a night of sleep.
        var long: Bool { at - from > 1_200_000 }
    }
    /// Local usage between two crossings of whole percentages, which can lie
    /// hours apart because the meter keeps counting while nobody reads it.
    /// Other devices add usage this Mac never records, so a stretch's price
    /// per point is at most the real one.
    struct Observation: Sendable {
        let at: Int
        let points: Double
        let weight: HistoryWeight
        var value: Double { weight.quota / points }
        /// Most local tokens are priced and come from the verified account.
        /// The rest, such as an unlinked Codex import, count like another device.
        var shown: Bool { weight.unknown <= weight.raw / 50 && 2 * (weight.raw - weight.scopedRaw) <= weight.raw }
        var usable: Bool { shown && weight.quota > 0 }
    }
    struct Cycle: Sendable {
        let first: HistoryQuota
        var last: HistoryQuota
        var steps: [Step] = []
        var observations: [Observation] = []
        var interrupted = false
        var shiftedStart = false
        var ended: HistoryCycleEnd?
        var planChanged = false
        var hasGap = false
        var exhausted: Int?
        /// API dollars per point as plan usage counts them.
        var point: Double?
        /// Observations that agree on the point, earlier windows' included.
        var support = 0
        /// The window's own observations agree well enough to compare it
        /// with earlier windows. Its point then comes from them alone.
        var established = false
        var own: Double?
        var change: Double?
        /// This window's observations among those that agree on the point.
        var members = Set<Int>()
        var reset: Int { first.reset! }
        var start: Int { reset - first.minutes * 60_000 }
        func coverageGap(at now: Int) -> Bool {
            // Interior gaps lose individual crossings, not the cumulative meter.
            let tolerance = first.minutes == 10080 ? HistoryShard.span : 3_600_000
            return now >= reset && last.used < 100 && reset - last.at > tolerance
        }
    }
    let meter: HistoryQuotaMeter
    var provider: AgentProvider { meter.provider }
    let minutes: Int
    let scope: String
    private(set) var cycles: [Cycle]
    /// Windows before the latest plan change: shown and used for attribution,
    /// never for averages, the typical cap, comparisons or the token mix.
    private let archivedCount: Int
    // Later crossings can inform attribution, but cannot turn an empty
    // historical period into a period with readings.
    let lastReadingAt: Int
    /// Tokens of the last 14 days' verified requests and what they cost on
    /// each of the newest models in API dollars.
    private let mixTokens: Int
    private let mixPrices: SIMD3<Double>
    private let weights: HistoryWeights
    private let now: Int
    /// The service's newest models and their included usage per API dollar.
    private let newest: [(id: String, times: Double)]

    init?(samples: [HistoryQuota], requests: [HistoryRequest], pricing: HistoryPricing,
          calendar: Calendar, now: Int, through: Int? = nil) {
        guard let meter = samples.first?.meter else { return nil }
        let charges = requests.filter { HistoryQuotaMeter(meter.provider, model: $0.model) == meter }
            .map { HistoryCharge($0, provider: meter.provider, pricing: pricing) }.sorted { $0.at < $1.at }
        self.init(samples: samples, sortedCharges: charges, newest: pricing.newest(meter, at: min(now, through ?? now)),
                  calendar: calendar, now: now, through: through)
    }

    /// One quota's readings and the usage that counts against it.
    init?(samples: [HistoryQuota], sortedCharges: [HistoryCharge], newest: [(id: String, times: Double)],
          calendar: Calendar, now: Int, through: Int? = nil) {
        let cutoff = min(now, through ?? now)
        let usable = samples.filter { $0.serviceWide && $0.at <= now && ($0.reset ?? 0) > $0.at &&
            [300, 10080].contains($0.minutes) && (0...100).contains($0.used) }.sorted { $0.at < $1.at }
        guard let latest = usable.last(where: { $0.at <= cutoff }), let reset = latest.reset else { return nil }
        let meter = latest.meter, minutes = latest.minutes, scope = latest.scope
        self.meter = meter; self.minutes = minutes; self.scope = scope; self.now = now; self.newest = newest
        lastReadingAt = latest.at
        let weights = HistoryWeights(sortedCharges, scope: scope)
        self.weights = weights
        var list: [Cycle] = [], archived: [Cycle] = []
        // Crossings read within a short interval since the last stretch ended.
        var open: [(lower: Int, upper: Int, level: Double)] = []
        var plan: String?
        // One account and window. Readings of other windows are skipped, so
        // interleaved ones, such as a model's own weekly window, cannot
        // restart the series.
        for var q in usable where q.meter == meter && q.minutes == minutes && q.scope == scope && q.window == latest.window {
            // Match HistoryShard before comparing levels. 100 * (1 - 0.93) falls just short of 7.
            if q.provider == .antigravity { q.used = (q.used * 10000).rounded() / 10000 }
            // Later readings can complete only the window already observed on
            // the selected day. Never switch the historical series to a new plan.
            if q.at > cutoff {
                guard let last = list.last?.last, let deadline = q.reset, q.at < reset, !q.redeemed,
                      abs(deadline - reset) <= 60_000, q.plan == nil || plan == nil || q.plan == plan,
                      last.used - q.used < 5 else { break }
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
                    archived += list; list.removeAll(); open.removeAll(); planChange = true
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
                // A window nobody has used yet can report a deadline that
                // moves with the clock. It starts once something uses it.
                if newDeadline, !q.redeemed, q.used == 0, let last = list.last, last.first.used == 0,
                   last.last.used == 0, q.at < last.reset - 60_000 {
                    var moved = Cycle(first: q, last: q, shiftedStart: last.shiftedStart)
                    moved.planChanged = last.planChanged
                    list[list.count - 1] = moved
                    continue
                }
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
                open.removeAll()
                continue
            }
            guard let prior else { continue }
            let i = list.count - 1
            list[i].last = q
            let step = Step(from: prior.at, at: q.at, rise: q.used - prior.used)
            // A drop leaves earlier levels incomparable.
            guard step.rise >= 0 else { list[i].hasGap = true; open.removeAll(); continue }
            // Nobody can tell whose usage this rise reports.
            guard !q.gap else { list[i].hasGap = true; continue }
            list[i].steps.append(step)
            guard step.rise > 0 else { continue }
            if q.used == 100, list[i].exhausted == nil { list[i].exhausted = q.at }
            // A long interval only blurs this crossing: the next one still
            // counts every point since the last clear crossing.
            guard !step.long else { list[i].hasGap = true; continue }
            // Antigravity's meter can move by fractions of a point, too little
            // against how late it reports. Whole points count for every service.
            let level = q.used.rounded(.down)
            guard level > prior.used.rounded(.down) else { continue }
            // A reporting request belongs to the rise it reports.
            let next = (lower: q.rollout ? q.at : prior.at, upper: q.at, level: level)
            // Each crossing happened at some moment between two readings. Take
            // the shortest stretch whose usage that leaves within 15%.
            for start in open.reversed() {
                let weight = weights.between(start.upper, next.upper)
                let most = weights.between(start.lower, next.upper).quota, least = weights.between(start.upper, next.lower).quota
                guard most - least <= 0.3 * weight.quota else { continue }
                list[i].observations.append(.init(at: q.at, points: next.level - start.level, weight: weight))
                open.removeAll()
                break
            }
            open.append(next)
        }
        // A plan switch can preserve the same account and window IDs. Keep the
        // conversion mix and comparisons inside the surviving series.
        let mixEnd = max(cutoff, list.last?.last.at ?? cutoff)
        let recent = calendar.date(byAdding: .day, value: -14, to: mixEnd.historyDate)?.historyMS ?? mixEnd
        let mixStart = max(recent, (list.first?.first.at ?? mixEnd) - 1)
        var mixTokens = 0, mixPrices = SIMD3<Double>()
        for charge in sortedCharges where charge.scope == scope && charge.at > mixStart && charge.at <= mixEnd && charge.newest != .zero {
            mixTokens += charge.weight.raw; mixPrices += charge.newest
        }
        self.mixTokens = mixTokens; self.mixPrices = mixPrices
        archivedCount = archived.count
        list = archived + list
        Self.estimate(&list, weekly: minutes == 10080, calendar: calendar)
        cycles = list
    }

    /// A window decides its own point once a quarter of its stretches agree,
    /// with at least eight weekly stretches seen over 48 hours on three days,
    /// or four five-hour ones. Only such windows are compared, and a weekly
    /// cap more than 10% below the earlier ones starts afresh, like a plan
    /// change. Other windows take the level that the recent windows of the
    /// same plan agree on (four weeks, or seven days of five-hour windows),
    /// else their own best guess.
    private static func estimate(_ list: inout [Cycle], weekly: Bool, calendar: Calendar) {
        let lookback = (weekly ? 28 : 7) * HistoryShard.span, near = weekly ? 1.1 : 1.25
        var first = 0, baseline: [Double] = []
        for i in list.indices {
            if list[i].planChanged { first = i; baseline.removeAll() }
            let cycle = list[i]
            let usable = cycle.observations.indices.filter { cycle.observations[$0].usable }
            let own = cluster(usable.map { cycle.observations[$0].value }, near: near)
            var established = false
            if let own, own.confirmed, usable.count >= (weekly ? 8 : 4),
               own.members.count >= max(weekly ? 4 : 3, (usable.count + 3) / 4) {
                established = !weekly
                if weekly, cycle.last.at - cycle.first.at >= 48 * 3_600_000 {
                    var dates = Set<Date>()
                    for step in cycle.steps where dates.count < 3 { dates.insert(calendar.startOfDay(for: step.at.historyDate)) }
                    established = dates.count >= 3
                }
            }
            if established, let own {
                list[i].established = true
                list[i].own = own.center
                list[i].point = own.center
                list[i].support = own.members.count
                list[i].members = Set(own.members.map { usable[$0] })
                if baseline.count >= 2, let typical = historyMedian(Array(baseline.suffix(3))) {
                    let change = own.center / typical - 1
                    list[i].change = change * 100
                    if weekly, change < -0.1 { first = i; baseline.removeAll() }
                }
                baseline.append(own.center)
                continue
            }
            var values: [Double] = [], owners: [(cycle: Int, index: Int)] = []
            for j in first...i where j == i || list[j].reset > cycle.start - lookback {
                for (k, o) in list[j].observations.enumerated() where o.usable {
                    values.append(o.value); owners.append((j, k))
                }
            }
            let pooled = cluster(values, near: near)
            if let pooled, pooled.confirmed || own == nil {
                list[i].point = pooled.center
                list[i].support = pooled.members.count
                list[i].members = Set(pooled.members.compactMap { owners[$0].cycle == i ? owners[$0].index : nil })
            } else if let own {
                list[i].point = own.center
                list[i].support = own.members.count
                list[i].members = Set(own.members.map { usable[$0] })
            }
        }
    }

    /// Prices per point within 10% of each other. Other devices only lower a
    /// stretch's price, so the answer is the best-supported group near the
    /// top, with at least two members in the upper half. Without one, the
    /// median of the top quarter is a provisional guess. The meter lags a
    /// little, which moves the short stretches of a five-hour window more, so
    /// there the highest few are often chance and `near` is wider.
    static func cluster(_ values: [Double], near: Double = 1.1) -> (center: Double, members: [Int], confirmed: Bool)? {
        guard !values.isEmpty else { return nil }
        let order = values.indices.sorted { values[$0] < values[$1] }
        let sorted = order.map { values[$0] }
        let upper = max(0, sorted.count - max(2, (sorted.count + 1) / 2))
        func index(_ x: Double, after: Bool) -> Int {
            var lo = 0, hi = sorted.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if after ? sorted[mid] <= x : sorted[mid] < x { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
        func around(_ x: Double) -> Range<Int> { index(x * 0.9, after: false)..<index(x * 1.1, after: true) }
        func median(_ r: Range<Int>) -> Double {
            let mid = r.lowerBound + r.count / 2
            return r.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
        }
        var groups: [(center: Double, range: Range<Int>)] = []
        var top = 0.0, seed = sorted.count - 1
        while seed >= 0 {
            let value = sorted[seed]
            // A group around a seed centers at most 21% above it.
            if value * 1.21 * near < top { break }
            let range = around(median(around(value)))
            if range.count >= 2, range.upperBound - max(range.lowerBound, upper) >= 2 {
                let center = median(range)
                groups.append((center, range)); top = max(top, center)
            }
            seed = index(value, after: false) - 1
        }
        if let best = groups.filter({ $0.center * near >= top }).max(by: { ($0.range.count, $0.center) < ($1.range.count, $1.center) }) {
            return (best.center, best.range.map { order[$0] }, true)
        }
        let quarter = (sorted.count - (sorted.count + 3) / 4)..<sorted.count
        return (median(quarter), quarter.map { order[$0] }, false)
    }

    /// Takes the shared estimate for the windows it knows.
    mutating func adopt(_ prices: HistoryPrices) {
        guard minutes == 10080 else { return }
        for i in cycles.indices {
            if let dollars = prices.dollars(cycles[i], meter: meter, scope: scope) { cycles[i].point = dollars }
        }
    }

    /// What a point costs now, for usage read without the meter's history.
    var latest: HistoryQuotaPoint? { cycles.last.flatMap { cycle in cycle.point.map { HistoryQuotaPoint(scope: scope, dollars: $0) } } }

    func point(at: Int, scope: String?) -> Double? {
        guard self.scope == scope, let first = cycles.first, at >= first.first.at else { return nil }
        return cycles.last { $0.start <= at && at < $0.reset && (!$0.interrupted || $0.first.at <= at && at <= $0.last.at) }?.point
    }
    /// A limit in plan-usage dollars as tokens of each newest model, at the
    /// token types of the last 14 days' verified requests.
    private func models(_ dollars: Double) -> [HistoryModelCap] {
        guard mixTokens > 0 else { return [] }
        return newest.indices.compactMap { k in
            mixPrices[k] > 0 ? HistoryModelCap(model: newest[k].id, times: newest[k].times,
                                                tokens: dollars * newest[k].times * Double(mixTokens) / mixPrices[k]) : nil
        }
    }
    /// One rise of the meter and this Mac's part of it, nil without a price
    /// per point or enough priced usage. Partial when some usage is unpriced
    /// or exceeds what the meter counted.
    private struct Rise {
        let at: Int
        let points: Double
        let local: Double?
        let partial: Bool
    }
    /// The meter moves in whole points, so a rise reports all usage since the
    /// last one, often an hour of it. What this Mac used beyond a rise waits
    /// for the next one, up to a point. A rise that nobody watched for longer
    /// is spread over that time.
    private func rises(in range: Range<Int>) -> [Rise] {
        var result: [Rise] = []
        for c in cycles where c.first.at < range.upperBound && c.last.at >= range.lowerBound {
            var waiting = 0.0, since = HistoryWeight(), end = c.first.at
            func add(_ from: Int, _ through: Int) {
                let value = weights.between(from, through)
                since = since + value
                if let point = c.point { waiting += value.quota / point }
            }
            for s in c.steps where s.from < range.upperBound {
                // The meter can have risen unseen while nobody read it.
                if s.from > end { add(end, s.from); waiting = min(1, waiting) }
                add(s.from, s.at)
                end = s.at
                guard s.rise > 0 else { continue }
                // Unverified requests count like another device's usage.
                let local = c.point != nil && since.unknown <= since.raw / 50 ? min(s.rise, waiting) : nil
                let rise = Rise(at: s.at, points: s.rise, local: local, partial: since.partial || waiting > s.rise + 1)
                result += (s.long ? spread(rise, since: s.from) : [rise]).filter { range.contains($0.at) }
                waiting = local.map { min(1, waiting - $0) } ?? 0
                since = HistoryWeight()
            }
        }
        return result
    }
    /// This Mac's part goes to when it was used, the rest evenly to all of the
    /// time. Hours begin on a quarter hour in every time zone.
    private func spread(_ rise: Rise, since: Int) -> [Rise] {
        let used = weights.between(since, rise.at).quota, all = Double(rise.at - since)
        var result: [Rise] = [], from = since
        while from < rise.at {
            let at = min(rise.at, ((from + 1) / 900_000 + 1) * 900_000 - 1), time = Double(at - from) / all
            let local = rise.local.map { $0 * (used > 0 ? weights.between(from, at).quota / used : time) }
            result.append(Rise(at: at, points: (local ?? 0) + (rise.points - (rise.local ?? 0)) * time, local: local, partial: rise.partial))
            from = at
        }
        return result
    }
    func bar(_ range: Range<Int>) -> HistoryQuotaBar { bars([range])[0] }
    /// Consecutive ranges, each with the rises inside it.
    func bars(_ ranges: [Range<Int>], keepingKnownShares: Bool = false) -> [HistoryQuotaBar] {
        guard let first = ranges.first, let last = ranges.last else { return [] }
        let rises = rises(in: first.lowerBound..<max(first.lowerBound, last.upperBound))
        return ranges.map { range in
            var covered = 0, split = true, partial = false
            for c in cycles where c.first.at < range.upperBound && c.last.at >= range.lowerBound {
                var end: Int?
                for s in c.steps where s.at >= range.lowerBound && s.from < range.upperBound {
                    if let end, end != s.from { partial = true }
                    covered += min(s.at + 1, range.upperBound) - max(end == s.from ? s.from + 1 : s.from, range.lowerBound)
                    end = s.at
                    split = split && c.point != nil
                }
            }
            guard covered > 0 else {
                return .init(start: range.lowerBound, observed: nil, local: nil, other: nil, partial: covered < range.count)
            }
            let inside = rises.filter { range.contains($0.at) }, known = inside.compactMap(\.local)
            let observed = inside.reduce(0) { $0 + $1.points }
            let divided = (keepingKnownShares && !known.isEmpty) || (split && known.count == inside.count)
            let local = divided ? known.reduce(0, +) : nil
            let unknown = keepingKnownShares && known.count < inside.count
                ? inside.reduce(0) { $0 + ($1.local == nil ? $1.points : 0) } : 0
            return .init(start: range.lowerBound, observed: observed, local: local, other: local.map { max(0, observed - unknown - $0) },
                         partial: partial || covered < range.count || inside.contains(where: \.partial),
                         undivided: unknown > 0 ? unknown : nil)
        }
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
            let dots = c.observations.indices.filter { c.observations[$0].shown }.map { index in
                HistoryCrossing(at: c.observations[index].at, dollarsPerPoint: c.observations[index].value,
                                included: c.members.contains(index))
            }
            let gap = c.coverageGap(at: now)
            let change = c.change
            let local = weights.between(c.first.at - 1, c.last.at)
            // Unverified usage only lowers the estimate, like other devices.
            let partial = gap || c.interrupted || local.unknown != 0
            // Other devices are assumed to use the same models as this Mac.
            let rate = local.quota > 0 ? local.usd / local.quota : 1
            return .init(start: c.start, last: c.last.at, reset: c.reset, used: c.last.used, projected: projected,
                         exhaustedAt: c.exhausted, provisional: live, interrupted: c.interrupted, partial: partial, coverageGap: gap,
                         apiDollars: c.point.map { $0 * 100 },
                         changePercent: change, possibleReduction: minutes == 10080 && (change ?? 0) < -10.000001, support: c.support,
                         observations: Array(dots.suffix(100)), ended: c.ended, planChanged: c.planChanged,
                         value: c.point.map { $0 * c.last.used * rate })
        }
        let finished = cycles.dropFirst(archivedCount).filter { $0.reset <= now && $0.first.at < period.upperBound && !$0.interrupted }
        let measured = finished.filter { !$0.shiftedStart && !$0.coverageGap(at: now) }.suffix(7)
        let average = measured.isEmpty ? nil : measured.map(\.last.used).reduce(0, +) / Double(measured.count)
        let typical = finished.suffix(7).compactMap { $0.own.map { $0 * 100 } }
        let total = bar(period), bars = bars(bins)
        let peakAt = bars.filter { ($0.observed ?? 0) > 0 }.max { ($0.observed ?? 0) < ($1.observed ?? 0) }?.start
        var weeklyAverage: Double?
        if let days = monthDays, days > 0, minutes == 10080, let observed = total.observed {
            weeklyAverage = observed * 7 / Double(days)
        }
        return .init(provider: provider, group: meter.group, minutes: minutes, cycles: rows,
                     models: displayed.last?.point.map { models($0 * 100) } ?? [],
                     typicalDollars: typical.count >= 2 ? historyMedian(typical) : nil,
                     exhaustedCount: cycles.compactMap(\.exhausted).filter(period.contains).count, averageUsed: average,
                     averageCycleCount: measured.count, previous: previous.map(bar), peakAt: peakAt, weeklyAverage: weeklyAverage, total: total, bars: bars)
    }
}
