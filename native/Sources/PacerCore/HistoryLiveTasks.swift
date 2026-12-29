import Foundation

/// What History knows of the tasks that run now, for Overview.
package struct HistoryLiveTasks: Sendable {
    /// By the task's History id.
    package internal(set) var pages: [String: HistoryTaskPage] = [:]
    /// What was done in each thread given to Codex in the turn of its Claude task.
    package internal(set) var runs: [String: HistoryRuns] = [:]
    /// Each task's own records, for the title and command lookup only.
    package internal(set) var originals: [String: [HistorySegment]] = [:]
    package init() {}
}

/// The runs of one thread given to Codex. A follow-up goes on in the same
/// thread, so one that runs can have finished others before.
package struct HistoryRuns: Equatable, Sendable {
    package var finished = 0
    /// What the finished ones used.
    package var earlier = HistoryUsage()
    /// What the one under way has used.
    package var current: HistoryUsage?
}

extension HistoryRecorder {
    /// The pages of tasks that run now, read again after each of their replies.
    /// Only their own records since yesterday's midnight are read, so it takes
    /// a few milliseconds. What a point of the weekly quota is worth takes weeks
    /// of readings, so `points` brings it from `today`. `runs` are the threads
    /// given to Codex, each with the time its finished runs count in, which ends
    /// where the one under way began.
    package func liveTasks(_ ids: Set<String>, runs: [String: Range<Int>] = [:], points: [HistoryQuotaMeter: HistoryQuotaPoint] = [:], now: Date,
                           calendar: Calendar = .current) async throws -> HistoryLiveTasks {
        guard !ids.isEmpty || !runs.isEmpty else { return .init() }
        let pricing = try HistoryPricing.current()
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let (days, epoch) = try await snapshot(in: DateInterval(start: start, end: max(start, now)),
                                               calendar: calendar, pricingRevision: pricing.revision)
        try Task.checkCancellation()
        var query = HistoryQuery(.day, anchor: start, deepseekCurrency: epoch.deepseekCurrency)
        query.days = 2
        var data = HistoryAnalytics(days: [HistoryDay.only(ids.union(runs.keys), of: days)], query: query, now: now, calendar: calendar,
                                    pricing: pricing, since: epoch.since, points: points)
        if let shared = rollupCache.prices(.init(epoch, calendar: calendar, pricing: pricing)) {
            for window in shared.prices.during(data.current).windows where points[window.meter]?.scope == window.scope {
                data.taskWindows[window.meter, default: []].append(window)
            }
        }
        var result = HistoryLiveTasks()
        for id in ids {
            guard let page = data.taskPage(id, live: true) else { continue }
            result.pages[id] = page
            result.originals[id] = data.taskSegments(id)
        }
        for (id, span) in runs { result.runs[id] = data.runs(id, in: span) }
        return result
    }
}

extension HistoryAnalytics {
    struct TaskRead: Sendable {
        let id: String
        let epoch: HistoryRecorder.Epoch
        let revisions: [Int: UInt64]
        var parts: [Int: HistoryDay] = [:]
    }
}

extension HistoryRecorder {
    /// The list already knows on which days a conversation worked. Keep just
    /// its parts, separately so that a late write can replace any one of them.
    package func taskAnalytics(_ id: String, query: HistoryQuery, now: Date, calendar: Calendar = .current,
                               previous: HistoryAnalytics? = nil) async throws -> HistoryAnalytics {
        let epoch = await currentEpoch(), pricing = try HistoryPricing.current()
        let context = HistoryRollupCache.Context(epoch, calendar: calendar, pricing: pricing)
        let bounds = HistoryBounds(query, calendar: calendar, now: now)
        let prior: HistoryAnalytics.TaskRead?
        if let previous, let read = previous.taskRead, read.id == id, read.epoch == epoch,
           previous.calendar == calendar, previous.pricing.revision == pricing.revision,
           previous.current.lowerBound == bounds.current.lowerBound, previous.bounds.end == bounds.end {
            prior = read
        } else { prior = nil }
        let shared = try await prices(now: now, calendar: calendar, context: context)
        let span = HistoryShard.span, first = HistoryStore.day(bounds.current.lowerBound)
        let last = HistoryStore.day(max(bounds.current.lowerBound, bounds.current.upperBound - 1))
        let revisions = await dayRevisions(Array(stride(from: first - span, through: last + span, by: span)))
        var read = HistoryAnalytics.TaskRead(id: id, epoch: epoch, revisions: revisions)
        var windows: [HistoryQuotaMeter: [HistoryPrices.Window]] = [:]
        var keys = Set<Int>()
        let interval = DateInterval(start: bounds.current.lowerBound.historyDate, end: bounds.current.upperBound.historyDate)
        for day in Self.localDays(interval, calendar: calendar) {
            let start = day.start.historyMS, end = day.end.historyMS
            let entry = rollupCache.entry(start, context: context)
            let row = entry?.rollup.tasks.first { $0.id == id }
            // An adjacent write can invalidate a whole rollup. Its row still
            // locates the task in every shard whose own revision is unchanged.
            var changed = false
            for key in stride(from: HistoryStore.day(start), through: min(last, HistoryStore.day(end - 1)), by: span) {
                let written = entry?.revisions[key] != revisions[key]
                if written { changed = true }
                if let prior {
                    if prior.parts[key] != nil || prior.revisions[key] != revisions[key] { keys.insert(key) }
                } else if written || row.map({ $0.start < key + span && $0.last >= key }) == true {
                    keys.insert(key)
                }
            }
            guard changed || row != nil else { continue }
            let range = start..<end
            var prices = shared.during(range)
            if let entry, let row, entry.prices == prices {
                if !changed || prices.windows.isEmpty { prices = entry.rollup.taskPrices }
                for meter in entry.rollup.quota.keys where meter.provider == row.provider && windows[meter] == nil { windows[meter] = [] }
            }
            for var window in prices.windows {
                guard let covered = window.valid.overlap(range) else { continue }
                window.valid = covered
                windows[window.meter, default: []].append(window)
            }
        }
        var sessions: Set<String> = [id]
        func load(_ key: Int) async throws {
            try Task.checkCancellation()
            if let prior, prior.revisions[key] == revisions[key] {
                read.parts[key] = prior.parts[key]
            } else {
                let range = DateInterval(start: key.historyDate, duration: 86_400)
                let snapshot = try await snapshot(in: range, calendar: calendar, pricingRevision: pricing.revision)
                guard snapshot.epoch == epoch else { throw CancellationError() }
                let part = HistoryDay.only(sessions, of: snapshot.days)
                if !part.segments.isEmpty || !part.gaps.isEmpty || !part.filled.isEmpty { read.parts[key] = part }
            }
            if let part = read.parts[key] { sessions.formUnion(part.segments.values.map(\.session)) }
        }
        for key in keys.sorted() { try await load(key) }
        // An adjacent shard can hold the opening or closing mark of a turn.
        if first >= span, read.parts[first]?.segments.values.contains(where: { $0.start == first && $0.marks.first?.state != .running }) == true {
            try await load(first - span)
        }
        if last + span <= now.historyMS, !keys.contains(last + span),
           read.parts[last]?.segments.values.contains(where: { $0.marks.last?.state.terminal == false }) == true {
            try await load(last + span)
        }
        var query = query
        query.deepseekCurrency = epoch.deepseekCurrency
        var result = HistoryAnalytics(days: read.parts.keys.sorted().compactMap { read.parts[$0] }, query: query, now: now,
                                      calendar: calendar, pricing: pricing, since: epoch.since)
        result.taskRead = read
        result.taskWindows = windows.filter { result.providers.contains($0.key.provider) }
        try await checkEpoch(epoch)
        return result
    }
}

/// Today so far and the tasks that ended last.
package struct HistoryToday: Sendable {
    package let usage: HistoryUsage
    /// How far each weekly quota's meter rose today.
    package let quota: [HistoryQuotaMeter: Double]
    /// Newest first; a task that ran past midnight counts once. Runs that
    /// Claude gave to Codex are part of their Claude tasks.
    package let ended: [HistoryTaskRow]
    /// For the cancellable title lookup only.
    package let originals: [HistorySegment]
    /// What a point of each weekly quota is worth.
    package let points: [HistoryQuotaMeter: HistoryQuotaPoint]

    init(_ rollups: [HistoryDayRollup], now: Date, calendar: Calendar, hideProjectNames: Bool, limit: Int) {
        let start = calendar.startOfDay(for: now).historyMS
        let today = rollups.first { $0.day == start }
        usage = (today?.cells ?? []).reduce(into: HistoryUsage()) { $0.add($1.usage) }
        quota = (today?.quota ?? [:]).compactMapValues { hours in
            let rises = hours.compactMap(\.observed)
            return rises.isEmpty ? nil : rises.reduce(0, +)
        }
        let rows = HistoryTaskIndex.merged(rollups.flatMap(\.tasks), rollups: rollups).filter { ![.running, .waiting].contains($0.result) && $0.origin == .direct }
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
        result.filled = filled(days)
        return result
    }
}
