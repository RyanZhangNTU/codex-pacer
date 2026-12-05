import CryptoKit
import Foundation

package enum MiniMaxQuota {
    package enum Region: String, CaseIterable, Sendable {
        case en, cn
        package var matrixHost: String { self == .en ? "agent.minimax.io" : "agent.minimax.cn" }
        package var planHost: String { self == .en ? "platform.minimax.io" : "www.minimaxi.com" }
    }
    package struct Credential: Equatable, Sendable {
        package let region: Region
        package let token: String
        private static let salt = HMACSHA256.randomKey()
        package var scope: String {
            HMACSHA256.authenticationCode(message: Data((region.rawValue + "\n" + token).utf8), key: Self.salt).base64EncodedString()
        }
    }
    package struct Reading: Sendable {
        package let scope: String
        package let snapshot: QuotaSnapshot?
        package init(scope: String, snapshot: QuotaSnapshot?) { self.scope = scope; self.snapshot = snapshot }
    }

    package static func signedOut(_ state: Data) throws -> Bool {
        try JSONFieldView.document(state, maximumBytes: 32768).fields(["status"])["status"]?.matchesStringLiteral("anonymous") == true
    }

    package static func credential(state: Data, record: Data, region: Region, authHome: URL, now: Date) throws -> Credential {
        try credential(state: state, record: record, region: region, authPath: authHome.path, now: now)
    }

    package static func credential(state: Data, record: Data, region: Region, authPath: String, now: Date) throws -> Credential {
        let rejected = URLError(.userAuthenticationRequired)
        let s = try JSONFieldView.document(state, maximumBytes: 32768).fields()
        guard s["schemaVersion"]?.integer() == 2, s["buildEnv"]?.string() == "prod", s["region"]?.string() == region.rawValue,
              s["status"]?.string() == "authenticated", s["storeKind"]?.string() == "file",
              s["clientId"]?.string() == "mcode-public", s["audience"]?.string() == "agent-backend",
              let generation = s["generation"]?.integer(), generation >= 0 else { throw rejected }
        let account = Data(SHA256.hash(data: Data((authPath + "\0mcode-public").utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let key = "com.minimax.mcode.oauth.prod." + region.rawValue + "\0" + account
        let root = try JSONFieldView.document(record, maximumBytes: 65536).fields(["schemaVersion", "records"])
        guard root["schemaVersion"]?.integer() == 1, let entries = try root["records"]?.fields([key]),
              let value = try entries[key]?.fields(["schemaVersion","generation","tokenType","clientId","audience","scopes","expiresAtMs","accessToken"]),
              value["schemaVersion"]?.integer() == 1, value["generation"]?.integer() == generation, value["tokenType"]?.string() == "Bearer",
              value["clientId"]?.string() == "mcode-public", value["audience"]?.string() == "agent-backend",
              try value["scopes"]?.elements(maximumCount: 16).contains(where: { $0.matchesStringLiteral("agent.default") }) == true,
              let expiry = value["expiresAtMs"]?.number(), expiry / 1000 > now.timeIntervalSince1970,
              let token = value["accessToken"]?.string(limit: 16 * 1024), !token.isEmpty,
              token.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { throw rejected }
        return .init(region: region, token: token)
    }

    package enum Route: Sendable {
        case identity
        case workspace(user: String)
        case membership(user: String, workspace: Data)
        case remains(group: String)
        package var path: String {
            switch self {
            case .identity: "/v1/api/user/info"
            case .workspace: "/matrix/api/v1/user/get_user_extra_info"
            case .membership: "/matrix/api/v1/commerce/get_membership_info"
            case .remains: "/v1/api/openplatform/coding_plan/remains"
            }
        }
    }

    package struct Request: Sendable {
        package let url: URL
        package let method: String
        package let headers: [String: String]
        package let body: Data?
    }

    package static func makeRequest(_ route: Route, auth: Credential, at now: Date,
                                    timeZone: TimeZone = L10n.timeZone) throws -> Request {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.path = route.path
        var headers = ["Authorization": "Bearer " + auth.token, "Accept": "application/json", "Accept-Encoding": "identity"]
        let user: String
        let body: Data?
        switch route {
        case .identity:
            user = "0"
            body = nil
        case .workspace(let id):
            user = id
            body = Data("{}".utf8)
        case .membership(let id, let workspace):
            user = id
            body = workspace
        case .remains(let group):
            parts.host = auth.region.planHost
            parts.queryItems = [.init(name: "business", value: "Agent"), .init(name: "device_platform", value: "desktop")]
            headers["X-Group-Id"] = group
            guard let url = parts.url else { throw URLError(.badURL) }
            return Request(url: url, method: "GET", headers: headers, body: nil)
        }

        parts.host = auth.region.matrixHost
        let language = auth.region == .en ? "en" : "zh"
        let milliseconds = Int64(now.timeIntervalSince1970 * 1000)
        let seconds = String(milliseconds / 1000)
        let query = [
            ("device_platform", "web"), ("biz_id", "3"), ("app_id", "3001"), ("version_code", "22201"),
            ("unix", String(milliseconds)), ("timezone_offset", String(timeZone.secondsFromGMT(for: now))),
            ("sys_language", language), ("lang", language), ("device_id", "0"), ("user_id", user),
            ("client", "desktop"), ("region", auth.region.rawValue), ("is_desktop", "1")
        ]
        parts.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = parts.url, let search = parts.percentEncodedQuery else { throw URLError(.badURL) }

        // Matrix signing format from MiniMax's MIT-licensed CLI:
        // https://github.com/MiniMax-AI/minimax-code/blob/main/packages/tui/src/account/matrix-account-client.ts
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.!~*'()")
        guard let encoded = (route.path + "?" + search).addingPercentEncoding(withAllowedCharacters: allowed) else { throw URLError(.badURL) }
        let bodyText = String(decoding: body ?? Data(), as: UTF8.self)
        func md5(_ value: String) -> String { CompletionDismissalStore.hex(MD5.hash(value.utf8)) }
        headers["yy"] = md5(encoded + "_" + (bodyText.isEmpty ? "{}" : bodyText) + md5(String(milliseconds)) + "ooui")
        headers["x-timestamp"] = seconds
        headers["x-signature"] = md5(seconds + "I*7Cf%WZ#S&%1RlZJ&C2" + bodyText)
        headers["Content-Type"] = "application/json"
        return Request(url: url, method: body == nil ? "GET" : "POST", headers: headers, body: body)
    }

    private static func body(_ bytes: Data) throws -> JSONFieldView {
        let root = try JSONFieldView.document(bytes, maximumBytes: 128 << 10)
        let fields = try root.fields(["statusInfo", "base_resp", "data"])
        for (key, code) in [("statusInfo","code"), ("base_resp","status_code")] {
            if let status = fields[key] {
                let value = try status.fields([code])[code]?.integer()
                if value == 1_000_048 { throw URLError(.userAuthenticationRequired) }
                guard value == 0 else { throw URLError(.badServerResponse) }
            }
        }
        return fields["data"] ?? root
    }
    package static func fetch(now: @Sendable () -> Date, send: (Route) async throws -> Data) async throws -> QuotaSnapshot {
        let bad = URLError(.badServerResponse)
        let identity = try body(await send(.identity)).fields(["userInfo","user_info"])
        let user = try (identity["userInfo"] ?? identity["user_info"])?.fields(["realUserID","real_user_id"])
        guard let userID = (user?["realUserID"] ?? user?["real_user_id"])?.string(limit: 128), !userID.isEmpty else { throw bad }
        let workspaces = try body(await send(.workspace(user: userID))).fields(["workspaces"])["workspaces"]?.elements(maximumCount: 256)
        let personal = try workspaces?.compactMap { item -> [String: JSONFieldView]? in
            let fields = try item.fields(["workspace_type","workspace_id","op_group_id"])
            return fields["workspace_type"]?.integer() == 0 ? fields : nil
        }
        guard personal?.count == 1, let workspace = personal?.first, let id = workspace["workspace_id"] else { throw bad }
        let workspaceID: Any
        if let value = id.string(limit: 128), !value.isEmpty { workspaceID = value }
        else if let value = id.integer(), value >= 0 { workspaceID = value }
        else { throw bad }
        let data = try JSONSerialization.data(withJSONObject: ["workspace_id": workspaceID], options: [.withoutEscapingSlashes])
        let membership = try body(await send(.membership(user: userID, workspace: data))).fields(
            ["op_group_id","has_token_plan","token_plan_tier","op_credit_summary","opcredit_balance"])
        let creditField = try membership["op_credit_summary"]?.fields(["total_remaining_amount"])["total_remaining_amount"] ?? membership["opcredit_balance"]
        let amount = creditField?.string(limit: 64) ?? creditField?.number().map { String($0) }
        let credits = amount.flatMap { raw -> CreditBalance? in
            let balance = CreditBalance(hasCredits: true, unlimited: false, balance: raw)
            return balance.amount.map { $0 >= 0 } == true ? balance : nil
        }
        let plan = membership["token_plan_tier"]?.string(limit: 64)
        let windows: [QuotaWindow]
        if membership["has_token_plan"]?.boolean() == false { windows = [] }
        else {
            guard let group = (workspace["op_group_id"] ?? membership["op_group_id"])?.string(limit: 256),
                  !group.isEmpty, group.utf8.allSatisfy({ (33...126).contains($0) }) else { throw bad }
            windows = try decodeWindows(await send(.remains(group: group)), at: now())
        }

        return .init(buckets: [.init(id: "minimax-code", name: nil, plan: plan, windows: windows, credits: credits)],
                     capturedAt: now(), accountScope: nil, resetCredits: nil)
    }

    static func decodeWindows(_ data: Data, at now: Date) throws -> [QuotaWindow] {
        let root = try body(data).fields(["model_remains"])
        let models = try root["model_remains"]?.elements(maximumCount: 256)
        guard let model = try models?.first(where: { try $0.fields(["model_name"])["model_name"]?.string(limit: 64)?.lowercased() == "general" })
        else { throw URLError(.badServerResponse) }
        let f = try model.fields()
        let windows = ["interval", "weekly"].compactMap { kind -> QuotaWindow? in
            let prefix = "current_" + kind
            let unlimited = f[prefix + "_status"]?.integer() == 3
            let percent: Double?
            if unlimited { percent = nil }
            else if let explicit = f[prefix + "_remaining_percent"] { guard let value = explicit.number() else { return nil }; percent = value }
            else if let total = f[prefix + "_total_count"]?.number(), total > 0, let remaining = f[prefix + "_usage_count"]?.number() {
                percent = remaining / total * 100
            } else { return nil }
            if let percent, !(0...100).contains(percent) { return nil }
            let weekly = kind == "weekly"
            let end = f[weekly ? "weekly_end_time" : "end_time"]?.number()
            let duration = f[weekly ? "weekly_remains_time" : "remains_time"]?.number()
            let reset = end.flatMap { (1...253402300799999).contains($0) ? Date(timeIntervalSince1970: $0 / 1000) : nil }
                ?? duration.flatMap { (0...366 * 86_400_000).contains($0) ? now.addingTimeInterval($0 / 1000) : nil }
            return .init(id: "minimax-code/" + (weekly ? "weekly" : "fiveHour"), usedPercent: percent.map { 100 - $0 },
                         durationMinutes: weekly ? 10080 : 300, resetsAt: reset, unlimited: unlimited ? true : nil)
        }
        guard !windows.isEmpty else { throw URLError(.badServerResponse) }
        return windows
    }
}

actor MiniMaxQuotaCoordinator: LocalHarnessQuotaCoordinator {
    private let home: URL
    private let read: @Sendable (URL) async throws -> MiniMaxQuota.Reading
    private let clock: @Sendable () -> Date
    private let output: LocalQuotaOutput
    private let generation = QuotaWorkGeneration()
    private let revision: UInt64
    private var scope: String?
    private var state = LocalHarnessQuotaState()

    init(home: URL, read: @escaping @Sendable (URL) async throws -> MiniMaxQuota.Reading, clock: @escaping @Sendable () -> Date,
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
            guard let snapshot = reading.snapshot else { throw URLError(.badServerResponse) }
            state.snapshot = snapshot
            state.failures = 0; state.error = nil
        } catch {
            if (error as? URLError)?.code == .userAuthenticationRequired { state.snapshot = nil }
            state.error = L10n.text("minimax-code.quota.unavailable"); state.failures = min(4, state.failures + 1)
        }
        state.refreshing = false
        if generation.contains(revision), !Task.isCancelled { await output(state, []) }
    }
}
