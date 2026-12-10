#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Foundation
import XCTest
@testable import PacerCore

final class ClaudeSharedPortTests: XCTestCase {
    private final class Files: PlatformFileSystem, @unchecked Sendable {
        private let lock = NSRecursiveLock()
        private var values: [String: Data] = [:]
        private var metadataValues: [String: PlatformFileMetadata] = [:]
        private var reads: [String: Int] = [:]
        private var revision = 0
        private var absent: Set<String> = []
        private var unreadable: Set<String> = []
        func setPresent(_ present: Bool, at url: URL) {
            lock.lock(); defer { lock.unlock() }
            if present { absent.remove(url.path) } else { absent.insert(url.path) }
        }
        func setReadable(_ readable: Bool, at url: URL) {
            lock.lock(); defer { lock.unlock() }
            if readable { unreadable.remove(url.path) } else { unreadable.insert(url.path) }
        }
        func put(_ data: Data, at url: URL, regular: Bool = true) {
            lock.lock(); defer { lock.unlock() }
            revision += 1; values[url.path] = data
            metadataValues[url.path] = .init(identity: String(revision), size: UInt64(data.count),
                modified: Date(timeIntervalSince1970: Double(revision)), created: nil, isRegularFile: regular)
        }
        func directory(_ url: URL) {
            lock.lock(); defer { lock.unlock() }
            metadataValues[url.path] = .init(identity: url.path, size: 0, modified: .distantPast,
                created: nil, isRegularFile: false, isDirectory: true)
        }
        func metadata(_ url: URL, followingSymbolicLinks: Bool) -> PlatformFileMetadata? {
            lock.lock(); defer { lock.unlock() }; return absent.contains(url.path) ? nil : metadataValues[url.path]
        }
        func read(_ url: URL, offset: UInt64, maximumBytes: Int) throws -> Data {
            lock.lock(); defer { lock.unlock() }
            reads[url.path, default: 0] += 1
            return Data((values[url.path] ?? Data()).dropFirst(Int(offset)).prefix(maximumBytes))
        }
        func replace(_ url: URL, with data: Data) -> Bool { put(data, at: url); return true }
        func entries(in directory: URL) throws -> [URL] {
            lock.lock(); defer { lock.unlock() }
            guard !unreadable.contains(directory.path) else { throw CocoaError(.fileReadNoPermission) }
            return metadataValues.keys.filter { !absent.contains($0) }.map { URL(fileURLWithPath: $0) }
                .filter { $0.deletingLastPathComponent().path == directory.path }
        }
        func readCount(_ url: URL) -> Int { lock.lock(); defer { lock.unlock() }; return reads[url.path, default: 0] }
    }
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func append(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
        var snapshot: [String] { lock.lock(); defer { lock.unlock() }; return values }
    }
    private let date = Date(timeIntervalSince1970: 1_800_000_000)
    private let account = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    private let organization = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
    private let cli = "cccccccc-cccc-cccc-cccc-cccccccccccc"
    private func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed]) }

    func testClaudeDesktopDiscoveryKeepsRecentRecordsAndExactLookupsCrossTheCap() async throws {
        let files = Files(), home = URL(fileURLWithPath: "/synthetic/desktop-record-caps")
        let base = home.appendingPathComponent("Desktop"), config = base.appendingPathComponent("config.json")
        let root = base.appendingPathComponent("claude-code-sessions/" + account)
        let archive = root.appendingPathComponent(organization)
        let latestOrg = root.appendingPathComponent("ffffffff-ffff-4fff-8fff-ffffffffffff")
        files.put(try json(["lastKnownAccountUuid": account]), at: config)
        for folder in [root, archive, latestOrg] { files.directory(folder) }
        for n in 0..<1024 {
            let uuid = String(format: "00000000-0000-4000-8000-%012d", n)
            let id = "local_" + uuid
            var row = ["sessionId": id, "cliSessionId": uuid] as [String: Any]
            if n == 0 { row["bridgeSessionIds"] = ["session_old-cloud"] }
            files.put(try json(row), at: archive.appendingPathComponent(id + ".json"))
        }
        let target = "local_ffffffff-ffff-4fff-8fff-ffffffffffff"
        let targetFile = latestOrg.appendingPathComponent(target + ".json")
        files.put(try json(["sessionId": target, "cliSessionId": cli, "sshConfig": ["sshHost": "fixture"],
                            "bridgeSessionIds": ["cse_synthetic-cloud"]]), at: targetFile)
        let recent = ClaudeDesktopRecords.load(configFiles: [config], files: files)
        XCTAssertEqual(recent.count, 1024)
        XCTAssertEqual(recent.first?.desktopID, target)
        let oldest = "00000000-0000-4000-8000-000000000000"
        XCTAssertNil(ClaudeDesktopRecords.localSessionID(for: oldest, records: recent))
        let oldestFile = archive.appendingPathComponent("local_" + oldest + ".json")
        XCTAssertEqual(files.readCount(oldestFile), 0, "Bulk discovery caps payload reads")
        let exact = ClaudeDesktopRecords.load(configFiles: [config], files: files, matchingCLI: oldest)
        XCTAssertEqual(ClaudeDesktopRecords.localSessionID(for: oldest, records: exact), "local_" + oldest)
        XCTAssertEqual(ClaudeDesktopRecords.remoteMirrorSessionIDs(claudeHome: home, defaultClaudeHome: home, directory: base, files: files), [cli])
        XCTAssertEqual(ClaudeDesktopRecords.cloudSessionIDs(directory: base, files: files), ["synthetic-cloud", "old-cloud"])
        let route = ClaudeSSHRoute(hostname: "fixture", user: "synthetic", port: 22)
        let opened = await ClaudeDesktopRecords.desktopSessionID(for: cli, sourceHostID: "remote-ssh-discovered:fixture",
                                                                 directory: base, files: files) { _, _ in route }
        XCTAssertEqual(opened, target)
        XCTAssertEqual(files.readCount(targetFile), 1)
        XCTAssertEqual(files.readCount(oldestFile), 1, "Exact lookups reuse the metadata cache")
    }

    func testClaudeDesktopExactLocalMappingRejectsADuplicateOutsideTheBulkCap() async throws {
        let files = Files(), base = URL(fileURLWithPath: "/synthetic/desktop-local-caps")
        let config = base.appendingPathComponent("config.json")
        let root = base.appendingPathComponent("claude-code-sessions/" + account)
        let org = root.appendingPathComponent(organization)
        files.put(try json(["lastKnownAccountUuid": account]), at: config)
        for folder in [root, org] { files.directory(folder) }
        let duplicate = "local_00000000-0000-4000-8000-000000000000"
        let duplicateFile = org.appendingPathComponent(duplicate + ".json")
        files.put(try json(["sessionId": duplicate, "cliSessionId": cli]), at: duplicateFile)
        files.setPresent(false, at: duplicateFile)
        for n in 1...1023 {
            let uuid = String(format: "00000000-0000-4000-8000-%012d", n)
            let id = "local_" + uuid
            files.put(try json(["sessionId": id, "cliSessionId": uuid]), at: org.appendingPathComponent(id + ".json"))
        }
        let target = "local_ffffffff-ffff-4fff-8fff-ffffffffffff"
        files.put(try json(["sessionId": target, "cliSessionId": cli]), at: org.appendingPathComponent(target + ".json"))
        let recent = ClaudeDesktopRecords.load(configFiles: [config], files: files)
        XCTAssertEqual(recent.count, 1024)
        XCTAssertEqual(recent.first?.desktopID, target)
        let unique = ClaudeDesktopRecords.load(configFiles: [config], files: files, matchingCLI: cli)
        XCTAssertEqual(ClaudeDesktopRecords.localSessionID(for: cli, records: unique), target)

        files.setPresent(true, at: duplicateFile)
        let capped = ClaudeDesktopRecords.load(configFiles: [config], files: files)
        XCTAssertFalse(capped.contains { $0.desktopID == duplicate })
        XCTAssertEqual(files.readCount(duplicateFile), 0)
        let ambiguous = ClaudeDesktopRecords.load(configFiles: [config], files: files, matchingCLI: cli)
        XCTAssertEqual(ambiguous.map(\.desktopID), [target, duplicate], "Exact lookup must include the oldest record")
        XCTAssertNil(ClaudeDesktopRecords.localSessionID(for: cli, records: ambiguous))
        let macMapping = await ClaudeDesktopRecords.desktopSessionID(for: cli, sourceHostID: nil, directory: base, files: files) { _, _ in nil }
        XCTAssertNil(macMapping)
    }

    func testClaudeDesktopCachePrunesMissingPathsOnlyAfterACompleteScopedInventory() throws {
        let files = Files(), root = URL(fileURLWithPath: "/synthetic/desktop-prune")
        let id = "local_dddddddd-dddd-4ddd-8ddd-dddddddddddd"
        func install(_ base: URL) throws -> (config: URL, org: URL, file: URL) {
            let config = base.appendingPathComponent("config.json")
            let accountRoot = base.appendingPathComponent("claude-code-sessions/" + account)
            let org = accountRoot.appendingPathComponent(organization)
            let file = org.appendingPathComponent(id + ".json")
            files.put(try json(["lastKnownAccountUuid": account]), at: config)
            files.directory(accountRoot); files.directory(org)
            files.put(try json(["sessionId": id, "cliSessionId": cli]), at: file)
            return (config, org, file)
        }
        let scanned = try install(root.appendingPathComponent("scanned"))
        let other = try install(root.appendingPathComponent("other"))
        XCTAssertEqual(ClaudeDesktopRecords.load(configFiles: [scanned.config, other.config], files: files).count, 2)

        files.setReadable(false, at: scanned.org)
        XCTAssertTrue(ClaudeDesktopRecords.load(configFiles: [scanned.config], files: files).isEmpty)
        files.setReadable(true, at: scanned.org)
        XCTAssertEqual(ClaudeDesktopRecords.load(configFiles: [scanned.config], files: files).count, 1)
        XCTAssertEqual(files.readCount(scanned.file), 1, "An unreadable organization does not invalidate cached records")

        files.setPresent(false, at: scanned.file)
        XCTAssertTrue(ClaudeDesktopRecords.load(configFiles: [scanned.config], files: files).isEmpty)
        // Restore the fixture with the same stamp so a fresh payload read proves eviction.
        files.setPresent(true, at: scanned.file)
        XCTAssertEqual(ClaudeDesktopRecords.load(configFiles: [scanned.config, other.config], files: files).count, 2)
        XCTAssertEqual(files.readCount(scanned.file), 2)
        XCTAssertEqual(files.readCount(other.file), 1, "Scanning one profile preserves the other profile's cache")
    }

    func testJSONNumbersRejectBooleansNonfiniteValuesAndOtherTypesOnEveryPlatform() throws {
        for text in ["true", "false", "null", "\"1\"", "{}", "[]"] {
            let value = try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
            XCTAssertNil(ClaudeQuotaDecoder.number(value), text)
        }
        for value in [0.0, 1, -1, 0.5, 123.25] {
            let decoded = try JSONSerialization.jsonObject(with: json(value), options: [.fragmentsAllowed])
            XCTAssertEqual(ClaudeQuotaDecoder.number(decoded), value)
        }
        for value in [Double.infinity, -.infinity, .nan] { XCTAssertNil(ClaudeQuotaDecoder.number(NSNumber(value: value))) }
        for value in [NSNumber(value: Int8(0)), NSNumber(value: Int8(1)), NSNumber(value: UInt8(1))] {
            XCTAssertEqual(ClaudeQuotaDecoder.number(value), value.doubleValue)
        }
        XCTAssertThrowsError(try ClaudeQuotaDecoder.decodeUsage(json(["five_hour": ["utilization": true, "resets_at": date.timeIntervalSince1970 + 300]])))
        let scope = String(repeating: "a", count: 64)
        let cache: [String: Any] = ["version": true, "account_binding": scope, "scope": scope,
            "access_token": "synthetic-token", "expires_at": date.timeIntervalSince1970 + 100]
        XCTAssertNil(try ClaudeQuotaCredentialCache.decode(json(cache), accountBinding: scope, expectedScope: scope, now: date))
    }

    func testAccountIdentityUsesInjectedFileIdentityAndNeverReadsAnotherProfile() throws {
        let files = Files(), user = URL(fileURLWithPath: "/synthetic/shared-user-" + UUID().uuidString, isDirectory: true)
        let home = user.appendingPathComponent(".claude"), config = user.appendingPathComponent(".claude.json")
        try files.put(json(["oauthAccount": ["accountUuid": account, "organizationUuid": organization]]), at: config)
        let first = try XCTUnwrap(ClaudeCredentialStore.identity(userHome: user, home: home, files: files))
        XCTAssertEqual(ClaudeCredentialStore.identity(userHome: user, home: home, files: files)?.scope, first.scope)
        XCTAssertEqual(files.readCount(config), 1)
        XCTAssertNil(ClaudeCredentialStore.identity(userHome: user, home: user.appendingPathComponent("custom"), files: files))
        XCTAssertEqual(files.readCount(config), 1)
        try files.put(json(["oauthAccount": ["accountUuid": cli, "organizationUuid": organization]]), at: config)
        XCTAssertNotEqual(ClaudeCredentialStore.identity(userHome: user, home: home, files: files)?.scope, first.scope)
        XCTAssertEqual(files.readCount(config), 2)
    }

    func testDesktopConfigurationValidatesItsFileBeforeReadingAccountIdentity() throws {
        let files = Files(), config = URL(fileURLWithPath: "/synthetic/desktop/config.json"), events = Events()
        files.put(Data("{}".utf8), at: config)
        XCTAssertNil(ClaudeDesktopCredentialStore.configuration(at: config, files: files, identity: { events.append("identity"); return nil }))
        XCTAssertTrue(events.snapshot.isEmpty)
        try files.put(json(["lastKnownAccountUuid": account.uppercased(), "oauth:tokenCacheV2": Data("v10-synthetic".utf8).base64EncodedString()]), at: config)
        let value = ClaudeDesktopCredentialStore.configuration(at: config, files: files, identity: { events.append("identity"); return nil })
        XCTAssertEqual(value?.account, account)
        XCTAssertEqual(events.snapshot, ["identity"])
    }

    func testDesktopRecordsUseInjectedRootsAndRejectSymbolicEntriesAndAmbiguousRoutes() async throws {
        let files = Files(), base = URL(fileURLWithPath: "/synthetic/desktop"), home = URL(fileURLWithPath: "/synthetic/claude")
        let root = base.appendingPathComponent("claude-code-sessions/" + account), org = root.appendingPathComponent(organization)
        files.directory(root); files.directory(org)
        try files.put(json(["lastKnownAccountUuid": account]), at: base.appendingPathComponent("config.json"))
        let local = "local_dddddddd-dddd-dddd-dddd-dddddddddddd", linked = "local_eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"
        func record(_ id: String) throws -> Data {
            try json(["sessionId": id, "cliSessionId": cli, "sshConfig": ["sshHost": "fixture", "sshPort": 2222],
                "bridgeSessionIds": ["session_synthetic-cloud"]])
        }
        try files.put(record(local), at: org.appendingPathComponent(local + ".json"))
        let linkedURL = org.appendingPathComponent(linked + ".json")
        try files.put(record(linked), at: linkedURL, regular: false)
        XCTAssertEqual(ClaudeDesktopRecords.remoteMirrorSessionIDs(claudeHome: home, defaultClaudeHome: home, directory: base, files: files), [cli])
        XCTAssertTrue(ClaudeDesktopRecords.remoteMirrorSessionIDs(claudeHome: home.appendingPathComponent("custom"), defaultClaudeHome: home, directory: base, files: files).isEmpty)
        XCTAssertEqual(ClaudeDesktopRecords.cloudSessionIDs(directory: base, files: files), ["synthetic-cloud"])
        XCTAssertEqual(files.readCount(linkedURL), 0)
        let route = ClaudeSSHRoute(hostname: "fixture", user: "synthetic", port: 2222)
        let matched = await ClaudeDesktopRecords.desktopSessionID(for: cli, sourceHostID: "remote-ssh-discovered:fixture", directory: base, files: files) { _, _ in route }
        XCTAssertEqual(matched, local)
        try files.put(record(linked), at: linkedURL)
        XCTAssertTrue(ClaudeDesktopRecords.remoteMirrorSessionIDs(claudeHome: home, defaultClaudeHome: home, directory: base, files: files).isEmpty)
        let ambiguous = await ClaudeDesktopRecords.desktopSessionID(for: cli, sourceHostID: "remote-ssh-discovered:fixture", directory: base, files: files) { _, _ in route }
        XCTAssertNil(ambiguous)
    }

    func testInjectedCredentialAndTransportCleanupKeepTheOriginalConnectionBoundary() async throws {
        let files = Files(), events = Events(), capturedAt = date, scope = String(repeating: "a", count: 64)
        let data = try json(["five_hour": ["utilization": 20, "resets_at": date.timeIntervalSince1970 + 300]])
        let value = ClaudeQuotaClient(statusLineURL: URL(fileURLWithPath: "/synthetic/absent.json"), files: files,
            credentialProvider: { .init(token: "synthetic-token", expiresAt: capturedAt.addingTimeInterval(100), plan: nil, scope: scope) },
            identityProvider: { (scope, "synthetic-org") }, transport: { request in
                (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }, now: { capturedAt }, persistVerifiedCredentials: true,
            rememberCredential: { _, _ in events.append("remember"); return true },
            finishConnectionAttempt: { events.append("finish") }, discardCredentialMemory: { events.append("discard") },
            invalidateTransport: { events.append("transport") })
        _ = try await value.readQuota()
        XCTAssertEqual(events.snapshot, ["remember", "finish"])
        await value.shutdown()
        XCTAssertEqual(events.snapshot, ["remember", "finish", "discard", "transport"])
        let web = ClaudeWebQuotaClient(cookieProvider: { nil }, metadataProvider: { .init() },
            transport: { _ in XCTFail("No request during shutdown"); throw ClaudeQuotaError.connectionFailed }, now: { capturedAt },
            invalidateTransport: { events.append("web") })
        await web.shutdown()
        let cloud = ClaudeCloudProjectMonitor(cookieProvider: { nil },
            transport: { _ in XCTFail("No request during shutdown"); throw ClaudeCloudFailure.connection }, now: { capturedAt },
            invalidateTransport: { events.append("cloud") })
        await cloud.shutdown()
        XCTAssertEqual(Array(events.snapshot.suffix(2)), ["web", "cloud"])
    }

}
