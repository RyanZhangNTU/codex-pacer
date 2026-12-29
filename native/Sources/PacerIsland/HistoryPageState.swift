import AppKit
import PacerCore
import SwiftUI
import UniformTypeIdentifiers

struct HistoryRoute: Sendable {
    var query: HistoryQuery
    var isQuota = false
    var task: String?
    /// The subagent whose work the task page shows; nil for the main conversation.
    var agent: String?
    var requestOffset = 0
    var previous: HistoryAnalytics?
}

struct HistoryDisplay: Sendable {
    var period: HistoryPeriodPage?
    /// Stats, from each day's rollup.
    var overview: HistoryOverview?
    var quota: [HistoryAllowance] = []
    var task: HistoryTaskPage?
    var providers: [AgentProvider]
    var folders: [HistoryFolder]
    var machines: [String: HistoryTransport]
    var originals: [HistorySegment] = []
    var daySnapshot: HistoryAnalytics?
    var summary: HistorySummary? { period?.summary }

    init(_ data: HistoryAnalytics, route: HistoryRoute) {
        providers = data.providers
        folders = data.folders
        machines = data.machines
        if let id = route.task {
            daySnapshot = data
            task = data.taskPage(id, agent: route.agent, requestOffset: route.requestOffset)
            // The main conversation first, then its subagents for their names.
            let segments = data.taskSegments(id)
            originals = segments.filter { $0.session == id } + segments.filter { $0.session != id }
        } else if route.isQuota {
            quota = data.recentQuota()
        } else {
            period = data.periodPage()
        }
    }

    init(overview: HistoryOverview) {
        self.overview = overview
        providers = overview.providers
        folders = overview.folders
        machines = overview.machines
    }
}

/// A task that another page opens directly.
struct HistoryTaskLink: Hashable {
    let id: String
    let day, last: Int
    init(id: String, day: Int, last: Int) { self.id = id; self.day = day; self.last = last }
    init(_ page: OverviewEnding.Page) { self.init(id: page.id, day: page.day, last: page.last) }
    /// A running task from its first record that Overview read until now.
    init(_ row: HistoryTaskRow, now: Date, calendar: Calendar = .current) {
        self.init(id: row.id, day: HistoryLiveCard.ms(calendar.startOfDay(for: HistoryFormat.date(row.start))),
                  last: max(row.last, HistoryLiveCard.ms(now)))
    }
}

/// No live text is part of the projection, back stack or export.
struct HistoryText: Sendable {
    var titles: [String: String] = [:]
    var commands: [String: String] = [:]
    var agents: [String: HistoryAgentName] = [:]
}

struct HistorySourceActions: Sendable {
    var load: @Sendable (HistoryRoute) async throws -> HistoryDisplay
    var lookup: @Sendable ([HistorySegment], String?) async -> HistoryText
    var retention: @Sendable (HistoryRetention?) async throws -> HistoryStatus
    var clear: @Sendable () async throws -> Void
    /// One page of the sorted task list, from this offset.
    var tasks: @Sendable (HistoryTaskQuery, Int) async throws -> HistoryTaskIndex
    var export: @Sendable (HistoryTaskQuery, DateInterval) async throws -> Data

    var names: @Sendable () async -> HistoryMachineNames = { .init() }
    var importer: (HistoryRecorder, HistoryImportSources)?
    var releaseCache: (@Sendable () -> Void)?
    /// Changes after any write to the interval's days, so a live page reads
    /// again only then. Without a store every check reads again.
    var revision: @Sendable (DateInterval) async -> UInt64 = { _ in UInt64(Date().timeIntervalSince1970 * 1000) }
    /// The History ids of tasks running on this Mac, mapped to their island rows.
    var liveIDs: @Sendable ([HistoryLiveCandidate]) async -> [String: String] = { _ in [:] }
    /// The clock live readings count from.
    var now: @Sendable () -> Date = { Date() }
    /// Overview's reads: the tasks that run now and the threads they gave to
    /// Codex, with what a point of each weekly quota is worth, and today without
    /// project names if they are hidden.
    var liveTasks: @Sendable (Set<String>, [String: Range<Int>], [HistoryQuotaMeter: HistoryQuotaPoint]) async throws -> HistoryLiveTasks = { _, _, _ in .init() }
    var today: @Sendable (Bool) async throws -> HistoryToday? = { _ in nil }
    /// What these open calls of a running task run, and these subagents' names.
    var running: @Sendable (String, [HistorySegment], Set<String>, Set<String>) async -> HistoryLiveDetail = { _, _, _, _ in .init() }

    static func local(_ recorder: HistoryRecorder, lookup: HistoryDetailLookup?, sources: HistoryImportSources? = nil,
                      now: @escaping @Sendable () -> Date = { Date() }) -> Self {
        var actions = Self(load: { route in
            let clock = now()
            if route.task == nil && !route.isQuota {
                let overview = try await recorder.overview(route.query, now: clock)
                try Task.checkCancellation()
                return HistoryDisplay(overview: overview)
            }
            let data: HistoryAnalytics
            if let id = route.task {
                data = try await recorder.taskAnalytics(id, query: route.query, now: clock, previous: route.previous)
            } else {
                data = try await recorder.analytics(.init(.day, anchor: clock), now: clock)
            }
            try Task.checkCancellation()
            return HistoryDisplay(data, route: route)
        }, lookup: { records, id in
            guard let lookup else { return HistoryText() }
            if let id {
                let detail = await lookup.detail(for: records, hideProjectNames: false)
                return HistoryText(titles: detail.title.map { [id: $0] } ?? [:], commands: detail.commands, agents: detail.agents)
            }
            return HistoryText(titles: await lookup.titles(for: records, hideProjectNames: false))
        }, retention: { choice in
            if let choice { try await recorder.setRetention(choice) }
            return await recorder.status()
        }, clear: {
            try await recorder.clear()
        }, tasks: { query, offset in
            try await recorder.taskIndex(query, now: now(), offset: offset)
        }, export: { query, interval in
            try await recorder.taskCSV(query, interval: interval)
        }, names: {
            await HistoryMachineNames(recorder.remoteDisplayNames())
        }, importer: sources.map { (recorder, $0) }, releaseCache: { recorder.releaseHistoryCache() })
        actions.revision = { await recorder.revision(in: $0) }
        actions.now = now
        actions.liveIDs = { await lookup?.liveTaskIDs($0) ?? [:] }
        actions.liveTasks = { try await recorder.liveTasks($0, runs: $1, points: $2, now: now()) }
        actions.today = { try await recorder.today(now: now(), hideProjectNames: $0) }
        actions.running = { id, segments, calls, agents in
            await lookup?.running(id, segments: segments, calls: calls, agents: agents, hideProjectNames: false) ?? .init()
        }
        return actions
    }
}

/// Only the import controls need to redraw as the byte count changes.
@MainActor
final class HistoryImportStatus: ObservableObject {
    @Published var row: HistoryImportRow?
}

@MainActor
final class HistoryPageState: ObservableObject {
    let pane: SettingsPane
    @Published private(set) var route: HistoryRoute
    @Published private(set) var taskQuery: HistoryTaskQuery
    /// The shown page of the task list; kept while the next one loads.
    @Published private(set) var list: HistoryTaskIndex?
    @Published private(set) var listTitles: [String: String] = [:]
    var rows: [HistoryTaskRow] { list?.rows ?? [] }
    private(set) var interval: DateInterval?
    private(set) var referenceDate: Date?
    private(set) var providers = [AgentProvider]()
    private(set) var folders = [HistoryFolder]()
    private(set) var models = [HistoryModelChoice]()
    @Published private(set) var choices = HistoryChoices()
    var openTasks: ((HistoryTaskQuery) -> Void)?
    /// Back from a task that another page opened leads to that page.
    var returns: (() -> Void)?

    init(pane: SettingsPane = .stats, tasks: HistoryTaskQuery = .init(), provider: AgentProvider? = nil, task: HistoryTaskLink? = nil) {
        self.pane = pane
        taskQuery = tasks
        route = HistoryRoute(query: .init(pane == .quota ? .day : .week, anchor: Date()), isQuota: pane == .quota)
        if pane == .tasks, let task { route = HistoryRoute(query: tasks.dayQuery(task.day, through: task.last), task: task.id) }
        quotaProvider = provider
    }

    @Published private(set) var page: HistoryDisplay?
    @Published private(set) var live = HistoryText()
    @Published private(set) var recording: HistoryStatus?
    var retention: HistoryRetention { recording?.retention ?? .year }
    @Published private(set) var busy = false
    @Published private(set) var failure: String?
    @Published var confirmsClear = false
    @Published var quotaProvider: AgentProvider?
    /// Which of the service's quotas the page shows, for one with several.
    @Published var quotaGroup: String?
    @Published var resetDetails = false
    let importStatus = HistoryImportStatus()
    var importRow: HistoryImportRow? {
        get { importStatus.row }
        set { importStatus.row = newValue }
    }
    private var observingImport: Task<Void, Never>?
    private var sizing: Task<Void, Never>?
    private var importHomes: [AgentProvider: [URL]]?

    private func connectImport() {
        guard let (recorder, sources) = actions?.importer, importHomes != sources.homes else { return }
        importHomes = sources.homes
        observingImport?.cancel()
        let stream = recorder.importEvents()
        observingImport = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                sizing?.cancel()
                switch event {
                case .progress(let p): importRow = .running(p.bytes, p.total)
                case .finished(let result):
                    if result.stopped { refreshEstimate() }
                    else { importRow = .done(result) }
                    reload()
                case .failed: failure = "writeFailed"; refreshEstimate()
                }
            }
        }
        refreshEstimate()
    }

    private func refreshEstimate() {
        guard let (recorder, sources) = actions?.importer else { return }
        sizing?.cancel()
        sizing = Task { [weak self] in
            do {
                let estimate = try await recorder.estimateImport(sources)
                guard !Task.isCancelled else { return }
                if self?.pane == .tasks, estimate.started { self?.importRow = nil }
                else { self?.importRow = HistoryImportRow(estimate) }
            } catch { if !Task.isCancelled { self?.failure = "readFailed" } }
        }
    }

    func importAction() {
        guard let (recorder, sources) = actions?.importer, let importRow else { return }
        switch importRow {
        case .running: recorder.stopImport()
        case .idle, .stopped:
            Task { _ = try? await recorder.startImport(sources) }
        case .done: break
        }
    }
    private var actions: HistorySourceActions?
    private var generation = 0
    private(set) var work: Task<Void, Never>?
    private var saving: Task<Void, Never>?

    // A running task's page and the list's running tasks read again after
    // each new record while the window is on screen.
    /// History task ids of tasks running on this Mac, mapped to their island rows.
    @Published private(set) var liveIDs: [String: String] = [:]
    private var liveLoop: Task<Void, Never>?
    private(set) var liveWork: Task<Void, Never>?
    private var liveVisible = true
    private var liveTicket = 0
    private var liveLookupAt = Date.distantPast
    static var livePeriod: Duration = .seconds(2)

    private var watchesLive: Bool {
        guard liveVisible, actions != nil else { return false }
        if route.task != nil { return page?.task?.live != nil }
        return pane == .tasks && list?.running.isEmpty == false
    }
    /// Days whose writes can change what the page shows now.
    private var liveInterval: DateInterval {
        let now = now()
        let start = route.task != nil ? page?.task.map { HistoryFormat.date($0.task.start) } : nil
        return DateInterval(start: min(now, start ?? now.addingTimeInterval(-2 * 86_400)), end: now.addingTimeInterval(1))
    }

    /// The window that shows the page went on or off screen.
    func setLiveVisible(_ visible: Bool) {
        guard liveVisible != visible else { return }
        liveVisible = visible
        if visible {
            // Catch up on what happened while hidden.
            if watchesLive { refreshLive() }
            watchLive()
        } else { stopLive() }
    }

    /// The source's clock, for running times on live pages.
    func now() -> Date { actions?.now() ?? Date() }

    func matchLive(_ candidates: [HistoryLiveCandidate]) async {
        guard let actions else { return }
        let ids = await actions.liveIDs(candidates)
        if ids != liveIDs { liveIDs = ids }
    }

    private func watchLive() {
        guard liveLoop == nil, watchesLive, let actions else { return }
        liveLoop = Task { [weak self] in
            var known: UInt64?
            while !Task.isCancelled {
                guard let self, self.watchesLive else { self?.liveLoop = nil; return }
                let revision = await actions.revision(self.liveInterval)
                guard !Task.isCancelled else { return }
                // A write seen while a read is under way waits for the next
                // tick, so the write that ends a task is never skipped.
                if known == nil || known == revision || self.refreshLive() { known = revision }
                let period = self.route.task != nil ? Self.livePeriod : Self.livePeriod * 2
                try? await Task.sleep(for: period)
            }
        }
    }
    private func stopLive() {
        liveLoop?.cancel(); liveLoop = nil
        liveWork?.cancel(); liveWork = nil
    }

    private func finishLive(_ ticket: Int) { if liveTicket == ticket { liveWork = nil } }

    /// The window is in front again. The shown page of the list or task stays,
    /// with its titles and commands, until the new reading replaces it.
    func refresh() {
        let shown = route.task != nil ? page?.task != nil : pane == .tasks && list != nil
        guard shown, failure == nil else { reload(); return }
        refreshLive(names: true)
        watchLive()
    }

    /// Reads the shown page again without clearing it or its titles, unless
    /// a read is already under way. `names`: look up a task's texts again too.
    @discardableResult private func refreshLive(names: Bool = false) -> Bool {
        guard liveWork == nil, let actions else { return false }
        if route.task == nil {
            guard let list else { return false }
            loadTasks(offset: list.offset, quietly: true)
            return true
        }
        let ticket = generation
        var request = route
        request.previous = page?.daySnapshot
        liveTicket &+= 1
        let mine = liveTicket
        liveWork = Task { [weak self, route = request] in
            defer { self?.finishLive(mine) }
            let worker = Task.detached(priority: .utility) { try await actions.load(route) }
            guard var result = try? await withTaskCancellationHandler(operation: { try await worker.value },
                                                                       onCancel: { worker.cancel() }),
                  let self, !Task.isCancelled, self.generation == ticket, result.task != nil else { return }
            let records = result.originals
            result.originals = []
            self.page = result
            // Read commands again for calls that started since, at most every 10 seconds.
            // Commands come from the main conversation's transcript only.
            let unnamed = result.task?.focus == nil && result.task?.lanes.contains { $0.open == true && self.live.commands[$0.id] == nil } == true
            guard !route.query.hideProjectNames, !records.isEmpty,
                  names || unnamed && Date().timeIntervalSince(self.liveLookupAt) >= 10 else { return }
            self.liveLookupAt = Date()
            let text = await actions.lookup(records, route.task)
            guard !Task.isCancelled, self.generation == ticket else { return }
            self.live = text
        }
        return true
    }

    var query: HistoryQuery { route.query }
    var hasStore: Bool { actions != nil }

    func consumeResetRequest(_ model: IslandModel) {
        guard pane == .quota, model.takeResetExpiryRequest() else { return }
        quotaProvider = .codex
        resetDetails = true
    }

    func connect(_ source: HistorySourceActions?, hidden: Bool) {
        page = nil
        actions = source
        if pane == .tasks || pane == .general { connectImport() }
        resetList()
        taskQuery.hideProjectNames = hidden
        if hidden {
            route.query.project = nil
            route.query.host = nil
            taskQuery.project = nil
            taskQuery.host = nil
        }
        route.query.hideProjectNames = hidden
        reload()
    }
    func cancel() {
        generation &+= 1
        work?.cancel()
        work = nil
        liveWork?.cancel()
        liveWork = nil
        live = HistoryText()
    }
    func leave() {
        cancel()
        stopLive()
        liveIDs = [:]
        saving?.cancel()
        saving = nil
        busy = false
        page = nil
        resetList()
        observingImport?.cancel(); observingImport = nil
        sizing?.cancel(); sizing = nil
        importHomes = nil; importRow = nil
        actions?.releaseCache?()
        actions = nil
    }

    func reload(using day: HistoryAnalytics? = nil) {
        cancel()
        failure = nil
        if pane == .tasks && route.task == nil {
            loadTasks()
            return
        }
        let route = route, ticket = generation
        guard let actions else { page = nil; return }
        work = Task { [weak self] in
            do {
                if self?.pane == .general {
                    let keep = try await actions.retention(nil)
                    guard !Task.isCancelled, self?.generation == ticket else { return }
                    self?.recording = keep
                    return
                }
                let worker = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    if let day { return HistoryDisplay(day, route: route) }
                    return try await actions.load(route)
                }
                var result = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
                guard !Task.isCancelled, self?.generation == ticket else { return }
                if result.period != nil || result.overview != nil || (result.task != nil && self?.interval == nil) {
                    let names = route.query.hideProjectNames ? HistoryMachineNames() : await actions.names()
                    guard !Task.isCancelled, self?.generation == ticket else { return }
                    self?.choices = HistoryChoices(names: names, transports: result.machines, folders: result.folders)
                }
                let records = result.originals
                result.originals = []
                self?.page = result
                self?.watchLive()
                guard !route.query.hideProjectNames, !records.isEmpty else { return }
                let text = await actions.lookup(records, route.task)
                guard !Task.isCancelled, self?.generation == ticket else { return }
                self?.live = text
            } catch {
                guard !Task.isCancelled, self?.generation == ticket else { return }
                self?.failure = "readFailed"
            }
        }
    }
    func update(_ change: (inout HistoryQuery) -> Void) {
        let old = query
        change(&route.query)
        if old.provider != query.provider {
            route.query.project = nil
            route.query.host = nil
            if let provider = query.provider, HarnessRegistry.descriptor(for: provider)?.hasQuotaWindows != true && query.metric == .quota { route.query.metric = .time }
        }
        if old.provider != query.provider || old.project != query.project || old.host != query.host || old.period != query.period || old.anchor != query.anchor {
            page = nil
        } else if pane == .stats { return }
        reload()
    }
    func binding<T>(_ key: WritableKeyPath<HistoryQuery, T>) -> Binding<T> {
        Binding(get: { self.query[keyPath: key] }, set: { value in self.update { $0[keyPath: key] = value } })
    }
    func jump(_ ms: Int) {
        var q = query
        q.anchor = HistoryFormat.date(ms)
        route = HistoryRoute(query: q)
        page = nil
        reload()
    }
    /// Opens Tasks with the Stats filters plus the picked range, model or
    /// hour of the week. Each can be changed there.
    func openTasks(_ change: (inout HistoryTaskQuery) -> Void) {
        var selection = HistoryTaskQuery()
        selection.provider = query.provider
        selection.project = query.project
        selection.host = query.host
        change(&selection)
        openTasks?(selection)
    }

    private func resetList() {
        list = nil
        interval = nil
        referenceDate = nil
        providers = []
        folders = []
        models = []
        choices = HistoryChoices()
        taskQuery.names = .init()
        listTitles = [:]
        taskQuery.titleMatches = []
    }

    func filter(_ change: (inout HistoryTaskQuery) -> Void) {
        var selection = taskQuery
        change(&selection)
        if selection.model != taskQuery.model { selection.speedMode = nil }
        if selection.provider != taskQuery.provider {
            selection.project = nil
            selection.host = nil
            if let model = selection.model, let provider = selection.provider,
               !models.contains(HistoryModelChoice(provider: provider, model: model)) { selection.model = nil; selection.speedMode = nil }
            folders = []
        }
        let term = selection.text.trimmingCharacters(in: .whitespacesAndNewlines)
        selection.titleMatches = term.isEmpty ? [] : Set(listTitles.compactMap {
            $0.value.localizedCaseInsensitiveContains(term) ? $0.key : nil
        })
        taskQuery = selection
        reload()
    }

    func taskBinding<T>(_ key: WritableKeyPath<HistoryTaskQuery, T>) -> Binding<T> {
        Binding(get: { self.taskQuery[keyPath: key] }, set: { value in self.filter { $0[keyPath: key] = value } })
    }

    /// Shows the page that starts at this row.
    func page(_ offset: Int) {
        guard route.task == nil, list?.offset != offset else { return }
        cancel()
        failure = nil
        loadTasks(offset: offset)
    }

    /// A quiet read refreshes the shown page for running tasks: it keeps the
    /// page and its titles, and a failure leaves them as they were.
    private func loadTasks(offset: Int = 0, quietly: Bool = false) {
        guard let actions else { return }
        let ticket = generation, selection = taskQuery
        if quietly { liveTicket &+= 1 }
        let mine = liveTicket
        let job = Task { [weak self] in
            defer { if quietly { self?.finishLive(mine) } }
            do {
                if !quietly, offset == 0, !selection.text.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
                var request = selection
                if !request.hideProjectNames { request.names = await actions.names() }
                try Task.checkCancellation()
                let page = try await actions.tasks(request, offset)
                // Another page can have opened while a quiet read was under way.
                guard let self, !Task.isCancelled, generation == ticket, !quietly || list?.offset == offset else { return }
                if case .machine(let host) = request.source, page.machines[host] == nil {
                    filter { $0.source = nil }
                    return
                }
                interval = page.interval
                referenceDate = page.now
                taskQuery.names = request.names
                providers = page.providers
                folders = page.folders
                models = page.models
                choices = HistoryChoices(names: request.names, transports: page.machines, folders: page.folders)
                list = page
                watchLive()
                let unresolved = page.originals.filter { self.listTitles[$0.session] == nil }
                if !unresolved.isEmpty {
                    let text = await actions.lookup(unresolved, nil)
                    guard !Task.isCancelled, generation == ticket else { return }
                    listTitles.merge(text.titles) { _, new in new }
                }
            } catch {
                guard !quietly, !Task.isCancelled, self?.generation == ticket else { return }
                self?.failure = "readFailed"
            }
        }
        if quietly { liveWork = job } else { work = job }
    }

    func openTask(_ row: HistoryTaskRow) {
        // Newest lists each day of a task; the other sorts list the whole task.
        let last = taskQuery.sort == .newest ? nil : row.last
        route = HistoryRoute(query: taskQuery.dayQuery(row.day, through: last), task: row.id)
        page = nil
        reload()
    }

    func back() {
        if let returns { returns(); return }
        cancel()
        route.task = nil
        route.agent = nil
        route.requestOffset = 0
        page = nil
        failure = nil
        if list == nil { reload() }
        // A task may have ended while its page was open.
        else if watchesLive { refreshLive(); watchLive() }
    }

    func offset(_ value: Int) {
        route.requestOffset = value
        reload(using: page?.daySnapshot)
    }
    /// Shows one subagent's work on the task page, or the main conversation's.
    /// Names and commands already read stay while the page reads again.
    func focus(_ agent: String?) {
        guard route.agent != agent else { return }
        route.agent = agent
        route.requestOffset = 0
        let text = live
        reload(using: page?.daySnapshot)
        live = text
    }
    func setRetention(_ value: HistoryRetention) async {
        guard let actions, !busy else { return }
        busy = true
        defer { busy = false }
        do { recording = try await actions.retention(value); refreshEstimate(); reload() }
        catch { failure = "writeFailed" }
    }
    func clear() async {
        guard let actions, !busy else { return }
        busy = true
        defer { busy = false }
        cancel()
        page = nil
        resetList()
        do {
            try await actions.clear()
            importRow = nil
            refreshEstimate()
            let hidden = query.hideProjectNames
            taskQuery = HistoryTaskQuery()
            taskQuery.hideProjectNames = hidden
            route = HistoryRoute(query: .init(.week, anchor: Date()))
            route.query.hideProjectNames = hidden
            reload()
        } catch { failure = "writeFailed" }
    }
    func export(to sink: @escaping @Sendable (Data) throws -> Void) async {
        guard let actions, !busy, let interval else { return }
        busy = true
        defer { busy = false }
        let filter = taskQuery
        let job = Task.detached {
            let bytes = try await actions.export(filter, interval)
            try Task.checkCancellation()
            try sink(bytes)
        }
        do { try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() } }
        catch { if !Task.isCancelled { failure = "exportFailed" } }
    }
    func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Pacer-History.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        saving = Task { [weak self] in
            await self?.export { try $0.write(to: url, options: .atomic) }
        }
    }
}
