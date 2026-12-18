import Foundation

package enum HistoryTaskRange: Hashable, Sendable {
    case sevenDays, thirtyDays, all, day(Int)

    package func interval(now: Date, retention: HistoryRetention, calendar: Calendar) -> DateInterval {
        let floor = HistoryStore.day(now.historyMS) - (retention.rawValue - 1) * HistoryShard.span
        let start: Date, end: Date
        switch self {
        case .day(let ms):
            let day = calendar.dateInterval(of: .day, for: ms.historyDate)!
            start = day.start
            end = min(now, day.end)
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

package struct HistoryTaskQuery: Sendable {
    package var range: HistoryTaskRange = .sevenDays
    package var provider: AgentProvider?
    package var project, host: String?
    package var source: HistoryTaskSource?
    package var result: HistoryResult?
    package var text = ""
    package var names = HistoryMachineNames()
    package var hideProjectNames = false
    // The host matches already displayed titles. Only keyed session IDs cross this boundary.
    package var titleMatches = Set<String>()

    package init() {}

    func matches(_ row: HistoryTaskRow) -> Bool {
        if let source, !source.matches(row) { return false }
        if let result, row.result != result { return false }
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty || (!hideProjectNames && titleMatches.contains(row.id)) { return true }
        let tag = row.sourceTag(hideProjectNames ? .init() : names) ?? L10n.text("history.onDevice")
        let labels = [row.project, row.model, row.model.map { ModelDisplay.name($0, provider: row.provider) }, tag]
        return labels.compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(term) }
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
            for row in data.taskRows() where query.matches(row) {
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
        func parts(_ range: DateInterval) async throws -> [HistoryDay] {
            let snapshot = try await snapshot(in: range, calendar: calendar, pricingRevision: revision)
            guard snapshot.epoch == epoch else { throw CancellationError() }
            return snapshot.days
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
        return days
    }
}
