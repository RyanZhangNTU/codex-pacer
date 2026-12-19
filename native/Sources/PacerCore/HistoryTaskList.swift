import Foundation

package enum HistoryTaskRange: Hashable, Sendable {
    /// `span` is a Stats period or bin: whole local days from start to end.
    case sevenDays, thirtyDays, all, day(Int), span(Int, Int)

    package func interval(now: Date, retention: HistoryRetention, calendar: Calendar) -> DateInterval {
        let floor = HistoryStore.day(now.historyMS) - (retention.rawValue - 1) * HistoryShard.span
        let start: Date, end: Date
        switch self {
        case .day(let ms):
            let day = calendar.dateInterval(of: .day, for: ms.historyDate)!
            start = day.start
            end = min(now, day.end)
        case .span(let from, let to):
            start = calendar.startOfDay(for: from.historyDate)
            end = min(now, max(start, to.historyDate))
        case .all:
            start = floor.historyDate
            end = now
        case .sevenDays, .thirtyDays:
            start = calendar.date(byAdding: .day, value: self == .sevenDays ? -6 : -29, to: calendar.startOfDay(for: now))!
            end = now
        }
        return DateInterval(start: min(end, max(start, floor.historyDate)), end: end)
    }
}

package enum HistoryTaskSource: Hashable, Sendable {
    case local, collaboration, machine(String)

    func matches(_ row: HistoryTaskRow) -> Bool {
        switch self {
        case .local: row.isLocal && row.origin == .direct
        case .collaboration: row.origin == .delegated
        case .machine(let host): row.host == host
        }
    }
}

extension HistoryTransport {
    package var fallback: String { self == .wsl ? "WSL" : "SSH" }
}

/// An ephemeral snapshot of the recorder's display map, shared by tag search
/// and presentation. Only digests go into the row and the filter selection.
package struct HistoryMachineNames: Sendable {
    private let names: [String: String]

    package init(_ names: [String: String] = [:]) {
        self.names = names.compactMapValues(HistoryMetadata.machine)
    }

    package func name(_ host: String, transport: HistoryTransport) -> String {
        names[host] ?? transport.fallback
    }
}

extension HistoryTaskRow {
    package var isLocal: Bool { host == nil && transport == .local }

    package func sourceTag(_ names: HistoryMachineNames, language: AppLanguage = L10n.language) -> String? {
        let via = origin == .delegated ? L10n.text("history.viaClaude", language: language) : nil
        guard !isLocal else { return via }
        let machine = host.map { names.name($0, transport: transport) } ?? transport.fallback
        let wsl = transport == .wsl && machine != "WSL" ? "WSL" : nil
        return [via, wsl, machine].compactMap { $0 }.joined(separator: " · ")
    }
}

package enum HistoryTaskSort: String, Codable, Sendable, CaseIterable {
    case newest, value, tokens, duration, slowest
}

package struct HistoryTaskQuery: Sendable {
    package var range: HistoryTaskRange = .sevenDays
    package var sort: HistoryTaskSort = .newest
    package var provider: AgentProvider?
    package var project, host: String?
    /// The latest model of the task, as stored.
    package var model: String?
    /// A Stats heat map cell: weekday from Monday times 24, plus the local hour.
    package var slot: Int?
    package var source: HistoryTaskSource?
    package var result: HistoryResult?
    package var text = ""
    package var names = HistoryMachineNames()
    package var hideProjectNames = false
    // The host matches already displayed titles. Only keyed session IDs cross this boundary.
    package var titleMatches = Set<String>()

    package init() {}

    /// Service, folder and machine, which day queries apply before rows reach
    /// `matches`. The folder compares stored names even when names are hidden.
    func selects(_ row: HistoryTaskRow) -> Bool {
        if let provider, row.provider != provider { return false }
        if let project { return row.project == project && row.host == host }
        if let host { return row.host == host }
        return true
    }

    func matches(_ row: HistoryTaskRow, calendar: Calendar = .current) -> Bool {
        if let model, row.model != model { return false }
        if let slot, !Self.overlaps(row, slot: slot, calendar: calendar) { return false }
        if let source, !source.matches(row) { return false }
        if let result, row.result != result { return false }
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty || (!hideProjectNames && titleMatches.contains(row.id)) { return true }
        let tag = row.sourceTag(hideProjectNames ? .init() : names) ?? L10n.text("history.onDevice")
        let labels = [hideProjectNames ? nil : row.project, row.model, row.model.map { ModelDisplay.name($0, provider: row.provider) }, tag]
        return labels.compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(term) }
    }

    // A task matches a heat map cell when its span touches that local hour
    // on that weekday. Long tasks check at most a week of hours.
    static func overlaps(_ row: HistoryTaskRow, slot: Int, calendar: Calendar) -> Bool {
        var at = row.start, checked = 0
        while at <= row.last, checked < 170 {
            let date = at.historyDate
            let weekday = (calendar.component(.weekday, from: date) + 5) % 7
            if weekday * 24 + calendar.component(.hour, from: date) == slot { return true }
            guard let next = calendar.dateInterval(of: .hour, for: date)?.end.historyMS, next > at else { break }
            at = next; checked += 1
        }
        return false
    }

    package func dayQuery(_ day: Int) -> HistoryQuery {
        var query = HistoryQuery(.day, anchor: day.historyDate, provider: provider, project: project)
        query.host = host
        query.hideProjectNames = hideProjectNames
        return query
    }
}

package struct HistoryTaskList: Sendable {
    package struct Cursor: Hashable, Sendable {
        let now: Date
        let day, start: Int
        let id: String
    }

    package let now: Date
    package let interval: DateInterval
    package private(set) var rows = [HistoryTaskRow]()
    package private(set) var next: Cursor?
    package private(set) var providers = [AgentProvider]()
    package private(set) var machines = [String: HistoryTransport]()
    package private(set) var folders = [HistoryFolder]()
    package private(set) var originals = [HistorySegment]()

    // Decode complete local days newest first. A cursor can split a busy day,
    // including ties at midnight. Never read a further day to count the rest.
    static func read(_ query: HistoryTaskQuery, interval: DateInterval, now: Date, calendar: Calendar,
                     after cursor: Cursor?, choicesOnly: Bool = false,
                     load: (DateInterval) async throws -> [HistoryDay]) async throws -> Self {
        var page = Self(now: now, interval: interval)
        let pricing = try HistoryPricing.bundled()
        var providers = Set<AgentProvider>(), folders = Set<HistoryFolder>()
        var until = interval.end
        if let cursor { until = min(until, calendar.dateInterval(of: .day, for: cursor.day.historyDate)!.end) }
        while until > interval.start {
            try Task.checkCancellation()
            let start = calendar.startOfDay(for: until.addingTimeInterval(-0.001))
            let days = try await load(DateInterval(start: max(start, interval.start), end: until))
            until = start
            guard !days.isEmpty else { continue }
            let data = HistoryAnalytics(days: days, query: query.dayQuery(start.historyMS), now: now,
                                        calendar: calendar, pricing: pricing)
            providers.formUnion(data.providers)
            folders.formUnion(data.folders)
            page.machines.merge(data.machines) { current, _ in current }
            if choicesOnly { continue }
            for row in data.taskRows() where query.matches(row, calendar: calendar) {
                if let cursor, (row.start, row.id) >= (cursor.start, cursor.id) { continue }
                page.rows.append(row)
                if !query.hideProjectNames, row.isLocal {
                    page.originals.append(HistorySegment(id: row.id, session: row.id, provider: row.provider,
                        project: row.project, start: row.start, last: row.last, partial: row.usage.partial))
                }
                if page.rows.count == 60 {
                    page.next = Cursor(now: now, day: row.day, start: row.start, id: row.id)
                    break
                }
            }
            if page.next != nil { break }
        }
        page.providers = providers.sorted(by: HarnessRegistry.orderedBefore)
        page.folders = folders.sorted { ($0.name, $0.host ?? "") < ($1.name, $1.host ?? "") }
        return page
    }
}

extension HistoryRecorder {
    package func taskList(_ query: HistoryTaskQuery, now: Date, calendar: Calendar = .current,
                          after cursor: HistoryTaskList.Cursor? = nil) async throws -> HistoryTaskList {
        let now = cursor?.now ?? now
        let expected = await currentEpoch()
        let interval = query.range.interval(now: now, retention: expected.retention, calendar: calendar)
        let revision = try HistoryPricing.bundled().revision
        let result = try await HistoryTaskList.read(query, interval: interval, now: now, calendar: calendar, after: cursor) { day in
            try await self.taskParts(in: day, calendar: calendar, revision: revision, epoch: expected)
        }
        try await checkEpoch(expected)
        return result
    }

    // Finish the menus separately, after displaying the first page. The
    // cursor day has already contributed all of its machines and folders.
    package func earlierTaskChoices(_ query: HistoryTaskQuery, page: HistoryTaskList,
                                    calendar: Calendar = .current) async throws -> HistoryTaskList {
        guard let cursor = page.next else { return page }
        let expected = await currentEpoch()
        let revision = try HistoryPricing.bundled().revision
        let interval = DateInterval(start: page.interval.start, end: max(page.interval.start, cursor.day.historyDate))
        let choices = try await HistoryTaskList.read(query, interval: interval, now: page.now, calendar: calendar,
                                                     after: nil, choicesOnly: true) { day in
            try await self.taskParts(in: day, calendar: calendar, revision: revision, epoch: expected)
        }
        try await checkEpoch(expected)
        return choices
    }

    // A mark in the adjacent UTC shard can start or close a span in this
    // local day. Read it only for a boundary turn, before computing its row.
    func taskParts(in day: DateInterval, calendar: Calendar, revision: String, epoch: Epoch) async throws -> [HistoryDay] {
        try await loadTaskParts(in: day, calendar: calendar, revision: revision, epoch: epoch).days
    }

    func loadTaskParts(in day: DateInterval, calendar: Calendar, revision: String,
                       epoch: Epoch) async throws -> (days: [HistoryDay], keys: Set<Int>) {
        var keys = Set<Int>()
        func parts(_ range: DateInterval) async throws -> [HistoryDay] {
            var days: [HistoryDay] = []
            let expected = try await visitDays(in: range, calendar: calendar, pricingRevision: revision) { key, parts, _ in
                keys.insert(key)
                days += parts
            }
            guard expected == epoch else { throw CancellationError() }
            return days
        }
        var days = try await parts(day)
        let first = HistoryStore.day(day.start.historyMS)
        let last = HistoryStore.day(day.end.historyMS - 1)
        let earlier = days.contains { part in
            part.segments.values.contains { $0.start == first && $0.marks.first?.state != .running }
        }
        let later = days.contains { part in
            part.segments.values.contains { segment in
                guard segment.last >= last, let mark = segment.marks.last else { return false }
                return mark.state == .running || mark.state == .waitingForBackground
            }
        }
        if earlier, first >= HistoryShard.span {
            let range = DateInterval(start: (first - HistoryShard.span).historyDate, end: first.historyDate)
            days.insert(contentsOf: try await parts(range), at: 0)
        }
        if later, last + HistoryShard.span <= clock().historyMS {
            let range = DateInterval(start: (last + HistoryShard.span).historyDate, duration: 86400)
            days += try await parts(range)
        }
        return (days, keys)
    }
}

extension HistoryTaskRow {
    var hidingProject: Self {
        HistoryTaskRow(day: day, id: id, provider: provider, project: nil, host: host, model: model, origin: origin,
                       transport: transport, start: start, last: last, result: result, usage: usage, rate: rate)
    }
}

package struct HistoryModelChoice: Codable, Hashable, Sendable {
    package let provider: AgentProvider
    package let model: String
}

/// One page of the task list, sorted over every matching task in the range.
package struct HistoryTaskIndex: Sendable {
    package static let pageSize = 50
    package let now: Date
    package let interval: DateInterval
    package let rows: [HistoryTaskRow]
    /// Rows in the whole list, for paging. Newest lists a task once per day it
    /// ran; the other sorts list each task once.
    package let offset, total: Int
    /// Distinct matching tasks.
    package let count: Int
    /// Totals of every matching task, not only this page.
    package let usage: HistoryUsage
    package let providers: [AgentProvider]
    package let folders: [HistoryFolder]
    package let models: [HistoryModelChoice]
    package let machines: [String: HistoryTransport]
    /// Local rows of this page, for the cancellable title lookup only.
    package let originals: [HistorySegment]
    package var pages: Int { max(1, (total + Self.pageSize - 1) / Self.pageSize) }

    /// One row per task: the day parts of a task that ran past midnight.
    static func merged(_ rows: [HistoryTaskRow]) -> [HistoryTaskRow] {
        var order: [String] = [], parts: [String: [HistoryTaskRow]] = [:]
        for row in rows {
            if parts[row.id] == nil { order.append(row.id) }
            parts[row.id, default: []].append(row)
        }
        return order.compactMap { id in
            guard let list = parts[id]?.sorted(by: { $0.day < $1.day }), let first = list.first, let last = list.last else { return nil }
            guard list.count > 1 else { return first }
            var usage = HistoryUsage()
            for part in list { usage.add(part.usage) }
            usage.tasks = 1
            // Day medians weighted by their samples; speeds keep one basis.
            let basis = list.max { $0.rate.samples < $1.rate.samples }?.rate.basis ?? first.rate.basis
            func mean(_ rates: [HistoryRate], _ value: (HistoryRate) -> Double?, _ weight: (HistoryRate) -> Int) -> (Double?, Int) {
                let known = rates.compactMap { rate in value(rate).map { ($0, weight(rate)) } }.filter { $0.1 > 0 }
                let n = known.reduce(0) { $0 + $1.1 }
                guard n > 0 else { return (nil, 0) }
                return (known.reduce(0) { $0 + $1.0 * Double($1.1) } / Double(n), n)
            }
            let rates = list.map(\.rate)
            let (median, samples) = mean(rates.filter { $0.basis == basis }, \.median, \.samples)
            let (ttft, ttftSamples) = mean(rates, \.ttftMS, \.ttftSamples)
            return HistoryTaskRow(day: first.day, id: id, provider: first.provider, project: first.project, host: first.host,
                                  model: first.model, origin: first.origin, transport: first.transport,
                                  start: list.map(\.start).min() ?? first.start, last: list.map(\.last).max() ?? last.last,
                                  result: last.result, usage: usage,
                                  rate: HistoryRate(basis: basis, median: median, samples: samples, ttftMS: ttft, ttftSamples: ttftSamples))
        }
    }

    static func sorted(_ rows: [HistoryTaskRow], by sort: HistoryTaskSort) -> [HistoryTaskRow] {
        func newest(_ a: HistoryTaskRow, _ b: HistoryTaskRow) -> Bool { (a.day, a.start, a.id) > (b.day, b.start, b.id) }
        func larger(_ a: Double?, _ b: Double?, _ x: HistoryTaskRow, _ y: HistoryTaskRow) -> Bool {
            switch (a, b) {
            case let (a?, b?) where a != b: return a > b
            case (.some, .none): return true
            case (.none, .some): return false
            default: return newest(x, y)
            }
        }
        switch sort {
        case .newest: return rows.sorted(by: newest)
        case .value: return rows.sorted { larger($0.usage.api.total > 0 ? $0.usage.api.total : nil, $1.usage.api.total > 0 ? $1.usage.api.total : nil, $0, $1) }
        case .tokens: return rows.sorted { larger(Double($0.usage.tokens.total), Double($1.usage.tokens.total), $0, $1) }
        case .duration: return rows.sorted { larger(Double($0.usage.runningMS), Double($1.usage.runningMS), $0, $1) }
        case .slowest: return rows.sorted { larger($0.rate.median.map { -$0 }, $1.rate.median.map { -$0 }, $0, $1) }
        }
    }

    init(rows all: [HistoryTaskRow], query: HistoryTaskQuery, interval: DateInterval, now: Date,
         offset: Int, calendar: Calendar) {
        self.now = now; self.interval = interval
        let range = interval.start.historyMS..<interval.end.historyMS
        let inRange = all.filter { range.contains($0.day) }
        var providers = Set<AgentProvider>(), folders = Set<HistoryFolder>(), models = Set<HistoryModelChoice>()
        var machines: [String: HistoryTransport] = [:]
        for row in inRange {
            providers.insert(row.provider)
            if let host = row.host { machines[host] = row.transport }
            guard query.provider == nil || query.provider == row.provider else { continue }
            if !query.hideProjectNames, let name = row.project { folders.insert(HistoryFolder(name: name, host: row.host)) }
            if let model = row.model { models.insert(HistoryModelChoice(provider: row.provider, model: model)) }
        }
        let parts = inRange.filter { query.selects($0) && query.matches($0, calendar: calendar) }.map { row in
            query.hideProjectNames ? row.hidingProject : row
        }
        var usage = HistoryUsage()
        for row in parts { usage.add(row.usage) }
        self.usage = usage
        let matching = Self.sorted(query.sort == .newest ? parts : Self.merged(parts), by: query.sort)
        total = matching.count
        count = Set(parts.map(\.id)).count
        self.offset = max(0, min(offset, max(0, total - 1)) / Self.pageSize * Self.pageSize)
        rows = Array(matching.dropFirst(self.offset).prefix(Self.pageSize))
        self.providers = providers.sorted(by: HarnessRegistry.orderedBefore)
        self.folders = folders.sorted { ($0.name, $0.host ?? "") < ($1.name, $1.host ?? "") }
        self.models = models.sorted { ($0.provider.rawValue, $0.model) < ($1.provider.rawValue, $1.model) }
        self.machines = machines
        originals = query.hideProjectNames ? [] : rows.filter(\.isLocal).map {
            HistorySegment(id: $0.id, session: $0.id, provider: $0.provider, project: $0.project,
                           start: $0.start, last: $0.last, partial: $0.usage.partial)
        }
    }
}

extension HistoryRecorder {
    /// The task list from day rollups: every task in the range is filtered and
    /// sorted, then one page is returned with the total count.
    package func taskIndex(_ query: HistoryTaskQuery, now: Date, calendar: Calendar = .current,
                           offset: Int = 0) async throws -> HistoryTaskIndex {
        let expected = await currentEpoch()
        let interval = query.range.interval(now: now, retention: expected.retention, calendar: calendar)
        let rollups = try await rollups(in: interval, now: now, calendar: calendar, epoch: expected)
        return HistoryTaskIndex(rows: rollups.flatMap(\.tasks), query: query, interval: interval, now: now,
                                offset: offset, calendar: calendar)
    }
}
