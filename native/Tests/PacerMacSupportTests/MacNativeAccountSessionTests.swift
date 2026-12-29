import Foundation
import XCTest
import PacerCore
@testable import PacerMacSupport

@MainActor
final class MacNativeAccountSessionTests: XCTestCase {
    private let day: TimeInterval = 24 * 60 * 60
    private let date = Date(timeIntervalSince1970: 1_800_000_000)
    private let userAgent = "PacerFixture/1.0 (WebKit)"

    func testReadyUsesSavedCredentialWithoutOpeningBrowserAndKeepsHistoryIdentity() async throws {
        let fixture = try Fixture(saved: .init(token: "fixture-token", alertBound: "4.5"), replies: [.wallet])
        let result = try await fixture.read()
        XCTAssertEqual(result.total, 12)
        XCTAssertEqual(result.alertBound, 4.5)
        XCTAssertEqual(fixture.extractions, 0)
        XCTAssertEqual(fixture.browserReasons, [])
        let browserBalance = try DeepSeekBalance.web([
            "state": "ok", "normal": ["12"],
            "sessionFingerprint": "d07f963c2bb7a3cc74a910e51ca0075b194da412a93737881f105a55156a988f"
        ], at: date)
        let salt = DeepSeekHistoryCredential(loadSalt: { Data(repeating: 7, count: 32) }, saveSalt: { _ in })
        let nativeTag = try salt.fingerprint(source: result.source, identity: XCTUnwrap(result.sessionFingerprint))
        let browserTag = try salt.fingerprint(source: browserBalance.source, identity: XCTUnwrap(browserBalance.sessionFingerprint))
        XCTAssertNotNil(nativeTag)
        XCTAssertEqual(nativeTag, browserTag)
    }

    func testNativeDollarReadingRestoresTheDollarAlert() async throws {
        let reply = Reply(status: 200, body: #"{"data":{"biz_data":{"normal_wallets":[{"currency":"USD","balance":"8.40"}]}}}"#)
        let fixture = try Fixture(saved: .init(token: "fixture-token", alertBound: "10", alertBoundUSD: "3.50"), replies: [reply])
        let result = try await fixture.read()
        XCTAssertEqual(result.currency, .usd)
        XCTAssertEqual(result.total, 8.4)
        XCTAssertEqual(result.alertBound, 3.5)
        XCTAssertEqual(fixture.extractions, 0)
    }

    func testUnauthorizedDeletesCredentialAndRetriesWithFreshExtraction() async throws {
        let fixture = try Fixture(saved: .init(token: "fixture-old"), replies: [.unauthorized, .wallet])
        let result = try await fixture.read()
        XCTAssertEqual(result.total, 12)
        XCTAssertEqual(fixture.extractions, 1)
        XCTAssertEqual(fixture.browserReasons, [])
        XCTAssertEqual(fixture.store.credential?.token, "fixture-new")
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer fixture-old", "Bearer fixture-new"])
    }

    func testInitialExtractionErrorFallsBackWithoutSavingBrowserMode() async throws {
        let fixture = try Fixture(replies: [])
        let result = try await fixture.read(extractionError: CocoaError(.fileReadUnknown))
        XCTAssertEqual(result.total, 24)
        XCTAssertEqual(fixture.extractions, 1)
        XCTAssertEqual(fixture.browserReasons, [.fallback])
        XCTAssertNil(fixture.store.read())
        let requests = await fixture.transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testInitialExtractionCancellationSkipsBrowserFallback() async throws {
        let fixture = try Fixture(replies: [])
        do {
            _ = try await fixture.read(extractionError: CancellationError())
            XCTFail("Expected extraction cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(fixture.extractions, 1)
        XCTAssertTrue(fixture.browserReasons.isEmpty)
    }

    func testTwoUnauthorizedRepliesAreConfirmedInBrowserAndStartCooldown() async throws {
        let fixture = try Fixture(replies: [.unauthorized, .unauthorized])
        let result = try await fixture.read()
        XCTAssertEqual(result.total, 24)
        XCTAssertEqual(fixture.extractions, 2)
        XCTAssertEqual(fixture.browserReasons, [.confirmUnauthorized])
        XCTAssertEqual(fixture.store.credential?.browserOnly, true)
        XCTAssertEqual(fixture.store.credential?.browserUntil, fixture.clock.now.addingTimeInterval(day))

        fixture.clock.now.addTimeInterval(day - 1)
        let next = try await fixture.read()
        XCTAssertEqual(next.total, 24)
        XCTAssertEqual(fixture.extractions, 2)
        XCTAssertEqual(fixture.browserReasons, [.confirmUnauthorized, .fallback])
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.count, 2)
    }

    func testTwoUnauthorizedRepliesWithBrowserSignOutClearTheRecord() async throws {
        let fixture = try Fixture(replies: [.unauthorized, .unauthorized], browser: .signedOut)
        guard case .signedOut = try await fixture.readState() else { return XCTFail("Expected browser-confirmed sign-out") }
        XCTAssertEqual(fixture.extractions, 2)
        XCTAssertEqual(fixture.browserReasons, [.confirmUnauthorized])
        XCTAssertNil(fixture.store.credential)
    }

    func testTwoUnauthorizedRepliesWithBrowserFailureLeaveTheAccountUnconfirmed() async throws {
        let fixture = try Fixture(replies: [.unauthorized, .unauthorized], browser: .offline)
        guard case .offline = try await fixture.readState() else { return XCTFail("Expected browser failure") }
        XCTAssertEqual(fixture.browserReasons, [.confirmUnauthorized])
        XCTAssertNil(fixture.store.credential)
    }

    func testBlockedRequestStartsCooldownThenExpiryExtractsAndProbesAgain() async throws {
        let fixture = try Fixture(replies: [.blocked, .blocked, .wallet])
        let fallback = try await fixture.read()
        XCTAssertEqual(fallback.total, 24)
        let firstDeadline = fixture.clock.now.addingTimeInterval(day)
        XCTAssertEqual(fixture.store.credential?.browserUntil, firstDeadline)

        fixture.clock.now = firstDeadline
        let fallbackAgain = try await fixture.read()
        XCTAssertEqual(fallbackAgain.total, 24)
        XCTAssertEqual(fixture.store.credential?.browserUntil, firstDeadline.addingTimeInterval(day))

        fixture.clock.now.addTimeInterval(day)
        let result = try await fixture.read()
        XCTAssertEqual(result.total, 12)
        XCTAssertEqual(fixture.extractions, 3)
        XCTAssertEqual(fixture.browserReasons, [.fallback, .fallback])
        XCTAssertEqual(fixture.store.credential?.browserOnly, false)
    }

    func testUndatedBrowserModeExpiresAndProbesOnlyOnceBeforeConfirmation() async throws {
        var saved = MacAccountCredential(token: "fixture-stale")
        saved.browserOnly = true
        let fixture = try Fixture(saved: saved, replies: [.unauthorized])
        let result = try await fixture.read()
        XCTAssertEqual(result.total, 24)
        XCTAssertEqual(fixture.extractions, 1)
        XCTAssertEqual(fixture.browserReasons, [.confirmUnauthorized])
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer fixture-new"])
    }

    func testClearDeletesCredentialAndSerializesReplacementBehindCancelledRead() async throws {
        let store = MemoryStore()
        let transport = Transport([.wallet])
        let session = MacNativeAccountSession(deepSeekStore: store, transport: { try await transport.fetch($0) })
        var read: Task<MacNativeAccountSession<DeepSeekBalance>.Reading, Error>?
        var lateExtraction: CheckedContinuation<MacAccountCredential?, Never>?
        await withCheckedContinuation { started in
            read = Task {
                try await session.read(extract: {
                    await withCheckedContinuation { extraction in
                        lateExtraction = extraction
                        started.resume()
                    }
                }, browser: { _ in XCTFail("Unexpected browser read"); return .offline })
            }
        }
        try store.seed(.init(token: "fixture-seeded-during-read"))
        session.clear()
        XCTAssertNil(store.credential)
        var replacement: Task<MacNativeAccountSession<DeepSeekBalance>.Reading, Error>?
        var oldReadReleased = false
        await withCheckedContinuation { queued in
            replacement = Task {
                queued.resume()
                return try await session.read(extract: {
                    XCTAssertTrue(oldReadReleased)
                    return .init(token: "fixture-replacement")
                }, browser: { _ in XCTFail("Unexpected browser read"); return .offline })
            }
        }
        oldReadReleased = true
        lateExtraction?.resume(returning: .init(token: "fixture-obsolete"))
        do {
            _ = try await read?.value
            XCTFail("Expected a cancelled read")
        } catch is CancellationError {}
        guard case .ready = try await replacement?.value else { return XCTFail("Expected the replacement reading") }
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer fixture-replacement"])
        XCTAssertEqual(store.credential?.token, "fixture-replacement")
    }

    func testWorkBuddyIgnoresRotationsOnRedirectAndUnauthorizedReplies() async throws {
        func cookie(_ value: String) throws -> MacAccountCookie {
            MacAccountCookie(try XCTUnwrap(HTTPCookie(properties: [
                .name: "fixture", .value: value, .domain: ".workbuddy.cn", .path: "/"
            ])))
        }
        let seededCookies = [try cookie("original")]
        let extractedCookies = [try cookie("extracted")]
        for status in [302, 401] {
            let isUnauthorized = status == 401
            let requestCount = isUnauthorized ? 2 : 1
            let store = MemoryStore()
            try store.seed(.init(cookies: seededCookies, userAgent: userAgent))
            let refused = Reply(status: status, headers: [
                "Content-Type": "application/json", "Set-Cookie": "fixture=expired; Domain=workbuddy.cn; Path=/; Max-Age=0"
            ])
            let transport = Transport(Array(repeating: refused, count: requestCount))
            let session = MacNativeAccountSession(workBuddyStore: store, china: true,
                transport: { try await transport.fetch($0) }, now: { self.date })
            var reasons: [MacNativeAccountSession<HarnessAccountCredits>.BrowserReason] = []
            for _ in 0..<2 {
                let result = try await session.read(extract: {
                    XCTAssertNil(store.credential)
                    return .init(cookies: extractedCookies, userAgent: self.userAgent)
                }, browser: { reason in
                    reasons.append(reason)
                    if reason == .confirmUnauthorized { XCTAssertNil(store.credential) }
                    return .ready(.init(state: .ready, remaining: 1, total: 2, reserved: nil,
                                        plan: nil, cycle: nil, expiration: nil))
                }, restoreCookies: { _ in XCTFail("Unexpected cookie restore") })
                guard case .ready = result else { return XCTFail("Expected the browser reading") }
            }
            XCTAssertEqual(reasons, [isUnauthorized ? .confirmUnauthorized : .fallback, .fallback])
            let requests = await transport.requests
            XCTAssertEqual(requests.map { $0.url?.path }, Array(repeating: "/console/accounts", count: requestCount))
            XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Cookie") },
                           isUnauthorized ? ["fixture=original", "fixture=extracted"] : ["fixture=original"])

            let saved = try store.savedRecords.map { try JSONDecoder().decode(MacAccountCredential.self, from: $0) }
            XCTAssertFalse(saved.contains(where: \.rotated))
            XCTAssertEqual(saved.map(\.cookies), isUnauthorized ? [seededCookies, extractedCookies, []] : [seededCookies, []])
            XCTAssertEqual(store.credential?.browserOnly, true)
            XCTAssertEqual(store.credential?.browserUntil, date.addingTimeInterval(day))
        }
    }

    func testWorkBuddyCookieJarIgnoresErrorNonJSONAndChallengedReplies() throws {
        let origin = URL(string: "https://www.workbuddy.cn/")!
        let request = URLRequest(url: origin)
        let original = try XCTUnwrap(HTTPCookie(properties: [
            .name: "fixture", .value: "original", .domain: origin.host!, .path: "/"
        ]))
        let credential = MacAccountCredential(cookies: [MacAccountCookie(original)], userAgent: userAgent)
        let replies: [(Int, [String: String])] = [
            (403, ["Content-Type": "application/json"]),
            (500, ["Content-Type": "application/json"]),
            (200, [:]),
            (200, ["Content-Type": "text/html; profile=\"application/json\""]),
            (200, ["Content-Type": "application/json", "X-Amzn-Waf-Action": "captcha"]),
            (200, ["Content-Type": "application/json", "CF-Mitigated": "Challenge"])
        ]
        let jar = MacAccountCookieJar(credential, origin: origin)
        for (status, responseHeaders) in replies {
            var headers = responseHeaders
            headers["Set-Cookie"] = "fixture=replacement; Path=/"
            let response = try XCTUnwrap(HTTPURLResponse(url: origin, statusCode: status, httpVersion: nil, headerFields: headers))
            XCTAssertFalse(jar.receive(response, for: request, at: date))
            XCTAssertFalse(jar.credential.rotated)
            XCTAssertEqual(jar.credential.cookies, credential.cookies)
        }
    }

    func testWorkBuddySavesJSONResponseRotationsAndRestoresBeforeBrowserRead() async throws {
        let store = MemoryStore()
        let origin = URL(string: "https://www.workbuddy.cn/")!
        let original = try XCTUnwrap(HTTPCookie(properties: [.name: "fixture", .value: "old", .domain: ".workbuddy.cn", .path: "/"]))
        let removed = try XCTUnwrap(HTTPCookie(properties: [.name: "obsolete", .value: "old", .domain: origin.host!, .path: "/"]))
        let transport = Transport([
            .init(status: 200, headers: ["Content-Type": "Application/JSON; charset=utf-8",
                "Set-Cookie": "fixture=new; Domain=workbuddy.cn; Path=/; Secure; HttpOnly; SameSite=Lax, obsolete=gone; Path=/; Expires=Wed, 21 Oct 2015 07:28:00 GMT"],
                body: #"{"data":{"accounts":[]}}"#),
            .blocked
        ])
        let session = MacNativeAccountSession(workBuddyStore: store, china: true, transport: { request in
            if request.url?.path == "/billing/meter/get-user-resource-summary" {
                XCTAssertEqual(store.credential?.rotated, true)
                XCTAssertEqual(store.credential?.browserOnly, false)
            }
            return try await transport.fetch(request)
        }, now: { self.date })
        var restored: [MacAccountCookie]?
        let result = try await session.read(extract: {
            .init(cookies: [MacAccountCookie(original), MacAccountCookie(removed)], userAgent: self.userAgent)
        },
            browser: { _ in
                XCTAssertEqual(restored?.map(\.value), ["new"])
                XCTAssertEqual(store.credential?.rotated, false)
                return .offline
            }, restoreCookies: { cookies in
                XCTAssertEqual(store.credential?.rotated, true)
                XCTAssertEqual(store.credential?.browserOnly, true)
                XCTAssertEqual(store.credential?.cookies, cookies)
                XCTAssertEqual(store.credential?.userAgent, self.userAgent)
                let cookie = try XCTUnwrap(cookies.first?.httpCookie)
                XCTAssertTrue(cookie.isHTTPOnly)
                XCTAssertTrue(cookie.isSecure)
                XCTAssertEqual(cookie.sameSitePolicy?.rawValue, "lax")
                restored = cookies
            })
        guard case .offline = result else { return XCTFail("Expected the browser's offline result") }
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Cookie") }, ["fixture=old; obsolete=old", "fixture=new"])
        XCTAssertEqual(store.credential?.browserUntil, date.addingTimeInterval(day))
    }

    func testWorkBuddyUsesTheSavedEditionAndSelectedEnterpriseWithoutWebKit() async throws {
        let store = MemoryStore()
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "fixture", .value: "session", .domain: ".workbuddy.ai", .path: "/"
        ]))
        try store.seed(.init(selectedAccount: "fixture-team", cookies: [MacAccountCookie(cookie)], userAgent: userAgent))
        let json = ["Content-Type": "application/json"]
        let transport = Transport([
            .init(status: 200, headers: json, body: #"{"data":{"accounts":[{"type":"personal","uid":"fixture-person"},{"enterpriseId":"fixture-team"}]}}"#),
            .init(status: 200, headers: json, body: #"{"code":0,"data":{"credit":250,"limitNum":1000}}"#)
        ])
        let session = MacNativeAccountSession(workBuddyStore: store, china: false, transport: { try await transport.fetch($0) })
        let result = try await session.read(extract: { XCTFail("Unexpected extraction"); return nil },
            browser: { _ in XCTFail("Unexpected browser read"); return .offline })
        guard case .ready(let credits) = result else { return XCTFail("Expected a ready WorkBuddy reading") }
        XCTAssertEqual(credits.remaining, 750)
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.host }, ["www.workbuddy.ai", "www.workbuddy.ai"])
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Cookie") }, ["fixture=session", "fixture=session"])
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "X-Enterprise-Id"), "fixture-team")
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == userAgent })
    }

    func testWorkBuddySendsTheSavedUserAgentOnPersonalSummaryAndBothDetailRequests() async throws {
        let store = MemoryStore()
        try store.seed(.init(userAgent: userAgent))
        let json = ["Content-Type": "application/json"]
        let bill = """
        {"code":0,"data":{"Packages":[
          {"CapacityUnit":"credits","PackageCode":"TCACA_code_009_extra","CycleRemainCapacity":1,"CycleTotalCapacity":2}
        ]}}
        """
        let transport = Transport([
            .init(status: 200, headers: json, body: "{}"), .init(status: 200, headers: json, body: bill),
            .init(status: 200, headers: json, body: "{}"), .init(status: 200, headers: json, body: "{}")
        ])
        let session = MacNativeAccountSession(workBuddyStore: store, china: true, transport: { try await transport.fetch($0) })
        let result = try await session.read(extract: { XCTFail("Unexpected extraction"); return nil },
            browser: { _ in XCTFail("Unexpected browser read"); return .offline })
        guard case .ready = result else { return XCTFail("Expected a ready WorkBuddy reading") }
        let requests = await transport.requests
        XCTAssertEqual(requests.compactMap { $0.url?.path }.sorted(), [
            "/billing/meter/get-user-resource-free-packages", "/billing/meter/get-user-resource-paid-packages",
            "/billing/meter/get-user-resource-summary", "/console/accounts"
        ])
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == userAgent })
    }

    func testWorkBuddyMissingOrInvalidSavedUserAgentGoesStraightToBrowser() async throws {
        let oldRecord = Data(#"{"cookies":[],"rotated":false,"browserOnly":false}"#.utf8)
        let decoded = try JSONDecoder().decode(MacAccountCredential.self, from: oldRecord)
        XCTAssertNil(decoded.userAgent)
        let invalidRecord = Data(#"{"cookies":[],"rotated":false,"browserOnly":false,"userAgent":" invalid"}"#.utf8)
        for record in [oldRecord, invalidRecord] {
            let store = MemoryStore()
            _ = store.save(record)
            let transport = Transport([])
            let session = MacNativeAccountSession(workBuddyStore: store, china: true,
                transport: { try await transport.fetch($0) }, now: { self.date })
            let result = try await session.read(extract: { XCTFail("Unexpected extraction"); return nil },
                browser: { reason in
                    XCTAssertEqual(reason, .fallback)
                    return .offline
                }, restoreCookies: { _ in XCTFail("Unexpected cookie restore") })
            guard case .offline = result else { return XCTFail("Expected the browser's offline result") }
            let requests = await transport.requests
            XCTAssertTrue(requests.isEmpty)
            let fallback = try XCTUnwrap(store.credential)
            XCTAssertTrue(fallback.browserOnly)
            XCTAssertEqual(fallback.browserUntil, date.addingTimeInterval(day))
            XCTAssertFalse(fallback.rotated)
            XCTAssertEqual(fallback.cookies, [])
            XCTAssertNil(fallback.userAgent)
        }
    }

    func testWorkBuddyCredentialValidatesUserAgentBeforeStoring() {
        let invalid = ["", " leading", "trailing ", "a\tb", "a\u{7F}", "a\u{E9}", String(repeating: "a", count: 513)]
        for agent in invalid { XCTAssertNil(MacAccountCredential(userAgent: agent).userAgent) }
        for agent in ["~", userAgent, String(repeating: "a", count: 512)] {
            XCTAssertEqual(MacAccountCredential(userAgent: agent).userAgent, agent)
        }
    }

    func testCookieScopeUsesHostDomainPathAndHTTPS() throws {
        func cookie(_ domain: String, _ path: String, secure: Bool = false) throws -> MacAccountCookie {
            MacAccountCookie(try XCTUnwrap(HTTPCookie(properties: [.name: "fixture", .value: "value",
                .domain: domain, .path: path, .secure: secure ? "TRUE" : "FALSE"])))
        }
        let secureDomain = try cookie(".workbuddy.ai", "/billing", secure: true)
        XCTAssertTrue(secureDomain.matches(URL(string: "https://www.workbuddy.ai/billing/read")!, at: date))
        XCTAssertFalse(secureDomain.matches(URL(string: "https://www.workbuddy.ai/billing-extra")!, at: date))
        XCTAssertFalse(secureDomain.matches(URL(string: "http://www.workbuddy.ai/billing/read")!, at: date))
        XCTAssertFalse(secureDomain.matches(URL(string: "https://www.workbuddy.cn/billing/read")!, at: date))
        XCTAssertFalse(secureDomain.matches(URL(string: "https://badworkbuddy.ai/billing/read")!, at: date))
        let hostOnly = try cookie("www.workbuddy.ai", "/")
        XCTAssertFalse(hostOnly.matches(URL(string: "https://sub.www.workbuddy.ai/")!, at: date))
    }

    private final class MemoryStore: PlatformCredentialStore, @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data?
        private var records: [Data] = []
        func read() -> Data? { lock.withLock { data } }
        var exists: Bool { read() != nil }
        var savedRecords: [Data] { lock.withLock { records } }
        func save(_ data: Data) -> Bool {
            lock.withLock {
                self.data = data
                records.append(data)
                return true
            }
        }
        func remove() { lock.withLock { data = nil } }
        var credential: MacAccountCredential? { read().flatMap { try? JSONDecoder().decode(MacAccountCredential.self, from: $0) } }
        func seed(_ credential: MacAccountCredential) throws { _ = save(try JSONEncoder().encode(credential)) }
    }

    private struct Reply {
        let status: Int
        var headers: [String: String] = [:]
        var body = ""
        static let wallet = Reply(status: 200, body: #"{"data":{"biz_data":{"normal_wallets":[{"currency":"CNY","balance":"12"}]}}}"#)
        static let blocked = Reply(status: 403, body: "<html>fixture challenge</html>")
        static let unauthorized = Reply(status: 401)
    }

    private actor Transport {
        let replies: [Reply]
        private(set) var requests: [URLRequest] = []
        init(_ replies: [Reply]) { self.replies = replies }
        func fetch(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            let next = requests.count
            requests.append(request)
            guard next < replies.count else { XCTFail("Unexpected native request"); throw URLError(.badServerResponse) }
            let reply = replies[next]
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: reply.status,
                                                        httpVersion: nil, headerFields: reply.headers))
            return (Data(reply.body.utf8), response)
        }
    }

    @MainActor private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    @MainActor private final class Fixture {
        typealias Session = MacNativeAccountSession<DeepSeekBalance>
        let store = MemoryStore()
        let transport: Transport
        let clock = Clock()
        let session: Session
        let browser: Session.Reading
        private(set) var extractions = 0
        private(set) var browserReasons: [Session.BrowserReason] = []

        init(saved: MacAccountCredential? = nil, replies: [Reply], browser: Session.Reading? = nil) throws {
            if let saved { try store.seed(saved) }
            self.browser = browser ?? .ready(.init(total: 24, capturedAt: clock.now, source: .web))
            let transport = Transport(replies)
            self.transport = transport
            session = Session(deepSeekStore: store, transport: { try await transport.fetch($0) }, now: { [clock] in clock.now })
        }

        func readState(extractionError: Error? = nil) async throws -> Session.Reading {
            try await session.read(extract: {
                self.extractions += 1
                XCTAssertNil(self.store.credential)
                if let extractionError { throw extractionError }
                return .init(token: "fixture-new")
            }, browser: { reason in
                self.browserReasons.append(reason)
                return self.browser
            })
        }

        func read(extractionError: Error? = nil) async throws -> DeepSeekBalance {
            guard case let .ready(balance) = try await readState(extractionError: extractionError) else { throw URLError(.badServerResponse) }
            return balance
        }
    }
}
