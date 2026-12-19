import Foundation

package struct HistorySummary: Codable, Sendable {
    package let period: HistoryPeriod
    package let start, end, through, back: Int
    package let next: Int?
    package let title: String
    package let provider: AgentProvider?
    package let metric: HistoryMetric
    package let grouping: HistoryTokenGrouping
    package let usage: HistoryUsage?
    package let previous: HistoryUsage?
    package let services: [HistoryServiceUsage]
    package let buckets: [HistoryBucket]
    package let quotaEnabled: Bool
    package let quota: [HistoryAllowance]
    package let spending: [HistorySpend]
    package let estimatorNote: String
    package let labels: [String: String]
    static let sharedLabels = Dictionary(uniqueKeysWithValues: [
        "week", "month", "all", "allProjects", "insights", "usage",
        "time", "tokens", "hit", "quota", "service", "type", "input",
        "output", "read", "write", "tasks", "requests", "peak", "date",
        "hour", "speed", "median", "ttft", "generation", "throughput", "project",
        "share", "cache", "compaction", "most", "rewrites", "extra", "cost",
        "credits", "avg", "highest", "weekly", "short", "cycle", "remaining",
        "details", "api", "basis", "local", "other", "summary", "split",
        "timeline", "user", "model", "tools", "foreground", "background", "backgroundWait",
        "first", "generating", "uncategorized", "sent", "context", "completed", "interrupted",
        "failed", "running", "waiting", "unconfirmed", "partial", "unknown", "record",
        "keep", "export", "clear", "after", "name", "count", "total",
        "longest", "average", "spans", "excluded", "empty"
    ].map { ($0, L10n.text("history." + $0)) })
}
package struct HistorySpend: Codable, Sendable {
    package enum Unit: String, Codable, Sendable { case cny, credits }
    package let provider: AgentProvider
    package let unit: Unit
    package let total: Double
    package let previous: Double?
    package let average: Double?
    package let highestAt: Int?
    package let values: [Double?]
    package let partial: Bool
}
package struct HistoryProject: Codable, Sendable {
    package let project, host: String?
    package let usage: HistoryUsage
    package let services: [HistoryServiceUsage]
}
package struct HistoryModelSpeed: Codable, Sendable {
    package let provider: AgentProvider
    package let model: String
    package let name: String
    package let basis: HistoryRateBasis
    package let overall: HistoryRate
    package let previous: HistoryRate?
    package let byDate: [HistoryRate?]
    package let byHour: [HistoryRate?]
}
package struct HistoryCacheCost: Codable, Sendable {
    package let provider: AgentProvider
    package let points, cny: Double?
}
package struct HistoryCache: Codable, Sendable {
    package var automatic = 0
    package var topProject, topHost: String?
    package var topCount: Int?
    package var rewrites = 0
    package var eligible = 0
    package var extra: [HistoryCacheCost] = []
}
package struct HistoryPeriodPage: Codable, Sendable {
    package let summary: HistorySummary
    package let insights: [HistoryInsight]
    package let projects: [HistoryProject]
    package let projectCount: Int
    package let speed: [HistoryModelSpeed]
    package let axis: HistorySpeedAxis
    package let cache: HistoryCache?
}

extension HistoryAnalytics {
    var current: HistoryRange { bounds.current }
    var metric: HistoryMetric {
        query.metric == .quota && !quotaEnabled ? .time : query.metric
    }
    var quotaEnabled: Bool {
        query.provider.map { HarnessRegistry.descriptor(for: $0)?.hasQuotaWindows == true } ?? !allowances.isEmpty
    }
    private var comparable: Bool {
        guard bounds.previous.lowerBound >= since else { return false }
        let from = bounds.previous, to = current
        func breaksComparison(_ at: Int) -> Bool {
            (from.contains(at) && at != from.lowerBound) || (to.contains(at) && at != to.lowerBound)
        }
        var relevant = Set<AgentProvider>()
        for item in work {
            if item.segment.host == nil { relevant.insert(item.provider) }
            else if item.segment.marks.contains(where: { $0.state == .gap && breaksComparison($0.at) }) { return false }
        }
        return !gaps.contains { provider, times in
            relevant.contains(provider) && times.contains(where: breaksComparison)
        }
    }
    func summary() -> HistorySummary {
        let live = work.filter { $0.intersects(current) }
        let active = services(live, in: current)
        let prior = work.filter { $0.intersects(bounds.previous) }
        let previous = comparable && !prior.isEmpty ? usage(prior, in: bounds.previous) : nil
        let before = previous == nil ? [] : services(prior, in: bounds.previous)
        let day = query.period == .day
        let bins = bounds.bins.map { range -> HistoryBucket in
            let clipped = range.clamped(to: current)
            let style: Date.FormatStyle
            switch query.period {
            case .day: style = Date.FormatStyle().hour()
            case .week, .month: style = Date.FormatStyle().day()
            case .year: style = Date.FormatStyle().month(.abbreviated)
            }
            let label = L10n.format(range.lowerBound.historyDate, style, calendar: calendar)
            let parts = services(live, in: clipped)
            return .init(start: range.lowerBound, end: range.upperBound, label: label,
                         usage: parts.isEmpty ? nil : usage(live, in: clipped), services: parts)
        }
        var spend: [HistorySpend] = []
        for service in active {
            let provider = service.provider
            let wallet = HarnessRegistry.descriptor(for: provider)?.balance == .wallet
            func amount(_ values: [HistoryServiceUsage]) -> Double? {
                guard let row = values.first(where: { $0.provider == provider }) else { return nil }
                return wallet ? row.usage.cny : row.usage.credits
            }
            guard let total = amount(active) else { continue }
            let values = bins.map { amount($0.services) }
            let measured = values.indices.filter { values[$0] != nil }
            let highest = measured.max { (values[$0] ?? 0) < (values[$1] ?? 0) }
            spend.append(.init(provider: provider, unit: wallet ? .cny : .credits, total: total,
                               previous: amount(before), average: measured.isEmpty ? nil : total / Double(measured.count),
                               highestAt: highest.map { bins[$0].start }, values: values, partial: service.usage.partial))
        }
        let title: String
        if day { title = L10n.format(current.lowerBound.historyDate, .dateTime.month().day().weekday(), calendar: calendar) }
        else if query.period == .year { title = L10n.format(current.lowerBound.historyDate, .dateTime.year(), calendar: calendar) }
        else {
            let first = L10n.date(current.lowerBound.historyDate, time: .omitted, calendar: calendar)
            let last = L10n.date((bounds.end - 1).historyDate, time: .omitted, calendar: calendar)
            title = L10n.text("history.range", first, last)
        }
        // Month and Year compare weekly usage per elapsed week of local days.
        let monthDays: Int?
        switch query.period {
        case .month: monthDays = bounds.bins.filter { $0.lowerBound < current.upperBound }.count
        case .year: monthDays = calendar.dateComponents([.day], from: current.lowerBound.historyDate,
                                                          to: calendar.startOfDay(for: (current.upperBound - 1).historyDate)).day.map { $0 + 1 }
        default: monthDays = nil
        }
        let quota = allowances.compactMap { series -> HistoryAllowance? in
            guard bounds.end > clock || current.contains(series.lastReadingAt) else { return nil }
            return series.presentation(in: current, bins: bounds.quarters,
                                       previous: comparable ? bounds.previous : nil, monthDays: monthDays)
        }
        return .init(period: query.period, start: current.lowerBound, end: bounds.end, through: current.upperBound,
                     back: bounds.back, next: bounds.next <= clock ? bounds.next : nil, title: title, provider: query.provider,
                     metric: metric, grouping: query.grouping, usage: live.isEmpty ? nil : usage(live, in: current),
                     previous: previous, services: active, buckets: bins, quotaEnabled: quotaEnabled, quota: quota,
                     spending: spend, estimatorNote: L10n.text("history.estimator.note"), labels: HistorySummary.sharedLabels)
    }

    private struct Folder: Hashable { let name, host: String? }
    func projects() -> [HistoryProject] {
        guard !query.hideProjectNames else { return [] }
        let items = work.filter { !$0.accounting && $0.intersects(current) }
        let groups = Dictionary(grouping: items) { Folder(name: $0.project, host: $0.segment.host) }
        let rows = groups.map { key, items in
            HistoryProject(project: key.name, host: key.host, usage: usage(items, in: current), services: services(items, in: current))
        }
        func score(_ project: HistoryProject) -> Double {
            switch metric {
            case .time: return Double(project.usage.runningMS)
            case .tokens: return Double(project.usage.tokens.total)
            case .value: return project.usage.apiDollars ?? -1
            case .hit: return -(project.usage.tokens.hitPercent ?? 101)
            case .quota: return project.services.compactMap(\.usage.estimatedPoints).max() ?? -1
            }
        }
        return rows.sorted {
            let a = score($0), b = score($1)
            return a != b ? a > b : ($0.project ?? "", $0.host ?? "") < ($1.project ?? "", $1.host ?? "")
        }
    }

    private struct Model: Hashable { let provider: AgentProvider; let id: String }
    func speed() -> [HistoryModelSpeed] {
        var groups: [Model: [HistoryRate.Sample]] = [:]
        for item in work {
            for r in item.segment.requests.values where !r.accountingOnly && (current.contains(r.at) || bounds.previous.contains(r.at)) {
                guard let model = r.model, let sample = HistoryRate.Sample(r) else { continue }
                groups[.init(provider: item.provider, id: model), default: []].append(sample)
            }
        }
        let keys = groups.keys.sorted { ($0.provider.rawValue, $0.id) < ($1.provider.rawValue, $1.id) }
        let compare = comparable
        var rows: [HistoryModelSpeed] = []
        for key in keys {
            let values = groups[key] ?? []
            let requests = values.filter { current.contains($0.at) }
            guard !requests.isEmpty else { continue }
            let live = requests.filter { !$0.imported }
            let prior = values.filter { !$0.imported && bounds.previous.contains($0.at) }
            let hours = Dictionary(grouping: requests) { calendar.component(.hour, from: $0.hourAt.historyDate) }
            let dates = bounds.bins.map { slot in requests.filter { slot.contains($0.at) } }
            for basis in [HistoryRateBasis.generation, .throughput] {
                let overall = HistoryRate(live, basis: basis)
                guard overall.samples > 0 || overall.ttftSamples > 0 && basis == .generation ||
                    basis == .throughput && requests.contains(where: { $0.throughput != nil }) else { continue }
                func rate(_ items: [HistoryRate.Sample]) -> HistoryRate? {
                    let value = HistoryRate(items, basis: basis)
                    return value.samples > 0 || value.ttftSamples > 0 ? value : nil
                }
                rows.append(.init(provider: key.provider, model: key.id, name: ModelDisplay.name(key.id, provider: key.provider),
                                  basis: basis, overall: overall, previous: compare ? rate(prior) : nil,
                                  byDate: dates.map(rate), byHour: (0..<24).map { rate(hours[$0] ?? []) }))
            }
        }
        return rows
    }

    func cache(in range: HistoryRange) -> HistoryCache? {
        var result = HistoryCache(), projects: [HistoryFolder: Int] = [:]
        var extra: [AgentProvider: Double] = [:], unavailable = Set<AgentProvider>()
        var hasEvidence = false
        for (_, items) in Dictionary(grouping: work.filter { !$0.accounting }, by: { $0.segment.session }) {
            let compactions = items.flatMap { $0.segment.compactions }.sorted { $0.at < $1.at }
            for item in items {
                for c in item.segment.compactions where range.contains(c.at) && c.trigger == .automatic {
                    hasEvidence = true; result.automatic += 1
                    if let name = item.project, !query.hideProjectNames {
                        projects[HistoryFolder(name: name, host: item.segment.host), default: 0] += 1
                    }
                }
            }
            guard let provider = items.first?.provider else { continue }
            // A resumed session can contain thousands of requests. Sort
            // references into this immutable snapshot, then compare each pair.
            var order: [(at: Int, item: Int, id: String)] = []
            for (index, item) in items.enumerated() {
                for (id, request) in item.segment.requests where request.at < range.upperBound {
                    order.append((request.at, index, id))
                }
            }
            order.sort { $0.at < $1.at }
            var prior: HistoryRequest?
            for entry in order {
                guard let r = items[entry.item].segment.requests[entry.id] else { continue }
                defer { prior = r }
                guard range.contains(r.at), !r.partial, r.tokens.total != nil, let write = r.tokens.write else { continue }
                hasEvidence = true; result.eligible += 1
                guard let previous = prior, !previous.partial, previous.scope == r.scope, previous.model == r.model,
                      let oldRead = previous.tokens.read, let oldWrite = previous.tokens.write, oldRead + oldWrite >= 10_000,
                      write >= 10_000, let input = r.tokens.input, let read = r.tokens.read,
                      Double(write) >= 0.70 * Double(write + input + read),
                      !compactions.contains(where: { $0.at >= previous.at && $0.at <= r.at }) else { continue }
                let pause = (r.start ?? r.at) - (previous.end ?? previous.at)
                if provider == .claude && pause <= 3_600_000 { continue }
                result.rewrites += 1
                guard let premium = pricing.rewritePremium(r, provider: provider, reused: min(write, oldRead + oldWrite)) else {
                    unavailable.insert(provider); continue
                }
                if provider == .deepseek { extra[provider, default: 0] += premium }
                else if let point = weekly(provider)?.point(at: r.at, scope: r.scope) { extra[provider, default: 0] += premium / point }
                else { unavailable.insert(provider) }
            }
        }
        if let top = projects.min(by: {
            if $0.value != $1.value { return $0.value > $1.value }
            return ($0.key.name, $0.key.host ?? "") < ($1.key.name, $1.key.host ?? "")
        }) {
            result.topProject = top.key.name
            result.topHost = top.key.host
            result.topCount = top.value
        }
        result.extra = extra.keys.sorted(by: HarnessRegistry.orderedBefore).compactMap { p in
            guard !unavailable.contains(p) else { return nil }
            return .init(provider: p, points: p == .deepseek ? nil : extra[p], cny: p == .deepseek ? extra[p] : nil)
        }
        return hasEvidence ? result : nil
    }

    package func periodPage() -> HistoryPeriodPage {
        let totals = summary(), projects = projects(), speed = speed(), cache = cache(in: current)
        return .init(summary: totals, insights: insights(totals, speed: speed, cache: cache),
                     projects: Array(projects.prefix(200)), projectCount: projects.count,
                     speed: Array(speed.prefix(64)), axis: query.axis, cache: cache)
    }
}

extension L10n {
    /// Use a 24-hour axis even in locales that normally omit the day period
    /// on a compact hour mark. Both halves of a day must be distinguishable.
    package static func historyTime(_ date: Date, seconds: Bool = false, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        let time = String(format: "%02d:%02d", locale: locale, parts.hour ?? 0, parts.minute ?? 0)
        return seconds ? time + String(format: ":%02d", locale: locale, parts.second ?? 0) : time
    }
}

extension HistoryAnalytics {
    /// Independent of the Stats calendar: 96 clock quarter hours, the last one
    /// still running, so bars and labels fall on :00, :15, :30 and :45 even across DST.
    package func recentQuota() -> [HistoryAllowance] {
        let end = (clock + 899_999) / 900_000 * 900_000
        let range = (end - HistoryShard.span)..<clock
        let bins = stride(from: range.lowerBound, to: end, by: 900_000).map { $0..<($0 + 900_000) }
        return allowances.map { estimator in
            var allowance = estimator.presentation(in: range, bins: bins)
            allowance.windows = estimator.windows(since: clock - 7 * HistoryShard.span)
            return allowance
        }
    }
}
