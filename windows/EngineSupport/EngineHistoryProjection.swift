import Foundation
import PacerCore

struct EngineHistoryFormats: Encodable {
    let language = L10n.language.rawValue
    let locale, decimal, group: String
    let patterns: [String: String]

    init(locale: Locale = L10n.locale) {
        self.locale = locale.identifier
        decimal = locale.decimalSeparator ?? "."
        group = locale.groupingSeparator ?? ","
        let templates = ["Md", "MMMd", "MMMdE", "yMMMM", "MMMM", "MMM", "E", "y"]
        patterns = Dictionary(uniqueKeysWithValues: templates.map {
            ($0, DateFormatter.dateFormat(fromTemplate: $0, options: 0, locale: locale) ?? $0)
        })
    }
}

struct EngineHistoryPlace: Encodable {
    let kind, name: String

    init(_ place: TaskPlace) {
        kind = switch place.kind {
        case .server: "server"
        case .cloud: "cloud"
        case .application: "application"
        case .collaboration: "collaboration"
        case .project: "project"
        }
        name = place.name
    }

    static func list(_ row: HistoryTaskRow, _ names: HistoryMachineNames, hidden: Bool) -> [Self] {
        row.places(names, title: "", hidesProject: hidden)
            .filter { !hidden || $0.kind == .collaboration }.map(Self.init)
    }
}

private struct Names: Encodable {
    struct Machine: Encodable {
        let transport, name: String
    }
    struct Group: Encodable {
        let id, name: String
    }
    var machines: [String: Machine] = [:]
    var providers: [String: String] = [:]
    /// The quotas of a service that has several, in their order.
    var quotaGroups: [String: [Group]] = [:]
    /// Services whose models come from several vendors.
    var mixedVendors: [String] = []
    var models: [String: String] = [:]

    init(_ providers: [AgentProvider], _ transports: [String: HistoryTransport] = [:], _ names: HistoryMachineNames = .init()) {
        for provider in providers { add(provider) }
        for (id, transport) in transports where transport != .local {
            machines[id] = Machine(transport: transport == .wsl ? "wsl" : "ssh", name: names.name(id, transport: transport))
        }
    }

    mutating func add(_ provider: AgentProvider, _ model: String? = nil) {
        if providers.updateValue(provider.displayName, forKey: provider.rawValue) == nil {
            if let groups = provider.quotaGroups { quotaGroups[provider.rawValue] = groups.ids.map { Group(id: $0, name: groups.name($0)) } }
            if provider.mixesVendors { mixedVendors.append(provider.rawValue) }
        }
        if let model, !model.isEmpty {
            let key = provider.rawValue + "/" + model
            if models[key] == nil { models[key] = ModelDisplay.name(model, provider: provider) }
        }
    }

    mutating func add(_ overview: HistoryOverview) {
        for choice in overview.modelOrder { add(choice.provider, choice.model) }
        for model in overview.models { add(model.provider, model.model) }
        for metric in overview.metrics {
            for series in metric.groups.values.joined() {
                if let provider = series.group.provider { add(provider, series.group.model) }
            }
        }
        for item in overview.services { add(item.provider) }
        for item in overview.quota { add(item.provider) }
        for item in overview.savings { add(item.provider) }
        for item in overview.spending { add(item.provider) }
        for item in overview.cache?.extra ?? [] { add(item.provider) }
        for item in overview.insights {
            if let provider = item.provider { add(provider, item.model) }
        }
        for project in overview.projects {
            for service in project.services { add(service.provider) }
        }
    }

    func encoding<T: Encodable>(_ value: T) throws -> Data {
        try JSONEncoder().encode(Named(names: self, value: value))
    }

    private struct Named<T: Encodable>: Encodable {
        let names: Names
        let value: T
        func encode(to encoder: any Encoder) throws {
            try value.encode(to: encoder)
            try names.encode(to: encoder)
        }
    }
}

struct EngineHistoryList: Sendable {
    var titles: [String: String] = [:]
    var originals: [HistorySegment] = []
    var remote: [HistoryTaskRow] = []
    var revision: String?
    var dropped: String?
}

struct EngineHistoryDetail: Sendable {
    struct Key: Equatable, Sendable {
        let id: String
        let day, last: Int
        let range: HistoryTaskRange
        let provider: AgentProvider?
        let project, host: String?
    }
    let key: Key
    let analytics: HistoryAnalytics
    let revision: String
    let row: HistoryTaskRow?
    let machines: HistoryMachineNames
    var text = HistoryLiveDetail()
    var lookedUp: Date?
    var needsCommands = false
    /// The running tasks it was looked for among, and the one it is.
    var candidates: [HistoryLiveCandidate] = []
    var activity: String?
}

struct EngineHistoryProjection: Sendable {
    let history: EngineHistory
    let island: EngineHistoryIsland?
    let request: EngineHistoryRequest
    let now: Date
    let hidden: Bool

    private var recorder: HistoryRecorder { history.recorder }

    private func machineNames() async -> HistoryMachineNames {
        if hidden { return .init() }
        return await HistoryMachineNames(recorder.remoteDisplayNames())
    }

    func stats() async throws -> Data {
        struct Stats: Encodable { let overview: HistoryOverview }
        let query = try request.stats(now: now, hidden: hidden)
        let overview = try await recorder.overview(query, now: now)
        try Task.checkCancellation()
        var names = Names(overview.providers, hidden ? [:] : overview.machines, await machineNames())
        names.add(overview)
        return try names.encoding(Stats(overview: overview))
    }

    func quota() async throws -> Data {
        struct Quota: Encodable { let allowances: [HistoryAllowance]; let now: Int }
        let data = try await recorder.analytics(HistoryQuery(.day, anchor: now), now: now, shared: false)
        try Task.checkCancellation()
        let allowances = data.recentQuota()
        var names = Names(allowances.map(\.provider))
        for item in allowances {
            for model in item.models { names.add(item.provider, model.model) }
        }
        return try names.encoding(Quota(allowances: allowances, now: historyMilliseconds(now)))
    }

    private struct Unchanged: Encodable {
        let revision: String
        let unchanged = true
    }

    private func revision(from start: Date) async -> String {
        let interval = DateInterval(start: min(now, start), end: now.addingTimeInterval(1))
        return String(await recorder.revision(in: interval))
    }

    func tasks(_ list: inout EngineHistoryList) async throws -> Data {
        struct Row: Encodable {
            let task: HistoryTaskRow
            let places: [EngineHistoryPlace]
            let title: String?
        }
        struct ListPage: Encodable {
            let revision: String
            let now: Int
            let interval: EngineHistoryRequest.Interval
            let offset, total, count, pages: Int
            let usage: HistoryUsage
            let rows, running: [Row]
            let providersInRange: [AgentProvider]
            let folders: [HistoryFolder]
            let modelsInRange: [HistoryModelChoice]
            let sourceDropped: Bool?
        }
        let current = await revision(from: now.addingTimeInterval(-2 * 86_400))
        if list.revision == current, request.since == current { return try JSONEncoder().encode(Unchanged(revision: current)) }
        let machines = await machineNames()
        var query = request.filter(hidden: hidden, names: machines, titles: list.titles)
        let offset = request.offset ?? 0
        try Task.checkCancellation()
        var page = try await recorder.taskIndex(query, now: now, offset: offset)
        list.dropped = nil
        if case .machine(let host) = query.source, page.machines[host] == nil {
            list.dropped = host
            query.source = nil
            try Task.checkCancellation()
            page = try await recorder.taskIndex(query, now: now, offset: offset)
        }
        try Task.checkCancellation()
        let shown = page.rows + page.running
        let direct = Set(shown.filter { $0.origin == .direct }.map(\.id))
        list.originals = page.originals.filter { direct.contains($0.session) && list.titles[$0.session] == nil }
        list.remote = hidden ? [] : shown.filter { !$0.isLocal && $0.origin == .direct && list.titles[$0.id] == nil }
        list.revision = current
        var names = Names(page.providers, hidden ? [:] : page.machines, machines)
        for choice in page.models { names.add(choice.provider, choice.model) }
        for row in shown { names.add(row.provider, row.model) }
        func row(_ task: HistoryTaskRow) -> Row {
            Row(task: task, places: EngineHistoryPlace.list(task, machines, hidden: hidden),
                title: hidden || task.origin != .direct ? nil : list.titles[task.id])
        }
        let interval = EngineHistoryRequest.Interval(start: historyMilliseconds(page.interval.start), end: historyMilliseconds(page.interval.end))
        return try names.encoding(ListPage(revision: current, now: historyMilliseconds(page.now), interval: interval,
            offset: page.offset, total: page.total, count: page.count, pages: page.pages, usage: page.usage,
            rows: page.rows.map(row), running: page.running.map(row), providersInRange: page.providers,
            folders: page.folders, modelsInRange: page.models, sourceDropped: list.dropped == nil ? nil : true))
    }

    // Core's originals are local. Remote titles need only one recorded segment per thread.
    static func remoteOriginals(_ rows: [HistoryTaskRow], recorder: HistoryRecorder) async throws -> [HistorySegment] {
        var found: [String: HistorySegment] = [:]
        let wanted = Set(rows.map(\.id))
        for start in Set(rows.map(\.day)).sorted(by: >) {
            try Task.checkCancellation()
            guard found.count < wanted.count else { break }
            guard let interval = Calendar.current.dateInterval(of: .day, for: historyDate(start)) else { continue }
            for day in await recorder.records(in: interval) {
                for segment in day.segments.values where segment.host != nil && wanted.contains(segment.session) {
                    found[segment.session] = segment
                }
            }
        }
        return Array(found.values)
    }

    func titles(_ list: inout EngineHistoryList) async throws -> Data {
        struct Titles: Encodable { let titles: [String: String] }
        var found: [String: String] = [:]
        if !hidden {
            let remote = try await Self.remoteOriginals(list.remote, recorder: recorder)
            found = await history.lookup().titles(for: list.originals + remote, hideProjectNames: false)
            try Task.checkCancellation()
            list.titles.merge(found) { _, new in new }
            list.originals.removeAll { found[$0.session] != nil }
            list.remote.removeAll { found[$0.id] != nil }
        }
        return try JSONEncoder().encode(Titles(titles: found))
    }

    func task(_ cached: inout EngineHistoryDetail?, titles: [String: String]) async throws -> Data {
        struct Detail: Encodable {
            let revision: String
            let page: HistoryTaskPage?
            let places: [EngineHistoryPlace]
            let title: String?
            let running: Bool
            let activity: String?
        }
        guard let id = request.id, let day = request.day else { throw EngineHistoryFailure.invalidCommand }
        let filter = request.filter(hidden: hidden, names: .init(), titles: [:])
        let key = EngineHistoryDetail.Key(id: id, day: day, last: request.last ?? day, range: filter.range, provider: filter.provider,
                                          project: filter.project, host: filter.host)
        let prior = cached.flatMap { $0.key == key ? $0 : nil }
        let data: HistoryAnalytics
        var current: String
        if request.reuse == true, let prior {
            data = prior.analytics
            current = prior.revision
        } else {
            let start = prior?.row.map { historyDate($0.start) } ?? Calendar.current.startOfDay(for: historyDate(day))
            current = await revision(from: start)
            if prior?.revision == current, request.since == current { return try JSONEncoder().encode(Unchanged(revision: current)) }
            try Task.checkCancellation()
            data = try await recorder.taskAnalytics(id, query: filter.dayQuery(day, through: request.last), now: now,
                                                    previous: prior?.analytics)
        }
        try Task.checkCancellation()
        let page = data.taskPage(id, agent: request.agent, requestOffset: request.offset ?? 0)
        let row = page?.task
        // A local day can span two UTC shards. Never acknowledge a write during the read.
        if prior == nil, let row {
            let start = Calendar.current.startOfDay(for: historyDate(day))
            if historyMilliseconds(start) / 86_400_000 != row.start / 86_400_000 {
                let narrower = await revision(from: historyDate(row.start))
                if await revision(from: start) == current { current = narrower }
            }
        }
        let machines: HistoryMachineNames
        if request.reuse == true, let prior { machines = prior.machines }
        else { machines = await machineNames() }
        var next = EngineHistoryDetail(key: key, analytics: data, revision: current, row: row, machines: machines)
        if !hidden, let row {
            next.text = prior?.text ?? .init(title: row.origin == .direct ? titles[id] : nil)
            next.lookedUp = prior?.lookedUp
            next.needsCommands = page?.focus == nil && page?.lanes.contains { $0.open == true && next.text.commands[$0.id] == nil } == true
        }
        if page?.live != nil, let island {
            if row?.origin == .delegated {
                // History knows the root, but the run's line gets its readings from the reviewer.
                next.candidates = island.presentation.groups.flatMap(\.delegations).compactMap { run in
                    guard run.isCodexReviewRun, let root = run.codexDelegation?.rootThread else { return HistoryLiveCandidate(run) }
                    return .init(provider: run.provider, thread: root, id: run.id, remote: run.sourceHostID != nil)
                }
            } else {
                next.candidates = island.activities.compactMap(HistoryLiveCandidate.init)
            }
            if let prior, prior.activity != nil, prior.candidates == next.candidates { next.activity = prior.activity }
            else { next.activity = await history.lookup().liveTaskIDs(next.candidates)[id] }
            try Task.checkCancellation()
        }
        cached = next
        var names = Names(data.providers, hidden ? [:] : data.machines, machines)
        if let page {
            names.add(page.task.provider, page.task.model)
            for agent in page.agents { names.add(page.task.provider, agent.model) }
            for item in page.requests { names.add(page.task.provider, item.model) }
        }
        let places = row.map { EngineHistoryPlace.list($0, machines, hidden: hidden) } ?? []
        return try names.encoding(Detail(revision: current, page: page, places: places, title: next.text.title, running: page?.live != nil,
                                         activity: next.activity.map { EngineHistoryIdentifier(island, hidden: hidden)($0) }))
    }

    func taskText(_ cached: inout EngineHistoryDetail?) async throws -> Data {
        struct Agent: Encodable { let title, type: String? }
        struct Text: Encodable {
            let title: String?
            let commands: [String: String]
            let agents: [String: Agent]
        }
        var text = HistoryLiveDetail()
        if !hidden, var task = cached, let row = task.row {
            if task.lookedUp == nil || request.refreshNames == true ||
                (task.needsCommands && now.timeIntervalSince(task.lookedUp ?? .distantPast) >= 10) {
                let segments = task.analytics.taskSegments(row.id)
                var records = segments.filter { $0.session == row.id } + segments.filter { $0.session != row.id }
                if !row.isLocal { records = try await Self.remoteOriginals([row], recorder: recorder) }
                let found = await history.lookup().detail(for: records, hideProjectNames: false)
                try Task.checkCancellation()
                task.text = found
                task.lookedUp = now
                cached = task
            }
            text = task.text
        }
        return try JSONEncoder().encode(Text(title: text.title, commands: text.commands,
                                             agents: text.agents.mapValues { Agent(title: $0.title, type: $0.type) }))
    }

    func export(_ list: EngineHistoryList) async throws {
        guard let path = request.path, let interval = request.interval else { throw EngineHistoryFailure.invalidCommand }
        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard WindowsFileSystem().metadata(url.deletingLastPathComponent(), followingSymbolicLinks: true)?.isDirectory == true
        else { throw EngineHistoryFailure.invalidCommand }
        let range = DateInterval(start: historyDate(interval.start), end: historyDate(interval.end))
        var query = request.filter(hidden: hidden, names: await machineNames(), titles: list.titles)
        if case .machine(let host) = query.source, list.dropped == host { query.source = nil }
        let data = try await recorder.taskCSV(query, interval: range)
        try Task.checkCancellation()
        let temporary = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString + ".tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        try Task.checkCancellation()
        guard WindowsFiles.replace(temporary, with: url) else { throw EngineHistoryFailure.historyExportFailed }
    }
}
