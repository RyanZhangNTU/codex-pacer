import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The DeepSeek platform wallet. Granted credit is spent first.
public struct DeepSeekBalance: Equatable, Sendable {
    public enum Source: String, Sendable { case web, apiKey }
    private struct Wallet: Equatable, Sendable {
        let total: Double
        let granted, alertBound: Double?
    }
    private var wallet: Wallet
    private var alternate: Wallet?
    public private(set) var currency: DeepSeekCurrency
    public var total: Double { wallet.total }
    public var granted: Double? { wallet.granted }
    /// False when the platform reports that requests can no longer be paid.
    public let available: Bool
    /// The platform's own estimate of the tokens the balance buys (web only).
    public let tokenEstimation: Double?
    /// The alert line set on the platform, when enabled there (web only).
    public var alertBound: Double? { wallet.alertBound }
    public let capturedAt: Date
    public let source: Source
    /// The existing page-token digest, kept only in memory until HMAC binding.
    public let sessionFingerprint: String?
    public init(total: Double, granted: Double? = nil, available: Bool = true, tokenEstimation: Double? = nil,
                alertBound: Double? = nil, capturedAt: Date, source: Source, sessionFingerprint: String? = nil,
                currency: DeepSeekCurrency = .cny) {
        wallet = Wallet(total: total, granted: granted, alertBound: alertBound)
        self.currency = currency; self.available = available; self.tokenEstimation = tokenEstimation
        self.capturedAt = capturedAt; self.source = source; self.sessionFingerprint = sessionFingerprint
    }
    public var isExhausted: Bool { !available || total <= 0.005 }
    public func isStale(at now: Date) -> Bool { now.timeIntervalSince(capturedAt) > 600 }

    public static func sessionIdentity(_ raw: Any?) -> String? {
        guard let value = raw as? String, value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return value
    }

    package static func amount(_ value: Any?) -> Double? {
        let number: Double?
        switch value {
        case let text as String: number = Double(text.trimmingCharacters(in: .whitespaces))
        case let value as NSNumber: number = value.doubleValue
        default: number = nil
        }
        return number.flatMap { $0.isFinite && $0 >= 0 && $0 < 1e9 ? $0 : nil }
    }

    // A tie can only be resolved after the coordinator has verified the account.
    private static func select(_ wallets: [DeepSeekCurrency: Wallet], available: Bool? = nil, estimation: Double? = nil,
                               at date: Date, source: Source, fingerprint: String? = nil) throws -> Self {
        let funded = wallets.filter { $0.value.total > 0 }
        let choices = funded.isEmpty ? wallets : funded
        let currency: DeepSeekCurrency = choices[.cny] == nil ? .usd : .cny
        guard let wallet = choices[currency] else { throw DeepSeekBalanceError.invalidReply }
        var result = Self(total: wallet.total, granted: wallet.granted, available: available ?? (wallet.total > 0),
            tokenEstimation: estimation, alertBound: wallet.alertBound, capturedAt: date, source: source,
            sessionFingerprint: fingerprint, currency: currency)
        if choices.count == 2 { result.alternate = choices[.usd] }
        return result
    }

    func preferring(_ previous: DeepSeekCurrency) -> Self {
        guard previous != currency, let alternate else { return self }
        var result = self
        result.currency = previous
        result.wallet = alternate
        result.alternate = wallet
        return result
    }

    public static func api(_ data: Data, at date: Date = Date()) throws -> Self {
        guard data.count <= 64 * 1024, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let infos = object["balance_infos"] as? [[String: Any]], !infos.isEmpty else { throw DeepSeekBalanceError.invalidReply }
        var wallets: [DeepSeekCurrency: Wallet] = [:]
        for info in infos {
            guard let code = info["currency"] as? String, let currency = DeepSeekCurrency(rawValue: code.lowercased()) else { continue }
            guard let total = amount(info["total_balance"]) else { throw DeepSeekBalanceError.invalidReply }
            wallets[currency] = Wallet(total: total, granted: amount(info["granted_balance"]), alertBound: nil)
        }
        guard !wallets.isEmpty else { throw DeepSeekBalanceError.unsupportedCurrency }
        return try select(wallets, available: object["is_available"] as? Bool, at: date, source: .apiKey)
    }

    public static func web(_ reply: [String: Any], at date: Date = Date()) throws -> Self {
        switch reply["state"] as? String {
        case "signedOut": throw DeepSeekBalanceError.signedOut
        case "challenge": throw DeepSeekBalanceError.challenge
        case "ok": break
        default: throw DeepSeekBalanceError.invalidReply
        }
        let fingerprint: String?
        if let raw = reply["sessionFingerprint"] {
            guard let verified = sessionIdentity(raw) else { throw DeepSeekBalanceError.invalidReply }
            fingerprint = verified
        } else { fingerprint = nil }
        var wallets: [DeepSeekCurrency: Wallet] = [:]
        for currency in DeepSeekCurrency.allCases {
            let suffix = currency == .usd ? "USD" : ""
            let normal = (reply["normal" + suffix] as? [Any] ?? []).compactMap(amount)
            let bonus = (reply["bonus" + suffix] as? [Any] ?? []).compactMap(amount)
            guard !normal.isEmpty || !bonus.isEmpty else { continue }
            let granted = bonus.reduce(0, +)
            let alert = reply["alertEnabled" + suffix] as? Bool == true ? amount(reply["alertBound" + suffix]) : nil
            wallets[currency] = Wallet(total: normal.reduce(0, +) + granted, granted: granted, alertBound: alert)
        }
        if wallets.isEmpty, reply["otherCurrency"] as? Bool == true { throw DeepSeekBalanceError.unsupportedCurrency }
        return try select(wallets, estimation: amount(reply["estimation"]), at: date, source: .web, fingerprint: fingerprint)
    }
}

public enum DeepSeekBalanceError: Error, LocalizedError, Equatable {
    case signedOut, missingKey, invalidKey, challenge, unsupportedCurrency, invalidReply, connectionFailed, timedOut, unavailable
    public var errorDescription: String? {
        switch self {
        case .signedOut: L10n.text("deepseek.balance.signed_out")
        case .missingKey: L10n.text("deepseek.balance.missing_key")
        case .invalidKey: L10n.text("deepseek.balance.invalid_key")
        case .challenge: L10n.text("deepseek.balance.challenge")
        case .unsupportedCurrency: L10n.text("deepseek.balance.currency")
        case .invalidReply: L10n.text("deepseek.balance.invalid_reply")
        case .connectionFailed: L10n.text("deepseek.balance.connection_failed")
        case .timedOut: L10n.text("deepseek.balance.timed_out")
        case .unavailable: L10n.text("deepseek.balance.unavailable")
        }
    }
    /// Signing in again or replacing the key is the only fix.
    public var needsConnection: Bool { [.signedOut, .missingKey, .invalidKey, .challenge].contains(self) }
}

/// A user-supplied balance key. Storage is supplied by the host.
public struct DeepSeekAPIKeyStore: Sendable {
    private let store: any PlatformCredentialStore
    public init(store: any PlatformCredentialStore) { self.store = store }
    public static func validated(_ raw: String) -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.utf8.count >= 16, key.utf8.count <= 256,
              key.range(of: #"^[A-Za-z0-9._-]+\z"#, options: .regularExpression) != nil else { return nil }
        return key
    }
    public func read() -> String? {
        store.read().flatMap { String(data: $0, encoding: .utf8) }.flatMap(Self.validated)
    }
    public var hasKey: Bool { store.exists }
    @discardableResult public func save(_ raw: String) -> Bool {
        guard let key = Self.validated(raw) else { return false }
        return store.save(Data(key.utf8))
    }
    public func remove() { store.remove() }
}

public enum DeepSeekAPIBalanceClient {
    static let endpoint = URL(string: "https://api.deepseek.com/user/balance")!
    public static func read(key: String, session: URLSession = .shared, now: @Sendable () -> Date = { Date() }) async throws -> DeepSeekBalance {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: ProviderQuotaRefreshPolicy.replyTimeout)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw (error as? URLError)?.code == .timedOut ? DeepSeekBalanceError.timedOut : DeepSeekBalanceError.connectionFailed }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return try DeepSeekBalance.api(data, at: now())
        case 401, 403: throw DeepSeekBalanceError.invalidKey
        case 402: throw DeepSeekBalanceError.unavailable
        default: throw DeepSeekBalanceError.connectionFailed
        }
    }
}
