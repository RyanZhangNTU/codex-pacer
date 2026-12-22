import Foundation

/// What History knows of the tasks that run now, for Overview.
package struct HistoryLiveTasks: Sendable {
    /// By the task's History id.
    package internal(set) var pages: [String: HistoryTaskPage] = [:]
    /// Each task's own records, for the title and command lookup only.
    package internal(set) var originals: [String: [HistorySegment]] = [:]
    package init() {}
}

extension HistoryRecorder {
    /// The pages of tasks that run now, read again after each of their replies.
    /// Only their own records since yesterday's midnight are read, so it takes
    /// a few milliseconds. Shares of the weekly quota need weeks of readings;
    /// they are on the task's own page.
    package func liveTasks(_ ids: Set<String>, now: Date, calendar: Calendar = .current) async throws -> HistoryLiveTasks {
        guard !ids.isEmpty else { return .init() }
        let pricing = try HistoryPricing.current()
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let (days, epoch) = try await snapshot(in: DateInterval(start: start, end: max(start, now)),
                                               calendar: calendar, pricingRevision: pricing.revision)
        try Task.checkCancellation()
        var query = HistoryQuery(.day, anchor: start)
        query.days = 2
        let data = HistoryAnalytics(days: [HistoryDay.only(ids, of: days)], query: query, now: now, calendar: calendar,
                                    pricing: pricing, since: epoch.since)
        var result = HistoryLiveTasks()
        for id in ids {
            guard let page = data.taskPage(id, live: true) else { continue }
            result.pages[id] = page
            result.originals[id] = data.taskSegments(id)
        }
        return result
    }
}

/// Today so far, yesterday to compare with, and the tasks that ended last.
package struct HistoryToday: Sendable {
    package struct Service: Sendable {
        package let provider: AgentProvider
        package let usage: HistoryUsage
        /// By the clock hour, 0 to 23.
        package let hours: [HistoryUsage]
        /// How far its weekly quota meter rose today.
        package let quota: Double?
    }
    /// The clock hour the numbers end in.
    package let hour: Int
    package let usage: HistoryUsage
    /// Every service together, by the clock hour.
    package let hours: [HistoryUsage]
    package let services: [Service]
    /// The whole day before, if it has records.
    package let yesterday: HistoryUsage?
    /// Newest first; a task that ran past midnight counts once. Runs that
    /// Claude gave to Codex are part of their Claude tasks.
    package let ended: [HistoryTaskRow]
    /// For the cancellable title lookup only.
    package let originals: [HistorySegment]

    init(_ rollups: [HistoryDayRollup], now: Date, calendar: Calendar, hideProjectNames: Bool, limit: Int) {
        let start = calendar.startOfDay(for: now).historyMS
        hour = calendar.component(.hour, from: now)
        func total(_ cells: [HistoryRollupCell]) -> HistoryUsage {
            cells.reduce(into: HistoryUsage()) { $0.add($1.usage) }
        }
        func hourly(_ cells: [HistoryRollupCell]) -> [HistoryUsage] {
            (0..<24).map { hour in total(cells.filter { $0.hour == hour }) }
        }
        let today = rollups.first { $0.day == start }
        let cells = today?.cells ?? []
        usage = total(cells)
        hours = hourly(cells)
        services = Set(cells.map(\.key.provider)).union(today?.quota.keys.map { $0 } ?? []).sorted(by: HarnessRegistry.orderedBefore).map { provider in
            let own = cells.filter { $0.key.provider == provider }
            let rises = today?.quota[provider]?.compactMap(\.observed)
            return Service(provider: provider, usage: total(own), hours: hourly(own),
                           quota: rises.flatMap { $0.isEmpty ? nil : $0.reduce(0, +) })
        }
        yesterday = rollups.first { $0.day < start && !$0.cells.isEmpty }.map { total($0.cells) }
        let rows = HistoryTaskIndex.merged(rollups.flatMap(\.tasks)).filter { ![.running, .waiting].contains($0.result) && $0.origin == .direct }
            .sorted { ($0.last, $0.id) > ($1.last, $1.id) }.prefix(limit)
        ended = rows.map { hideProjectNames ? $0.hidingProject : $0 }
        originals = hideProjectNames ? [] : rows.compactMap(\.original)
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
