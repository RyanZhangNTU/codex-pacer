import Foundation

/// One share of a stacked chart: a service, token type, model, folder or source.
package struct HistoryGroup: Codable, Sendable, Hashable {
    package enum Kind: String, Codable, Sendable {
        case service, read, input, output, model, project, local, collaboration, machine, main, subagent, other
    }
    package let kind: Kind
    package var provider: AgentProvider?
    package var model: String?
    package var name: String?
    package var host: String?
    package var transport: HistoryTransport?
}

package struct HistorySeries: Codable, Sendable {
    package let group: HistoryGroup
    package let values: [Double]
    package let total: Double
}

package struct HistoryOverviewBin: Codable, Sendable {
    package let start, end: Int
    package let label: String
    /// Elapsed local days in the bin, for weekly averages.
    package let days: Int
}

/// One indicator tile and its chart: token count, API value, task time in
/// milliseconds or cache hit percentage.
package struct HistoryMetricSeries: Codable, Sendable {
    package let metric: HistoryMetric
    package let total, previous: Double?
    package let values: [Double?]
    /// Stacked shares by grouping raw value: top five and the rest.
    package let groups: [String: [HistorySeries]]
    /// Seven weekdays from Monday, 24 local hours each.
    package let heat: [Double?]
    package let partial: Bool
}

/// Observed weekly quota points. Month and Year values are weekly averages.
package struct HistoryQuotaSeries: Codable, Sendable {
    package let provider: AgentProvider
    package let total, previous, local: Double?
    package let values, locals: [Double?]
    package let heat: [Double?]
    package let partial: Bool
}

package struct HistoryActivity: Codable, Sendable {
    /// The Monday that starts the first of 53 weeks.
    package let start: Int
    /// Running milliseconds for each day; nil after today or before recording.
    package let days: [Int?]
    package let activeDays, longestStreak, currentStreak: Int
    package let busiestDay: Int?
    package let busiestMS: Int
    /// The displayed week or month. A year has none.
    package let highlight: [Int]?
}

package struct HistoryBand: Codable, Sendable, Equatable {
    package let low, median, high: Double
    package let samples: Int
}

package struct HistoryModelStat: Codable, Sendable {
    package let provider: AgentProvider
    package let model: String
    package let name: String
    package let usage: HistoryUsage
    package let share: Double?
    package let speed, ttft: HistoryBand?
    /// The speed band of the previous period.
    package let previous: HistoryBand?
    /// Speed bands for each bin, by date and by local hour.
    package let byDate, byHour: [HistoryBand?]
    package let ttftByDate, ttftByHour: [HistoryBand?]
}

package struct HistoryProjectStat: Codable, Sendable {
    package let project: String
    package let host: String?
    package let usage: HistoryUsage
    package let services: [HistoryServiceUsage]
    /// Token count, API value and task time for each bin.
    package let tokens, value, time: [Double]
}

package struct HistorySaving: Codable, Sendable {
    package let provider: AgentProvider
    package let saved: Double
    package let previous: Double?
}

/// Stats for a week, month or year, aggregated from day rollups.
package struct HistoryOverview: Codable, Sendable {
    package let period: HistoryPeriod
    package let start, end, through: Int
    package let back: Int
    package let next: Int?
    package let title: String
    package let bins: [HistoryOverviewBin]
    package let usage, previous: HistoryUsage?
    package let services: [HistoryServiceUsage]
    package let metrics: [HistoryMetricSeries]
    package let quota: [HistoryQuotaSeries]
    package let activity: HistoryActivity
    package let models: [HistoryModelStat]
    /// Every model of the past year by the day it was first used, whatever the
    /// period and filters, so a chart's color stays with its model.
    package let modelOrder: [HistoryModelChoice]
    package let projects: [HistoryProjectStat]
    package let projectCount: Int
    package let savings: [HistorySaving]
    package let spending: [HistorySpend]
    package let cache: HistoryCache?
    package let providers: [AgentProvider]
    package let folders: [HistoryFolder]
    package let machines: [String: HistoryTransport]
    package let insights: [HistoryInsight]

    package func metric(_ metric: HistoryMetric) -> HistoryMetricSeries? { metrics.first { $0.metric == metric } }
}

extension HistoryUsage {
    func amount(_ metric: HistoryMetric) -> Double? {
        switch metric {
        case .tokens: Double(tokens.total)
        case .value: apiDollars
        case .time: Double(runningMS)
        case .hit: tokens.hitPercent
        case .quota: estimatedPoints
        }
    }
}

extension HistoryBand {
    /// A value counts as often as the responses it stands for.
    init?(_ values: [(value: Double, weight: Double)]) {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted { $0.value < $1.value }, total = sorted.reduce(0) { $0 + $1.weight }
        func percentile(_ p: Double) -> Double {
            var below = 0.0, last: (at: Double, value: Double)?
            for item in sorted {
                let at = total > item.weight ? below / (total - item.weight) : 1
                if at >= p {
                    guard let last, at > last.at else { return item.value }
                    return last.value + (item.value - last.value) * ((p - last.at) / (at - last.at))
                }
                last = (at, item.value); below += item.weight
            }
            return sorted[sorted.count - 1].value
        }
        low = percentile(0.1); median = percentile(0.5); high = percentile(0.9)
        samples = Int(total.rounded())
    }
}

struct HistoryOverviewBuilder {
    let query: HistoryQuery
    let bounds: HistoryBounds
    let calendar: Calendar
    let now: Int
    let since: Int
    let rollups: [HistoryDayRollup]

    private var current: HistoryRange { bounds.current }

    private func selected(_ key: HistoryGroupKey) -> Bool {
        if let p = query.provider, key.provider != p { return false }
        if let project = query.project { return key.project == project && key.host == query.host }
        if let host = query.host { return key.host == host }
        return true
    }
    private func selected(_ row: HistoryTaskRow) -> Bool {
        selected(HistoryGroupKey(provider: row.provider, model: row.model, project: row.project, host: row.host,
                                 delegated: row.origin == .delegated, transport: row.transport))
    }
    private func sum(_ days: [HistoryDayRollup], in range: HistoryRange) -> HistoryUsage? {
        var total = HistoryUsage(), any = false
        for day in days where range.overlaps(day.day..<day.end) {
            for cell in day.cells where selected(cell.key) {
                total.add(cell.usage); any = true
            }
            if query.provider == nil, query.project == nil, query.host == nil { total.peak = max(total.peak, day.peak) }
        }
        return any ? total : nil
    }
    /// The previous period stops at the same point as this one: its last day
    /// keeps the hours before that point.
    private func clipped(_ day: HistoryDayRollup, to range: HistoryRange) -> HistoryDayRollup {
        guard day.day < range.lowerBound || day.end > range.upperBound else { return day }
        var starts: [Int: Bool] = [:]
        func inside(_ hour: Int) -> Bool {
            if let known = starts[hour] { return known }
            let at = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day.day.historyDate)?.historyMS ?? day.day
            let result = range.contains(at)
            starts[hour] = result
            return result
        }
        var copy = day
        copy.cells = day.cells.filter { inside($0.hour) }
        copy.speeds = day.speeds.mapValues { $0.filter { inside(Int($0.hour)) } }
        return copy
    }
    private var comparable: Bool {
        guard bounds.previous.lowerBound >= since, !bounds.previous.isEmpty else { return false }
        let from = bounds.previous, to = current
        var relevant = Set<AgentProvider>()
        for day in rollups where from.overlaps(day.day..<day.end) || to.overlaps(day.day..<day.end) {
            for cell in day.cells where cell.key.host == nil && selected(cell.key) { relevant.insert(cell.key.provider) }
        }
        for day in rollups {
            for (provider, times) in day.gaps where relevant.contains(provider) {
                if times.contains(where: { (from.contains($0) && $0 != from.lowerBound) || (to.contains($0) && $0 != to.lowerBound) }) {
                    return false
                }
            }
        }
        return true
    }

    func build() -> HistoryOverview {
        let days = rollups.filter { current.overlaps($0.day..<$0.end) }
        let earlier = comparable ? rollups.filter { bounds.previous.overlaps($0.day..<$0.end) }.map { clipped($0, to: bounds.previous) } : []
        let bins = makeBins()
        let index = binIndex(bins)
        let usage = sum(days, in: current)
        var previous = earlier.isEmpty ? nil : sum(earlier, in: bounds.previous)
        if usage == nil { previous = nil }
        // Tasks count per root and local day, so they add across days.
        let metrics = HistoryMetric.allCases.filter { $0 != .quota }.map { metric in
            series(metric, days: days, previous: previous, bins: bins, index: index)
        }
        var services: [AgentProvider: HistoryUsage] = [:]
        for day in days { for cell in day.cells where selected(cell.key) { services[cell.key.provider, default: .init()].add(cell.usage) } }
        let serviceRows = services.keys.sorted(by: HarnessRegistry.orderedBefore).map { HistoryServiceUsage(provider: $0, usage: services[$0]!) }
        var providers = Set<AgentProvider>(), machines: [String: HistoryTransport] = [:], folders = Set<HistoryFolder>()
        for day in days {
            providers.formUnion(day.providers)
            for cell in day.cells {
                if let host = cell.key.host { machines[host] = cell.key.transport }
                if !query.hideProjectNames, query.provider == nil || query.provider == cell.key.provider, let name = cell.key.project {
                    folders.insert(HistoryFolder(name: name, host: cell.key.host))
                }
            }
        }
        let projects = query.hideProjectNames ? [] : projectStats(days, bins: bins, index: index)
        let models = modelStats(days, earlier: earlier, bins: bins, index: index)
        let cache = cache(days)
        return HistoryOverview(
            period: query.period, start: current.lowerBound, end: bounds.end, through: current.upperBound,
            back: bounds.back, next: bounds.next <= now ? bounds.next : nil, title: title(), bins: bins,
            usage: usage, previous: previous, services: serviceRows, metrics: metrics,
            quota: quotaSeries(days, earlier: earlier, bins: bins, index: index),
            activity: activity(), models: models, modelOrder: modelOrder(),
            projects: Array(projects.prefix(100)), projectCount: projects.count,
            savings: savings(days, earlier: earlier), spending: spending(days, earlier: earlier, bins: bins, index: index),
            cache: cache, providers: providers.sorted(by: HarnessRegistry.orderedBefore),
            folders: Array(folders.sorted { ($0.name, $0.host ?? "") < ($1.name, $1.host ?? "") }.prefix(512)),
            machines: machines,
            insights: insights(days, earlier: earlier, usage: usage, previous: previous, models: models, cache: cache))
    }

    /// Highlights from the rollups alone. A lower cap needs the whole cycle's
    /// requests, so Quota shows it instead.
    private func insights(_ days: [HistoryDayRollup], earlier: [HistoryDayRollup], usage: HistoryUsage?,
                          previous: HistoryUsage?, models: [HistoryModelStat], cache: HistoryCache?) -> [HistoryInsight] {
        var list = HistoryInsightList(period: query.period)
        if query.project == nil, query.host == nil {
            var counts: [AgentProvider: [Int: Int]] = [:]
            for day in days {
                for (p, windows) in day.exhausted where query.provider == nil || query.provider == p {
                    for (minutes, times) in windows { counts[p, default: [:]][minutes, default: 0] += times.filter(current.contains).count }
                }
            }
            for p in counts.keys.sorted(by: HarnessRegistry.orderedBefore) {
                for (minutes, count) in (counts[p] ?? [:]).sorted(by: { $0.key < $1.key }) {
                    list.exhausted(p, minutes: minutes, count: count)
                }
            }
        }
        if let a = usage, let b = previous, !a.partial, !b.partial {
            list.compare(.tokens, a.tokens.total, b.tokens.total, minimum: 10000, service: query.provider)
            list.compare(.time, a.runningMS, b.runningMS, minimum: 300000, service: query.provider)
            for row in models {
                guard let band = row.speed, band.samples >= 10, let prior = row.previous, prior.samples >= 10 else { continue }
                list.speed(row.provider, model: row.model, name: row.name, rate: band.median, earlier: prior.median)
            }
            if let cache, let prior = self.cache(earlier) {
                list.rewrites(cache, previous: prior, service: query.provider)
            }
        }
        return list.result
    }

    private func title() -> String { bounds.title(query.period, now: now, calendar: calendar) }

    private func makeBins() -> [HistoryOverviewBin] {
        bounds.bins.map { range in
            let style: Date.FormatStyle
            switch query.period {
            case .day: style = Date.FormatStyle().hour()
            case .week: style = Date.FormatStyle().weekday(.abbreviated).day()
            case .month: style = Date.FormatStyle().day()
            case .year: style = Date.FormatStyle().month(.abbreviated)
            }
            var elapsed = 0
            if range.lowerBound < current.upperBound {
                let last = calendar.startOfDay(for: (min(range.upperBound, current.upperBound) - 1).historyDate)
                elapsed = (calendar.dateComponents([.day], from: range.lowerBound.historyDate, to: last).day ?? 0) + 1
            }
            return .init(start: range.lowerBound, end: range.upperBound,
                         label: L10n.format(range.lowerBound.historyDate, style, calendar: calendar), days: elapsed)
        }
    }
    private func binIndex(_ bins: [HistoryOverviewBin]) -> (Int) -> Int? {
        let starts = bins.map(\.start)
        return { at in
            var lo = 0, hi = starts.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if starts[mid] <= at { lo = mid + 1 } else { hi = mid }
            }
            let i = lo - 1
            return i >= 0 && at < bins[i].end ? i : nil
        }
    }
    private func weekday(_ day: Int) -> Int {
        (calendar.component(.weekday, from: day.historyDate) + 5) % 7
    }

    // MARK: Indicator tiles and stacked charts

    private func groupKey(_ key: HistoryGroupKey, _ grouping: HistoryTokenGrouping) -> HistoryGroup {
        switch grouping {
        case .service, .type: return HistoryGroup(kind: .service, provider: key.provider)
        case .model: return HistoryGroup(kind: .model, provider: key.provider, model: key.model ?? "",
                                         name: key.model.map { ModelDisplay.name($0, provider: key.provider) })
        case .project:
            guard let name = key.project else { return HistoryGroup(kind: .other) }
            return HistoryGroup(kind: .project, name: name, host: key.host)
        case .source:
            if key.delegated { return HistoryGroup(kind: .collaboration) }
            if let host = key.host { return HistoryGroup(kind: .machine, host: host, transport: key.transport) }
            return HistoryGroup(kind: .local)
        case .agent: return HistoryGroup(kind: key.subagent ? .subagent : .main)
        }
    }

    private func series(_ metric: HistoryMetric, days: [HistoryDayRollup], previous: HistoryUsage?,
                        bins: [HistoryOverviewBin], index: (Int) -> Int?) -> HistoryMetricSeries {
        var perBin = Array(repeating: HistoryUsage?.none, count: bins.count)
        var heat = Array(repeating: HistoryUsage?.none, count: 168)
        var total = HistoryUsage(), any = false
        var grouped: [HistoryTokenGrouping: [HistoryGroup: [Double]]] = [:]
        var hits: [AgentProvider: [HistoryTokenBreakdown]] = [:]
        let groupings: [HistoryTokenGrouping] = metric == .hit ? [] :
            // Task time belongs to the task, not to one of its conversations.
            HistoryTokenGrouping.allCases.filter { !(metric == .time && ($0 == .type || $0 == .agent)) && !(query.hideProjectNames && $0 == .project) }
        for day in days {
            let w = weekday(day.day)
            guard let bin = index(day.day) else { continue }
            for cell in day.cells where selected(cell.key) {
                any = true
                total.add(cell.usage)
                let slot = w * 24 + min(23, max(0, cell.hour))
                var binned = perBin[bin] ?? HistoryUsage(); binned.add(cell.usage); perBin[bin] = binned
                var hourly = heat[slot] ?? HistoryUsage(); hourly.add(cell.usage); heat[slot] = hourly
                if metric == .hit {
                    var service = hits[cell.key.provider] ?? Array(repeating: HistoryTokenBreakdown(), count: bins.count)
                    service[bin].add(cell.usage.tokens)
                    hits[cell.key.provider] = service
                }
                for grouping in groupings {
                    if grouping == .type {
                        let parts: [(HistoryGroup.Kind, Double)] = metric == .value
                            ? [(.read, cell.usage.api.read), (.input, cell.usage.api.input), (.output, cell.usage.api.output)]
                            : [(.read, Double(cell.usage.tokens.read)), (.input, Double(cell.usage.tokens.newInput)),
                               (.output, Double(cell.usage.tokens.output))]
                        for (kind, value) in parts where value > 0 {
                            grouped[grouping, default: [:]][HistoryGroup(kind: kind), default: Array(repeating: 0, count: bins.count)][bin] += value
                        }
                        continue
                    }
                    let value: Double
                    switch metric {
                    case .tokens: value = Double(cell.usage.tokens.total)
                    case .value: value = cell.usage.api.total
                    case .time: value = Double(cell.usage.runningMS)
                    default: value = 0
                    }
                    guard value > 0 else { continue }
                    let group = groupKey(cell.key, grouping)
                    grouped[grouping, default: [:]][group, default: Array(repeating: 0, count: bins.count)][bin] += value
                }
            }
        }
        var groups: [String: [HistorySeries]] = [:]
        if metric == .hit {
            // Cache hit is a ratio: each service keeps its own line.
            groups[HistoryTokenGrouping.service.rawValue] = hits.keys.sorted(by: HarnessRegistry.orderedBefore).map { p in
                let parts = hits[p] ?? []
                var all = HistoryTokenBreakdown()
                for part in parts { all.add(part) }
                return HistorySeries(group: HistoryGroup(kind: .service, provider: p),
                                     values: parts.map { $0.hitPercent ?? 0 }, total: all.hitPercent ?? 0)
            }
        }
        for (grouping, map) in grouped {
            var rows = map.map { HistorySeries(group: $0.key, values: $0.value, total: $0.value.reduce(0, +)) }
            if grouping == .type || grouping == .agent {
                let order: [HistoryGroup.Kind] = [.read, .input, .output, .main, .subagent]
                rows.sort { (order.firstIndex(of: $0.group.kind) ?? 9) < (order.firstIndex(of: $1.group.kind) ?? 9) }
            } else if grouping == .service {
                rows.sort { HarnessRegistry.orderedBefore($0.group.provider ?? .codex, $1.group.provider ?? .codex) }
            } else {
                rows.sort { $0.total != $1.total ? $0.total > $1.total : ($0.group.name ?? "", $0.group.host ?? "") < ($1.group.name ?? "", $1.group.host ?? "") }
                let named = rows.filter { $0.group.kind != .other }
                if named.count > 5 || rows.contains(where: { $0.group.kind == .other }) {
                    let keep = Array(named.prefix(5))
                    let rest = rows.filter { row in !keep.contains { $0.group == row.group } }
                    var values = Array(repeating: 0.0, count: bins.count)
                    for row in rest { for i in values.indices { values[i] += row.values[i] } }
                    rows = keep
                    if !rest.isEmpty { rows.append(HistorySeries(group: HistoryGroup(kind: .other), values: values, total: values.reduce(0, +))) }
                }
            }
            groups[grouping.rawValue] = rows
        }
        let prior = previous?.amount(metric)
        return HistoryMetricSeries(metric: metric, total: any ? total.amount(metric) : nil, previous: prior,
                                   values: perBin.map { $0?.amount(metric) }, groups: groups,
                                   heat: heat.map { $0?.amount(metric) }, partial: total.partial)
    }

    // MARK: Quota

    private func quotaSeries(_ days: [HistoryDayRollup], earlier: [HistoryDayRollup],
                             bins: [HistoryOverviewBin], index: (Int) -> Int?) -> [HistoryQuotaSeries] {
        // Quota follows the account, not a folder or machine.
        guard query.project == nil, query.host == nil else { return [] }
        var providers = Set<AgentProvider>()
        for day in days { providers.formUnion(day.quota.keys) }
        if let p = query.provider { providers = providers.intersection([p]) }
        let weekly = query.period == .month || query.period == .year
        let elapsed = bins.reduce(0) { $0 + $1.days }
        return providers.sorted(by: HarnessRegistry.orderedBefore).map { p in
            var values = Array(repeating: Double?.none, count: bins.count)
            var locals = Array(repeating: Double?.none, count: bins.count)
            var heat = Array(repeating: Double?.none, count: 168)
            var total: Double?, local: Double?, partial = false
            for day in days {
                guard let bars = day.quota[p], let bin = index(day.day) else { continue }
                let w = weekday(day.day)
                for bar in bars {
                    guard let observed = bar.observed else { continue }
                    partial = partial || bar.partial
                    values[bin] = (values[bin] ?? 0) + observed
                    total = (total ?? 0) + observed
                    let h = calendar.component(.hour, from: bar.start.historyDate)
                    heat[w * 24 + h] = (heat[w * 24 + h] ?? 0) + observed
                    if let l = bar.local { locals[bin] = (locals[bin] ?? 0) + l; local = (local ?? 0) + l }
                }
            }
            var prior: Double?
            for day in earlier {
                for bar in day.quota[p] ?? [] where bounds.previous.contains(bar.start) {
                    if let observed = bar.observed { prior = (prior ?? 0) + observed }
                }
            }
            if weekly {
                let scale = elapsed > 0 ? 7 / Double(elapsed) : 0
                total = total.map { $0 * scale }; local = local.map { $0 * scale }
                if query.period == .year {
                    for i in bins.indices where bins[i].days > 0 {
                        values[i] = values[i].map { $0 * 7 / Double(bins[i].days) }
                        locals[i] = locals[i].map { $0 * 7 / Double(bins[i].days) }
                    }
                }
                let previousDays = calendar.dateComponents([.day], from: bounds.previous.lowerBound.historyDate,
                                                           to: bounds.previous.upperBound.historyDate).day ?? 0
                prior = previousDays > 0 ? prior.map { $0 * 7 / Double(previousDays) } : nil
            }
            return HistoryQuotaSeries(provider: p, total: total, previous: total == nil ? nil : prior, local: local,
                                      values: values, locals: locals, heat: heat, partial: partial)
        }
    }

    // MARK: Activity

    private func activity() -> HistoryActivity {
        var cal = calendar
        cal.firstWeekday = 2
        let today = cal.startOfDay(for: now.historyDate)
        let week = cal.dateInterval(of: .weekOfYear, for: today)?.start ?? today
        let first = cal.date(byAdding: .weekOfYear, value: -52, to: week) ?? week
        var byDay: [Int: Int] = [:]
        var earliest = since
        for day in rollups {
            var ms = 0
            for cell in day.cells where selected(cell.key) { ms += cell.usage.runningMS }
            byDay[day.day] = ms
            if !day.cells.isEmpty || !day.tasks.isEmpty { earliest = min(earliest, day.day) }
        }
        var values: [Int?] = [], date = first
        for _ in 0..<(53 * 7) {
            let key = date.historyMS
            if date > today { values.append(nil) }
            else { values.append(byDay[key] ?? (key >= earliest ? 0 : nil)) }
            guard let next = cal.date(byAdding: .day, value: 1, to: date) else { break }
            date = next
        }
        var active = 0, longest = 0, run = 0, busiest: Int?, busiestMS = 0
        for (i, value) in values.enumerated() {
            guard let value, value > 0 else { run = 0; continue }
            active += 1; run += 1; longest = max(longest, run)
            if value > busiestMS { busiestMS = value; busiest = cal.date(byAdding: .day, value: i, to: first)?.historyMS }
        }
        // A streak that reaches yesterday continues until today ends.
        var currentRun = 0
        var i = values.lastIndex { $0 != nil } ?? -1
        if i >= 0, (values[i] ?? 0) == 0 { i -= 1 }
        while i >= 0, let value = values[i], value > 0 { currentRun += 1; i -= 1 }
        var highlight: [Int]?
        if query.period == .week || query.period == .month { highlight = [current.lowerBound, bounds.end] }
        return HistoryActivity(start: first.historyMS, days: values, activeDays: active, longestStreak: longest,
                               currentStreak: currentRun, busiestDay: busiest, busiestMS: busiestMS, highlight: highlight)
    }

    // MARK: Models

    private func modelStats(_ days: [HistoryDayRollup], earlier: [HistoryDayRollup],
                            bins: [HistoryOverviewBin], index: (Int) -> Int?) -> [HistoryModelStat] {
        var usage: [HistoryModelKey: HistoryUsage] = [:]
        var total = 0
        for day in days {
            for cell in day.cells where selected(cell.key) {
                total += cell.usage.tokens.total
                guard let model = cell.key.model else { continue }
                usage[HistoryModelKey(provider: cell.key.provider, model: model), default: .init()].add(cell.usage)
            }
        }
        // Speeds follow the folder filter through the rows of the same day.
        func samples(_ list: [HistoryDayRollup], _ key: HistoryModelKey) -> [(day: Int, s: HistorySpeedSample)] {
            list.flatMap { day in (day.speeds[key] ?? []).map { (day.day, $0) } }
        }
        let filtered = query.project != nil || query.host != nil
        let keys = Set(usage.keys).union(filtered ? [] : Set(days.flatMap { $0.speeds.keys }))
            .filter { query.provider == nil || $0.provider == query.provider }
        func values(_ list: [(day: Int, s: HistorySpeedSample)], _ pick: (HistorySpeedSample) -> Float) -> [(value: Double, weight: Double)] {
            list.compactMap { let v = pick($0.s); return v.isNaN ? nil : (Double(v), Double($0.s.weight)) }
        }
        // Live and imported responses share one speed, so every period and
        // its comparison use all of them. Only live ones carry TTFT.
        let rows: [HistoryModelStat] = keys.map { key in
            let all = filtered ? [] : samples(days, key)
            func byDate(_ f: (HistorySpeedSample) -> Float) -> [HistoryBand?] {
                bins.indices.map { i in HistoryBand(values(all.filter { index($0.day) == i }, f)) }
            }
            func byHour(_ f: (HistorySpeedSample) -> Float) -> [HistoryBand?] {
                (0..<24).map { h in HistoryBand(values(all.filter { Int($0.s.hour) == h }, f)) }
            }
            let prior = filtered ? nil : HistoryBand(values(samples(earlier, key), \.speed))
            let u = usage[key] ?? HistoryUsage()
            return HistoryModelStat(provider: key.provider, model: key.model, name: ModelDisplay.name(key.model, provider: key.provider),
                                    usage: u, share: total > 0 ? Double(u.tokens.total) / Double(total) : nil,
                                    speed: HistoryBand(values(all, \.speed)), ttft: HistoryBand(values(all, \.ttft)), previous: prior,
                                    byDate: byDate(\.speed), byHour: byHour(\.speed), ttftByDate: byDate(\.ttft), ttftByHour: byHour(\.ttft))
        }
        return Array(rows.sorted {
            $0.usage.tokens.total != $1.usage.tokens.total ? $0.usage.tokens.total > $1.usage.tokens.total
                : ($0.provider.rawValue, $0.model) < ($1.provider.rawValue, $1.model)
        }.prefix(24))
    }

    private func modelOrder() -> [HistoryModelChoice] {
        var seen = Set<HistoryModelChoice>(), order: [HistoryModelChoice] = []
        for day in rollups.sorted(by: { $0.day < $1.day }) {
            var used = Set(day.speeds.keys.map { HistoryModelChoice(provider: $0.provider, model: $0.model) })
            for cell in day.cells { if let model = cell.key.model { used.insert(.init(provider: cell.key.provider, model: model)) } }
            for choice in used.subtracting(seen).sorted(by: { ($0.provider.rawValue, $0.model) < ($1.provider.rawValue, $1.model) }) {
                seen.insert(choice); order.append(choice)
            }
        }
        return order
    }

    // MARK: Projects, savings, spending and cache

    private func projectStats(_ days: [HistoryDayRollup], bins: [HistoryOverviewBin],
                              index: (Int) -> Int?) -> [HistoryProjectStat] {
        struct Folder: Hashable { let name: String; let host: String? }
        struct Row { var usage = HistoryUsage(); var services: [AgentProvider: HistoryUsage] = [:]; var tokens, value, time: [Double] }
        var rows: [Folder: Row] = [:]
        let empty = Array(repeating: 0.0, count: bins.count)
        for day in days {
            guard let bin = index(day.day) else { continue }
            for cell in day.cells where selected(cell.key) {
                guard let name = cell.key.project else { continue }
                let folder = Folder(name: name, host: cell.key.host)
                var row = rows[folder] ?? Row(tokens: empty, value: empty, time: empty)
                row.usage.add(cell.usage)
                row.services[cell.key.provider, default: .init()].add(cell.usage)
                row.tokens[bin] += Double(cell.usage.tokens.total)
                row.value[bin] += cell.usage.api.total
                row.time[bin] += Double(cell.usage.runningMS)
                rows[folder] = row
            }
        }
        return rows.map { folder, row in
            HistoryProjectStat(project: folder.name, host: folder.host, usage: row.usage,
                               services: row.services.keys.sorted(by: HarnessRegistry.orderedBefore).map { .init(provider: $0, usage: row.services[$0]!) },
                               tokens: row.tokens, value: row.value, time: row.time)
        }.sorted {
            $0.usage.runningMS != $1.usage.runningMS ? $0.usage.runningMS > $1.usage.runningMS : ($0.project, $0.host ?? "") < ($1.project, $1.host ?? "")
        }
    }

    private func savings(_ days: [HistoryDayRollup], earlier: [HistoryDayRollup]) -> [HistorySaving] {
        func saved(_ list: [HistoryDayRollup]) -> [AgentProvider: Double] {
            var map: [AgentProvider: Double] = [:]
            for day in list { for cell in day.cells where selected(cell.key) && cell.usage.api.saved > 0 { map[cell.key.provider, default: 0] += cell.usage.api.saved } }
            return map
        }
        let now = saved(days), before = earlier.isEmpty ? nil : saved(earlier)
        return now.keys.sorted(by: HarnessRegistry.orderedBefore).map { p in
            HistorySaving(provider: p, saved: now[p] ?? 0, previous: before.map { $0[p] ?? 0 })
        }
    }

    private func spending(_ days: [HistoryDayRollup], earlier: [HistoryDayRollup],
                          bins: [HistoryOverviewBin], index: (Int) -> Int?) -> [HistorySpend] {
        var result: [HistorySpend] = []
        var providers = Set<AgentProvider>()
        for day in days { for cell in day.cells where selected(cell.key) && (cell.usage.cny != nil || cell.usage.credits != nil) { providers.insert(cell.key.provider) } }
        for p in providers.sorted(by: HarnessRegistry.orderedBefore) {
            let wallet = HarnessRegistry.descriptor(for: p)?.balance == .wallet
            func amount(_ u: HistoryUsage) -> Double? { wallet ? u.cny : u.credits }
            var values = Array(repeating: Double?.none, count: bins.count)
            var total: Double?, partial = false
            for day in days {
                guard let bin = index(day.day) else { continue }
                for cell in day.cells where cell.key.provider == p && selected(cell.key) {
                    guard let v = amount(cell.usage) else { continue }
                    values[bin] = (values[bin] ?? 0) + v
                    total = (total ?? 0) + v
                    partial = partial || cell.usage.partial
                }
            }
            guard let total else { continue }
            var prior: Double?
            for day in earlier { for cell in day.cells where cell.key.provider == p && selected(cell.key) { if let v = amount(cell.usage) { prior = (prior ?? 0) + v } } }
            let measured = values.indices.filter { values[$0] != nil }
            let highest = measured.max { (values[$0] ?? 0) < (values[$1] ?? 0) }
            result.append(HistorySpend(provider: p, unit: wallet ? .cny : .credits, total: total, previous: earlier.isEmpty ? nil : prior ?? 0,
                                       average: measured.isEmpty ? nil : total / Double(measured.count),
                                       highestAt: highest.map { bins[$0].start }, values: values, partial: partial))
        }
        return result
    }

    private func cache(_ days: [HistoryDayRollup]) -> HistoryCache? {
        var result = HistoryCache(), any = false
        var extra: [AgentProvider: (points: Double?, cny: Double?)] = [:]
        var folders: [HistoryFolder: Int] = [:]
        for day in days {
            for (folder, count) in day.compactions { folders[folder, default: 0] += count }
            guard let cache = day.cache else { continue }
            any = true
            result.automatic += cache.automatic; result.rewrites += cache.rewrites; result.eligible += cache.eligible
            for item in cache.extra {
                let old = extra[item.provider]
                extra[item.provider] = (item.points.map { $0 + (old?.points ?? 0) } ?? old?.points,
                                        item.cny.map { $0 + (old?.cny ?? 0) } ?? old?.cny)
            }
        }
        guard any else { return nil }
        if !query.hideProjectNames, let top = folders.min(by: {
            $0.value != $1.value ? $0.value > $1.value : ($0.key.name, $0.key.host ?? "") < ($1.key.name, $1.key.host ?? "")
        }) {
            result.topProject = top.key.name; result.topHost = top.key.host; result.topCount = top.value
        }
        result.extra = extra.keys.sorted(by: HarnessRegistry.orderedBefore).map {
            HistoryCacheCost(provider: $0, points: extra[$0]?.points, cny: extra[$0]?.cny)
        }
        return result
    }
}

extension HistoryRecorder {
    /// Stats from day rollups. The first call for a cold day reads its shards;
    /// later calls aggregate cached rollups. The activity calendar always
    /// covers 53 weeks ending this week.
    package func overview(_ query: HistoryQuery, now: Date, calendar: Calendar = .current) async throws -> HistoryOverview {
        let expected = await currentEpoch()
        let bounds = HistoryBounds(query, calendar: calendar, now: now)
        var cal = calendar
        cal.firstWeekday = 2
        let week = cal.dateInterval(of: .weekOfYear, for: now)?.start ?? now
        let first = cal.date(byAdding: .weekOfYear, value: -52, to: week) ?? week
        let from = min(first.historyMS, bounds.previous.lowerBound, bounds.current.lowerBound)
        let interval = DateInterval(start: from.historyDate, end: max(from.historyDate, now))
        let rollups = try await rollups(in: interval, now: now, calendar: calendar, epoch: expected)
        try Task.checkCancellation()
        return HistoryOverviewBuilder(query: query, bounds: bounds, calendar: calendar, now: now.historyMS,
                                      since: expected.since, rollups: rollups).build()
    }
}

extension HistoryOverview {
    /// Stats straight from recorded days, for previews and tests: one rollup
    /// for each local day from the first record to now.
    package static func make(days: [HistoryDay], query: HistoryQuery, now: Date, calendar: Calendar = .current,
                             pricing: HistoryPricing, since: Int = 0) -> HistoryOverview {
        let bounds = HistoryBounds(query, calendar: calendar, now: now)
        let first = days.flatMap { day in day.segments.values.map(\.start) + day.quota.map(\.at) }.min() ?? now.historyMS
        let from = max(first, since).historyDate
        let interval = DateInterval(start: from, end: max(from, now))
        let rollups = HistoryRecorder.localDays(interval, calendar: calendar).map { day in
            HistoryAnalytics(days: days, query: HistoryQuery(.day, anchor: day.start), now: now, calendar: calendar,
                             pricing: pricing, since: since).rollup()
        }
        return HistoryOverviewBuilder(query: query, bounds: bounds, calendar: calendar, now: now.historyMS,
                                      since: since, rollups: rollups).build()
    }
}
