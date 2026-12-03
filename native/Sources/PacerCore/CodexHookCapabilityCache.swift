import Foundation

actor CodexHookCapabilityCache {
    static let shared = CodexHookCapabilityCache()

    private struct Waiter {
        let store: CodexHookVerificationStore
        let cancelled: ShutdownSignal
        let continuation: CheckedContinuation<Bool?, Never>
    }

    private struct Probe {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: Waiter]
    }
    private var probes: [CodexExecutableIdentity: Probe] = [:]

    func support(for identity: CodexExecutableIdentity, store: CodexHookVerificationStore,
                 probe: @escaping @Sendable () async -> Bool?) async -> Bool? {
        guard !Task.isCancelled else { return nil }
        if let known = try? store.supportsCompaction(for: identity) { return known }
        let waiter = UUID(), cancelled = ShutdownSignal()
        let result: Bool? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !cancelled.isFinished else { continuation.resume(returning: nil); return }
                let entry = Waiter(store: store, cancelled: cancelled, continuation: continuation)
                if probes[identity] != nil {
                    probes[identity]?.waiters[waiter] = entry
                    return
                }
                let id = UUID()
                let task = Task {
                    let result = await probe()
                    finish(identity, id: id, result: Task.isCancelled ? nil : result)
                }
                probes[identity] = Probe(id: id, task: task, waiters: [waiter: entry])
            }
        } onCancel: {
            cancelled.finish()
            Task { await self.cancel(identity, waiter: waiter) }
        }
        return Task.isCancelled ? nil : result
    }

    private func finish(_ identity: CodexExecutableIdentity, id: UUID, result: Bool?) {
        guard probes[identity]?.id == id, let probe = probes.removeValue(forKey: identity) else { return }
        // Publish the answer to each caller's home before admitting another probe.
        for waiter in probe.waiters.values {
            let answer = waiter.cancelled.isFinished ? nil : result
            if let answer { try? waiter.store.save(supportsCompaction: answer, for: identity) }
            waiter.continuation.resume(returning: answer)
        }
    }

    private func cancel(_ identity: CodexExecutableIdentity, waiter: UUID) async {
        guard let entry = probes[identity]?.waiters.removeValue(forKey: waiter) else { return }
        if probes[identity]?.waiters.isEmpty == true, let probe = probes.removeValue(forKey: identity) {
            probe.task.cancel()
            await probe.task.value
        }
        entry.continuation.resume(returning: nil)
    }
}
