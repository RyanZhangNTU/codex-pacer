import Foundation
import PacerCore

struct EngineHistoryImport: Encodable, Sendable {
    struct Provider: Encodable, Sendable {
        let id, name: String
    }

    enum State: String, Encodable, Sendable { case idle, running, stopped, done, failed }

    let state: State
    let bytes: Int64
    let bytesText: String
    let total: Int64?
    let totalText: String?
    let providers: [Provider]
    let started: Bool
    let first, last, failures: Int?

    init(_ state: State, bytes: Int64, total: Int64? = nil, providers: Set<AgentProvider>,
         started: Bool, result: HistoryImportResult? = nil) {
        self.state = state
        self.bytes = bytes
        bytesText = Self.size(bytes)
        self.total = total
        totalText = total.map(Self.size)
        self.providers = providers.sorted(by: HarnessRegistry.orderedBefore).map {
            Provider(id: $0.rawValue, name: $0 == .claude ? "Claude Code" : $0.displayName)
        }
        self.started = started
        first = result?.first
        last = result?.last
        failures = result?.skippedFiles.values.reduce(0, +)
    }

    /// Foundation on Windows spells out small sizes in English ("Zero KB", "512 bytes"), whatever the language.
    static func size(_ bytes: Int64) -> String {
        bytes < 1_000 ? (bytes > 0 ? "1 KB" : "0 KB") : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    init?(_ estimate: HistoryImportEstimate) {
        let state: State
        if estimate.completed != nil { state = .done }
        else if estimate.stopped { state = .stopped }
        else if estimate.available { state = .idle }
        else { return nil }
        self.init(state, bytes: estimate.bytes, providers: estimate.providers, started: estimate.started, result: estimate.completed ?? estimate.interrupted)
    }

    struct Estimate: Encodable {
        let `import`: EngineHistoryImport?
    }

    struct Push: Encodable {
        let protocolVersion = EngineProtocol.version
        let type = "historyImport"
        let `import`: EngineHistoryImport
    }
}

extension EngineRuntime {
    func observeHistoryImport(_ recorder: HistoryRecorder) -> Task<AsyncStream<HistoryImportEvent>, Never>? {
        guard historyQueries.observer == nil else { return nil }
        let token = UUID()
        historyQueries.observation = token
        let subscription = Task.detached { recorder.importEvents() }
        historyQueries.observer = Task.detached(priority: .utility) { [weak self] in
            var progress: HistoryImportProgress?
            let events = await subscription.value
            for await event in events {
                guard !Task.isCancelled, let (providers, estimated) = await self?.importEstimate(token) else { return }
                let row: EngineHistoryImport
                switch event {
                case .progress(let value):
                    progress = value
                    row = .init(.running, bytes: value.bytes, total: value.total, providers: providers, started: true)
                case .finished(let result):
                    let bytes = result.stopped ? progress?.bytes : progress?.total
                    row = .init(result.stopped ? .stopped : .done, bytes: bytes ?? (result.stopped ? 0 : estimated),
                                providers: providers, started: true, result: result)
                    progress = nil
                case .failed:
                    row = .init(.failed, bytes: progress?.bytes ?? 0, providers: providers, started: true)
                    progress = nil
                }
                guard var bytes = try? JSONEncoder().encode(EngineHistoryImport.Push(import: row)) else { continue }
                bytes.append(10)
                await self?.pushHistoryImport(bytes, progress: progress, token: token)
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
        return subscription
    }

    private func importEstimate(_ token: UUID) -> (Set<AgentProvider>, Int64)? {
        guard historyQueries.observation == token else { return nil }
        return (historyQueries.cache.providers, historyQueries.cache.estimateBytes)
    }

    private func pushHistoryImport(_ bytes: Data, progress: HistoryImportProgress?, token: UUID) {
        guard historyQueries.observation == token else { return }
        historyQueries.progress = progress
        outputCurrent(bytes)
    }
}
