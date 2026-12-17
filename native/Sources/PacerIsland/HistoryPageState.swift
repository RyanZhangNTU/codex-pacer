import AppKit
import PacerCore
import SwiftUI
import UniformTypeIdentifiers

struct HistoryRoute: Sendable {
    var query: HistoryQuery
    var dayOffset = 0
    var task: String?
    var requestOffset = 0
}

struct HistoryDisplay: Sendable {
    var period: HistoryPeriodPage?
    var day: HistoryDayPage?
    var task: HistoryTaskPage?
    var providers: [AgentProvider]
    var folders: [HistoryFolder]
    var originals: [HistorySegment] = []
    var daySnapshot: HistoryAnalytics?
    var summary: HistorySummary? { period?.summary ?? day?.summary }

    init(_ data: HistoryAnalytics, route: HistoryRoute) {
        if route.query.period == .day { daySnapshot = data }
        providers = data.providers
        folders = data.folders
        if let id = route.task {
            task = data.taskPage(id, requestOffset: route.requestOffset)
            originals = data.taskSegments(id).filter { $0.session == id }
        } else if route.query.period == .day {
            day = data.dayPage(offset: route.dayOffset)
            originals = (day?.tasks ?? []).compactMap { row in
                data.taskSegments(row.id).first { $0.session == row.id }
            }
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
    var export: @Sendable (HistoryQuery, DateInterval) async throws -> Data

    var importer: (HistoryRecorder, HistoryImportSources)?
    var releaseCache: (@Sendable () -> Void)?

    static func local(_ recorder: HistoryRecorder, lookup: HistoryDetailLookup?, sources: HistoryImportSources? = nil) -> Self {
        Self(load: { route in
            let data = try await recorder.analytics(route.query, now: Date())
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
        }, export: { query, interval in
            try await recorder.csv(query, interval: interval)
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
    @Published private(set) var route = HistoryRoute(query: .init(.week, anchor: Date()))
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
                self?.importRow = HistoryImportRow(estimate)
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
    private var origin: HistoryRoute?
    private var actions: HistorySourceActions?
    private var generation = 0
    private(set) var work: Task<Void, Never>?
    private var saving: Task<Void, Never>?

    var query: HistoryQuery { route.query }
    var canGoBack: Bool { route.task != nil || origin != nil }
    var hasStore: Bool { actions != nil }

    func connect(_ source: HistorySourceActions?, hidden: Bool) {
        page = nil
        actions = source
        connectImport()
        if hidden {
            route.query.project = nil
            route.query.host = nil
            origin = nil
        }
        route.query.hideProjectNames = hidden
        origin?.query.hideProjectNames = hidden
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
        observingImport?.cancel(); observingImport = nil
        sizing?.cancel(); sizing = nil
        importHomes = nil; importRow = nil
        actions?.releaseCache?()
        actions = nil
    }

    func reload(using day: HistoryAnalytics? = nil) {
        cancel()
        failure = nil
        let route = route, ticket = generation
        guard let actions else { page = nil; return }
        work = Task { [weak self] in
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    if let day { return HistoryDisplay(day, route: route) }
                    return try await actions.load(route)
                }
                var result = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
                let keep = try await actions.retention(nil)
                guard !Task.isCancelled, self?.generation == ticket else { return }
                let records = result.originals
                result.originals = []
                self?.page = result
                self?.retention = keep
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
            quotaProvider = query.provider
            if let provider = query.provider, HarnessRegistry.descriptor(for: provider)?.hasQuotaWindows != true && query.metric == .quota { route.query.metric = .time }
        }
        if old.period != query.period || query.anchor != old.anchor { origin = nil }
        if old.provider != query.provider || old.project != query.project || old.period != query.period || old.anchor != query.anchor {
            page = nil
            route.dayOffset = 0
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
        guard query.period != .day else { return }
        origin = route
        route.query.period = .day
        jump(ms)
    }
    func openTask(_ id: String) {
        let snapshot = page?.daySnapshot
        route.task = id
        route.requestOffset = 0
        page = nil
        reload(using: snapshot)
    }
    func back() {
        let snapshot = route.task == nil ? nil : page?.daySnapshot
        if route.task != nil { route.task = nil; route.requestOffset = 0 }
        else if let origin { route = origin; self.origin = nil }
        page = nil
        reload(using: snapshot)
    }
    func offset(_ value: Int) {
        if route.task == nil { route.dayOffset = value }
        else { route.requestOffset = value }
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
        origin = nil
        do {
            try await actions.clear()
            importRow = nil
            refreshEstimate()
            let hidden = query.hideProjectNames
            route = HistoryRoute(query: .init(.week, anchor: Date()))
            route.query.hideProjectNames = hidden
            reload()
        } catch { failure = "writeFailed" }
    }
    func export(to sink: @escaping @Sendable (Data) throws -> Void) async {
        guard let actions, !busy, let summary = page?.summary else { return }
        busy = true
        defer { busy = false }
        let interval = DateInterval(start: HistoryFormat.date(summary.start), end: HistoryFormat.date(summary.through))
        let filter = query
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
