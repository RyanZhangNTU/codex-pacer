import Foundation
import PacerCore

enum EngineHistorySlot: String, Decodable, Sendable, CaseIterable {
    case stats, quota, tasks, task, overview, records
}

enum EngineHistoryMethod: String, Sendable {
    case historyFormats, historyStats, historyQuota, historyTasks, historyTitles, historyTask, historyTaskText
    case historyOverview, historyRecords, historyRetention, historyClear, historyEstimate, historyImport, historyExport, historyLeave

    var readSlot: EngineHistorySlot? {
        switch self {
        case .historyStats: .stats
        case .historyQuota: .quota
        case .historyTasks, .historyTitles: .tasks
        case .historyTask, .historyTaskText: .task
        case .historyOverview: .overview
        case .historyRecords, .historyEstimate: .records
        default: nil
        }
    }

    var followsRead: Bool { self == .historyTitles || self == .historyTaskText }
    var changesStore: Bool { self == .historyClear || self == .historyRetention || self == .historyImport }
}

enum EngineHistoryFailure: String, Error {
    case invalidCommand, historyUnavailable, historyCancelled, historyReadFailed, historyWriteFailed, historyExportFailed, historyTooLarge
}

struct EngineHistoryRequest: Decodable, Sendable {
    struct RangeFilter: Decodable, Sendable {
        enum Kind: String, Decodable, Sendable { case sevenDays, thirtyDays, all, day, span }
        let kind: Kind
        let start, end: Int?

        var selection: HistoryTaskRange? {
            switch kind {
            case .sevenDays: .sevenDays
            case .thirtyDays: .thirtyDays
            case .all: .all
            case .day: start.map(HistoryTaskRange.day)
            case .span: if let start, let end, start < end { .span(start, end) } else { nil }
            }
        }
    }

    struct Source: Decodable, Sendable {
        enum Kind: String, Decodable, Sendable { case local, collaboration, machine }
        let kind: Kind
        let host: String?

        var selection: HistoryTaskSource? {
            switch kind {
            case .local: .local
            case .collaboration: .collaboration
            case .machine: host.map(HistoryTaskSource.machine)
            }
        }
    }

    enum Slot: Decodable, Sendable {
        case hour(Int), page(EngineHistorySlot)

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let hour = try? value.decode(Int.self), (0..<168).contains(hour) { self = .hour(hour) }
            else { self = .page(try value.decode(EngineHistorySlot.self)) }
        }
    }

    struct Interval: Codable, Sendable {
        let start, end: Int
    }
    enum Action: String, Decodable, Sendable { case start, stop }

    let period: HistoryPeriod?
    let anchor, day, last, days, offset: Int?
    let provider: AgentProvider?
    let project, host, model, text, id, agent, since, tag, path: String?
    let metric: HistoryMetric?
    let grouping: HistoryTokenGrouping?
    let axis: HistorySpeedAxis?
    let speedMode: HistorySpeed?
    let range: RangeFilter?
    let sort: HistoryTaskSort?
    let slot: Slot?
    let source: Source?
    let result: HistoryResult?
    let reuse, refreshNames: Bool?
    let action: Action?
    let interval: Interval?

    private static func digest(_ id: String) -> Bool {
        guard id.utf8.count == 22, let bytes = Data(base64Encoded: id + "==") else { return false }
        return bytes.count == 16 && bytes.base64EncodedString() == id + "=="
    }

    func valid(for method: EngineHistoryMethod) -> Bool {
        for value in [project, model, text, since, tag].compactMap({ $0 }) {
            if value.utf8.count > 1024 || value.rangeOfCharacter(from: .controlCharacters) != nil { return false }
        }
        for value in [anchor, day, last, range?.start, range?.end, interval?.start, interval?.end].compactMap({ $0 }) {
            guard (0...253_402_300_799_999).contains(value) else { return false }
        }
        guard [id, agent, host, source?.host].compactMap({ $0 }).allSatisfy(Self.digest),
              (offset ?? 0) >= 0, period != .day,
              range == nil || range?.selection != nil, source == nil || source?.selection != nil else { return false }
        if let since, UInt64(since).map({ String($0) }) != since { return false }
        if let day, let last, last < day || last - day > 732 * 86_400_000 { return false }
        if let days, HistoryRetention(rawValue: days) == nil { return false }
        if speedMode != nil, method != .historyTasks, method != .historyExport { return false }
        if let slot {
            switch slot {
            case .page: guard method == .historyLeave else { return false }
            case .hour: guard method == .historyTasks || method == .historyExport else { return false }
            }
        }
        if let path {
            guard method == .historyExport, path.utf16.count <= 32 * 1024,
                  path.rangeOfCharacter(from: .controlCharacters) == nil,
                  path.range(of: #"^(?:[A-Za-z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+[\\/])"#, options: .regularExpression) != nil,
                  !path.hasSuffix("/"), !path.hasSuffix("\\") else { return false }
        }
        switch method {
        case .historyStats: return period != nil && metric != nil && grouping != nil && axis != nil
        case .historyTasks: return range != nil && sort != nil && offset != nil
        case .historyTask: return id != nil && day != nil && offset != nil && reuse != nil
        case .historyRetention: return days != nil
        case .historyImport: return action != nil
        case .historyExport:
            guard let interval, interval.end >= interval.start, interval.end - interval.start <= 732 * 86_400_000 else { return false }
            return path != nil
        case .historyLeave: return slot != nil
        default: return true
        }
    }

    func stats(now: Date, hidden: Bool) throws -> HistoryQuery {
        guard let period, let metric, let grouping, let axis else { throw EngineHistoryFailure.invalidCommand }
        var query = HistoryQuery(period, anchor: anchor.map(historyDate) ?? now, provider: provider, project: hidden ? nil : project)
        query.host = hidden ? nil : host
        query.hideProjectNames = hidden
        query.metric = metric
        query.grouping = grouping
        query.axis = axis
        return query
    }

    func filter(hidden: Bool, names: HistoryMachineNames, titles: [String: String]) -> HistoryTaskQuery {
        var query = HistoryTaskQuery()
        query.hideProjectNames = hidden
        query.range = range?.selection ?? .sevenDays
        query.sort = sort ?? .newest
        query.provider = provider
        query.model = model
        query.speedMode = speedMode
        query.result = result
        query.source = source?.selection
        if case .hour(let hour) = slot { query.slot = hour }
        query.text = text ?? ""
        query.localName = L10n.text("windows.history.onDevice")
        if hidden {
            if case .machine = query.source { query.source = nil }
        } else {
            query.project = project
            query.host = host
            query.names = names
            let term = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !term.isEmpty {
                query.titleMatches = Set(titles.compactMap { $0.value.localizedCaseInsensitiveContains(term) ? $0.key : nil })
            }
        }
        return query
    }
}

func historyDate(_ ms: Int) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
func historyMilliseconds(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded()) }
