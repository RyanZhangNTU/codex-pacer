import Foundation
import PacerCore

public struct MacAccountCredential: Codable, Sendable {
    public var token: String?
    public var alertBound: String?
    public var alertBoundUSD: String?
    public var selectedAccount: String?
    public var cookies: [MacAccountCookie]
    public let userAgent: String?
    var rotated = false
    var browserOnly = false
    var browserUntil: Date?

    public init(token: String? = nil, alertBound: String? = nil, alertBoundUSD: String? = nil, selectedAccount: String? = nil,
                cookies: [MacAccountCookie] = [], userAgent: String? = nil) {
        self.token = token
        self.alertBound = alertBound
        self.alertBoundUSD = alertBoundUSD
        self.selectedAccount = selectedAccount
        self.cookies = cookies
        self.userAgent = Self.validatedUserAgent(userAgent)
    }

    static func validatedUserAgent(_ value: String?) -> String? {
        guard let value, (1...512).contains(value.utf8.count),
              value.utf8.allSatisfy({ (0x20...0x7E).contains($0) }),
              !value.hasPrefix(" "), !value.hasSuffix(" ") else { return nil }
        return value
    }
}

/// Serializes native reads and WebKit handoffs for one profile. Each await is
/// followed by a generation check before the result can change the credential.
@MainActor
public final class MacNativeAccountSession<Value: Sendable> {
    public enum Reading: Sendable {
        case ready(Value), signedOut, offline, invalid
    }

    public enum BrowserReason: Equatable {
        case fallback, confirmUnauthorized
    }

    public typealias Extract = @MainActor () async throws -> MacAccountCredential?
    public typealias Browser = @MainActor (BrowserReason) async throws -> Reading
    public typealias RestoreCookies = @MainActor ([MacAccountCookie]) async throws -> Void

    private static var credentialLimit: Int { 512 * 1024 }
    private let store: any PlatformCredentialStore
    private let transport: ClaudeWebQuotaClient.Transport
    private let now: () -> Date
    private let makeRead: (MacAccountCredential, Date) -> NativeAccountRead
    private let project: (NativeAccountRead.Step, Date) throws -> Reading
    private let sendsCookies: Bool
    private var active: Task<Reading, Error>?
    private var generation: UInt64 = 0

    private init(store: any PlatformCredentialStore, transport: @escaping ClaudeWebQuotaClient.Transport,
                 now: @escaping () -> Date, sendsCookies: Bool,
                 makeRead: @escaping (MacAccountCredential, Date) -> NativeAccountRead,
                 project: @escaping (NativeAccountRead.Step, Date) throws -> Reading) {
        self.store = store
        self.transport = transport
        self.now = now
        self.sendsCookies = sendsCookies
        self.makeRead = makeRead
        self.project = project
    }

    public convenience init(deepSeekStore store: any PlatformCredentialStore,
                            transport: @escaping ClaudeWebQuotaClient.Transport = MacNativeAccountHTTP.transport,
                            now: @escaping () -> Date = { Date() }) where Value == DeepSeekBalance {
        self.init(store: store, transport: transport, now: now, sendsCookies: false, makeRead: { credential, date in
            NativeAccountRead(deepSeekToken: credential.token ?? "", alertBound: credential.alertBound,
                              alertBoundUSD: credential.alertBoundUSD, now: date)
        }, project: { step, date in
            guard let wallet = step.wallet else { return .invalid }
            return .ready(try wallet.balance(at: date))
        })
    }

    public convenience init(workBuddyStore store: any PlatformCredentialStore, china: Bool,
                            transport: @escaping ClaudeWebQuotaClient.Transport = MacNativeAccountHTTP.transport,
                            now: @escaping () -> Date = { Date() }) where Value == HarnessAccountCredits {
        self.init(store: store, transport: transport, now: now, sendsCookies: true, makeRead: { credential, date in
            NativeAccountRead(workBuddyChina: china, selectedAccount: credential.selectedAccount,
                              userAgent: credential.userAgent, now: date)
        }, project: { step, date in
            guard let credits = step.credits, credits.reading(at: date) != nil else { return .invalid }
            return .ready(credits)
        })
    }

    public func cancel() {
        generation &+= 1
        active?.cancel()
    }

    public func clear() {
        cancel()
        store.remove()
    }

    /// Drain any WebKit cookie writes before erasing the profile itself.
    public func waitForRead() async { _ = await active?.result }

    public func capture(extract: @escaping Extract) async throws {
        _ = try await serialized { owner in
            _ = try await self.extractCredential(extract, owner: owner)
            return .invalid
        }
    }

    public func read(extract: @escaping Extract, browser: @escaping Browser,
                     restoreCookies: @escaping RestoreCookies = { _ in }) async throws -> Reading {
        try await serialized { owner in
            try await self.read(owner: owner, extract: extract, browser: browser, restoreCookies: restoreCookies)
        }
    }

    private func serialized(_ run: @escaping @MainActor (UInt64) async throws -> Reading) async throws -> Reading {
        let owner = generation
        while let active {
            try check(owner)
            _ = await active.result
        }
        try check(owner)
        let task = Task { @MainActor in
            defer { active = nil }
            try check(owner)
            return try await run(owner)
        }
        active = task
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try check(owner)
            return result
        } onCancel: { task.cancel() }
    }

    private func check(_ owner: UInt64) throws {
        try Task.checkCancellation()
        guard generation == owner else { throw CancellationError() }
    }

    private func read(owner: UInt64, extract: Extract, browser: Browser, restoreCookies: RestoreCookies) async throws -> Reading {
        var credential = load()
        let wasInBrowserMode = credential?.browserOnly == true
        if let saved = credential, saved.browserOnly {
            let current = try await restore(saved, using: restoreCookies, owner: owner)
            if let until = current.browserUntil, until > now() {
                if saved.rotated { save(current) }
                return try await readInBrowser(browser, owner: owner)
            }
            store.remove()
            credential = nil
        }
        if credential == nil {
            do {
                credential = try await extractCredential(extract, owner: owner)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try check(owner)
            }
        }
        // An empty profile or an unreadable credential can still be checked by the
        // browser. Only a native rejection followed by a valid browser read starts a cooldown.
        guard var current = credential else { return try await readInBrowser(browser, owner: owner) }

        let attempts = wasInBrowserMode ? 1 : 2
        for attempt in 0..<attempts {
            let date = now()
            let (step, updated) = try await readNative(current, at: date, owner: owner)
            switch step.state {
            case .ready: return try project(step, date)
            case .offline: return .offline
            case .invalid, .request: return .invalid
            case .browser:
                let fallback = enterBrowserMode(retaining: updated)
                if fallback.rotated { save(try await restore(fallback, using: restoreCookies, owner: owner)) }
                return try await readInBrowser(browser, owner: owner)
            case .unauthorized:
                _ = try await restore(updated, using: restoreCookies, owner: owner)
                store.remove()
                if attempt + 1 < attempts {
                    do {
                        if let replacement = try await extractCredential(extract, owner: owner) {
                            current = replacement
                            continue
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // The browser can still confirm the session after a failed extraction.
                        try check(owner)
                    }
                }
            }
            break
        }
        return try await readInBrowser(browser, owner: owner, confirmingUnauthorized: true)
    }

    private func readNative(_ credential: MacAccountCredential, at date: Date, owner: UInt64) async throws
        -> (NativeAccountRead.Step, MacAccountCredential) {
        let reader = makeRead(credential, date)
        let transport = self.transport
        let jar = sendsCookies ? MacAccountCookieJar(credential, origin: reader.origin) : nil
        let step = try await reader.read { request in
            let prepared = try await self.prepare(request, jar: jar, owner: owner)
            try Task.checkCancellation()
            let (data, response) = try await transport(prepared)
            try await self.storeRotation(response, request: request, jar: jar, owner: owner)
            return (data, response)
        }
        try check(owner)
        return (step, jar?.credential ?? credential)
    }

    private func prepare(_ request: URLRequest, jar: MacAccountCookieJar?, owner: UInt64) throws -> URLRequest {
        try check(owner)
        return jar?.attach(to: request, at: now()) ?? request
    }

    private func storeRotation(_ response: HTTPURLResponse, request: URLRequest, jar: MacAccountCookieJar?,
                               owner: UInt64) throws {
        try check(owner)
        if let jar, jar.receive(response, for: request, at: now()) { save(jar.credential) }
    }

    private func restore(_ credential: MacAccountCredential, using restoreCookies: RestoreCookies, owner: UInt64)
        async throws -> MacAccountCredential {
        guard credential.rotated else { return credential }
        try await restoreCookies(credential.cookies)
        try check(owner)
        // Once the browser has the current cookies it owns subsequent rotations.
        var restored = MacAccountCredential()
        restored.browserOnly = credential.browserOnly
        restored.browserUntil = credential.browserUntil
        return restored
    }

    private func readInBrowser(_ browser: Browser, owner: UInt64, confirmingUnauthorized: Bool = false) async throws -> Reading {
        let result = try await browser(confirmingUnauthorized ? .confirmUnauthorized : .fallback)
        try check(owner)
        switch result {
        case .signedOut: store.remove()
        case .ready where confirmingUnauthorized: enterBrowserMode()
        default: break
        }
        return result
    }

    @discardableResult
    private func enterBrowserMode(retaining credential: MacAccountCredential = .init()) -> MacAccountCredential {
        var fallback = credential.rotated ? credential : MacAccountCredential()
        fallback.browserOnly = true
        fallback.browserUntil = now().addingTimeInterval(24 * 60 * 60)
        save(fallback)
        return fallback
    }

    private func extractCredential(_ extract: Extract, owner: UInt64) async throws -> MacAccountCredential? {
        let credential = try await extract()
        try check(owner)
        if let credential { save(credential) } else { store.remove() }
        return credential
    }

    private func load() -> MacAccountCredential? {
        guard let data = store.read(), data.count <= Self.credentialLimit else { return nil }
        return try? JSONDecoder().decode(MacAccountCredential.self, from: data)
    }

    private func save(_ credential: MacAccountCredential) {
        guard let data = try? JSONEncoder().encode(credential), data.count <= Self.credentialLimit,
              store.save(data) else {
            store.remove()
            return
        }
    }
}
