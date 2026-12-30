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
        "hour", "speed", "median", "ttft", "project",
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
    package enum Unit: String, Codable, Sendable {
        case cny, usd, credits
        init(_ currency: DeepSeekCurrency) { self = currency == .usd ? .usd : .cny }
    }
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
    package let speedMode: HistorySpeed
    package let name: String
    package let overall: HistoryRate
    package let previous: HistoryRate?
    package let byDate: [HistoryRate?]
    package let byHour: [HistoryRate?]
}
package struct HistoryCacheCost: Codable, Sendable {
    package let provider: AgentProvider
    package var group: String?
    package let points, cny, usd: Double?
    package var cost: Double? { usd ?? cny }
}
package struct HistoryCache: Codable, Sendable {
    package var automatic = 0
    package var topProject, topHost: String?
    package var topCount: Int?
    package var rewrites = 0
    package var eligible = 0
    package var extra: [HistoryCacheCost] = []
}
extension HistoryCache {
    /// The sum of several days' parts. A day adds nothing to a service's extra
    /// cost when that of some of its rewrites is unknown.
    init?(_ days: [[HistoryCachePart]], hideProjectNames: Bool, currency: DeepSeekCurrency = .cny) {
        guard days.contains(where: { !$0.isEmpty }) else { return nil }
        var folders: [HistoryFolder: Int] = [:], cost: [HistoryQuotaMeter: Double] = [:]
        for day in days {
            let unpriced = Set(day.filter(\.unpriced).map(\.meter))
            for part in day {
                automatic += part.automatic; rewrites += part.rewrites; eligible += part.eligible
                if part.automatic > 0, let name = part.project { folders[.init(name: name, host: part.host), default: 0] += part.automatic }
                if let value = part.extra, !unpriced.contains(part.meter) { cost[part.meter, default: 0] += value }
            }
        }
        if !hideProjectNames, let top = folders.min(by: {
            $0.value != $1.value ? $0.value > $1.value : ($0.key.name, $0.key.host ?? "") < ($1.key.name, $1.key.host ?? "")
        }) {
            topProject = top.key.name; topHost = top.key.host; topCount = top.value
        }
        extra = cost.keys.sorted(by: HistoryQuotaMeter.orderedBefore).map {
            let wallet = $0.provider == .deepseek
            return .init(provider: $0.provider, group: $0.group, points: wallet ? nil : cost[$0],
                         cny: wallet && currency == .cny ? cost[$0] : nil, usd: wallet && currency == .usd ? cost[$0] : nil)
        }
    }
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
        bounds.compares(Set(work.filter { $0.segment.host == nil }.map(\.provider)), since: since, lost: lost)
    }
    func summary() -> HistorySummary {
        let live = work.filter { $0.intersects(current) }
        let active = services(live, in: current)
        let prior = work.filter { $0.intersects(bounds.previous) }
        let previous = comparable && !prior.isEmpty ? usage(prior, in: bounds.previous) : nil
        let before = previous == nil ? [] : services(prior, in: bounds.previous)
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
                return wallet ? row.usage.cost : row.usage.credits
            }
            guard let total = amount(active) else { continue }
            let values = bins.map { amount($0.services) }
            let measured = values.indices.filter { values[$0] != nil }
            let highest = measured.max { (values[$0] ?? 0) < (values[$1] ?? 0) }
            spend.append(.init(provider: provider, unit: wallet ? .init(query.deepseekCurrency) : .credits, total: total,
                               previous: amount(before), average: measured.isEmpty ? nil : total / Double(measured.count),
                               highestAt: highest.map { bins[$0].start }, values: values, partial: service.usage.partial))
        }
        let title = bounds.title(query.period, now: clock, calendar: calendar)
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

    private struct Model: Hashable { let provider: AgentProvider; let id: String; let speedMode: HistorySpeed }
    func speed() -> [HistoryModelSpeed] {
        var groups: [Model: [HistoryRate.Sample]] = [:]
        for item in work {
            for r in item.segment.requests.values where !r.accountingOnly && (current.contains(r.at) || bounds.previous.contains(r.at)) {
                guard let model = r.model, let sample = HistoryRate.Sample(r) else { continue }
                groups[.init(provider: item.provider, id: model, speedMode: r.speed.known), default: []].append(sample)
            }
        }
        let keys = groups.keys.sorted {
            ($0.provider.rawValue, $0.id, $0.speedMode.rawValue) < ($1.provider.rawValue, $1.id, $1.speedMode.rawValue)
        }
        let compare = comparable
        var rows: [HistoryModelSpeed] = []
        for key in keys {
            let values = groups[key] ?? []
            let requests = values.filter { current.contains($0.at) }
            guard !requests.isEmpty else { continue }
            let prior = values.filter { bounds.previous.contains($0.at) }
            let hours = Dictionary(grouping: requests) { calendar.component(.hour, from: $0.hourAt.historyDate) }
            let dates = bounds.bins.map { slot in requests.filter { slot.contains($0.at) } }
            func rate(_ items: [HistoryRate.Sample]) -> HistoryRate? {
                let value = HistoryRate(items)
                return value.samples > 0 || value.ttftSamples > 0 ? value : nil
            }
            guard let overall = rate(requests) else { continue }
            rows.append(.init(provider: key.provider, model: key.id, speedMode: key.speedMode, name: ModelDisplay.name(key.id, provider: key.provider),
                              overall: overall, previous: compare ? rate(prior) : nil,
                              byDate: dates.map(rate), byHour: (0..<24).map { rate(hours[$0] ?? []) }))
        }
        return rows
    }

    func cache(in range: HistoryRange) -> HistoryCache? {
        HistoryCache([cacheParts(in: range, folder: \.project)], hideProjectNames: query.hideProjectNames, currency: query.deepseekCurrency)
    }

    func cacheParts(in range: HistoryRange, folder: (HistoryWork) -> String?) -> [HistoryCachePart] {
        struct Place: Hashable { let meter: HistoryQuotaMeter; let folder, host: String? }
        var parts: [Place: HistoryCachePart] = [:]
        func add(_ item: HistoryWork, model: String?, _ change: (inout HistoryCachePart) -> Void) {
            let place = Place(meter: .init(item.provider, model: model), folder: folder(item), host: item.segment.host)
            change(&parts[place, default: .init(meter: place.meter, project: place.folder, host: place.host)])
        }
        for (_, items) in Dictionary(grouping: work.filter { !$0.accounting }, by: { $0.segment.session }) {
            let compactions = items.flatMap { $0.segment.compactions }.sorted { $0.at < $1.at }
            for item in items {
                let count = item.segment.compactions.filter { range.contains($0.at) && $0.trigger == .automatic }.count
                if count > 0 { add(item, model: item.segment.model) { $0.automatic += count } }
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
                add(items[entry.item], model: r.model) { $0.eligible += 1 }
                guard let previous = prior, !previous.partial, previous.scope == r.scope, previous.model == r.model,
                      let oldRead = previous.tokens.read, let oldWrite = previous.tokens.write, oldRead + oldWrite >= 10_000,
                      write >= 10_000, let input = r.tokens.input, let read = r.tokens.read,
                      Double(write) >= 0.70 * Double(write + input + read),
                      !compactions.contains(where: { $0.at >= previous.at && $0.at <= r.at }) else { continue }
                let pause = (r.start ?? r.at) - (previous.end ?? previous.at)
                if provider == .claude && pause <= 3_600_000 { continue }
                let premium = pricing.rewritePremium(r, provider: provider, reused: min(write, oldRead + oldWrite), currency: query.deepseekCurrency)
                let point = provider == .deepseek ? 1 : weekly(.init(provider, model: r.model))?.point(at: r.at, scope: r.scope)
                add(items[entry.item], model: r.model) { part in
                    part.rewrites += 1
                    guard premium != 0 else { return }
                    if let premium, let point { part.extra = (part.extra ?? 0) + premium / point }
                    else { part.unpriced = true }
                }
            }
        }
        return Array(parts.values)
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
