import Foundation

/// `week` is a rolling seven days that end on the anchor's day; a month and a
/// year are the calendar's.
package enum HistoryPeriod: String, Codable, Sendable { case day, week, month, year }
package enum HistoryMetric: String, Codable, Sendable, CaseIterable { case tokens, value, time, hit, quota }
package enum HistoryTokenGrouping: String, Codable, Sendable, CaseIterable { case service, type, model, project, source, agent }
package enum HistorySpeedAxis: String, Codable, Sendable { case date, hour }

package struct HistoryQuery: Sendable {
    package var deepseekCurrency: DeepSeekCurrency
    package var period: HistoryPeriod
    package var anchor: Date
    package var provider: AgentProvider?
    package var project: String?
    package var host: String?
    package var metric: HistoryMetric = .time
    package var grouping: HistoryTokenGrouping = .service
    package var axis: HistorySpeedAxis = .date
    package var hideProjectNames = false
    /// Local days a Day query covers, for a task that ran on several days.
    package var days = 1
    var clip: Range<Int>?
    package init(_ period: HistoryPeriod, anchor: Date, provider: AgentProvider? = nil, project: String? = nil,
                 deepseekCurrency: DeepSeekCurrency = .cny) {
        self.deepseekCurrency = deepseekCurrency
        self.period = period; self.anchor = anchor; self.provider = provider; self.project = project
    }
}

struct HistoryBounds {
    let current, previous: Range<Int>
    let end, periodEnd: Int
    let bins: [Range<Int>]
    let quarters: [Range<Int>]
    let next, back: Int

    init(_ query: HistoryQuery, calendar: Calendar, now: Date) {
        var cal = calendar
        cal.firstWeekday = 2
        let unit: Calendar.Component
        switch query.period {
        case .day, .week: unit = .day
        case .month: unit = .month
        case .year: unit = .year
        }
        var period = cal.dateInterval(of: unit, for: min(query.anchor, now))!
        if query.period == .day, query.days > 1, let end = cal.date(byAdding: .day, value: query.days, to: period.start) {
            period = DateInterval(start: period.start, end: end)
        }
        // A week is the anchor's day and the six before it, so it never
        // starts out empty the way a calendar week does.
        let lastDay = period.start
        if query.period == .week, let first = cal.date(byAdding: .day, value: -6, to: lastDay) {
            period = DateInterval(start: first, end: period.end)
        }
        let start = period.start
        let cutoff = min(period.end, now)
        let available = start.historyMS..<max(start.historyMS, cutoff.historyMS)
        current = query.clip?.clamped(to: available) ?? available
        periodEnd = period.end.historyMS
        end = min(periodEnd, query.clip?.upperBound ?? .max)
        back = cal.date(byAdding: unit, value: -1, to: start)!.historyMS
        if query.period == .week, lastDay < cal.startOfDay(for: now), let later = cal.date(byAdding: .day, value: 7, to: lastDay) {
            // The newest seven days end today, even when fewer are left to go.
            next = min(later, cal.startOfDay(for: now)).historyMS
        } else { next = end }
        let before = query.period == .day || query.period == .week ? cal.date(byAdding: .day, value: -7, to: start)! : back.historyDate
        let lastEnd = query.period == .week ? start : cal.date(byAdding: unit, value: 1, to: before)!
        // Compare the same wall-clock time, even on 23/25-hour days. A shorter
        // preceding month ends at its own final midnight.
        let days = cal.dateComponents([.day], from: start, to: cal.startOfDay(for: cutoff)).day ?? 0
        let previousDate = cal.date(byAdding: .day, value: days, to: before) ?? lastEnd
        let time = cal.dateComponents([.hour, .minute, .second, .nanosecond], from: cutoff)
        let sameClock = cal.date(bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: time.second ?? 0,
                                 of: previousDate)?.addingTimeInterval(Double(time.nanosecond ?? 0) / 1e9)
        let previousEnd = cutoff == period.end ? lastEnd : min(lastEnd, sameClock ?? previousDate)
        previous = before.historyMS..<max(before.historyMS, previousEnd.historyMS)
        func intervals(_ component: Calendar.Component, _ step: Int) -> [Range<Int>] {
            var array: [Range<Int>] = [], date = start
            while date < period.end, array.count < 128 {
                guard let to = cal.date(byAdding: component, value: step, to: date), to > date else { break }
                array.append(date.historyMS..<min(period.end, to).historyMS)
                date = to
            }
            return array
        }
        switch query.period {
        case .day: bins = intervals(.hour, 1)
        case .week, .month: bins = intervals(.day, 1)
        case .year: bins = intervals(.month, 1)
        }
        quarters = query.period == .day ? intervals(.minute, 15) : bins
    }

    /// Whether the two periods can be compared for these services' tasks on
    /// this Mac: both were recorded, except for at most 2% of the time.
    func compares(_ services: Set<AgentProvider>, since: Int, lost: [AgentProvider: [HistoryRange]]) -> Bool {
        guard previous.lowerBound >= since, !previous.isEmpty else { return false }
        return services.allSatisfy { service in
            [previous, current].allSatisfy { period in
                HistoryRange.union((lost[service] ?? []).compactMap { $0.overlap(period) }).reduce(0) { $0 + $1.count } <= period.count / 50
            }
        }
    }

    /// A day, seven days by their first and last, a month or a year. The year
    /// shows only when it is not this one.
    func title(_ period: HistoryPeriod, now: Int, calendar: Calendar) -> String {
        let start = current.lowerBound.historyDate, last = (end - 1).historyDate
        let year = calendar.component(.year, from: now.historyDate)
        func day(_ date: Date) -> String {
            let style = Date.FormatStyle.dateTime.month().day()
            return L10n.format(date, calendar.component(.year, from: date) == year ? style : style.year(), calendar: calendar)
        }
        switch period {
        case .day: return L10n.format(start, .dateTime.month().day().weekday(), calendar: calendar)
        case .week: return L10n.text("history.range", day(start), day(last))
        case .month: return L10n.format(start, .dateTime.year().month(.wide), calendar: calendar)
        case .year: return L10n.format(start, .dateTime.year(), calendar: calendar)
        }
    }
}

package struct HistoryTokenBreakdown: Codable, Sendable, Equatable {
    package var read = 0, write = 0, input = 0, output = 0
    package var write5m = 0, write1h = 0
    package var incomplete = false
    // Keep all known counts in the totals. Only complete requests can
    // contribute to both sides of the cache-hit ratio.
    private var splitRead, splitInput: Int?
    package var newInput: Int { write + input }
    package var total: Int { read + newInput + output }
    package var hitPercent: Double? {
        guard let splitRead, let splitInput else { return nil }
        return splitInput == 0 ? 0 : Double(splitRead) * 100 / Double(splitInput)
    }
    mutating func add(_ t: HistoryTokens) {
        guard t.valid else { incomplete = true; return }
        if let read = t.read, let write = t.write, let input = t.input, t.output != nil {
            splitRead = (splitRead ?? 0) + read
            splitInput = (splitInput ?? 0) + read + write + input
        } else { incomplete = true }
        read += t.read ?? 0; write += t.write ?? 0; input += t.input ?? 0; output += t.output ?? 0
        write5m += t.write5m ?? 0; write1h += t.write1h ?? 0
    }
    package mutating func add(_ other: Self) {
        read += other.read; write += other.write; input += other.input; output += other.output
        write5m += other.write5m; write1h += other.write1h
        incomplete = incomplete || other.incomplete
        if let r = other.splitRead, let i = other.splitInput {
            splitRead = (splitRead ?? 0) + r; splitInput = (splitInput ?? 0) + i
        }
    }
}
/// What some usage took of a service's weekly quota, in points. Usage that
/// drew on several of its quotas keeps one share for each, since their points
/// don't add up; the largest stands for them where only one can show.
package struct HistoryShare: Codable, Sendable, Equatable {
    /// Which of the service's quotas, for one with several.
    package var group: String?
    package var points = 0.0
    /// The tokens it stands for and those among them without a known price,
    /// which leave the points too low.
    package var tokens = 0, unpriced = 0
    /// The shares of the service's other quotas.
    private var others: [HistoryShare]?
    package init(points: Double = 0, tokens: Int = 0, unpriced: Int = 0, group: String? = nil) {
        self.points = points; self.tokens = tokens; self.unpriced = unpriced; self.group = group
    }
    private var empty: Bool { tokens == 0 && points == 0 && unpriced == 0 }
    package mutating func add(_ other: Self) {
        guard group != other.group || others != nil || other.others != nil else {
            points += other.points; tokens += other.tokens; unpriced += other.unpriced
            return
        }
        for part in other.parts where !part.empty {
            if empty, others == nil { self = part }
            else if part.group == group { points += part.points; tokens += part.tokens; unpriced += part.unpriced }
            else if let i = others?.firstIndex(where: { $0.group == part.group }) { others?[i].add(part) }
            else { others = (others ?? []) + [part] }
        }
    }
    /// One for each quota.
    package var parts: [HistoryShare] {
        guard let others else { return [self] }
        var own = self
        own.others = nil
        return [own] + others
    }
    /// Shown only when unpriced tokens stay within 2% of all tokens.
    package var shown: Double? {
        parts.compactMap { $0.points > 0 && $0.unpriced <= $0.tokens / 50 ? $0.points : nil }.max()
    }
}
package struct HistoryUsage: Codable, Sendable, Equatable {
    package var runningMS = 0, tasks = 0, requests = 0, peak = 0
    package var tokens = HistoryTokenBreakdown()
    package var partial = false
    package var cny, usd: Double?
    package var cost: Double? { usd ?? cny }
    package var credits: Double?
    /// Against one provider's weekly cap, so mixed totals have no use for it.
    package var share = HistoryShare()
    /// Estimated points, unless too many tokens lack a price.
    package var estimatedPoints: Double? { share.shown }
    /// The same tokens at official API prices.
    package var api = HistoryValue()
    /// The API value, unless too many tokens lack a price.
    package var apiDollars: Double? { api.shown(tokens: tokens.total) }

    mutating func addCost(_ nanoCNY: Int, model: String?, currency: DeepSeekCurrency) {
        guard let cost = currency.estimate(nanoCNY: nanoCNY, model: model) else { partial = true; return }
        if currency == .usd { usd = (usd ?? 0) + cost }
        else { cny = (cny ?? 0) + cost }
    }

    mutating func addToolCost(_ nanoCNY: Int, currency: DeepSeekCurrency) {
        let cost = Double(nanoCNY) / 1e9
        if currency == .usd { usd = (usd ?? 0) + cost * (currency.searchCallPrice / DeepSeekCurrency.cny.searchCallPrice) }
        else { cny = (cny ?? 0) + cost }
    }

    /// Sum independent parts. Running time and tasks add because parts never
    /// share a root on the same local day; the peak keeps the larger value.
    package mutating func add(_ other: Self) {
        runningMS += other.runningMS; tasks += other.tasks; requests += other.requests
        peak = max(peak, other.peak)
        tokens.add(other.tokens); api.add(other.api); share.add(other.share)
        partial = partial || other.partial
        if let v = other.cny { cny = (cny ?? 0) + v }
        if let v = other.usd { usd = (usd ?? 0) + v }
        if let v = other.credits { credits = (credits ?? 0) + v }
    }
}
package struct HistoryServiceUsage: Codable, Sendable {
    package let provider: AgentProvider
    package let usage: HistoryUsage
}
package struct HistoryBucket: Codable, Sendable {
    package let start, end: Int
    package let label: String
    package let usage: HistoryUsage?
    package let services: [HistoryServiceUsage]
}
package struct HistoryRate: Codable, Sendable {
    /// Median speed of the responses, in output tokens per second.
    package let median: Double?
    package let samples: Int
    package let ttftMS: Double?
    package let ttftSamples: Int

    // The hour and date curves share lightweight samples. Avoid copying full
    // requests into every bin of both curves.
    struct Sample {
        let at, hourAt: Int
        let speed, ttft: Double?

        init?(_ r: HistoryRequest) {
            guard !r.partial else { return nil }
            at = r.at; hourAt = r.start ?? r.at
            speed = r.timing != .unavailable && (r.tokens.output ?? 0) > 0 ? r.tokensPerSecond : nil
            ttft = r.firstOutput == .unavailable ? nil : r.ttft.map(Double.init)
            if speed == nil && ttft == nil { return nil }
        }
    }
    init(median: Double?, samples: Int, ttftMS: Double?, ttftSamples: Int) {
        self.median = median; self.samples = samples
        self.ttftMS = ttftMS; self.ttftSamples = ttftSamples
    }
    init(_ values: [Sample]) {
        let speeds = values.compactMap(\.speed)
        let times = values.compactMap(\.ttft)
        median = historyMedian(speeds); samples = speeds.count
        ttftMS = historyMedian(times); ttftSamples = times.count
    }
    init(requests: [HistoryRequest]) { self.init(requests.compactMap(Sample.init)) }
}

typealias HistoryRange = Range<Int>
extension Range where Bound == Int {
    func overlap(_ other: Self) -> Self? {
        let from = Swift.max(lowerBound, other.lowerBound), to = Swift.min(upperBound, other.upperBound)
        return to > from ? from..<to : nil
    }
    static func union(_ spans: [Self]) -> [Self] {
        var result: [Self] = []
        for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) where !span.isEmpty {
            if let last = result.last, last.upperBound >= span.lowerBound {
                result[result.count - 1] = last.lowerBound..<Swift.max(last.upperBound, span.upperBound)
            } else { result.append(span) }
        }
        return result
    }
}

struct HistoryWork: Sendable {
    let segment: HistorySegment
    let root: String
    let project: String?
    let running, background: [HistoryRange]
    let accounting: Bool
    let partial: Bool
    var provider: AgentProvider { segment.provider }
    var child: Bool { segment.parent != nil }

    /// `gaps`: when the record stopped. `read`: such times whose logs were read later.
    init(_ s: HistorySegment, root: String, project: String?, gaps: [Int], read: [Int] = []) {
        segment = s; self.root = root; self.project = project
        accounting = s.accountingOnly
        var active: [HistoryRange] = [], waiting: [HistoryRange] = []
        var partial = s.incomplete
        // Advance only to observed evidence. Source disappearance cannot close a
        // task, and a persisted unfinished task cannot run forever on relaunch.
        for (i, mark) in s.marks.enumerated() where mark.state == .running || mark.state == .waitingForBackground {
            let next = i + 1 < s.marks.count ? s.marks[i + 1] : nil
            // A reader that begins during a wait notes it again. Nothing in
            // this turn came of it yet: a report opens a turn of its own.
            if mark.state == .waitingForBackground, next != nil, s.marks[i...].allSatisfy({ $0.state == mark.state }) { continue }
            var stop = next?.at ?? s.last
            if next?.state == .gap && next?.evidenceEnd != true || gaps.contains(where: { $0 > mark.at && $0 < stop }) {
                let cutoff = min(stop, gaps.first { $0 > mark.at } ?? stop)
                let evidence = s.requests.values.map(\.at) + s.tools.values.compactMap(\.end)
                // A connection can close in the same millisecond as its last frame.
                stop = evidence.filter { $0 >= mark.at && (s.host == nil ? $0 < cutoff : $0 <= cutoff) }.max() ?? mark.at
                partial = true
            }
            // The logs miss nothing, but a turn that was quiet for long after
            // the last reader stopped may have stood still, as this Mac slept.
            var spans: [HistoryRange] = [], from = mark.at
            for at in read where at > from && at < stop {
                let next = min(s.facts.lazy.filter { $0 >= at }.min() ?? stop, stop)
                guard next - at > 600_000 else { continue }
                spans.append(from..<at); from = next
            }
            if stop > from { spans.append(from..<stop) }
            active += spans
            if mark.state == .waitingForBackground { waiting += spans }
        }
        if !accounting && s.marks.isEmpty { partial = true }
        self.partial = partial
        running = active; background = waiting
    }
    // A state change can close yesterday's work without adding any
    // activity today. Only positive spans and in-range events qualify.
    func intersects(_ range: HistoryRange) -> Bool {
        guard !range.isEmpty, segment.start < range.upperBound, segment.last >= range.lowerBound else { return false }
        return running.contains { $0.overlaps(range) } ||
            segment.requests.values.contains { range.contains($0.at) } ||
            segment.tools.values.contains { tool in
                guard let start = tool.start else { return tool.end.map(range.contains) ?? false }
                if let end = tool.end, end > start { return (start..<end).overlaps(range) }
                return range.contains(start)
            } ||
            segment.compactions.contains { range.contains($0.at) }
    }
}

package struct HistoryFolder: Codable, Hashable, Sendable {
    package let name: String
    package let host: String?
}

package struct HistoryAnalytics: Sendable {
    package let providers: [AgentProvider]
    package let folders: [HistoryFolder]
    package private(set) var machines = [String: HistoryTransport]()
    let query: HistoryQuery
    let bounds: HistoryBounds
    let calendar: Calendar
    let pricing: HistoryPricing
    let work: [HistoryWork]
    var taskRead: TaskRead?
    var taskWindows: [HistoryQuotaMeter: [HistoryPrices.Window]] = [:]
    let allowances: [HistoryQuotaEstimator]
    /// Known already, for data without quota readings.
    let points: [HistoryQuotaMeter: HistoryQuotaPoint]
    /// The gaps in which a service's whole record stopped. They end the
    /// evidence of its tasks, unless their time was read later. Even then a
    /// task that was not seen again has ended unseen.
    let breaks: [AgentProvider: [Int]]
    let since: Int
    /// When each service's tasks on this Mac were not recorded.
    let lost: [AgentProvider: [HistoryRange]]
    let clock: Int

    package init(days: [HistoryDay], query: HistoryQuery, now: Date, calendar: Calendar = .current, pricing: HistoryPricing, since: Int = 0,
                 points: [HistoryQuotaMeter: HistoryQuotaPoint] = [:], lost: [AgentProvider: [Range<Int>]] = [:]) {
        self.init(days: days, query: query, now: now, calendar: calendar, pricing: pricing, since: since, earlier: [:], points: points, lost: lost)
    }

    /// `earlier`: usage from days whose tasks are left out.
    init(days: [HistoryDay], query: HistoryQuery, now: Date, calendar: Calendar, pricing: HistoryPricing, since: Int,
         earlier: [HistoryQuotaMeter: [HistoryCharge]], points: [HistoryQuotaMeter: HistoryQuotaPoint] = [:], prices: HistoryPrices = .init(),
         lost: [AgentProvider: [HistoryRange]] = [:]) {
        self.query = query; self.calendar = calendar; self.pricing = pricing; self.since = since; self.points = points; self.lost = lost
        let bounds = HistoryBounds(query, calendar: calendar, now: now)
        self.bounds = bounds
        let asOf = min(bounds.end - 1, now.historyMS)
        clock = now.historyMS
        var stops: [AgentProvider: [Int]] = [:]
        for day in days { for (p, times) in day.breaks { stops[p, default: []] += times } }
        for p in stops.keys { stops[p]?.sort() }
        breaks = stops
        let filled = HistoryDay.filled(days), read = filled.mapValues { $0.sorted() }
        for (p, times) in filled { stops[p]?.removeAll(where: times.contains) }
        let segments = HistoryDay.joinedSegments(days)
        let roots = Dictionary(grouping: segments, by: \.session)
        let samples = days.flatMap(\.quota).filter { $0.serviceWide && (query.provider == nil || query.provider == $0.provider) }
        let metered = Set(samples.map(\.provider))
        var charges = earlier, tasks: [HistoryWork] = []
        var services = Set<AgentProvider>(), projects = Set<HistoryFolder>()
        for s in segments {
            let selected = query.provider == nil || query.provider == s.provider
            if selected, metered.contains(s.provider) {
                for request in s.requests.values {
                    charges[HistoryQuotaMeter(s.provider, model: request.model), default: []].append(HistoryCharge(request, provider: s.provider, pricing: pricing))
                }
            }
            guard s.start < bounds.current.upperBound else { continue }
            if !selected && s.last < bounds.current.lowerBound { continue }
            var root = s.session, folder = s.project, parent = s.parent
            var visited = Set<String>()
            while let id = parent, visited.count < 64, visited.insert(root).inserted {
                guard let owner = roots[id]?.last(where: { $0.start <= s.start }) ?? roots[id]?.first else {
                    // Siblings still share their known Codex parent when its
                    // own rollout was cleaned up or lies outside the query.
                    if s.provider == .codex { root = id }
                    break
                }
                guard owner.provider == s.provider, owner.host == s.host else { break }
                root = id; folder = owner.project ?? folder; parent = owner.parent
            }
            let item = HistoryWork(s, root: root, project: folder, gaps: s.host == nil ? stops[s.provider] ?? [] : [],
                                   read: s.host == nil ? read[s.provider] ?? [] : [])
            if item.intersects(bounds.current) {
                services.insert(s.provider)
                if !item.accounting, let host = s.host { machines[host] = s.transport }
                if selected, !query.hideProjectNames, let folder, !item.accounting {
                    projects.insert(.init(name: folder, host: s.host))
                }
            }
            guard selected else { continue }
            if let project = query.project, folder != project || s.host != query.host { continue }
            if let host = query.host, s.host != host { continue }
            tasks.append(item)
        }
        for day in days { for row in day.quota where bounds.current.contains(row.at) { services.insert(row.provider) } }
        providers = services.sorted(by: HarnessRegistry.orderedBefore)
        folders = Array(projects.sorted { ($0.name, $0.host ?? "") < ($1.name, $1.host ?? "") }.prefix(512))
        work = tasks
        for meter in charges.keys { charges[meter]?.sort { $0.at < $1.at } }
        struct Series: Hashable { let meter: HistoryQuotaMeter, minutes: Int }
        let grouped = Dictionary(grouping: samples) { Series(meter: $0.meter, minutes: $0.minutes) }
        let order = grouped.keys.sorted { a, b in
            a.meter == b.meter ? a.minutes > b.minutes : HistoryQuotaMeter.orderedBefore(a.meter, b.meter)
        }
        allowances = order.compactMap { key in
            guard let values = grouped[key] else { return nil }
            var estimate = HistoryQuotaEstimator(samples: values, sortedCharges: charges[key.meter] ?? [], newest: pricing.newest(key.meter, at: asOf),
                                                 calendar: calendar, now: now.historyMS, through: asOf)
            estimate?.adopt(prices)
            return estimate
        }
    }

    func weekly(_ meter: HistoryQuotaMeter) -> HistoryQuotaEstimator? {
        allowances.first { $0.meter == meter && $0.minutes == 10080 }
    }
    /// All weekly quotas of a service.
    func weeklies(_ p: AgentProvider) -> [HistoryQuotaMeter: HistoryQuotaEstimator] {
        Dictionary(allowances.lazy.filter { $0.provider == p && $0.minutes == 10080 }.map { ($0.meter, $0) }, uniquingKeysWith: { first, _ in first })
    }
    func usage(_ items: [HistoryWork], in range: HistoryRange) -> HistoryUsage {
        var value = HistoryUsage()
        var intervals: [String: [HistoryRange]] = [:]
        var tasks = Set<String>(), providers = Set<AgentProvider>()
        var share = HistoryShare()
        for item in items where item.intersects(range) {
            let s = item.segment
            providers.insert(s.provider)
            value.partial = value.partial || item.partial
            if !item.accounting {
                let spans = item.running.compactMap { $0.overlap(range) }
                intervals[item.root, default: []] += spans
                // Task identity is a root conversation on one local day.
                // A later day can have events even if only the first has a span.
                var start = max(s.start, range.lowerBound)
                while start < range.upperBound, start <= s.last,
                      let day = calendar.dateInterval(of: .day, for: start.historyDate) {
                    let end = min(range.upperBound, day.end.historyMS)
                    if item.intersects(start..<end) {
                        tasks.insert(item.root + "/" + String(day.start.historyMS))
                    }
                    start = end
                }
            }
            let cycles = weeklies(item.provider)
            for r in s.requests.values where range.contains(r.at) {
                value.requests += 1; value.tokens.add(r.tokens)
                value.api.add(pricing.value(r, provider: s.provider))
                if let cost = r.costNanoCNY { value.addCost(cost, model: r.model ?? s.model, currency: query.deepseekCurrency) }
                else if s.provider == .deepseek { value.partial = true }
                if let cost = r.creditMicros { value.credits = (value.credits ?? 0) + Double(cost) / 1e6 }
                let meter = HistoryQuotaMeter(s.provider, model: r.model), cycle = cycles[meter], known = points[meter]
                if let windows = taskWindows[meter] {
                    let point = windows.last { $0.scope == r.scope && $0.valid.contains(r.at) }?.dollars
                    share.add(pricing.share(r, provider: s.provider, point: point))
                } else if cycle != nil || known != nil {
                    // A task that also used another account's quota, or ran
                    // before the first reading, has no share of its own.
                    let point = cycle?.point(at: r.at, scope: r.scope) ?? known.flatMap { $0.scope == r.scope ? $0.dollars : nil }
                    share.add(pricing.share(r, provider: s.provider, point: point))
                }
            }
            for tool in s.tools.values where range.contains(tool.start ?? tool.end ?? 0) {
                if let cost = tool.costNanoCNY { value.addToolCost(cost, currency: query.deepseekCurrency) }
            }
        }
        value.tasks = tasks.count
        var edges: [(Int, Int)] = []
        for spans in intervals.values {
            for span in HistoryRange.union(spans) {
                value.runningMS += span.count
                edges.append((span.lowerBound, 1)); edges.append((span.upperBound, -1))
            }
        }
        var active = 0
        for (_, delta) in edges.sorted(by: <) { active += delta; value.peak = max(active, value.peak) }
        if providers.count == 1 { value.share = share }
        value.partial = value.partial || value.tokens.incomplete
        return value
    }
    func services(_ items: [HistoryWork], in range: HistoryRange) -> [HistoryServiceUsage] {
        let grouped = Dictionary(grouping: items.filter { $0.intersects(range) }, by: \.provider)
        return grouped.keys.sorted(by: HarnessRegistry.orderedBefore).map { p in
            .init(provider: p, usage: usage(grouped[p] ?? [], in: range))
        }
    }
}

extension HistoryRecorder {
    /// Call only on demand. The returned snapshot is immutable and safe to project
    /// off the main actor. The lookback covers seven preceding cycles and comparisons.
    /// `shared`: apply the same weekly prices as the lists.
    package func analytics(_ query: HistoryQuery, now: Date, calendar: Calendar = .current, shared: Bool = false) async throws -> HistoryAnalytics {
        let pricing = try HistoryPricing.current()
        let prices = shared ? try await prices(now: now, calendar: calendar, context: .init(await currentEpoch(), calendar: calendar, pricing: pricing)) : .init()
        let bounds = HistoryBounds(query, calendar: calendar, now: now)
        let from = min(bounds.previous.lowerBound, bounds.current.lowerBound - 56 * HistoryShard.span) - HistoryShard.span
        // A historical day can precede its cycle's first reliable estimate.
        // Read at most the rest of a week so the Day split agrees with Week.
        let until = min(now.historyMS, bounds.end + 7 * HistoryShard.span)
        let interval = DateInterval(start: max(0, from).historyDate, end: until.historyDate)
        try Task.checkCancellation()
        var days = [HistoryDay](), earlier = [HistoryQuotaMeter: [HistoryCharge]]()
        var metered = Set<AgentProvider>()
        let epoch = try await visitDays(in: interval, calendar: calendar, pricingRevision: pricing.revision) { key, parts, epoch in
            // The comparison cannot predate the recording generation. Older
            // days still supply complete crossing chains and cache predecessors.
            let end = key + HistoryShard.span
            let compare = bounds.previous.lowerBound >= epoch.since && bounds.previous.overlaps(key..<end)
            for part in parts {
                for q in part.quota where q.serviceWide && (query.provider == nil || query.provider == q.provider) {
                    metered.insert(q.provider)
                }
            }
            guard end <= bounds.current.lowerBound, !compare else { days += parts; return }
            var day = HistoryDay.joinedImports(parts)
            for id in Array(day.segments.keys) {
                guard var segment = day.segments.removeValue(forKey: id) else { continue }
                // Keep the final request for cache reuse across the boundary,
                // plus unfinished calls and the last tool end as gap evidence.
                let last = segment.requests.values.max { $0.at < $1.at }
                if metered.contains(segment.provider) {
                    for r in segment.requests.values where r.id != last?.id {
                        earlier[HistoryQuotaMeter(segment.provider, model: r.model), default: []].append(HistoryCharge(r, provider: segment.provider, pricing: pricing))
                    }
                }
                segment.requests = last.map { [$0.id: $0] } ?? [:]
                let lastEnd = segment.tools.values.lazy.compactMap(\.end).max()
                segment.tools = segment.tools.filter { $0.value.end == nil || $0.value.end == lastEnd }
                day.segments[id] = segment
            }
            days.append(day)
        }
        let lost = await lostTimes(now: now)
        try Task.checkCancellation()
        var query = query
        query.deepseekCurrency = epoch.deepseekCurrency
        let result = HistoryAnalytics(days: days, query: query, now: now, calendar: calendar, pricing: pricing,
                                      since: epoch.since, earlier: earlier, prices: prices, lost: lost)
        try await checkEpoch(epoch)
        return result
    }
}
