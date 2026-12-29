import Foundation

package enum HistoryTaskRange: Hashable, Sendable {
    /// `span` is a Stats period, a bin or an exact quota window.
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
            start = from.historyDate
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
        self.names = names
    }

    package func name(_ host: String, transport: HistoryTransport) -> String {
        names[host].flatMap { HistoryMetadata.machine($0, transport: transport) } ?? transport.fallback
    }
}

extension HistoryTaskRow {
    package var isLocal: Bool { host == nil && transport == .local }

    /// The machine it ran on, unless that is this one.
    private func machine(_ names: HistoryMachineNames) -> String? {
        guard !isLocal else { return nil }
        let name = host.map { names.name($0, transport: transport) } ?? transport.fallback
        return transport == .wsl && name != "WSL" ? "WSL · " + name : name
    }
    package func sourceTag(_ names: HistoryMachineNames, language: AppLanguage = L10n.language) -> String? {
        let parts = [origin == .delegated ? L10n.text("history.viaClaude", language: language) : nil, machine(names)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Its machine, whether Claude gave it to Codex, and its project.
    package func places(_ names: HistoryMachineNames, title: String, hidesProject: Bool = false) -> [TaskPlace] {
        TaskPlace.list([machine(names).map { .init(.server, $0) },
                        origin == .delegated ? .init(.collaboration, L10n.text("history.viaClaude")) : nil,
                        hidesProject ? nil : project.map { .init(.project, $0) }], title: title)
    }
    package var modelLabel: String? { model.map { ModelDisplay.name($0, provider: provider) } }
}

package enum HistoryTaskSort: String, Codable, Sendable, CaseIterable {
    case newest, value, tokens, duration, slowest
}

package struct HistoryTaskQuery: Sendable {
    package var range: HistoryTaskRange = .sevenDays
    package var sort: HistoryTaskSort = .newest
    package var provider: AgentProvider?
    package var project, host: String?
    /// The latest model of the task's main conversation, as stored.
    package var model: String?
    /// The speed of its latest reply, for a model with separate rows in Stats.
    package var speedMode: HistorySpeed?
    /// A Stats heat map cell: weekday from Monday times 24, plus the local hour.
    package var slot: Int?
    package var source: HistoryTaskSource?
    package var result: HistoryResult?
    package var text = ""
    package var names = HistoryMachineNames()
    package var hideProjectNames = false
    /// What the task list calls this computer, which a search also finds.
    package var localName: String?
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
        if let speedMode, row.speedMode != speedMode { return false }
        if let slot, !Self.overlaps(row, slot: slot, calendar: calendar) { return false }
        if let source, !source.matches(row) { return false }
        if let result, row.result != result { return false }
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty || (!hideProjectNames && titleMatches.contains(row.id)) { return true }
        let tag = row.sourceTag(hideProjectNames ? .init() : names) ?? localName ?? L10n.text("history.onDevice")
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

    /// The Day query for a task row; through its last day for a task listed once.
    /// `last` is the end of the day for a task that went on past the listed days.
    package func dayQuery(_ day: Int, through last: Int? = nil, calendar: Calendar = .current) -> HistoryQuery {
        var query = HistoryQuery(.day, anchor: day.historyDate, provider: provider, project: project)
        if case .span(let from, let to) = range { query.clip = from..<max(from, to) }
        query.host = host
        query.hideProjectNames = hideProjectNames
        if let last {
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: day.historyDate),
                                               to: calendar.startOfDay(for: (last - 1).historyDate)).day ?? 0
            query.days = max(1, days + 1)
        }
        return query
    }
}

extension HistoryRecorder {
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
                // Read on for the ending of a task that was still open at midnight.
                guard segment.last >= last, let mark = segment.marks.last else { return false }
                return !mark.state.terminal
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
    /// What the title lookup needs of a task on this Mac.
    var original: HistorySegment? {
        guard isLocal else { return nil }
        return HistorySegment(id: id, session: id, provider: provider, project: project,
                              start: start, last: last, partial: usage.partial)
    }
    var hidingProject: Self {
        HistoryTaskRow(day: day, id: id, provider: provider, project: nil, host: host, model: model, speedMode: speedMode, origin: origin,
                       transport: transport, start: start, last: last, result: result, usage: usage, rate: rate, agents: agents)
    }
}

package struct HistoryModelChoice: Codable, Hashable, Sendable {
    package let provider: AgentProvider
    package let model: String
    package init(provider: AgentProvider, model: String) { self.provider = provider; self.model = model }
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
    /// Matching tasks still running, newest first, whatever the page.
    package let running: [HistoryTaskRow]
    /// Local rows of this page and the running ones, for the cancellable title lookup only.
    package let originals: [HistorySegment]
    package var pages: Int { max(1, (total + Self.pageSize - 1) / Self.pageSize) }

    /// One row per task: the day parts of a task that ran past midnight.
    static func merged(_ rows: [HistoryTaskRow], rollups: [HistoryDayRollup]) -> [HistoryTaskRow] {
        let replies = Dictionary(rollups.map { ($0.day, $0.replies) }, uniquingKeysWith: { first, _ in first })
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
            let answered = list.filter { $0.usage.requests > 0 }
            let main = answered.filter { replies[$0.day]?[id]?.main != false }
            let own = main.isEmpty ? answered : main
            let mode = own.last?.speedMode ?? last.speedMode
            let model = (own.isEmpty ? list : own).last { $0.model != nil }?.model
            var speeds = [Double](), times = [Double]()
            for part in own {
                let sample = replies[part.day]?[id]?.samples.first { $0.mode == mode }
                if let sample {
                    speeds.append(contentsOf: sample.speeds.lazy.map(Double.init))
                    times.append(contentsOf: sample.times.lazy.map(Double.init))
                }
                guard part.speedMode == mode else { continue }
                if let speed = part.rate.median {
                    speeds += repeatElement(speed, count: part.rate.samples - (sample?.speeds.count ?? 0))
                }
                if let ttft = part.rate.ttftMS {
                    times += repeatElement(ttft, count: part.rate.ttftSamples - (sample?.times.count ?? 0))
                }
            }
            // Averaging two cached speeds in Double can move an exact half just past the display rounding boundary.
            let median = historyMedian(speeds).map { Double(Float($0)) }
            return HistoryTaskRow(day: first.day, id: id, provider: first.provider, project: first.project, host: first.host,
                                  model: model, speedMode: mode, origin: first.origin, transport: first.transport,
                                  start: list.map(\.start).min() ?? first.start, last: list.map(\.last).max() ?? last.last,
                                  result: last.result, usage: usage,
                                  rate: HistoryRate(median: median, samples: speeds.count,
                                                    ttftMS: historyMedian(times), ttftSamples: times.count),
                                  // A subagent can run on both days; the larger day is the nearest count.
                                  agents: list.map(\.agents).max() ?? 0)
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
        case .slowest:
            // Match a single day's precision to cached replies so equal rates still tie.
            func speed(_ row: HistoryTaskRow) -> Double? { row.rate.median.map { -Double(Float($0)) } }
            return rows.sorted { larger(speed($0), speed($1), $0, $1) }
        }
    }

    init(rollups: [HistoryDayRollup], query: HistoryTaskQuery, interval: DateInterval, now: Date,
         offset: Int, calendar: Calendar) {
        self.now = now; self.interval = interval
        let range = interval.start.historyMS..<interval.end.historyMS
        let inRange = rollups.filter { range.overlaps($0.day..<$0.end) }.flatMap(\.tasks)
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
        let matching = Self.sorted(query.sort == .newest ? parts : Self.merged(parts, rollups: rollups), by: query.sort)
        total = matching.count
        count = Set(parts.map(\.id)).count
        self.offset = max(0, min(offset, max(0, total - 1)) / Self.pageSize * Self.pageSize)
        rows = Array(matching.dropFirst(self.offset).prefix(Self.pageSize))
        // A task that ran past midnight runs in its latest day part.
        var live: [String: HistoryTaskRow] = [:]
        for row in parts where row.result == .running && (live[row.id]?.day ?? .min) < row.day { live[row.id] = row }
        running = Array(live.values.sorted { ($0.start, $0.id) > ($1.start, $1.id) }.prefix(8))
        self.providers = providers.sorted(by: HarnessRegistry.orderedBefore)
        self.folders = folders.sorted { ($0.name, $0.host ?? "") < ($1.name, $1.host ?? "") }
        self.models = models.sorted { ($0.provider.rawValue, $0.model) < ($1.provider.rawValue, $1.model) }
        self.machines = machines
        let shown = Set(rows.map(\.id))
        originals = query.hideProjectNames ? [] : (rows + running.filter { !shown.contains($0.id) }).compactMap(\.original)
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
        return HistoryTaskIndex(rollups: rollups, query: query, interval: interval, now: now,
                                offset: offset, calendar: calendar)
    }
}
