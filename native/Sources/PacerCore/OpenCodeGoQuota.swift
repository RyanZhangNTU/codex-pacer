import Foundation

/// Host bridge to the user's installed OpenCode CLI. The CLI already owns the
/// service connection and Console sign-in, so Pacer never handles Go keys.
package enum OpenCodeCommandOutcome: Sendable {
    case output(Data, status: Int32)
    case timedOut
    case unavailable
}

package protocol OpenCodeLocalHost: Sendable {
    func runOpenCode(_ arguments: [String], timeout: TimeInterval) async -> OpenCodeCommandOutcome
}

/// Reads OpenCode's documented-for-clients usage route through the CLI's own
/// authenticated bridge. The endpoint is experimental in OpenCode V2.6 and
/// returns only percentage meters, never the account's credential.
package enum OpenCodeGoUsage {
    enum Decoded: Equatable, Sendable {
        case snapshot(QuotaSnapshot, workspaceID: String?)
        case signedOut
        case noPlan
    }

    package static let arguments = ["api", "GET", "/api/experimental/usage/limits"]
    package static let maximumBytes = 128 * 1024

    static func decode(_ data: Data, scope: String?, at now: Date) throws -> Decoded {
        guard data.count > 0, data.count <= maximumBytes,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.malformed }
        guard let payload = root["data"] else { throw Failure.malformed }
        if payload is NSNull { return .signedOut }
        guard let info = payload as? [String: Any] else { throw Failure.malformed }
        guard let go = info["go"] as? [String: Any] else { return .noPlan }
        let workspace = (info["workspace"] as? [String: Any])?["id"] as? String
        var windows: [QuotaWindow] = []
        if let window = meter(go["rolling"], id: "opencode:5h", duration: 300, at: now) { windows.append(window) }
        if let window = meter(go["weekly"], id: "opencode:7d", duration: 10080, at: now) { windows.append(window) }
        guard !windows.isEmpty else { throw Failure.malformed }
        let bucket = QuotaBucket(id: AgentProvider.opencode.rawValue, name: "Go", plan: "Go", windows: windows, credits: nil)
        return .snapshot(QuotaSnapshot(buckets: [bucket], capturedAt: now, accountScope: scope, resetCredits: nil), workspaceID: workspace)
    }

    private static func meter(_ raw: Any?, id: String, duration: Int, at now: Date) -> QuotaWindow? {
        guard let object = raw as? [String: Any], let rawPercent = number(object["percent"]), (0...100).contains(rawPercent),
              let rawReset = number(object["resetsAt"]), rawReset.isFinite, rawReset > 0 else { return nil }
        let limited = object["limited"] as? Bool == true
        let used = limited ? max(rawPercent, 100) : rawPercent
        return QuotaWindow(id: id, usedPercent: used, durationMinutes: duration,
                           resetsAt: Date(timeIntervalSince1970: rawReset / 1000))
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber else { return nil }
        let type = String(cString: number.objCType)
        // Bridging makes NSNumber(1) and NSNumber(0) look like Bool; JSON
        // booleans alone have Objective-C type "c" or "B".
        guard type != "c", type != "B" else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    enum Failure: Error {
        case malformed
    }
}

package actor OpenCodeGoQuotaCoordinator: LocalHarnessQuotaCoordinator {
    private let host: any OpenCodeLocalHost
    private let home: URL
    private let credential: DeepSeekHistoryCredential
    private let store: QuotaHistoryStore
    private let now: @Sendable () -> Date
    private let output: @Sendable (LocalHarnessQuotaState, [IslandNotice]) async -> Void
    private let generation = QuotaWorkGeneration()
    private let revision: UInt64
    private var state = LocalHarnessQuotaState()
    private var scope: String?
    private var restoredScope: String?
    private var policies: [String: AttentionPolicy] = [:]

    package init(host: any OpenCodeLocalHost, home: URL, credential: DeepSeekHistoryCredential,
                 history: QuotaHistoryStore, now: @escaping @Sendable () -> Date = { Date() },
                 output: @escaping @Sendable (LocalHarnessQuotaState, [IslandNotice]) async -> Void) {
        self.host = host; self.home = home; self.credential = credential
        revision = generation.capture()
        self.store = history; self.now = now; self.output = output
    }

    private var current: Bool { generation.contains(revision) && !Task.isCancelled }

    private func clearReading() {
        scope = nil; restoredScope = nil
        state.snapshot = nil; state.history = .init(); state.warning = nil; state.error = nil
        policies.removeAll()
    }

    private func notices(_ reading: QuotaSnapshot) -> [IslandNotice] {
        guard let scope else { return [] }
        return reading.buckets.flatMap { bucket -> [IslandNotice] in
            let baseline = policies[bucket.id] == nil
            let notices = policies[bucket.id, default: AttentionPolicy()].quotaNotices(reading.showing(bucket), at: now())
            return baseline ? [] : notices.map {
                IslandNotice(id: "opencode:" + scope + ":" + $0.id, kind: $0.kind,
                             title: "OpenCode Go · " + $0.title, detail: $0.detail)
            }
        }
    }

    package func refresh(expanded: Bool, force: Bool = false) async {
        guard current, !state.refreshing,
              ProviderQuotaRefreshPolicy.isDue(lastAttempt: state.lastAttempt, expanded: expanded,
                                               failures: state.failures, now: now(), force: force) else { return }
        state.refreshing = true; state.lastAttempt = now()
        defer { state.refreshing = false }
        await output(state, [])
        guard current else { return }

        let outcome = await host.runOpenCode(OpenCodeGoUsage.arguments, timeout: 20)
        guard current else { return }
        var completed = state
        completed.refreshing = false
        var delivery: [IslandNotice] = []

        switch outcome {
        case .output(let data, let status) where status == 0:
            do {
                let decoded = try OpenCodeGoUsage.decode(data, scope: nil, at: now())
                switch decoded {
                case .signedOut:
                    if state.snapshot != nil { clearReading() }
                    state.error = L10n.text("opencode.quota.signed_out")
                    state.failures = 0
                case .noPlan:
                    if state.snapshot != nil { clearReading() }
                    state.error = L10n.text("opencode.quota.no_plan")
                    state.failures = 0
                case .snapshot(let raw, let workspaceID):
                    let newScope = workspaceID.flatMap { credential.openCodeScope(workspaceID: $0) }
                    if newScope != scope {
                        clearReading(); scope = newScope
                        await output(state, [])
                        guard current else { return }
                    }
                    guard let newScope else {
                        state.snapshot = raw; state.error = nil; state.failures = 0
                        state.warning = L10n.text("quota.no_identity")
                        completed = state
                        completed.refreshing = false
                        if current { await output(completed, []) }
                        return
                    }
                    if restoredScope != newScope {
                        restoredScope = newScope
                        if let cached = await store.restore(home: home, accountScope: newScope, now: now()) {
                            guard current else { return }
                            state.history = cached.1
                        }
                    }
                    var reading = raw
                    reading.accountScope = newScope
                    state.snapshot = reading; state.error = nil; state.failures = 0
                    state.history.record(reading, preservingMissingSeries: true)
                    let saved = await store.save(home: home, snapshot: reading, history: state.history, now: now())
                    guard current else { return }
                    state.warning = saved ? nil : L10n.text("quota.history_unsaved")
                    delivery = notices(reading)
                    completed = state
                }
            } catch {
                state.failures = min(4, state.failures + 1)
                if state.snapshot == nil { state.error = L10n.text("opencode.quota.unavailable") }
                completed = state
            }
        case .timedOut:
            state.failures = min(4, state.failures + 1)
            if state.snapshot == nil { state.error = L10n.text("opencode.quota.timed_out") }
            completed = state
        case .output(_, let status) where status == 1:
            // `opencode api` exits non-zero when its service is unavailable or
            // signed out. Keep a previous good reading and back off.
            state.failures = min(4, state.failures + 1)
            if state.snapshot == nil { state.error = L10n.text("opencode.quota.unavailable") }
            completed = state
        case .output, .unavailable:
            state.failures = min(4, state.failures + 1)
            if state.snapshot == nil { state.error = L10n.text("opencode.quota.unavailable") }
            completed = state
        }
        // `state.refreshing` is still true until `defer` runs; every terminal
        // publication must explicitly clear it, including success paths.
        completed = state
        completed.refreshing = false
        if current { await output(completed, delivery) }
    }

    package func flush() async { await store.flush() }
    package nonisolated func invalidateSource() { generation.invalidate() }
}
