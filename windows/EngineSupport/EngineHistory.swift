import Foundation
import PacerCore

/// EngineRuntime owns the bindings. Only the recorder's queues touch the store.
struct EngineHistory: Sendable {
    let services: [AgentProvider]
    let recorder: HistoryRecorder
    var hostTitles = HistoryHostTitles()
    private let fixture: EngineHistoryFixture?
    var cycles: [AgentProvider: QuotaCycleHistory] = [:]
    private var homes: [AgentProvider: URL] = [:]
    private let antigravityCLI: URL?
    private var providers = Set<AgentProvider>()
    private var bindings: [AgentProvider: (version: UInt64, source: HistorySource)] = [:]
    private var monitors: [AgentProvider: (version: UInt64, home: URL)] = [:]
    private var factory: RemoteHistoryFactory?
    private var awake = false
    private var resetPending = false
    private var forgetAll = false
    private var forgottenHosts = Set<String>()
    private var wslWasOff = false
    private var freshWSL: Set<String>?
    private let delay: Duration
    private var pending: Task<Void, Never>?

    init(storage: any HistoryStorage, services: [AgentProvider], antigravityCLI: URL?, now: @escaping @Sendable () -> Date,
         delay: Duration, fixture: EngineHistoryFixture? = nil) {
        recorder = HistoryRecorder(storage: storage, clock: now)
        self.services = services
        self.antigravityCLI = fixture?.root.appendingPathComponent("antigravity-cli", isDirectory: true) ?? antigravityCLI
        self.delay = delay
        self.fixture = fixture
    }

    func source(_ provider: AgentProvider) -> HistorySource? {
        awake ? bindings[provider]?.source : nil
    }

    // Settings reset sources before quota configuration can deliver a new reading.
    mutating func bind(_ lifecycle: ApplicationLifecycleCoordinator, resetting changed: Set<AgentProvider>,
                       home: (AgentProvider) -> URL, readBack: @escaping @Sendable () async -> Void) -> Bool {
        providers = lifecycle.configuration.enabled
        if let fixture {
            homes = Dictionary(uniqueKeysWithValues: services.map { ($0, fixture.root.appendingPathComponent($0.rawValue, isDirectory: true)) })
            bindReadings(of: fixture)
            return false
        }
        homes = Dictionary(uniqueKeysWithValues: services.map { ($0, home($0)) })
        guard lifecycle.acceptsObservedWork else { return false }
        if !awake, !bindings.isEmpty { retireReaders(.sleep) }
        awake = true
        var bound = false
        for provider in services {
            let version = lifecycle.version(provider)
            if let current = bindings[provider] {
                guard current.version != version || !providers.contains(provider) else { continue }
                retire(provider, .off)
                resetPending = true
            }
            guard providers.contains(provider), let root = homes[provider] else { continue }
            bindings[provider] = (version, recorder.bind(provider, home: root))
            bound = true
        }
        if bound {
            pending?.cancel()
            pending = Task { [delay] in
                do { try await Task.sleep(for: delay) } catch { return }
                await readBack()
            }
        }
        guard !changed.isEmpty, let factory else { return false }
        factory.update(providers: providers, resetting: changed)
        return true
    }

    /// The quota readings in a fixture's logs belong to the account of its
    /// `quota.json`, as those of an import do to the one signed in.
    private mutating func bindReadings(of fixture: EngineHistoryFixture) {
        for provider in services where bindings[provider] == nil {
            guard let home = homes[provider],
                  let bytes = try? fixture.read(home.appendingPathComponent("quota.json"), offset: 0, maximumBytes: 1 << 16),
                  let reading = try? JSONDecoder().decode(QuotaSnapshot.self, from: bytes) else { continue }
            let source = recorder.bind(provider, home: home)
            source.quota(reading)
            bindings[provider] = (0, source)
            var history = QuotaCycleHistory()
            history.record(reading)
            cycles[provider] = history
        }
    }

    mutating func resetCleanup() -> [ApplicationLifecycleCoordinator.Cleanup] {
        guard resetPending else { return [] }
        resetPending = false
        return [{ [recorder] in await recorder.flush() }]
    }

    // Claude and DeepSeek take a ticket only on their first start at a home.
    mutating func needsRestart(_ provider: AgentProvider) -> Bool {
        guard let binding = bindings[provider], let home = homes[provider] else { return false }
        let previous = monitors.updateValue((binding.version, home), forKey: provider)
        return previous?.home == home && previous?.version != binding.version
    }

    private mutating func retire(_ provider: AgentProvider, _ pause: HistoryPause) {
        if bindings.removeValue(forKey: provider) != nil { recorder.invalidate(provider, pause) }
    }

    mutating func suspend() {
        awake = false
        pending?.cancel()
        pending = nil
    }

    mutating func retireReaders(_ pause: HistoryPause) {
        guard !awake else { return }
        factory?.stop()
        factory = nil
        for provider in Array(bindings.keys) { retire(provider, pause) }
    }

    mutating func remoteHistory() -> RemoteHistoryFactory? {
        guard awake else { return nil }
        if let factory { return factory }
        let next = RemoteHistoryFactory(recorder: recorder, providers: providers)
        factory = next
        if forgetAll { next.forget(nil) }
        else { for id in forgottenHosts { next.forget(id) } }
        forgetAll = false
        forgottenHosts.removeAll()
        return next
    }

    mutating func forget(_ id: String?) {
        if let factory, awake { factory.forget(id) }
        else if let id { forgottenHosts.insert(id) }
        else { forgetAll = true }
    }

    mutating func setWSL(_ on: Bool) {
        if on && wslWasOff { freshWSL = [] }
        wslWasOff = !on
    }

    // A stopped distribution can first appear much later. Forget it only once per switch.
    mutating func bindWSL(_ targets: [RemoteActivityTarget]) {
        guard freshWSL != nil, awake else { return }
        for target in targets where freshWSL?.insert(target.id).inserted == true { forget(target.id) }
    }

    func importSources() -> HistoryImportSources {
        let enabled = homes.filter { providers.contains($0.key) }.mapValues { [$0] }
        if let fixture { return HistoryImportSources(homes: enabled, antigravityCLI: antigravityCLI, files: fixture, currentCycles: cycles) }
        return HistoryImportSources(homes: enabled, antigravityCLI: antigravityCLI,
            files: WindowsFileSystem(), currentCycles: cycles.filter { providers.contains($0.key) }) {
                WindowsClaudeSessions.excluded($0, includingCloud: true)
            }
    }

    func lookup() -> HistoryDetailLookup {
        if let fixture { return HistoryDetailLookup(recorder: recorder, homes: homes, antigravityCLI: antigravityCLI, files: fixture, hostTitles: hostTitles) }
        return HistoryDetailLookup(recorder: recorder, homes: homes, antigravityCLI: antigravityCLI, files: WindowsFileSystem(), hostTitles: hostTitles)
    }
}
