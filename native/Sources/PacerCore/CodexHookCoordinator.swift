import Foundation

public actor CodexHookCoordinator {
    public typealias Clock = @Sendable () -> TimeInterval
    public typealias Sleeper = @Sendable (TimeInterval) async throws -> Void

    private struct Binding: Sendable {
        let target: CodexHookTarget
        let executable: URL?
        let cleanupExecutable: URL?
    }

    private struct Status {
        let status: CodexHookStatus
        let identity: CodexExecutableIdentity?
        let set: CodexHookSet?
        let support: Bool?
    }

    private let platform: any CodexHookPlatform
    private let clock: Clock
    private let sleeper: Sleeper
    private let removalDeadline: TimeInterval?
    private let factory: CodexHookClientFactory
    private var binding: Binding?
    private var cleanup: [Binding] = []
    private var cleanupBlocker: CodexHookStatus?
    private var revokedHomes: Set<URL> = []
    private var revision: UInt64 = 0
    private var flight: Task<CodexHookUpdate?, Never>?
    private var flightKey: String?
    private var retryTimer: Task<Void, Never>?
    private var stopped = false
    private var diagnostics: [CodexHookFailure] = []
    private var confirmed: [String: Status] = [:]
    private var history: Status?
    private var exhausted: (key: String, next: TimeInterval)?

    public init(platform: any CodexHookPlatform,
                clock: @escaping Clock = { ProcessInfo.processInfo.systemUptime },
                sleeper: @escaping Sleeper = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.init(platform: platform, clock: clock, sleeper: sleeper,
                  factory: { platform.makeClient(home: $0, executable: $1, timeout: CodexClient.setupReplyTimeout) })
    }

    /// Installer cleanup shares its remaining process budget across all RPCs.
    package init(removingWith platform: any CodexHookPlatform, deadline: TimeInterval) {
        self.init(platform: platform, clock: { ProcessInfo.processInfo.systemUptime },
                  sleeper: { try await Task.sleep(for: .seconds($0)) }, removalDeadline: deadline,
                  factory: { home, cli in
                      let remaining = deadline - ProcessInfo.processInfo.systemUptime
                      return platform.makeClient(home: home, executable: cli, timeout: max(0.01, min(remaining, CodexClient.setupReplyTimeout)))
                  })
    }

    init(platform: any CodexHookPlatform, clock: @escaping Clock, sleeper: @escaping Sleeper,
         removalDeadline: TimeInterval? = nil, factory: @escaping CodexHookClientFactory) {
        self.removalDeadline = removalDeadline
        self.platform = platform
        self.clock = clock
        self.sleeper = sleeper
        self.factory = factory
    }

    public func reconcile(target: CodexHookTarget, trigger: CodexHookTrigger,
                          retryDue: (@Sendable () async -> Void)? = nil) async -> CodexHookUpdate? {
        guard !stopped, !Task.isCancelled else { return nil }
        let old = binding
        let selected = platform.executable(for: target)
        let sameHome = old.map { platform.paths.matches($0.target.home.path, target.home) } == true
        let cleanupExecutable = sameHome ? old?.cleanupExecutable : nil
        let executable = !target.enabled ? cleanupExecutable ?? selected : selected
        let next = Binding(target: target, executable: executable, cleanupExecutable: executable ?? cleanupExecutable)
        let changed = old?.target != target || old?.executable != executable
        let observed = operations(next).observe()
        let joinsFlight: Bool
        switch trigger {
        case .clock, .settingsOpened, .scheduledRetry: joinsFlight = true
        case .startup, .wake, .codexLaunched, .trustFileChanged, .filesChanged: joinsFlight = flightKey == observed.key
        case .targetChanged, .retry, .update: joinsFlight = false
        }
        if old?.target == target, joinsFlight, let flight, !flight.isCancelled {
            let ticket = revision
            let result = await flight.value
            return ticket == revision ? result : nil
        }
        if changed {
            if let old, !sameHome, old.target.enabled || history?.status != .off,
               !cleanup.contains(where: { platform.paths.matches($0.target.home.path, old.target.home) }) {
                cleanup.append(old)
            }
            confirmed.removeAll()
            if old?.target != target { history = nil }
            exhausted = nil
        }
        retryTimer?.cancel(); retryTimer = nil
        binding = next
        // Chain even cancelled tasks. A superseding writer must wait for a late
        // reply, child shutdown and any synchronous file write to finish.
        let previous = flight
        previous?.cancel()
        revision += 1
        let ticket = revision
        diagnostics.removeAll(keepingCapacity: true)
        let task = Task<CodexHookUpdate?, Never> {
            _ = await previous?.value
            guard current(ticket) else { return nil }
            let initial = previous == nil ? observed : operations(next).observe()
            let result = await reconcile(next, initial: initial, trigger: changed && trigger == .clock ? .targetChanged : trigger, ticket: ticket, schedulesRetry: retryDue != nil)
            guard current(ticket) else { return nil }
            if result != nil {
                for failure in diagnostics { platform.record(failure) }
            }
            diagnostics.removeAll(keepingCapacity: true)
            flightKey = nil
            flight = nil
            if let retryDue, let exhausted, removalDeadline == nil {
                scheduleRetry(at: exhausted.next, ticket: ticket, retryDue: retryDue)
            }
            return result
        }
        flightKey = observed.key
        flight = task
        let result = await task.value
        return revision == ticket ? result : nil
    }

    private func scheduleRetry(at deadline: TimeInterval, ticket: UInt64, retryDue: @escaping @Sendable () async -> Void) {
        retryTimer = Task { [weak self, sleeper, clock] in
            do { try await sleeper(max(0, deadline - clock())) } catch { return }
            guard !Task.isCancelled, await self?.consumeRetry(ticket) == true else { return }
            await retryDue()
        }
    }

    private func consumeRetry(_ ticket: UInt64) -> Bool {
        guard current(ticket) else { return false }
        retryTimer = nil
        return true
    }

    public func shutdown() async {
        stopped = true
        await cancelPending()
    }

    /// Sleep cancels the writer but retains its binding, cleanup obligations and last confirmed status.
    public func cancelPending() async {
        retryTimer?.cancel(); retryTimer = nil
        diagnostics.removeAll()
        revision += 1
        let ticket = revision
        let previous = flight
        previous?.cancel()
        flightKey = nil
        _ = await previous?.value
        guard revision == ticket else { return }
        flight = nil
    }

    private func operations(_ binding: Binding, cleaningUp: Bool = false) -> CodexHookOperations {
        let executable = cleaningUp ? binding.cleanupExecutable ?? platform.executable(for: binding.target) : binding.executable
        return .init(home: binding.target.home, executable: executable, platform: platform, factory: factory, clock: clock)
    }

    private func current(_ ticket: UInt64) -> Bool { !stopped && revision == ticket && !Task.isCancelled }

    private func mayStart(key: String, trigger: CodexHookTrigger) -> Bool {
        guard trigger != .retry, trigger != .update, trigger != .targetChanged,
              let exhausted, exhausted.key == key else { return true }
        return clock() >= exhausted.next
    }

    private func reconcile(_ binding: Binding, initial: CodexHookObservation, trigger: CodexHookTrigger,
                           ticket: UInt64, schedulesRetry: Bool) async -> CodexHookUpdate? {
        let deadline = removalDeadline ?? (clock() + 120)
        let work = operations(binding)
        var observation = initial
        while let old = cleanup.first {
            let revoke = operations(old, cleaningUp: true)
            let snapshot = revoke.observe()
            let key = CompletionDismissalStore.digest([old.target.home.path, snapshot.key, observation.key])
            guard mayStart(key: key, trigger: trigger) else { return update(binding, ticket: ticket, observation: observation) }
            let result = await round(revoke, initial: snapshot, remove: true, trigger: trigger, deadline: deadline, ticket: ticket)
            guard current(ticket) else { return nil }
            guard result.outcome == .removed else {
                if case .confirmed(let blocker, _, _) = result.outcome { cleanupBlocker = blocker }
                let remainingKey = CompletionDismissalStore.digest([old.target.home.path, revoke.observe().key, work.observe().key])
                exhausted = (remainingKey, clock() + 600)
                return update(binding, ticket: ticket, observation: observation)
            }
            cleanup.removeFirst()
            revokedHomes.remove(old.target.home)
            cleanupBlocker = nil
            exhausted = nil
            observation = work.observe()
        }

        let home = binding.target.home
        if revokedHomes.contains(home), (try? work.store.remove()) != nil {
            revokedHomes.remove(home)
            observation = work.observe()
        }
        let enabled = binding.target.enabled
        if enabled, !revokedHomes.contains(home), case .verified = observation.local.check,
           !(trigger == .update && observation.local.installed == .legacy && observation.supportsCompaction != false) {
            return remember(.init(status: .running, identity: observation.identity, set: observation.local.installed, support: observation.supportsCompaction),
                            key: nil, binding: binding, ticket: ticket, observation: observation)
        }
        let force = trigger == .retry || trigger == .targetChanged || trigger == .update
        if !force, exhausted?.key != observation.key, let cached = confirmed[observation.key] {
            exhausted = nil
            history = cached
            return update(binding, ticket: ticket, observation: observation)
        }
        guard mayStart(key: observation.key, trigger: trigger) else { return update(binding, ticket: ticket, observation: observation) }
        let result = await round(work, initial: observation, remove: !enabled, trigger: trigger, deadline: deadline, ticket: ticket)
        guard current(ticket) else { return nil }
        let after = work.observe()
        switch result.outcome {
        case .cancelled: return nil
        case .inconclusive:
            exhausted = (after.key, clock() + 600)
            return update(binding, ticket: ticket, observation: after)
        case .removed:
            revokedHomes.remove(home)
            confirmed.removeAll()
            return remember(.init(status: .off, identity: nil, set: nil, support: nil), key: after.key, binding: binding, ticket: ticket, observation: after)
        case let .confirmed(status, set, support):
            let before = result.before ?? observation
            var cacheKey: String? = before.key == after.key ? after.key : nil
            if case .needsApproval = status {
                do {
                    try work.store.remove()
                    revokedHomes.remove(home)
                    if cacheKey != nil { cacheKey = after.key(attesting: nil) }
                } catch {
                    revokedHomes.insert(home)
                    cacheKey = nil
                }
            } else if status == .running, let fp = before.local.candidate {
                if cacheKey != nil, fp == after.local.candidate {
                    do {
                        try work.store.save(fp)
                        revokedHomes.remove(home)
                        cacheKey = after.key(attesting: fp)
                    } catch { cacheKey = nil }
                } else { cacheKey = nil }
            }
            if cacheKey == nil { confirmed.removeValue(forKey: after.key) }
            let update = remember(.init(status: status, identity: before.identity, set: set, support: support), key: cacheKey,
                                  binding: binding, ticket: ticket, observation: after)
            if !enabled || (schedulesRetry && (cacheKey == nil || status == .installFailed)) {
                // Failed removal or attestation still needs another pass without a file event.
                confirmed.removeValue(forKey: after.key)
                exhausted = (after.key, clock() + 600)
            }
            return update
        }
    }

    private func remember(_ status: Status, key: String?, binding: Binding, ticket: UInt64,
                          observation: CodexHookObservation) -> CodexHookUpdate {
        history = status
        exhausted = nil
        if let key { confirmed[key] = status }
        return update(binding, ticket: ticket, observation: observation)
    }

    private func update(_ binding: Binding, ticket: UInt64, observation: CodexHookObservation) -> CodexHookUpdate {
        let status = cleanupBlocker ?? history?.status ?? .checking
        let set = observation.local.installed ?? (history?.identity == observation.identity ? history?.set : nil)
        let support = observation.supportsCompaction ?? (history?.identity == observation.identity ? history?.support : nil)
        return .init(target: binding.target, revision: ticket, status: status, hookCount: set?.events.count ?? 0,
                     updateAvailable: status == .running && set == .legacy && support == true)
    }

    private func round(_ work: CodexHookOperations, initial: CodexHookObservation, remove: Bool, trigger: CodexHookTrigger,
                       deadline: TimeInterval, ticket: UInt64) async -> CodexHookAttempt {
        var snapshot = initial
        let attempts = removalDeadline != nil || (trigger == .trustFileChanged && !remove) ? 1 : 3
        for number in 1...attempts {
            let remaining = deadline - clock()
            guard current(ticket) else { return .init(outcome: .cancelled) }
            let result: CodexHookAttempt
            if remaining <= 0 {
                let failure = CodexHookFailure(stage: .localVerify, error: CodexHookFailure.Category.timeout,
                                               elapsed: 0, attempt: number)
                result = .init(outcome: .inconclusive(failure), diagnostic: failure)
            } else {
                let input = snapshot
                result = await withTaskGroup(of: CodexHookAttempt.self) { group in
                    group.addTask { await work.attempt(input, remove: remove, trigger: trigger, number: number) }
                    group.addTask { [sleeper, clock] in
                        let delay = deadline - clock()
                        if delay > 0 {
                            do { try await sleeper(delay) } catch { return .init(outcome: .cancelled) }
                        }
                        let failure = CodexHookFailure(stage: work.stage.current, error: CodexHookFailure.Category.timeout,
                                                       elapsed: clock() - (deadline - remaining), attempt: number)
                        return .init(outcome: .inconclusive(failure), diagnostic: failure)
                    }
                    let first = await group.next()!
                    group.cancelAll()
                    return first
                }
            }
            guard current(ticket) else { return .init(outcome: .cancelled) }
            if let failure = result.diagnostic { diagnostics.append(failure) }
            guard case .inconclusive = result.outcome else { return result }
            let delay: TimeInterval = number == 1 ? 2 : 10
            guard number < attempts, clock() + delay < deadline else {
                return result
            }
            do { try await sleeper(delay) } catch { return .init(outcome: .cancelled) }
            guard current(ticket) else { return .init(outcome: .cancelled) }
            snapshot = work.observe()
        }
        return .init(outcome: .cancelled)
    }
}
