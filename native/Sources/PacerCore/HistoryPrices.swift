import Foundation

/// What a point of each weekly quota was worth, window by window. It takes
/// weeks of readings to tell, so pages that read only a few days share one
/// estimate, and a task takes the same share wherever it is shown.
struct HistoryPrices: Equatable, Sendable {
    struct Window: Equatable, Sendable {
        let meter: HistoryQuotaMeter
        let scope: String
        /// Its first reading and, when it ended early, its last one.
        let first, last: Int
        let start, reset: Int
        let dollars: Double
        /// Request times covered by the reading, including the last observation of an early reset.
        var valid: Range<Int>
    }
    private(set) var windows: [Window] = []

    init() {}
    /// A price that moved by less than half a percent stays, so shares don't
    /// flicker and the days that used it keep their rollups.
    init(_ estimates: [HistoryQuotaEstimator], keeping old: Self = .init()) {
        for estimate in estimates where estimate.minutes == 10080 {
            guard let first = estimate.cycles.first?.first.at else { continue }
            for cycle in estimate.cycles {
                guard let point = cycle.point else { continue }
                let known = old.dollars(cycle, meter: estimate.meter, scope: estimate.scope)
                let from = max(cycle.start, cycle.interrupted ? cycle.first.at : first)
                let until = cycle.interrupted ? cycle.last.at + 1 : cycle.reset
                windows.append(Window(meter: estimate.meter, scope: estimate.scope, first: cycle.first.at,
                                      last: cycle.interrupted ? cycle.last.at : cycle.reset, start: min(cycle.start, cycle.first.at),
                                      reset: cycle.reset, dollars: known.flatMap { abs(point / $0 - 1) < 0.005 ? $0 : nil } ?? point,
                                      valid: from..<max(from, until)))
            }
        }
    }
    func dollars(_ cycle: HistoryQuotaEstimator.Cycle, meter: HistoryQuotaMeter, scope: String) -> Double? {
        windows.last {
            $0.meter == meter && $0.scope == scope && abs($0.reset - cycle.reset) <= 60_000
                && $0.first <= cycle.last.at && cycle.first.at <= $0.last
        }?.dollars
    }
    /// Those that the shares of this time depend on.
    func during(_ range: Range<Int>) -> Self {
        var result = Self()
        result.windows = windows.filter { $0.start < range.upperBound && range.lowerBound <= $0.last }
        return result
    }
}

extension HistoryRecorder {
    /// The shared estimate, made again after an hour or once earlier logs were read.
    func prices(now: Date, calendar: Calendar, context: HistoryRollupCache.Context) async throws -> HistoryPrices {
        guard !context.scopes.isEmpty else { return .init() }
        let known = rollupCache.prices(context), backfills = rollupCache.backfills
        if let known, known.backfills == backfills, abs(now.historyMS - known.at) < 3_600_000 { return known.prices }
        let data = try await analytics(HistoryQuery(.day, anchor: now), now: now, calendar: calendar)
        let prices = HistoryPrices(data.allowances, keeping: known?.prices ?? .init())
        rollupCache.store(prices, at: now.historyMS, backfills: backfills, context: context)
        return prices
    }
}
