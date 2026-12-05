import Foundation

package enum ZCodeQuota {
    package struct Credential: Equatable, Sendable {
        package let endpoint: URL
        package let key: String

        // Compare accounts only within this process, including failed refreshes.
        private static let salt = HMACSHA256.randomKey()
        package var scope: String {
            let message = Data((endpoint.host! + "\n" + key).utf8)
            return HMACSHA256.authenticationCode(message: message, key: Self.salt).base64EncodedString()
        }
    }
    package struct Reading: Sendable {
        package let scope: String
        package let body: Data?
        package init(scope: String, body: Data?) { self.scope = scope; self.body = body }
    }

    /// Only personal instances of the two official Coding Plan templates.
    /// Account OAuth credentials, independent API providers and custom origins stay private.
    package static func credential(in data: Data) throws -> Credential {
        let root = try JSONFieldView.document(data, maximumBytes: 2 << 20).fields(["schemaVersion", "config"])
        guard root["schemaVersion"]?.integer() == 1,
              let config = try root["config"]?.fields(["providerConfigRules", "defaultModelSelection"]),
              let rules = try config["providerConfigRules"]?.fields(["providerRules"])["providerRules"]?.elements(maximumCount: 512)
        else { throw URLError(.userAuthenticationRequired) }
        let selected = try config["defaultModelSelection"]?.fields(["providerId"])["providerId"]?.string()
        var candidates: [(id: String, credential: Credential)] = []
        for rule in rules {
            let f = try rule.fields(["templateId", "providerId", "enabled", "config"])
            guard let id = f["providerId"]?.string(), !id.hasPrefix("account:"), f["enabled"]?.boolean() != false,
                  let template = f["templateId"]?.string(), ["zai-api", "bigmodel-api"].contains(template),
                  let settings = try f["config"]?.fields(["access", "api"]),
                  let access = try settings["access"]?.fields(["type", "apiKey"]),
                  access["type"] == nil || access["type"]?.string() == "zhipu-coding-plan-api-key",
                  let key = access["apiKey"]?.string(limit: 1025), key.utf8.count <= 1024,
                  key.range(of: #"^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil else { continue }
            let host = template == "zai-api" ? "api.z.ai" : "open.bigmodel.cn"
            if let api = settings["api"], !api.isNull, let base = try api.fields(["baseUrl"])["baseUrl"], !base.isNull {
                guard let text = base.string(limit: 2048), let url = URLComponents(string: text),
                      url.scheme == "https", url.host == host, url.port == nil, url.user == nil, url.password == nil else { continue }
            }
            candidates.append((id, Credential(endpoint: URL(string: "https://" + host + "/api/monitor/usage/quota/limit")!, key: key)))
        }
        if let selected {
            guard let match = candidates.first(where: { $0.id == selected }) else { throw URLError(.userAuthenticationRequired) }
            return match.credential
        }
        guard candidates.count == 1 else { throw URLError(.userAuthenticationRequired) }
        return candidates[0].credential
    }

    static func decode(_ data: Data, at now: Date) throws -> QuotaSnapshot {
        let root = try JSONFieldView.document(data, maximumBytes: 64 << 10).fields(["success", "code", "data"])
        guard root["success"]?.boolean() != false, root["code"]?.integer() == 200,
              let limits = try root["data"]?.fields(["limits"])["limits"]?.elements(maximumCount: 32)
        else { throw URLError(.badServerResponse) }
        var windows: [String: QuotaWindow] = [:]
        for limit in limits {
            let f = try limit.fields(["type", "unit", "number", "percentage", "nextResetTime", "remaining", "usage"])
            let id: String, minutes: Int?
            switch (f["type"]?.string(), f["unit"]?.integer(), f["number"]?.integer()) {
            case ("TOKENS_LIMIT", 3, 5): id = "fiveHour"; minutes = 300
            case ("TOKENS_LIMIT", 6, 1): id = "weekly"; minutes = 10080
            case ("TIME_LIMIT", 5, 1): id = "monthlyTools"; minutes = nil
            default: continue
            }
            var percent = f["percentage"]?.number()
            if percent == nil, id == "monthlyTools", let left = f["remaining"]?.integer(), let total = f["usage"]?.integer(),
               total > 0, (0...total).contains(left) { percent = 100 * Double(total - left) / Double(total) }
            guard let percent, (0...100).contains(percent), windows[id] == nil else { continue }
            let reset = f["nextResetTime"]?.number().flatMap { (1...253402300799999).contains($0) ? Date(timeIntervalSince1970: $0 / 1000) : nil }
            windows[id] = .init(id: "zcode/" + id, usedPercent: percent, durationMinutes: minutes, resetsAt: reset)
        }
        guard !windows.isEmpty else { throw URLError(.badServerResponse) }
        let ordered = ["fiveHour", "weekly", "monthlyTools"].compactMap { windows[$0] }
        return .init(buckets: [.init(id: "zcode", name: nil, plan: nil, windows: ordered, credits: nil)],
                     capturedAt: now, accountScope: nil, resetCredits: nil)
    }
}

actor ZCodeQuotaCoordinator: LocalHarnessQuotaCoordinator {
    private let home: URL
    private let read: @Sendable (URL) async throws -> ZCodeQuota.Reading
    private let clock: @Sendable () -> Date
    private let output: LocalQuotaOutput
    private let generation = QuotaWorkGeneration()
    private let revision: UInt64
    private var scope: String?
    private var state = LocalHarnessQuotaState()

    init(home: URL, read: @escaping @Sendable (URL) async throws -> ZCodeQuota.Reading, clock: @escaping @Sendable () -> Date,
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
            let reading = try await read(home)
            if scope != reading.scope { state.snapshot = nil; scope = reading.scope }
            guard let data = reading.body else { throw URLError(.badServerResponse) }
            state.snapshot = try ZCodeQuota.decode(data, at: clock())
            state.failures = 0; state.error = nil
        } catch {
            if (error as? URLError)?.code == .userAuthenticationRequired { state.snapshot = nil }
            state.error = L10n.text("zcode.quota.unavailable"); state.failures = min(4, state.failures + 1)
        }
        state.refreshing = false
        if generation.contains(revision), !Task.isCancelled { await output(state, []) }
    }
}
