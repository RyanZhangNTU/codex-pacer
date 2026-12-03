import PacerMacSupport
import XCTest
@testable import PacerCore

final class CodexConnectionFailureTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func write(_ name: String, _ content: String, executable: Bool = false) throws -> URL {
        let path = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: path)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path) }
        return path
    }

    private func server(account: [String: Any] = [
        "account": ["type": "chatgpt", "planType": "pro"],
        "workspaceRouting": ["chatgptAccountId": "fixture", "backendOrigin": "test"]
    ], failure: [String: Any]? = nil, paramsRejection: String? = nil, malformedAfterQuota: Bool = false,
       quota: [String: Any] = ["rateLimits": ["primary": ["usedPercent": 25, "windowDurationMins": 300]]]) throws -> String {
        func encoded(_ value: [String: Any]) throws -> String {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
            return json.replacingOccurrences(of: "%", with: "%%").replacingOccurrences(of: "'", with: "'\\''")
        }
        let accountJSON = try encoded(account)
        let quotaJSON = try encoded(failure.map { ["error": $0] } ?? ["result": quota])
        let quotaFields = String(quotaJSON.dropFirst().dropLast())
        let rejectionJSON = try encoded(["code": -32600, "message": paramsRejection ?? ""])
        // The external printf makes one write, so a malformed trailer arrives in the reply's read.
        let trailer = malformedAfterQuota ? #"not json\n"# : ""
        return #"""
        while IFS= read -r line; do
          printf '%s\n' "$line" >> '\#(root.appendingPathComponent("requests.log").path)'
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
          [ -n "$id" ] || continue
          case "$line" in
            *initialize*) printf '{"id":%s,"result":{}}\n' "$id" ;;
            *account/read*) printf '{"id":%s,"result":\#(accountJSON)}\n' "$id" ;;
            *account/rateLimits/read*)
              if [ '\#(paramsRejection != nil)' = true ] && printf '%s' "$line" | /usr/bin/grep -q '"params"'; then
                printf '{"id":%s,"error":\#(rejectionJSON)}\n' "$id"
              else
                /usr/bin/printf '{"id":%s,\#(quotaFields)}\n\#(trailer)' "$id"
              fi ;;
          esac
        done
        """#
    }

    private func client(_ script: String, timeout: TimeInterval = 1) throws -> CodexClient {
        let path = try write(UUID().uuidString + ".sh", script)
        return CodexClient(executable: URL(fileURLWithPath: "/bin/sh"), home: root, arguments: [path.path], timeout: timeout)
    }

    func testRpcErrorPreservesCodeMethodAndReasonWithoutCredentials() async throws {
        let client = try client(server(failure: [
            "code": -32001, "message": "HTTP 403: workspace quota denied; access_token=fixture-private-token user@example.test"
        ]))
        defer { Task { await client.disconnect() } }
        do { _ = try await client.readQuota(); XCTFail("expected error") }
        catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("account/rateLimits/read"))
            XCTAssertTrue(message.contains("-32001"))
            XCTAssertTrue(message.contains("HTTP 403"))
            XCTAssertTrue(message.contains("workspace quota denied"))
            XCTAssertFalse(message.contains("fixture-private-token"))
            XCTAssertFalse(message.contains("user@example.test"))
        }
    }

    func testNotLoggedInDoesNotMakeAQuotaRequest() async throws {
        let client = try client(server(account: ["account": NSNull(), "requiresOpenaiAuth": true]))
        defer { Task { await client.disconnect() } }
        do { _ = try await client.readQuota(); XCTFail("expected missing login") }
        catch CodexClientError.notLoggedIn { }
        catch { XCTFail("unexpected \(error)") }
        let requests = try String(contentsOf: root.appendingPathComponent("requests.log"))
        XCTAssertTrue(requests.contains("account/read"))
        XCTAssertFalse(requests.contains("account/rateLimits/read"))
    }

    func testKnownNonChatGPTAccountsHaveSpecificReasons() async throws {
        for kind in ["apiKey", "amazonBedrock"] {
            let client = try client(server(account: ["account": ["type": kind], "requiresOpenaiAuth": false]))
            do { _ = try await client.readQuota(); XCTFail("expected unsupported auth") }
            catch CodexClientError.unsupportedAccount(let label) {
                XCTAssertTrue(kind == "apiKey" ? label.contains("API Key") : label.contains("Amazon Bedrock"))
            }
            catch { XCTFail("unexpected \(error)") }
            await client.disconnect()
        }
    }

    private static let unitParams = "Invalid request: invalid type: map, expected unit"

    private func quotaRequests() throws -> [[String: Any]] {
        try String(contentsOf: root.appendingPathComponent("requests.log")).split(separator: "\n").compactMap {
            let request = try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            return request?["method"] as? String == "account/rateLimits/read" ? request : nil
        }
    }

    /// Expects two reads to fail with the server's own rate-limit error without keeping the
    /// legacy request shape, then returns the quota requests that were sent.
    private func quotaRequestsAfterFailures(_ script: String, code: Int, message: String,
                                            file: StaticString = #filePath, line: UInt = #line) async throws -> [[String: Any]] {
        try? FileManager.default.removeItem(at: root.appendingPathComponent("requests.log"))
        let client = try client(script)
        for _ in 0..<2 {
            do { _ = try await client.readQuota(); XCTFail("expected RPC failure", file: file, line: line) }
            catch CodexClientError.server(let method, let actualCode, let actualMessage) {
                XCTAssertEqual(method, "account/rateLimits/read", file: file, line: line)
                XCTAssertEqual(actualCode, code, file: file, line: line)
                XCTAssertEqual(actualMessage, message, file: file, line: line)
            }
            catch { XCTFail("unexpected \(error)", file: file, line: line) }
            let legacy = await client.usesLegacyRateLimitRequest()
            XCTAssertFalse(legacy, "A failed read must not keep the legacy request shape", file: file, line: line)
        }
        await client.disconnect()
        return try quotaRequests()
    }

    func testLegacyCliRetriesOnceAndKeepsParamlessRequestsForTheConnection() async throws {
        for (hasRouting, rejection) in [(true, Self.unitParams), (false, "Invalid Type: Map, Expected Unit at line 1 column 64")] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("requests.log"))
            var account: [String: Any] = ["account": ["type": "chatgpt", "planType": "pro"]]
            if hasRouting {
                account["workspaceRouting"] = ["chatgptAccountId": "fixture", "backendOrigin": "test"]
            }
            let client = try client(server(account: account, paramsRejection: rejection,
                quota: ["accountId": "fixture", "rateLimits": ["primary": ["usedPercent": 41, "windowDurationMins": 300]]]))
            let quota = try await client.readQuota()
            XCTAssertEqual(quota.windows.first?.usedPercent, 41)
            XCTAssertEqual(quota.accountScope != nil, hasRouting, "The fallback must preserve verified scope without inventing identity")
            let legacyAfterProbe = await client.usesLegacyRateLimitRequest()
            _ = try await client.readQuota()
            await client.disconnect()
            let legacyAfterDisconnect = await client.usesLegacyRateLimitRequest()
            _ = try await client.readQuota()
            await client.disconnect()
            XCTAssertTrue(legacyAfterProbe)
            XCTAssertFalse(legacyAfterDisconnect)
            let requests = try quotaRequests()
            XCTAssertEqual(requests.map { $0["params"] != nil }, [true, false, false, true, false],
                           "Probe once per connection, then omit params entirely until it closes")
            XCTAssertEqual((requests.first?["params"] as? [String: Any])?["excludeResetCreditDetails"] as? Bool, false)
            XCTAssertEqual(Set(requests.compactMap { $0["id"] as? Int }).count, requests.count)
        }
    }

    func testDisconnectDuringCompatibilityRetryDoesNotCarryLegacyShapeToTheNextConnection() async throws {
        // The retry reply and a malformed line share one read: the reply resumes the request,
        // then the malformed line disconnects before the quota read finishes.
        let client = try client(server(paramsRejection: Self.unitParams, malformedAfterQuota: true))
        for _ in 0..<2 {
            let quota = try await client.readQuota()
            XCTAssertEqual(quota.windows.first?.usedPercent, 25)
            let legacy = await client.usesLegacyRateLimitRequest()
            XCTAssertFalse(legacy, "A closed connection's retry must not mark its replacement as legacy")
        }
        await client.disconnect()
        XCTAssertEqual(try quotaRequests().map { $0["params"] != nil }, [true, false, true, false],
                       "Each new connection must probe with params again")
    }

    func testConcurrentReadsShareOneCompatibilityProbe() async throws {
        let client = try client(server(paramsRejection: Self.unitParams))
        async let first = client.readQuota()
        async let second = client.readQuota()
        let (a, b) = try await (first, second)
        await client.disconnect()
        XCTAssertEqual([a, b].map { $0.windows.first?.usedPercent }, [25, 25])
        let shapes = try quotaRequests().map { $0["params"] != nil }
        XCTAssertEqual(shapes.first, true)
        XCTAssertEqual(shapes.filter { $0 }.count, 1, "Concurrent reads must not probe twice")
    }

    func testModernCliUsesOneRequestWithResetDetails() async throws {
        let client = try client(server())
        for _ in 0..<2 {
            let quota = try await client.readQuota()
            XCTAssertEqual(quota.windows.first?.usedPercent, 25)
        }
        let legacy = await client.usesLegacyRateLimitRequest()
        await client.disconnect()
        XCTAssertFalse(legacy)
        let requests = try quotaRequests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { ($0["params"] as? [String: Any])?["excludeResetCreditDetails"] as? Bool == false })
    }

    func testOtherRpcFailuresDoNotTriggerCompatibilityRetry() async throws {
        for (code, message) in [
            (-32600, "codex account authentication required to read rate limits"),
            (-32600, "Invalid request: invalid type: map, expected string"),
            (-32600, "Invalid request: invalid type: map, expected unit variant Mode::Auto"),
            (-32600, "Invalid request: invalid type: map, expected unit struct Empty"),
            (-32601, Self.unitParams)
        ] {
            let requests = try await quotaRequestsAfterFailures(server(failure: ["code": code, "message": message]),
                                                                code: code, message: message)
            XCTAssertEqual(requests.map { $0["params"] != nil }, [true, true], message)
        }
    }

    func testCompatibilityRetryIsBoundedAndPreservesItsFailure() async throws {
        for (code, message) in [(-32600, Self.unitParams), (-32001, "Quota temporarily unavailable")] {
            let requests = try await quotaRequestsAfterFailures(
                server(failure: ["code": code, "message": message], paramsRejection: Self.unitParams),
                code: code, message: message)
            XCTAssertEqual(requests.map { $0["params"] != nil }, [true, false, true, false],
                           "A failed retry must not make a third request, and the next read probes again")
        }
    }

    func testCompatibilityRetryStillRejectsMismatchedAccount() async throws {
        let client = try client(server(paramsRejection: Self.unitParams,
            quota: ["accountId": "other-fixture", "rateLimits": ["primary": ["usedPercent": 41, "windowDurationMins": 300]]]))
        for _ in 0..<2 {
            do { _ = try await client.readQuota(); XCTFail("expected account mismatch") }
            catch CodexClientError.accountMismatch { }
            catch { XCTFail("unexpected \(error)") }
            let scope = await client.currentAccountScope()
            let legacy = await client.usesLegacyRateLimitRequest()
            XCTAssertNil(scope)
            XCTAssertFalse(legacy)
        }
        await client.disconnect()
        XCTAssertEqual(try quotaRequests().map { $0["params"] != nil }, [true, false, true, false])
    }

    func testEarlyExitRetainsStderrAndExitStatus() async throws {
        let client = try client("printf 'env: node: No such file or directory\\naccess_token=private-startup-token\\n' >&2\nexit 127\n")
        defer { Task { await client.disconnect() } }
        do { _ = try await client.readQuota(); XCTFail("expected startup error") }
        catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("127"), message)
            XCTAssertTrue(message.contains("env: node"), message)
            XCTAssertTrue(message.contains(L10n.text("cli.missing_node")), message)
            XCTAssertFalse(message.contains("private-startup-token"))
        }
    }

    func testLargeStderrIsDrainedWithoutBlockingAndBounded() async throws {
        let noise = String(repeating: "diagnostic line\n", count: 3000)
        let noiseFile = try write("noise.txt", noise)
        let client = try client("cat '\(noiseFile.path)' >&2\nprintf '\\nconnection refused\\n' >&2\nexit 2\n", timeout: 2)
        defer { Task { await client.disconnect() } }
        do { _ = try await client.readQuota(); XCTFail("expected process failure") }
        catch {
            XCTAssertLessThan(error.localizedDescription.count, 2000)
            guard case CodexClientError.processExited = error else { return XCTFail("unexpected \(error)") }
            XCTAssertTrue(error.localizedDescription.contains("connection refused"))
        }
    }

    func testWrongProtocolIsNotMisreportedAsAnAuthenticationFailure() async throws {
        let client = try client("IFS= read -r line\nprintf 'not an app-server response\\n'\nsleep 1\n")
        defer { Task { await client.disconnect() } }
        do { _ = try await client.readQuota(); XCTFail("expected protocol error") }
        catch CodexClientError.invalidReply(let method, let reason) {
            XCTAssertEqual(method, "initialize")
            XCTAssertTrue(reason == L10n.text("cli.not_json"))
        }
        catch { XCTFail("unexpected \(error)") }
    }

    func testNpmLauncherFindsNodeBesideItWithGuiPath() async throws {
        _ = try write("nvm/node/bin/node", "#!/bin/sh\n" + server(), executable: true)
        let cli = try write("nvm/node/bin/codex", "#!/usr/bin/env node\n// fixture\n", executable: true)
        let client = CodexClient(executable: cli, home: root, timeout: 2, environment: ["PATH": "/usr/bin:/bin"])
        defer { Task { await client.disconnect() } }
        let snapshot = try await client.readQuota()
        XCTAssertEqual(snapshot.windows.first?.remainingPercent, 75)
    }

    func testSlowRepliesKeepTheVerifiedAccountOnlyWhileTheAuthFileIsUnchanged() async throws {
        let auth = try write("auth.json", #"{"synthetic":"first"}"#)
        let hangAccount = root.appendingPathComponent("hang-account"), count = root.appendingPathComponent("quota-count")
        let rotateAuth = root.appendingPathComponent("rotate-auth")
        let client = try client(#"""
        while IFS= read -r line; do
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
          [ -n "$id" ] || continue
          case "$line" in
            *initialize*) printf '{"id":%s,"result":{}}\n' "$id" ;;
            *account/read*)
              [ -f '\#(hangAccount.path)' ] || printf '{"id":%s,"result":{"account":{"type":"chatgpt","planType":"pro"},"workspaceRouting":{"chatgptAccountId":"fixture","backendOrigin":"test"}}}\n' "$id" ;;
            *account/rateLimits/read*)
              n=$(($(cat '\#(count.path)' 2>/dev/null || echo 0) + 1)); echo "$n" > '\#(count.path)'
              if [ -f '\#(rotateAuth.path)' ]; then
                printf '%s' '{"synthetic":"rotated during quota read"}' > '\#(auth.path)'
              elif [ "$n" -eq 1 ]; then
                printf '{"id":%s,"result":{"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}}}}\n' "$id"
              fi ;;
          esac
        done
        """#, timeout: 0.3)
        defer { Task { await client.disconnect() } }
        func slowRead(_ method: String) async {
            do { _ = try await client.readQuota(); XCTFail("expected a slow \(method)") }
            catch CodexClientError.timeout(let timedOut, _) { XCTAssertEqual(timedOut, method) }
            catch { XCTFail("unexpected \(error)") }
        }
        let verified = try await client.readQuota().accountScope
        XCTAssertNotNil(verified)
        await slowRead("account/rateLimits/read")
        let afterQuota = await client.currentAccountScope(); XCTAssertEqual(afterQuota, verified)
        _ = FileManager.default.createFile(atPath: hangAccount.path, contents: Data())
        await slowRead("account/read")
        let afterAccount = await client.currentAccountScope()
        XCTAssertEqual(afterAccount, verified, "A fresh connection's slow account read keeps the account verified under the same auth file")
        try Data(#"{"synthetic":"another sign-in"}"#.utf8).write(to: auth)
        await slowRead("account/read")
        let afterSignIn = await client.currentAccountScope()
        XCTAssertNil(afterSignIn, "A changed auth file cannot reuse the earlier account")

        try FileManager.default.removeItem(at: hangAccount)
        try Data().write(to: rotateAuth)
        await slowRead("account/rateLimits/read")
        XCTAssertEqual(try String(contentsOf: auth, encoding: .utf8), #"{"synthetic":"rotated during quota read"}"#)
        let afterRotation = await client.currentAccountScope()
        XCTAssertNil(afterRotation, "A timeout cannot keep a scope verified before the auth file changed mid-read")
        XCTAssertEqual(ProviderQuotaRefreshPolicy.replyTimeout, 30)
    }

    private static let networkMessage = "error sending request for url (https://chatgpt.com/backend-api/wham/usage)"
    private static let networkReply = #""error":{"code":-32603,"message":"\#(networkMessage)"}"#
    private static let accountReply = #""result":{"account":{"type":"chatgpt","planType":"pro"},"workspaceRouting":{"chatgptAccountId":"fixture","backendOrigin":"test"}}"#

    private func usageReply(used: Int = 25) -> String {
        let reset = Int(Date().timeIntervalSince1970) + 3600
        return #""result":{"accountId":"fixture","rateLimits":{"planType":"pro","primary":{"usedPercent":\#(used),"windowDurationMins":300,"resetsAt":\#(reset)},"secondary":{"usedPercent":30,"windowDurationMins":10080,"resetsAt":\#(reset + 86400)},"credits":{"hasCredits":true,"unlimited":false,"balance":"42"}},"rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"fixture-reset","status":"available","grantedAt":\#(reset - 7200),"expiresAt":\#(reset + 86400)}]}}"#
    }

    private func quotaFixture() throws -> CodexClient {
        _ = try write("auth.json", #"{"synthetic":"first"}"#)
        _ = try write("account-response", Self.accountReply)
        _ = try write("usage-response", usageReply())
        return try client(#"""
        cd '\#(root.path)' || exit 1
        while IFS= read -r line; do
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
          [ -n "$id" ] || continue
          case "$line" in
            *initialize*) printf 'start\n' >> starts; printf '{"id":%s,"result":{}}\n' "$id" ;;
            *account/read*) printf '{"id":%s,%s}\n' "$id" "$(cat account-response)" ;;
            *account/rateLimits/read*)
              if [ -f next-auth ]; then mv next-auth auth.json; fi
              printf '{"id":%s,%s}\n' "$id" "$(cat usage-response)" ;;
          esac
        done
        """#, timeout: 3)
    }

    private func quotaCoordinator(_ client: CodexClient, store: QuotaHistoryStore? = nil) async -> CodexQuotaCoordinator {
        let quota = CodexQuotaCoordinator(services: .init(makeClient: { _, _ in client }, history: store), output: { _ in })
        await quota.configure(home: root, customPath: "", enabled: true, context: 1)
        return quota
    }

    private func poll(_ quota: CodexQuotaCoordinator) async -> CodexQuotaState {
        await quota.refreshIfDue(expanded: true, force: true)
        await quota.waitForRefresh()
        return await quota.currentState()
    }

    private func connection(_ state: CodexQuotaState) -> QuotaConnectionPresentation {
        .init(provider: .codex, snapshot: state.snapshot, error: state.error, refreshing: state.refreshing)
    }

    func testCodexNetworkFailuresKeepTheAccountAndQuotaUntilTheNextSuccess() async throws {
        let client = try quotaFixture(), quota = await quotaCoordinator(client)
        let baseline = await poll(quota), reading = try XCTUnwrap(baseline.snapshot)
        XCTAssertNotNil(reading.accountScope)
        XCTAssertEqual(reading.windows.compactMap(\.remainingPercent), [75, 70])
        XCTAssertEqual(reading.windows.compactMap(\.resetsAt).count, 2)
        XCTAssertEqual(reading.credits?.balance, "42")
        XCTAssertEqual(reading.resetCredits?.availableCount, 1)

        for response in ["usage-response", "account-response"] {
            _ = try write(response, Self.networkReply)
            let state = await poll(quota)
            XCTAssertEqual(state.snapshot, reading, "Scope, percentages, reset dates, credits and capture time stay intact")
            XCTAssertEqual(state.history, baseline.history)
            XCTAssertNil(state.error); XCTAssertNil(state.failure)
            XCTAssertEqual(state.failureCount, 0); XCTAssertEqual(state.successCount, baseline.successCount)
            XCTAssertEqual(CodexAccountState(quota: state.snapshot, error: state.error), .signedIn(plan: "pro"))
            XCTAssertEqual(connection(state).state, .hidden)
            XCTAssertTrue(connection(state).actions.isEmpty)
        }
        let retained = await quota.currentState()
        let afterTenMinutes = reading.capturedAt.addingTimeInterval(QuotaSnapshot.staleInterval + 1)
        XCTAssertEqual(QuotaDashboardPresentation.Reading(provider: .codex, period: .weekly, snapshot: retained.snapshot,
            failed: retained.error != nil, now: afterTenMinutes).availability, .stale)

        _ = try write("account-response", Self.accountReply)
        _ = try write("usage-response", usageReply(used: 40))
        let recovered = await poll(quota)
        XCTAssertEqual(recovered.snapshot?.windows.first?.remainingPercent, 60)
        XCTAssertNil(recovered.error); XCTAssertNil(recovered.failure)
        XCTAssertEqual(recovered.successCount, baseline.successCount + 1)
        XCTAssertEqual(connection(recovered).state, .hidden)
        XCTAssertEqual(QuotaDashboardPresentation.Reading(provider: .codex, period: .weekly, snapshot: recovered.snapshot,
            failed: recovered.error != nil, now: Date()).availability, .available)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("starts"), encoding: .utf8), "start\n")
        await quota.stop()
    }

    func testCodexNetworkFailureUsesOnlyTheVerifiedAccountsDiskCache() async throws {
        let store = QuotaHistoryStore(directory: root.appendingPathComponent("cache"))
        let original = await quotaCoordinator(try quotaFixture(), store: store)
        let saved = await poll(original)
        XCTAssertNotNil(saved.snapshot?.accountScope)
        await original.stop()

        let client = try quotaFixture()
        let reloaded = await quotaCoordinator(client, store: QuotaHistoryStore(directory: root.appendingPathComponent("cache")))
        _ = try write("usage-response", Self.networkReply)
        let restored = await poll(reloaded)
        XCTAssertEqual(restored.snapshot, saved.snapshot); XCTAssertEqual(restored.history, saved.history)
        XCTAssertEqual(restored.successCount, 0); XCTAssertEqual(restored.failureCount, 0)
        XCTAssertNil(restored.error); XCTAssertNil(restored.failure)
        XCTAssertEqual(connection(restored).state, .hidden)
        await reloaded.stop()
    }

    func testColdCodexNetworkFailureShowsNetworkRecovery() async throws {
        let quota = await quotaCoordinator(try quotaFixture())
        _ = try write("usage-response", Self.networkReply)
        let state = await poll(quota), status = connection(state)
        XCTAssertNil(state.snapshot); XCTAssertEqual(state.failureCount, 1)
        XCTAssertEqual(status.state, .error)
        let message = try XCTUnwrap(status.message)
        XCTAssertTrue(message.hasSuffix(L10n.text("cli.network_recovery")))
        XCTAssertFalse(message.contains(L10n.text("cli.retry_recovery")))
        await quota.stop()
    }

    func testCodexNetworkFailureClearsTheReadingWhenAuthChangesDuringTheRequest() async throws {
        let client = try quotaFixture()
        let quota = await quotaCoordinator(client, store: QuotaHistoryStore(directory: root.appendingPathComponent("cache")))
        let baseline = await poll(quota)
        XCTAssertNotNil(baseline.snapshot?.accountScope)
        _ = try write("next-auth", #"{"synthetic":"changed during quota read"}"#)
        _ = try write("usage-response", Self.networkReply)
        let state = await poll(quota), scope = await client.currentAccountScope()
        XCTAssertNil(scope); XCTAssertNil(state.snapshot); XCTAssertEqual(state.history, QuotaCycleHistory())
        XCTAssertEqual(CodexAccountState(quota: state.snapshot, error: state.error), .unavailable)
        XCTAssertEqual(connection(state).state, .error)
        XCTAssertEqual(state.failureCount, 1)
        await quota.stop()
    }

    func testNonRunnableBinaryReportsLaunchFailureAndPath() async throws {
        let cli = try write("bad-architecture/codex", "not an executable image\n", executable: true)
        let client = CodexClient(executable: cli, home: root, timeout: 1)
        defer { Task { await client.disconnect() } }
        do { _ = try await client.readQuota(); XCTFail("expected launch error") }
        catch CodexClientError.launchFailed(let path, let reason) {
            XCTAssertEqual(path, cli.path)
            XCTAssertFalse(reason.isEmpty)
        }
        catch { XCTFail("unexpected \(error)") }
    }
}
