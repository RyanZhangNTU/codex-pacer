import Foundation

/// What History knows of the tasks that run now, for Overview.
package struct HistoryLiveTasks: Sendable {
    /// By the task's History id.
    package internal(set) var pages: [String: HistoryTaskPage] = [:]
    /// What each task that has ended used in its last turn.
    package internal(set) var ended: [String: HistoryUsage] = [:]
    /// Each task's own records, for the title and command lookup only.
    package internal(set) var originals: [String: [HistorySegment]] = [:]
    package init() {}
}

extension HistoryRecorder {
    /// The pages of tasks that run now, read again after each of their replies.
    /// Only their own records since yesterday's midnight are read, so it takes
    /// a few milliseconds. What a point of the weekly quota is worth takes weeks
    /// of readings, so `points` brings it from `today`. `ended` tasks need no page.
    package func liveTasks(_ ids: Set<String>, ended: Set<String> = [], points: [AgentProvider: HistoryQuotaPoint] = [:], now: Date,
                           calendar: Calendar = .current) async throws -> HistoryLiveTasks {
        guard !ids.isEmpty || !ended.isEmpty else { return .init() }
        let pricing = try HistoryPricing.current()
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let (days, epoch) = try await snapshot(in: DateInterval(start: start, end: max(start, now)),
                                               calendar: calendar, pricingRevision: pricing.revision)
        try Task.checkCancellation()
        var query = HistoryQuery(.day, anchor: start)
        query.days = 2
        let data = HistoryAnalytics(days: [HistoryDay.only(ids.union(ended), of: days)], query: query, now: now, calendar: calendar,
                                    pricing: pricing, since: epoch.since, points: points)
        var result = HistoryLiveTasks()
        for id in ids {
            guard let page = data.taskPage(id, live: true) else { continue }
            result.pages[id] = page
            result.originals[id] = data.taskSegments(id)
        }
        for id in ended { result.ended[id] = data.lastTurn(id) }
        return result
    }
}

/// Today so far and the tasks that ended last.
package struct HistoryToday: Sendable {
    package let usage: HistoryUsage
    /// How far each weekly quota's meter rose today.
    package let quota: [AgentProvider: Double]
    /// Newest first; a task that ran past midnight counts once. Runs that
    /// Claude gave to Codex are part of their Claude tasks.
    package let ended: [HistoryTaskRow]
    /// For the cancellable title lookup only.
    package let originals: [HistorySegment]
    /// What a point of each weekly quota is worth.
    package let points: [AgentProvider: HistoryQuotaPoint]

    init(_ rollups: [HistoryDayRollup], now: Date, calendar: Calendar, hideProjectNames: Bool, limit: Int) {
        let start = calendar.startOfDay(for: now).historyMS
        let today = rollups.first { $0.day == start }
        usage = (today?.cells ?? []).reduce(into: HistoryUsage()) { $0.add($1.usage) }
        quota = (today?.quota ?? [:]).compactMapValues { hours in
            let rises = hours.compactMap(\.observed)
            return rises.isEmpty ? nil : rises.reduce(0, +)
        }
        let rows = HistoryTaskIndex.merged(rollups.flatMap(\.tasks)).filter { ![.running, .waiting].contains($0.result) && $0.origin == .direct }
            .sorted { ($0.last, $0.id) > ($1.last, $1.id) }.prefix(limit)
        ended = rows.map { hideProjectNames ? $0.hidingProject : $0 }
        originals = hideProjectNames ? [] : rows.compactMap(\.original)
        points = rollups.reduce(into: [:]) { $0.merge($1.points) { _, newer in newer } }
    }
}

extension HistoryRecorder {
    /// Today's numbers from day rollups. A write rebuilds only today's.
    package func today(now: Date, hideProjectNames: Bool = false, limit: Int = 12, calendar: Calendar = .current) async throws -> HistoryToday {
        let expected = await currentEpoch()
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let rollups = try await rollups(in: DateInterval(start: start, end: max(start, now)), now: now, calendar: calendar, epoch: expected)
        return HistoryToday(rollups, now: now, calendar: calendar, hideProjectNames: hideProjectNames, limit: limit)
    }
}

extension HistoryDay {
    /// One day with only these tasks: their main conversations and everything
    /// below them, without quota readings.
    static func only(_ ids: Set<String>, of days: [Self]) -> Self {
        let segments = joinedSegments(days)
        var parents: [String: String] = [:]
        for s in segments { if let parent = s.parent { parents[s.session] = parent } }
        func belongs(_ session: String) -> Bool {
            var id = session, steps = 0
            while !ids.contains(id) {
                guard steps < 64, let parent = parents[id] else { return false }
                id = parent
                steps += 1
            }
            return true
        }
        var result = HistoryDay()
        for s in segments where belongs(s.session) { result.segments[s.id] = s }
        for day in days {
            result.gaps.merge(day.gaps) { $0 + $1 }
            result.skips.merge(day.skips) { $0 + $1 }
        }
        return result
    }
}
