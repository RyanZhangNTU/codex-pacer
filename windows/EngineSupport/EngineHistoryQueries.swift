import Foundation
import PacerCore

// Owned by EngineRuntime. Workers take a value copy and commit only their slot.
final class EngineHistoryQueries {
    typealias Slot = EngineHistorySlot
    struct Cache: Sendable {
        var list = EngineHistoryList()
        var detail: EngineHistoryDetail?
        var overview = EngineHistoryOverview()
        var providers = Set<AgentProvider>()
        var estimateBytes: Int64 = 0
        var startImport: HistoryImportSources?
        var importing = false
        var progress: HistoryImportProgress?
    }
    struct Work {
        let id: String
        let owner: ApplicationWorkRegistry.Ticket
        let method: EngineHistoryMethod
        let task: Task<Void, Never>
    }

    var island: EngineHistoryIsland?
    var cache = Cache()
    var generation: [Slot: UInt64] = [:]
    var work: [UUID: Work] = [:]
    var active = Set<Slot>()
    var write: UUID?
    var lastOverview: Task<Void, Never>?
    var observer: Task<Void, Never>?
    var observation: UUID?
    var importJob: Task<Void, Never>?
    var progress: HistoryImportProgress?

    func commit(_ next: Cache, for slot: Slot) {
        switch slot {
        case .tasks: cache.list = next.list
        case .task: cache.detail = next.detail
        case .overview: cache.overview = next.overview
        case .records:
            cache.providers = next.providers
            cache.estimateBytes = next.estimateBytes
        case .stats, .quota: break
        }
    }

    func leave(_ slot: Slot, stopObserver: Bool = true) {
        active.remove(slot)
        commit(Cache(), for: slot)
        if slot == .records && stopObserver {
            observer?.cancel()
            observer = nil
            observation = nil
            progress = nil
        }
    }

    static func result(_ value: Data, id: String) throws -> Data {
        guard value.count <= EngineProtocol.maximumHistoryBytes else { throw EngineHistoryFailure.historyTooLarge }
        var bytes = Data(#"{"protocolVersion":\#(EngineProtocol.version),"type":"result","ok":true,"id":"#.utf8)
        bytes.append(try JSONEncoder().encode(id))
        bytes.append(contentsOf: #","value":"#.utf8)
        bytes.append(value)
        bytes.append(contentsOf: [125, 10])
        return bytes
    }

    struct Input: Sendable {
        let history: EngineHistory?
        let island: EngineHistoryIsland?
        let request: EngineHistoryRequest
        let method: EngineHistoryMethod
        let hidden: Bool
        let now: Date

        func run(_ cache: inout Cache) async throws -> Data {
            try Task.checkCancellation()
            let empty = Data("{}".utf8)
            if method == .historyFormats { return try JSONEncoder().encode(EngineHistoryFormats()) }
            if method == .historyOverview {
                if let history { try await cache.overview.read(history, island: island, hidden: hidden, now: now) }
                try Task.checkCancellation()
                let listing = EngineHistoryListing(island, overview: cache.overview, connected: history != nil, hidden: hidden, now: now)
                return try listing.encoded(now: now, matching: request.tag)
            }
            guard let history else { throw EngineHistoryFailure.historyUnavailable }
            let recorder = history.recorder
            let projection = EngineHistoryProjection(history: history, island: island, request: request, now: now, hidden: hidden)
            switch method {
            case .historyStats: return try await projection.stats()
            case .historyQuota: return try await projection.quota()
            case .historyTasks: return try await projection.tasks(&cache.list)
            case .historyTitles: return try await projection.titles(&cache.list)
            case .historyTask:
                let titles = cache.list.titles
                return try await projection.task(&cache.detail, titles: titles)
            case .historyTaskText: return try await projection.taskText(&cache.detail)
            case .historyExport:
                try await projection.export(cache.list)
            case .historyRecords, .historyRetention:
                struct Records: Encodable {
                    let retention: HistoryRetention
                    let retentionChoices = HistoryRetention.allCases
                    let issue: String?
                }
                if method == .historyRetention, let choice = request.days.flatMap(HistoryRetention.init(rawValue:)) {
                    recorder.stopImport()
                    try await recorder.setRetention(choice)
                }
                let status = await recorder.status()
                return try JSONEncoder().encode(Records(retention: status.retention, issue: status.issue))
            case .historyClear:
                try await recorder.clear()
            case .historyEstimate:
                if cache.importing {
                    let progress = EngineHistoryImport(.running, bytes: cache.progress?.bytes ?? 0,
                        total: cache.progress?.total ?? cache.estimateBytes, providers: cache.providers, started: true)
                    return try JSONEncoder().encode(EngineHistoryImport.Estimate(import: progress))
                }
                let value = try await recorder.estimateImport(history.importSources())
                try Task.checkCancellation()
                cache.providers = value.providers
                cache.estimateBytes = value.bytes
                return try JSONEncoder().encode(EngineHistoryImport.Estimate(import: EngineHistoryImport(value)))
            case .historyImport:
                if request.action == .start { cache.startImport = history.importSources() }
                else { recorder.stopImport() }
            case .historyLeave: break
            case .historyFormats, .historyOverview: throw EngineHistoryFailure.invalidCommand
            }
            return empty
        }
    }
}

extension EngineRuntime {
    private func cancelHistoryReads(_ slot: EngineHistorySlot, leaving: Bool, stopObserver: Bool = true) {
        let queries = historyQueries
        queries.generation[slot, default: 0] &+= 1
        for item in queries.work.values where item.method.readSlot == slot || (leaving && slot == .tasks && item.method == .historyExport) {
            cancelHistory(item)
        }
        if leaving { queries.leave(slot, stopObserver: stopObserver) }
    }

    private func cancelHistory(_ item: EngineHistoryQueries.Work) {
        historyQueries.work[item.owner.id] = nil
        ownedWork.cancel(item.owner.key)
        item.task.cancel()
        failure(id: item.id, code: EngineHistoryFailure.historyCancelled.rawValue)
    }

    func resetWalletHistoryQueries() {
        for slot in [EngineHistorySlot.overview, .stats, .tasks, .task] {
            cancelHistoryReads(slot, leaving: false)
            historyQueries.commit(.init(), for: slot)
        }
    }

    func resetHistoryQueries(suspending: Bool = false) {
        forgetHistoryTitles()
        for slot in EngineHistorySlot.allCases { cancelHistoryReads(slot, leaving: true, stopObserver: suspending) }
        if suspending {
            for item in historyQueries.work.values { cancelHistory(item) }
            historyQueries.write = nil
            historyQueries.island = nil
        }
        history?.recorder.releaseHistoryCache()
    }

    func startHistory(_ command: EngineCommand, method: EngineHistoryMethod, now: Date, hidden: Bool, sleeping: Bool) -> Task<Void, Never>? {
        let queries = historyQueries
        guard let request = command.params?.history, request.valid(for: method) else {
            failure(id: command.id, code: "invalidCommand")
            return nil
        }
        if history == nil, method != .historyOverview, method != .historyFormats {
            if method == .historyLeave, case .page(let slot) = request.slot { cancelHistoryReads(slot, leaving: true) }
            failure(id: command.id, code: "historyUnavailable")
            return nil
        }
        if sleeping, method != .historyFormats {
            failure(id: command.id, code: "historyCancelled")
            return nil
        }
        let slot = method.readSlot
        let previous: Task<Void, Never>?
        if method == .historyOverview { previous = queries.lastOverview }
        else if method.followsRead {
            previous = queries.work.values.first { $0.method.readSlot == slot && !$0.method.followsRead }?.task
            for item in queries.work.values where item.method == method { cancelHistory(item) }
        } else { previous = nil }
        if let slot {
            if !method.followsRead { cancelHistoryReads(slot, leaving: false) }
            queries.active.insert(slot)
        }
        let subscription = method == .historyEstimate ? history.flatMap { observeHistoryImport($0.recorder) } : nil
        if method == .historyLeave, case .page(let leaving) = request.slot {
            cancelHistoryReads(leaving, leaving: true)
            if queries.active.isEmpty { history?.recorder.releaseHistoryCache() }
        }
        if method == .historyClear || method == .historyRetention {
            if method == .historyClear { forgetHistoryTitles() }
            for page in EngineHistorySlot.allCases {
                cancelHistoryReads(page, leaving: page != .records || method == .historyClear, stopObserver: false)
            }
            history?.recorder.releaseHistoryCache()
        }
        let barrier = queries.write.flatMap { queries.work[$0]?.task }
        let version = slot.flatMap { queries.generation[$0] } ?? 0
        let owner = ownedWork.begin(.init(.navigation, identifier: "history-" + UUID().uuidString), version: version)
        let input = EngineHistoryQueries.Input(history: history, island: [.historyOverview, .historyTask].contains(method) ? queries.island : nil,
                                              request: request, method: method, hidden: hidden, now: now)
        let task = Task.detached(priority: .userInitiated) { [weak self, id = command.id] in
            await previous?.value
            await barrier?.value
            _ = await subscription?.value
            guard !Task.isCancelled, var cache = await self?.historyCache(for: method, action: input.request.action) else { return }
            let result: Result<Data, EngineHistoryFailure>
            do {
                let bytes = try await input.run(&cache)
                try Task.checkCancellation()
                result = .success(try EngineHistoryQueries.result(bytes, id: id))
            } catch let error as EngineHistoryFailure { result = .failure(error) }
            catch is CancellationError { result = .failure(.historyCancelled) }
            catch {
                if method == .historyExport { result = .failure(.historyExportFailed) }
                else { result = .failure(method.changesStore ? .historyWriteFailed : .historyReadFailed) }
            }
            await self?.finishHistory(owner, result: result, cache: cache)
        }
        queries.work[owner.id] = .init(id: command.id, owner: owner, method: method, task: task)
        if method == .historyOverview { queries.lastOverview = task }
        if method.changesStore { queries.write = owner.id }
        ownedWork.attach(task, to: owner)
        return task
    }

    private func historyCache(for method: EngineHistoryMethod, action: EngineHistoryRequest.Action?) -> EngineHistoryQueries.Cache {
        if method == .historyClear || method == .historyRetention || (method == .historyImport && action == .stop) {
            historyQueries.importJob?.cancel()
        }
        var cache = EngineHistoryQueries.Cache()
        switch method {
        case .historyTasks, .historyTitles, .historyExport: cache.list = historyQueries.cache.list
        case .historyTask, .historyTaskText:
            cache.detail = historyQueries.cache.detail
            cache.list.titles = historyQueries.cache.list.titles
        case .historyOverview: cache.overview = historyQueries.cache.overview
        case .historyRecords, .historyEstimate:
            cache.providers = historyQueries.cache.providers
            cache.estimateBytes = historyQueries.cache.estimateBytes
            cache.importing = historyQueries.importJob != nil
            cache.progress = historyQueries.progress
        default: break
        }
        return cache
    }

    private func finishHistory(_ owner: ApplicationWorkRegistry.Ticket, result: Result<Data, EngineHistoryFailure>,
                               cache: EngineHistoryQueries.Cache) {
        let queries = historyQueries
        guard let work = queries.work.removeValue(forKey: owner.id) else { return }
        let slot = work.method.readSlot
        if queries.write == owner.id { queries.write = nil }
        guard ownedWork.finish(owner), !Task.isCancelled, owner.version == (slot.flatMap { queries.generation[$0] } ?? 0) else {
            failure(id: work.id, code: "historyCancelled")
            return
        }
        switch result {
        case .success(let bytes):
            if let sources = cache.startImport, let recorder = history?.recorder {
                guard queries.importJob == nil else {
                    failure(id: work.id, code: "historyWriteFailed")
                    return
                }
                queries.importJob = Task.detached(priority: .utility) { [weak self] in
                    if !Task.isCancelled { _ = try? await recorder.startImport(sources) }
                    await self?.finishedHistoryImport()
                }
            }
            if let slot { queries.commit(cache, for: slot) }
            outputCurrent(bytes)
        case .failure(let error): failure(id: work.id, code: error.rawValue)
        }
    }

    private func finishedHistoryImport() {
        historyQueries.importJob = nil
        historyQueries.progress = nil
    }

    func stopHistoryImport() {
        for item in historyQueries.work.values where item.method == .historyImport { cancelHistory(item) }
        historyQueries.importJob?.cancel()
        history?.recorder.stopImport()
    }
}
