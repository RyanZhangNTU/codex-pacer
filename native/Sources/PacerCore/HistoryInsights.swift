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

extension HistoryAnalytics {
    func insights(_ page: HistorySummary, speed: [HistoryModelSpeed], cache: HistoryCache?) -> [HistoryInsight] {
        var candidates: [(priority: Int, magnitude: Double, value: HistoryInsight)] = []
        func add(_ priority: Int, _ value: Double, _ kind: HistoryInsight.Kind, _ service: AgentProvider?, _ text: String,
                 model: String? = nil, window: Int? = nil) {
            let isCount = kind == .exhausted || kind == .rewrites
            let line = HistoryInsight(kind: kind, severity: priority <= 1 ? .attention : .change,
                                      provider: service, model: model, windowMinutes: window,
                                      changePercent: isCount ? nil : value, count: isCount ? Int(value) : nil, text: text)
            candidates.append((priority, abs(value), line))
        }
        func percent(_ value: Double) -> String { String(Int(min(99999, abs(value).rounded()))) }
        if query.project == nil {
            for window in page.quota {
                let service = window.provider, name = service.displayName
                if window.exhaustedCount > 0 {
                    let key = window.minutes == 300 ? "history.insight.short" : "history.insight.weekly"
                    add(0, Double(window.exhaustedCount), .exhausted, service, L10n.text(key, name), window: window.minutes)
                }
                guard window.minutes == 10080, let cycle = window.cycles.last(where: { $0.last >= current.lowerBound && $0.start < current.upperBound }),
                      let delta = cycle.changePercent, abs(delta) >= 10 - 1e-7, cycle.capTokens != nil else { continue }
                let key = delta < 0 ? "history.insight.capDown" : "history.insight.capUp"
                add(delta < 0 ? 1 : 2, delta, .allowance, service, L10n.text(key, name, percent(delta)), window: window.minutes)
            }
        }
        if let a = page.usage, let b = page.previous, !a.partial, !b.partial {
            let comparison = L10n.text("history.compare." + query.period.rawValue)
            func compare(_ metric: HistoryInsight.Kind, _ current: Int, _ previous: Int, minimum: Int) {
                guard previous >= minimum else { return }
                let delta = (Double(current) / Double(previous) - 1) * 100
                guard abs(delta) >= 15 - 1e-7 else { return }
                let key = "history.insight." + metric.rawValue + (delta > 0 ? "Up" : "Down")
                add(4, delta, metric, query.provider, L10n.text(key, percent(delta), comparison))
            }
            compare(.tokens, a.tokens.total, b.tokens.total, minimum: 10000)
            compare(.time, a.runningMS, b.runningMS, minimum: 300000)
            var compared = Set<String>()
            for row in speed {
                guard let rate = row.overall.median, row.overall.samples >= 10, let previous = row.previous,
                      let earlier = previous.median, previous.samples >= 10, earlier > 0,
                      compared.insert(row.provider.rawValue + "/" + row.model).inserted else { continue }
                let loss = (1 - rate / earlier) * 100
                if loss >= 15 - 1e-7 {
                    add(3, -loss, .slower, row.provider, L10n.text("history.insight.slower", row.name, percent(loss), comparison), model: row.model)
                }
            }
            if let cache, let prior = self.cache(in: bounds.previous), prior.eligible > 0, cache.eligible > 0,
               cache.rewrites >= prior.rewrites + 3,
               Double(cache.rewrites) / Double(cache.eligible) >= 1.5 * Double(prior.rewrites) / Double(prior.eligible) {
                add(3, Double(cache.rewrites - prior.rewrites), .rewrites, query.provider,
                    L10n.text("history.insight.rewrites", cache.rewrites - prior.rewrites, comparison))
            }
        }
        var emitted = Set<String>()
        return candidates.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            if $0.magnitude != $1.magnitude { return $0.magnitude > $1.magnitude }
            return $0.value.text < $1.value.text
        }.compactMap { emitted.insert($0.value.text).inserted ? $0.value : nil }.prefix(3).map { $0 }
    }
}
