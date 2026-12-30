import Foundation
import CryptoKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One read against one signed-in profile. The host owns credential storage, cancellation
/// and the cookie jar. Windows drives the same steps through its in-process Swift bridge.
public final class NativeAccountRead {
    public struct Wallet: Encodable, Sendable {
        public let state = "ok"
        public let sessionFingerprint: String
        let normal, bonus, normalUSD, bonusUSD: [String]
        let otherCurrency: Bool
        let estimation: String?
        let alertEnabled, alertEnabledUSD: Bool
        let alertBound, alertBoundUSD: String?

        public func balance(at now: Date) throws -> DeepSeekBalance {
            try DeepSeekBalance.web(["state": state, "sessionFingerprint": sessionFingerprint,
                "normal": normal, "bonus": bonus, "otherCurrency": otherCurrency, "estimation": estimation as Any,
                "alertEnabled": alertEnabled, "alertBound": alertBound as Any,
                "normalUSD": normalUSD, "bonusUSD": bonusUSD, "alertEnabledUSD": alertEnabledUSD, "alertBoundUSD": alertBoundUSD as Any], at: now)
        }
    }

    public struct DetailRequest: Encodable, Sendable {
        public let path, body: String
        public let headers: [String: String]
    }

    public struct Step: Encodable, Sendable {
        public enum State: String, Encodable, Sendable { case request, ready, unauthorized, browser, invalid, offline }
        public let state: State
        public var path: String?
        public var headers: [String: String]?
        public var body: String?
        public var parallelDetail: DetailRequest?
        public var wallet: Wallet?
        public var credits: HarnessAccountCredits?
    }

    public let origin: URL
    private let token: String?
    private let selectedAccount: String?
    private let alert, alertUSD: String?
    private let china: Bool
    private let now: Date
    private var workBuddyHeaders: [String: String] = [:]
    private var bill: WorkBuddyNativeBill?
    private var pendingDetails: [(kind: String, codes: [String])] = []
    private var detailCodes: [String] = []
    private var rows: [[String: Any]] = []
    private enum Resource { case wallet, accounts, enterprise, summary, details }
    private var resource: Resource
    public private(set) var step: Step

    public init(deepSeekToken: String, alertBound: String?, alertBoundUSD: String? = nil, now: Date = Date()) {
        origin = DeepSeekWebScripts.origin
        token = deepSeekToken; alert = alertBound; alertUSD = alertBoundUSD; self.now = now
        selectedAccount = nil; china = false; resource = .wallet
        guard (8...16384).contains(deepSeekToken.utf8.count),
              deepSeekToken.utf8.allSatisfy({ (33...126).contains($0) }) else {
            step = .init(state: .browser); return
        }
        step = .init(state: .request, path: "/api/v0/users/get_user_summary",
            headers: ["Authorization": "Bearer " + deepSeekToken, "x-client-platform": "web", "x-client-version": "1.0.0"])
    }

    public init(workBuddyChina: Bool, selectedAccount: String?, userAgent: String?, now: Date = Date()) {
        china = workBuddyChina; self.selectedAccount = selectedAccount; self.now = now
        origin = WorkBuddyHarness.accountCredits(workBuddyChina ? .china : .international).sites[0].url
        token = nil; alert = nil; alertUSD = nil; resource = .accounts
        // WorkBuddy binds the session cookies to the browser's exact User-Agent.
        guard let userAgent, (1...512).contains(userAgent.utf8.count),
              userAgent.utf8.allSatisfy({ (0x20...0x7E).contains($0) }),
              !userAgent.hasPrefix(" "), !userAgent.hasSuffix(" ") else {
            step = .init(state: .browser); return
        }
        let headers = ["User-Agent": userAgent]
        workBuddyHeaders = headers
        step = .init(state: .request, path: "/console/accounts", headers: headers)
    }

    /// Use a private non-redirecting transport. For WorkBuddy, attach this edition's cookies
    /// and save rotations only from HTTP 200 JSON responses without a challenge header.
    public func read(transport: @escaping ClaudeWebQuotaClient.Transport) async throws -> Step {
        while step.state == .request, let path = step.path {
            try Task.checkCancellation()
            let request = makeRequest(path: path, body: step.body, headers: step.headers)
            if let detail = step.parallelDetail {
                let other = makeRequest(path: detail.path, body: detail.body, headers: detail.headers)
                async let first = Self.fetch(request, transport: transport)
                async let second = Self.fetch(other, transport: transport)
                let replies = await (first, second)
                try Task.checkCancellation()
                apply(replies.0)
                if step.state == .request { apply(replies.1) }
            } else {
                let reply = await Self.fetch(request, transport: transport)
                try Task.checkCancellation()
                apply(reply)
            }
        }
        try Task.checkCancellation()
        return step
    }

    private func makeRequest(path: String, body: String?, headers: [String: String]?) -> URLRequest {
        var request = URLRequest(url: origin.appendingPathComponent(String(path.dropFirst())), cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = resource == .details ? 3.5 : ProviderQuotaRefreshPolicy.replyTimeout
        request.allHTTPHeaderFields = headers
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"; request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private static func fetch(_ request: URLRequest, transport: ClaudeWebQuotaClient.Transport) async -> Result<(Data, HTTPURLResponse), Error> {
        do { return .success(try await transport(request)) }
        catch { return .failure(error) }
    }

    private func apply(_ reply: Result<(Data, HTTPURLResponse), Error>) {
        switch reply {
        case let .success((data, response)):
            receive(status: response.statusCode, contentType: response.mimeType,
                    challenge: response.value(forHTTPHeaderField: "x-amzn-waf-action") != nil ||
                        response.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge",
                    authenticate: response.value(forHTTPHeaderField: "WWW-Authenticate") != nil, data: data)
        case .failure:
            transportFailed()
        }
    }

    public func transportFailed() {
        guard step.state == .request else { return }
        switch resource {
        case .details: nextDetail()
        case .accounts: personalSummary()
        default: step = .init(state: .offline)
        }
    }

    public func receive(status: Int, contentType: String?, challenge: Bool, authenticate: Bool, data: Data) {
        guard step.state == .request else { return }
        if status == 408 || status == 429 || (500..<600).contains(status) { transportFailed(); return }
        if challenge { step = .init(state: .browser); return }
        if status == 401 || (status == 403 && authenticate) { step = .init(state: .unauthorized); return }
        if (300..<400).contains(status) { step = .init(state: .browser); return }
        guard status == 200 || status == 403 else { transportFailed(); return }
        guard data.count <= 262144 else {
            if status == 403 { step = .init(state: .browser) }
            else { transportFailed() }
            return
        }
        let document = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        let root = document as? [String: Any] ?? [:]
        let payload = root["data"] as? [String: Any] ?? [:]
        let errorFields: [Any?] = [root["message"], root["msg"], root["detail"], payload["biz_msg"], root["code"],
                                   payload["biz_code"], root["error"], (root["error"] as? [String: Any])?["code"]]
        let codes = Set(errorFields.compactMap { ($0 as? String)?.lowercased() ?? ($0 as? NSNumber)?.stringValue })
        if codes.contains("401") || (resource == .wallet && !codes.isDisjoint(with: ["40002", "40003"])) ||
            (status == 403 && !codes.isDisjoint(with: ["unauthorized", "invalid_token", "invalid token", "token_expired", "not_authenticated", "not authenticated"])) {
            step = .init(state: .unauthorized); return
        }
        if status == 403 || document == nil { step = .init(state: .browser); return }
        if resource != .wallet && !(contentType?.lowercased().contains("application/json") ?? false) {
            transportFailed(); return
        }
        switch resource {
        case .wallet:
            guard let data = payload["biz_data"] as? [String: Any], let token else { step = .init(state: .invalid); return }
            let normal = data["normal_wallets"] as? [[String: Any]] ?? []
            let bonus = data["bonus_wallets"] as? [[String: Any]] ?? []
            func money(_ value: Any?) -> String? {
                if let n = value as? NSNumber, n === NSNumber(value: true) || n === NSNumber(value: false) { return nil }
                return DeepSeekBalance.amount(value).map { String($0) }
            }
            func amounts(_ list: [[String: Any]], _ currency: String) -> [String] {
                list.filter { $0["currency"] as? String == currency }.compactMap { money($0["balance"]) }
            }
            let fingerprint = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
            let wallet = Wallet(sessionFingerprint: fingerprint, normal: amounts(normal, "CNY"), bonus: amounts(bonus, "CNY"),
                normalUSD: amounts(normal, "USD"), bonusUSD: amounts(bonus, "USD"),
                otherCurrency: (normal + bonus).compactMap { $0["currency"] as? String }.contains { !$0.isEmpty && $0 != "CNY" && $0 != "USD" },
                estimation: money(data["total_available_token_estimation"]), alertEnabled: alert != nil, alertEnabledUSD: alertUSD != nil,
                alertBound: alert, alertBoundUSD: alertUSD)
            step = .init(state: .ready, wallet: wallet)
        case .accounts:
            let list = payload["accounts"] as? [[String: Any]] ?? []
            guard (1...64).contains(list.count) else { personalSummary(); return }
            let selected = selectedAccount.flatMap { id in list.first {
                $0[$0["type"] as? String == "personal" ? "uid" : "enterpriseId"] as? String == id
            } }
            let chosen = selected ?? list.first {
                if let text = $0["lastLogin"] as? String { return !text.isEmpty }
                return ($0["lastLogin"] as? NSNumber)?.boolValue == true
            } ?? list[0]
            guard let id = chosen["enterpriseId"] as? String,
                  id.range(of: #"^[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil else { personalSummary(); return }
            resource = .enterprise
            var headers = workBuddyHeaders
            headers["X-Enterprise-Id"] = id
            step = .init(state: .request, path: "/billing/meter/get-enterprise-user-usage", headers: headers, body: "{}")
        case .enterprise:
            let credits = WorkBuddyNativeBill.enterprise(root, china: china, now: now)
            step = .init(state: credits == nil ? .invalid : .ready, credits: credits)
        case .summary:
            guard let bill = WorkBuddyNativeBill(root, china: china, now: now) else { step = .init(state: .invalid); return }
            self.bill = bill; pendingDetails = bill.details
            nextDetail()
        case .details:
            rows += WorkBuddyNativeBill.detailRows(root, codes: detailCodes)
            nextDetail()
        }
    }

    private func personalSummary() {
        resource = .summary
        step = .init(state: .request, path: "/billing/meter/get-user-resource-summary", headers: workBuddyHeaders, body: "{}")
    }

    private func nextDetail() {
        guard !pendingDetails.isEmpty else {
            step = .init(state: .ready, credits: bill?.credits(rows: rows))
            return
        }
        func request(_ detail: (kind: String, codes: [String])) -> DetailRequest? {
            // Package codes have already passed the site's alphanumeric allowlist.
            let fields: [String: Any] = ["PageNumber": 1, "PageSize": 24, "Status": [0, 3], "PackageCodes": detail.codes, "OnlyValidPeriod": true]
            guard let data = try? JSONSerialization.data(withJSONObject: fields) else { return nil }
            return .init(path: "/billing/meter/get-user-resource-\(detail.kind)-packages",
                         body: String(decoding: data, as: UTF8.self), headers: workBuddyHeaders)
        }
        let detail = pendingDetails.removeFirst()
        guard let first = request(detail) else { step = .init(state: .invalid); return }
        resource = .details; detailCodes = detail.codes
        step = .init(state: .request, path: first.path, headers: first.headers, body: first.body,
                     parallelDetail: pendingDetails.first.flatMap(request))
    }
}
