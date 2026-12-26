import Foundation

package struct HistoryInsight: Codable, Sendable {
    package enum Kind: String, Codable, Sendable {
        case exhausted, allowance, slower, rewrites, tokens, time
    }
    package enum Severity: String, Codable, Sendable { case attention, change }
    package let kind: Kind
    package let severity: Severity
    package let provider: AgentProvider?
    package let model: String?
    package let windowMinutes: Int?
    package let changePercent: Double?
    package let count: Int?
    package let text: String
}

/// Ranks candidate highlights: quota that ran out, then a lower cap, then
/// slower models and cache refills, then usage changes; at most three.
struct HistoryInsightList {
    private var candidates: [(priority: Int, magnitude: Double, value: HistoryInsight)] = []
    let comparison: String

    init(period: HistoryPeriod) {
        comparison = L10n.text("history.compare." + period.rawValue)
    }

    private static func percent(_ value: Double) -> String { String(Int(min(99999, abs(value).rounded()))) }

    private mutating func add(_ priority: Int, _ value: Double, _ kind: HistoryInsight.Kind, _ service: AgentProvider?,
                              _ text: String, model: String? = nil, window: Int? = nil) {
        let isCount = kind == .exhausted || kind == .rewrites
        let line = HistoryInsight(kind: kind, severity: priority <= 1 ? .attention : .change,
                                  provider: service, model: model, windowMinutes: window,
                                  changePercent: isCount ? nil : value, count: isCount ? Int(value) : nil, text: text)
        candidates.append((priority, abs(value), line))
    }

    mutating func exhausted(_ meter: HistoryQuotaMeter, minutes: Int, count: Int) {
        guard count > 0 else { return }
        let key = minutes == 300 ? "history.insight.short" : "history.insight.weekly"
        add(0, Double(count), .exhausted, meter.provider, L10n.text(key, meter.phrase), window: minutes)
    }

    mutating func cap(_ meter: HistoryQuotaMeter, minutes: Int, change delta: Double) {
        guard abs(delta) >= 10 - 1e-7 else { return }
        let key = delta < 0 ? "history.insight.capDown" : "history.insight.capUp"
        add(delta < 0 ? 1 : 2, delta, .allowance, meter.provider, L10n.text(key, meter.phrase, Self.percent(delta)), window: minutes)
    }

    mutating func compare(_ metric: HistoryInsight.Kind, _ current: Int, _ previous: Int, minimum: Int, service: AgentProvider?) {
        guard previous >= minimum else { return }
        let delta = (Double(current) / Double(previous) - 1) * 100
        guard abs(delta) >= 15 - 1e-7 else { return }
        let key = "history.insight." + metric.rawValue + (delta > 0 ? "Up" : "Down")
        add(4, delta, metric, service, L10n.text(key, Self.percent(delta), comparison))
    }

    /// Medians from at least ten requests in each period.
    mutating func speed(_ service: AgentProvider, model: String, mode: HistorySpeed, name: String, rate: Double, earlier: Double) {
        guard earlier > 0 else { return }
        let loss = (1 - rate / earlier) * 100
        guard loss >= 15 - 1e-7 else { return }
        add(3, -loss, .slower, service, L10n.text("history.insight.slower", [name, mode.name].compactMap { $0 }.joined(separator: " "), Self.percent(loss), comparison), model: model)
    }

    mutating func rewrites(_ cache: HistoryCache, previous prior: HistoryCache, service: AgentProvider?) {
        guard prior.eligible > 0, cache.eligible > 0, cache.rewrites >= prior.rewrites + 3,
              Double(cache.rewrites) / Double(cache.eligible) >= 1.5 * Double(prior.rewrites) / Double(prior.eligible) else { return }
        add(3, Double(cache.rewrites - prior.rewrites), .rewrites, service,
            L10n.text("history.insight.rewrites", cache.rewrites - prior.rewrites, comparison))
    }

    var result: [HistoryInsight] {
        var emitted = Set<String>()
        return candidates.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            if $0.magnitude != $1.magnitude { return $0.magnitude > $1.magnitude }
            return $0.value.text < $1.value.text
        }.compactMap { emitted.insert($0.value.text).inserted ? $0.value : nil }.prefix(3).map { $0 }
    }
}

extension HistoryAnalytics {
    func insights(_ page: HistorySummary, speed: [HistoryModelSpeed], cache: HistoryCache?) -> [HistoryInsight] {
        var list = HistoryInsightList(period: query.period)
        if query.project == nil {
            for window in page.quota {
                list.exhausted(window.meter, minutes: window.minutes, count: window.exhaustedCount)
                guard window.minutes == 10080, let cycle = window.cycles.last(where: { $0.last >= current.lowerBound && $0.start < current.upperBound }),
                      let delta = cycle.changePercent, cycle.apiDollars != nil else { continue }
                list.cap(window.meter, minutes: window.minutes, change: delta)
            }
        }
        if let a = page.usage, let b = page.previous {
            list.compare(.tokens, a.tokens.total, b.tokens.total, minimum: 10000, service: query.provider)
            list.compare(.time, a.runningMS, b.runningMS, minimum: 300000, service: query.provider)
            var compared = Set<String>()
            for row in speed {
                guard let rate = row.overall.median, row.overall.samples >= 10, let previous = row.previous,
                      let earlier = previous.median, previous.samples >= 10, earlier > 0,
                      compared.insert(row.provider.rawValue + "/" + row.model + "/\(row.speedMode.rawValue)").inserted else { continue }
                list.speed(row.provider, model: row.model, mode: row.speedMode, name: row.name, rate: rate, earlier: earlier)
            }
            if let cache, let prior = self.cache(in: bounds.previous) {
                list.rewrites(cache, previous: prior, service: query.provider)
            }
        }
        return list.result
    }
}
