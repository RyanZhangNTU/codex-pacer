import AppKit
import PacerCore
import SwiftUI
import UniformTypeIdentifiers

struct HistoryRoute: Sendable {
    var query: HistoryQuery
    var isQuota = false
    var task: String?
    var requestOffset = 0
}

struct HistoryDisplay: Sendable {
    var period: HistoryPeriodPage?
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
            task = data.taskPage(id, requestOffset: route.requestOffset)
            originals = data.taskSegments(id).filter { $0.session == id }
        } else if route.isQuota {
            quota = data.recentQuota()
        } else {
            period = data.periodPage()
        }
    }
}

/// No live text is part of the projection, back stack or export.
struct HistoryText: Sendable {
    var titles: [String: String] = [:]
    var commands: [String: String] = [:]
}

struct HistorySourceActions: Sendable {
    var load: @Sendable (HistoryRoute) async throws -> HistoryDisplay
    var lookup: @Sendable ([HistorySegment], String?) async -> HistoryText
    var retention: @Sendable (HistoryRetention?) async throws -> HistoryRetention
    var clear: @Sendable () async throws -> Void
    var tasks: @Sendable (HistoryTaskQuery, HistoryTaskList.Cursor?) async throws -> HistoryTaskList
    var export: @Sendable (HistoryTaskQuery, DateInterval) async throws -> Data

    var names: @Sendable () async -> HistoryMachineNames = { .init() }
    var earlierChoices: (@Sendable (HistoryTaskQuery, HistoryTaskList) async throws -> HistoryTaskList)?
    var importer: (HistoryRecorder, HistoryImportSources)?
    var releaseCache: (@Sendable () -> Void)?

    static func local(_ recorder: HistoryRecorder, lookup: HistoryDetailLookup?, sources: HistoryImportSources? = nil,
                      now: @escaping @Sendable () -> Date = { Date() }) -> Self {
        Self(load: { route in
            let clock = now()
            let query = route.isQuota ? HistoryQuery(.day, anchor: clock) : route.query
            let data = try await recorder.analytics(query, now: clock)
            try Task.checkCancellation()
            return HistoryDisplay(data, route: route)
        }, lookup: { records, id in
            guard let lookup else { return HistoryText() }
            if let id {
                let detail = await lookup.detail(for: records, hideProjectNames: false)
                return HistoryText(titles: detail.title.map { [id: $0] } ?? [:], commands: detail.commands)
            }
            return HistoryText(titles: await lookup.titles(for: records, hideProjectNames: false))
        }, retention: { choice in
            if let choice { try await recorder.setRetention(choice) }
            return await recorder.status().retention
        }, clear: {
            try await recorder.clear()
        }, tasks: { query, cursor in
            try await recorder.taskList(query, now: now(), after: cursor)
        }, export: { query, interval in
            try await recorder.taskCSV(query, interval: interval)
        }, names: {
            await HistoryMachineNames(recorder.remoteDisplayNames())
        }, earlierChoices: { query, page in
            try await recorder.earlierTaskChoices(query, page: page)
        }, importer: sources.map { (recorder, $0) }, releaseCache: { recorder.releaseHistoryCache() })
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
    @Published private(set) var rows: [HistoryTaskRow] = []
    @Published private(set) var next: HistoryTaskList.Cursor?
    @Published private(set) var listTitles: [String: String] = [:]
    private(set) var interval: DateInterval?
    private(set) var referenceDate: Date?
    private(set) var providers = [AgentProvider]()
    private(set) var folders = [HistoryFolder]()
    @Published private(set) var choices = HistoryChoices()
    private var machines = [String: HistoryTransport]()
    private var loadingChoices: Task<Void, Never>?
    private var choicesStart: Date?
    var openTasks: ((HistoryTaskQuery) -> Void)?

    init(pane: SettingsPane = .stats, tasks: HistoryTaskQuery = .init(), provider: AgentProvider? = nil) {
        self.pane = pane
        taskQuery = tasks
        route = HistoryRoute(query: .init(pane == .quota ? .day : .week, anchor: Date()), isQuota: pane == .quota)
        quotaProvider = provider
    }

    @Published private(set) var page: HistoryDisplay?
    @Published private(set) var live = HistoryText()
    @Published private(set) var retention = HistoryRetention.year
    @Published private(set) var busy = false
    @Published private(set) var failure: String?
    @Published var confirmsClear = false
    @Published var quotaProvider: AgentProvider?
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
    private var pendingCursor: HistoryTaskList.Cursor?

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
        live = HistoryText()
    }
    func leave() {
        cancel()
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
                    self?.retention = keep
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
                if result.period != nil || (result.task != nil && self?.interval == nil) {
                    let names = route.query.hideProjectNames ? HistoryMachineNames() : await actions.names()
                    guard !Task.isCancelled, self?.generation == ticket else { return }
                    self?.choices = HistoryChoices(names: names, transports: result.machines, folders: result.folders)
                }
                let records = result.originals
                result.originals = []
                self?.page = result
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
        }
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
    func openDay(_ ms: Int) {
        var selection = HistoryTaskQuery()
        selection.range = .day(ms)
        selection.provider = query.provider
        selection.project = query.project
        selection.host = query.host
        openTasks?(selection)
    }

    private func resetList() {
        rows = []
        next = nil
        pendingCursor = nil
        interval = nil
        referenceDate = nil
        providers = []
        folders = []
        machines = [:]
        choices = HistoryChoices()
        choicesStart = nil
        loadingChoices?.cancel()
        loadingChoices = nil
        taskQuery.names = .init()
        listTitles = [:]
        taskQuery.titleMatches = []
    }

    func filter(_ change: (inout HistoryTaskQuery) -> Void) {
        var selection = taskQuery
        change(&selection)
        if selection.range != taskQuery.range { choicesStart = nil }
        if selection.provider != taskQuery.provider || selection.range != taskQuery.range {
            loadingChoices?.cancel()
            loadingChoices = nil
        }
        if selection.provider != taskQuery.provider {
            selection.project = nil
            selection.host = nil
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

    func more(_ cursor: HistoryTaskList.Cursor) {
        guard next == cursor, route.task == nil else { return }
        pendingCursor = cursor
        next = nil
        loadTasks(after: cursor)
    }

    private func mergeChoices(_ batch: HistoryTaskList) {
        providers = Set(providers + batch.providers).sorted(by: HarnessRegistry.orderedBefore)
        folders = Set(folders + batch.folders).sorted { ($0.name, $0.host ?? "") < ($1.name, $1.host ?? "") }
        machines.merge(batch.machines) { _, new in new }
        choices = HistoryChoices(names: taskQuery.names, transports: machines, folders: folders)
    }

    // An active window can roll into a new day without a range change.
    // Keep a single menu scan across searches and paging in the same span.
    private func prepareChoices(_ batch: HistoryTaskList, request: HistoryTaskQuery) {
        if choicesStart != batch.interval.start {
            choicesStart = batch.interval.start
            providers = []
            machines = [:]
            folders = folders.filter { $0.name == request.project && $0.host == request.host }
            loadingChoices?.cancel()
            loadingChoices = nil
        }
        guard batch.next != nil, loadingChoices == nil, let earlier = actions?.earlierChoices else { return }
        loadingChoices = Task(priority: .utility) { [weak self] in
            do {
                let older = try await earlier(request, batch)
                guard !Task.isCancelled else { return }
                self?.mergeChoices(older)
            } catch {
                if !Task.isCancelled { self?.loadingChoices = nil }
            }
        }
    }

    private func loadTasks(after cursor: HistoryTaskList.Cursor? = nil) {
        guard let actions else { return }
        let ticket = generation, selection = taskQuery
        if cursor == nil { interval = nil; next = nil; pendingCursor = nil; rows = [] }
        work = Task { [weak self] in
            do {
                if cursor == nil, !selection.text.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
                var request = selection
                if cursor == nil && !request.hideProjectNames { request.names = await actions.names() }
                try Task.checkCancellation()
                let batch = try await actions.tasks(request, cursor)
                guard let self, !Task.isCancelled, generation == ticket else { return }
                if cursor == nil {
                    interval = batch.interval
                    referenceDate = batch.now
                    taskQuery.names = request.names
                    prepareChoices(batch, request: request)
                }
                mergeChoices(batch)
                if case .machine(let host) = request.source, batch.next == nil, cursor == nil, machines[host] == nil {
                    filter { $0.source = nil }
                    return
                }
                rows += batch.rows
                pendingCursor = batch.next
                let unresolved = batch.originals.filter { self.listTitles[$0.session] == nil }
                if !unresolved.isEmpty {
                    let text = await actions.lookup(unresolved, nil)
                    guard !Task.isCancelled, generation == ticket else { return }
                    listTitles.merge(text.titles) { _, new in new }
                }
                next = batch.next
            } catch {
                guard !Task.isCancelled, self?.generation == ticket else { return }
                self?.failure = "readFailed"
            }
        }
    }

    func openTask(_ row: HistoryTaskRow) {
        route = HistoryRoute(query: taskQuery.dayQuery(row.day), task: row.id)
        page = nil
        reload()
    }

    func back() {
        cancel()
        route.task = nil
        route.requestOffset = 0
        page = nil
        failure = nil
        next = pendingCursor
        if interval == nil { reload() }
    }

    func offset(_ value: Int) {
        route.requestOffset = value
        reload(using: page?.daySnapshot)
    }
    func setRetention(_ value: HistoryRetention) async {
        guard let actions, !busy else { return }
        busy = true
        defer { busy = false }
        do { retention = try await actions.retention(value); refreshEstimate(); reload() }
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
