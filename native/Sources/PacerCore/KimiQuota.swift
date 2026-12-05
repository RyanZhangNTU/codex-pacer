import Foundation

package enum KimiQuota {
    package static let path = "/api/v1/oauth/usage"

    /// Calendar months have no fixed duration. Preserve their identity even on
    /// plans that report both a total and a coding allowance.
    static func decode(_ data: Data, at now: Date) throws -> QuotaSnapshot {
        let root = try JSONFieldView.document(data, maximumBytes: 64 << 10).fields(["code", "data"])
        guard root["code"]?.integer() == 0,
              let result = try root["data"]?.fields(["kind", "quota", "status"]),
              result["kind"] != nil else { throw JSONFieldView.Failure.malformed }
        if result["kind"]?.matchesStringLiteral("error") == true {
            let status = result["status"]?.integer()
            if status == nil || status == 401 || status == 403 { throw URLError(.userAuthenticationRequired) }
            throw URLError(.badServerResponse)
        }
        guard result["kind"]?.matchesStringLiteral("ok") == true,
              let quota = try result["quota"]?.fields(["usages", "extraUsage"]),
              let entries = try quota["usages"]?.fields(["limit5h", "limit7d", "monthTotal", "monthCode"])
        else { throw JSONFieldView.Failure.malformed }
        let periods: [(String, Int?)] = [("limit5h", 300), ("limit7d", 10080), ("monthTotal", nil), ("monthCode", nil)]
        let windows = periods.compactMap { key, minutes -> QuotaWindow? in
            guard let f = try? entries[key]?.fields(["usedRatio", "resetAt"]),
                  let ratio = f["usedRatio"]?.number(), (0...1).contains(ratio) else { return nil }
            return .init(id: "kimi-code/" + key, usedPercent: ratio * 100, durationMinutes: minutes,
                         resetsAt: f["resetAt"]?.string(limit: 64).flatMap(SessionActivity.parseDate))
        }
        let wallet = extraUsage(quota["extraUsage"])
        guard !windows.isEmpty || wallet != nil else { throw JSONFieldView.Failure.malformed }
        return .init(buckets: [.init(id: "kimi-code", name: nil, plan: nil, windows: windows, credits: nil, extraUsage: wallet)],
                     capturedAt: now, accountScope: nil, resetCredits: nil)
    }
    private static func extraUsage(_ view: JSONFieldView?) -> QuotaExtraUsage? {
        guard let f = try? view?.fields(["balanceCents", "totalCents", "monthlyUsedCents", "monthlyChargeLimitEnabled", "monthlyChargeLimitCents", "currency"]),
              let balance = f["balanceCents"]?.integer(), let total = f["totalCents"]?.integer(), let used = f["monthlyUsedCents"]?.integer(),
              let enabled = f["monthlyChargeLimitEnabled"]?.boolean(), let limit = f["monthlyChargeLimitCents"]?.integer(),
              [balance, total, used, limit].allSatisfy({ $0 >= 0 }), let currency = f["currency"]?.string(limit: 4),
              currency.utf8.count == 3, currency.utf8.allSatisfy({ (65...90).contains($0) }) else { return nil }
        return .init(balanceCents: balance, totalCents: total, monthlyUsedCents: used,
                     monthlyChargeLimitCents: enabled ? limit : nil, currency: currency)
    }
}

actor KimiQuotaCoordinator: LocalHarnessQuotaCoordinator {
    private let home: URL
    private let read: @Sendable (URL) async throws -> Data
    private let clock: @Sendable () -> Date
    private let output: LocalQuotaOutput
    private let generation = QuotaWorkGeneration()
    private let revision: UInt64
    private var state = LocalHarnessQuotaState()

    init(home: URL, read: @escaping @Sendable (URL) async throws -> Data, clock: @escaping @Sendable () -> Date,
         output: @escaping LocalQuotaOutput) {
        self.home = home; self.read = read; self.clock = clock; self.output = output
        revision = generation.capture()
    }

    nonisolated func invalidateSource() { generation.invalidate() }
    func flush() async {}

    func refresh(expanded: Bool, force: Bool) async {
        guard generation.contains(revision), !state.refreshing,
              ProviderQuotaRefreshPolicy.isDue(lastAttempt: state.lastAttempt, expanded: expanded, failures: state.failures,
                                               now: clock(), force: force) else { return }
        state.refreshing = true; state.lastAttempt = clock()
        await output(state, [])
        do {
            let data = try await read(home)
            state.snapshot = try KimiQuota.decode(data, at: clock())
            state.failures = 0; state.error = nil
        } catch {
            if (error as? URLError)?.code == .userAuthenticationRequired { state.snapshot = nil }
            state.error = L10n.text("kimi-code.quota.unavailable"); state.failures = min(4, state.failures + 1)
        }
        state.refreshing = false
        if generation.contains(revision), !Task.isCancelled { await output(state, []) }
    }
}
