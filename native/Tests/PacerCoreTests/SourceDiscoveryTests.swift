#if canImport(PacerMacSupport)
import PacerMacSupport
#else
@testable import PacerEngineSupport
#endif
import XCTest
import SQLite3
@testable import PacerCore

final class SourceDiscoveryTests: XCTestCase {
    func testLongRolloutRecoversItsMatchingTurnModel() async throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(), formatter = DateFormatter(); formatter.dateFormat = "yyyy/MM/dd"
        let day = home.appendingPathComponent("sessions/" + formatter.string(from: now))
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased(), file = day.appendingPathComponent("rollout-" + id + ".jsonl")
        var bytes = try record("session_meta", payload: ["id": id], at: now)
        bytes += try record("event_msg", payload: ["type": "task_started", "turn_id": "turn"], at: now)
        bytes += try record("turn_context", payload: ["turn_id": "turn", "model": "gpt-fixture", "effort": NSNull()], at: now)
        bytes += try record("ignored", payload: ["padding": String(repeating: "x", count: 600_000)], at: now)
        try bytes.write(to: file)
        try CodexHookFixture.announceAll(home: home, at: now)
        let result = await LocalActivityReader().read(home: home, now: now)
        XCTAssertEqual(result.activities.first?.turnID, "turn")
        XCTAssertEqual(result.activities.first?.modelName, "gpt-fixture")
        XCTAssertNil(result.activities.first?.reasoningEffort)
    }

    func testRemovedRunningLogBecomesUnconfirmedAndFreesItsCursor() async throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(), formatter = DateFormatter(); formatter.dateFormat = "yyyy/MM/dd"
        let day = home.appendingPathComponent("sessions/" + formatter.string(from: now))
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let file = day.appendingPathComponent("rollout-" + UUID().uuidString + ".jsonl")
        try record("event_msg", payload: ["type": "task_started", "turn_id": "turn"], at: now).write(to: file)
        let reader = LocalActivityReader()
        try CodexHookFixture.announceAll(home: home, at: now)
        let first = await reader.read(home: home, now: now)
        XCTAssertEqual(first.activities.first?.phase, .running)
        try FileManager.default.removeItem(at: file)
        try CodexHookFixture.announceAll(home: home, at: now.addingTimeInterval(3600))
        let lost = await reader.read(home: home, now: now.addingTimeInterval(3600))
        XCTAssertEqual(lost.activities.first?.phase, .unknown)
        try CodexHookFixture.announceAll(home: home, at: now.addingTimeInterval(3601))
        let next = await reader.read(home: home, now: now.addingTimeInterval(3601))
        XCTAssertTrue(next.activities.isEmpty)
    }
    private func temp() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }
    private func database(home: URL, rollout: URL) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE threads (rollout_path TEXT, archived INTEGER, recency_at_ms INTEGER, thread_source TEXT, model TEXT, title TEXT)", nil, nil, nil), SQLITE_OK)
        let path = rollout.path.replacingOccurrences(of: "'", with: "''")
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO threads VALUES ('\(path)',0,123,'user','gpt-test','Resumed analysis')", nil, nil, nil), SQLITE_OK)
    }
    private func record(_ type: String, payload: [String: Any], at date: Date) throws -> Data {
        let f = ISO8601DateFormatter()
        return try JSONSerialization.data(withJSONObject: ["timestamp":f.string(from: date),"type":type,"payload":payload]) + Data([10])
    }
    func testOldDateResumedSessionIsFoundThroughReadOnlyIndex() async throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let day = home.appendingPathComponent("sessions/2025/01/01")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let file = day.appendingPathComponent("resumed.jsonl")
        let now = Date()
        try record("event_msg", payload: ["type":"task_started","turn_id":"resumed"], at: now).write(to: file)
        try database(home: home, rollout: file)
        try CodexHookFixture.announceAll(home: home, at: now)
        let result = await LocalActivityReader().read(home: home, now: now)
        XCTAssertEqual(result.activities.first?.phase, .running)
        XCTAssertEqual(result.activities.first?.title, "Resumed analysis")
        XCTAssertTrue(result.watchURLs.contains { $0.standardizedFileURL.path == day.standardizedFileURL.path })
    }
    /// Codex can index a Windows rollout as `\\?\C:\...` (#276). The index reads it as
    /// the hooks do, so a session resumed from an older day folder keeps Codex's title;
    /// a row outside the home's rollout trees, or one Windows would read differently, is not used.
    func testTheIndexReadsAWindowsExtendedPathAsTheHooksDo() async throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        try XCTSkipUnless(CodexHookSpool.windowsComponents(home.standardizedFileURL.path) != nil, "Windows paths only")
        func native(_ url: URL) -> String {
            var path = url.standardizedFileURL.path
            if path.hasPrefix("/"), path.dropFirst().dropFirst().first == ":" { path.removeFirst() }
            return path.replacingOccurrences(of: "/", with: "\\")
        }
        let day = home.appendingPathComponent("sessions/2025/01/01")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let now = Date()
        let drive = day.appendingPathComponent("rollout-2025-01-01T00-00-00-019a0000-0000-7000-8000-000000276001.jsonl")
        let extended = day.appendingPathComponent("rollout-2025-01-01T00-00-00-019a0000-0000-7000-8000-000000276002.jsonl")
        for (file, turn) in [(drive, "drive"), (extended, "extended")] {
            try record("event_msg", payload: ["type": "task_started", "turn_id": turn], at: now).write(to: file)
        }
        let outside = home.appendingPathComponent("elsewhere.jsonl"); try Data().write(to: outside)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE threads (rollout_path TEXT, archived INTEGER, recency_at_ms INTEGER, title TEXT)", nil, nil, nil), SQLITE_OK)
        for (path, title) in [(native(drive), "Drive path"), (#"\\?\"# + native(extended), "Extended path"),
                              (#"\\?\"# + native(outside), "Outside the rollout trees"),
                              (#"\\?\"# + native(day) + #"\..\01\"# + extended.lastPathComponent, "Dot segment"),
                              (#"\\?\"# + native(extended) + ":stream", "Alternate stream")] {
            let row = "INSERT INTO threads VALUES ('\(path.replacingOccurrences(of: "'", with: "''"))',0,123,'\(title)')"
            XCTAssertEqual(sqlite3_exec(db, row, nil, nil, nil), SQLITE_OK)
        }
        sqlite3_close(db)
        XCTAssertEqual(Set(SessionIndex.entries(home: home).compactMap(\.title)), ["Drive path", "Extended path"],
                       "Both spellings of a rollout in the sessions tree count; nothing else does")
        try CodexHookFixture.announce([drive, extended], home: home, at: now)
        let result = await LocalActivityReader().read(home: home, now: now)
        XCTAssertEqual(Set(result.activities.compactMap(\.title)), ["Drive path", "Extended path"],
                       "The task Codex indexed with \\\\?\\ keeps its title instead of the project's name")
    }
    func testAssignedConversationNameTakesPrecedenceOverOriginalPromptTitle() async throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let day = home.appendingPathComponent("sessions/2025/01/01")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let file = day.appendingPathComponent("named.jsonl")
        let now = Date()
        try record("event_msg", payload: ["type":"task_started","turn_id":"named"], at: now).write(to: file)
        try database(home: home, rollout: file)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "ALTER TABLE threads ADD COLUMN name TEXT", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE threads SET name='Assigned conversation'", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        try CodexHookFixture.announceAll(home: home, at: now)
        let result = await LocalActivityReader().read(home: home, now: now)
        XCTAssertEqual(result.activities.first?.title, "Assigned conversation")
    }
    func testANameCodexAssignsWhileTheTaskRunsShowsWithinFiveSeconds() async throws {
        // Codex Desktop starts a chat in a folder named from its first words
        // ("zhi-zuo") and names it 11 s later; the reads in between are metrics-only.
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(), formatter = DateFormatter(); formatter.dateFormat = "yyyy/MM/dd"
        let day = home.appendingPathComponent("sessions/" + formatter.string(from: now))
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let file = day.appendingPathComponent("rollout-" + UUID().uuidString.lowercased() + ".jsonl")
        try record("event_msg", payload: ["type": "task_started", "turn_id": "named-later"], at: now).write(to: file)
        try database(home: home, rollout: file)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "ALTER TABLE threads ADD COLUMN name TEXT; UPDATE threads SET title=NULL", nil, nil, nil), SQLITE_OK)
        let reader = LocalActivityReader()
        try CodexHookFixture.announceAll(home: home, at: now)
        let started = await reader.read(home: home, now: now)
        XCTAssertNil(started.activities.first?.title)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE threads SET name='Random number generator'", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        try CodexHookFixture.announceAll(home: home, at: now.addingTimeInterval(1))
        let soon = await reader.read(home: home, now: now.addingTimeInterval(1), metricsOnly: true)
        XCTAssertNil(soon.activities.first?.title, "Metrics-only reads reread names at most every five seconds")
        try CodexHookFixture.announceAll(home: home, at: now.addingTimeInterval(6))
        let named = await reader.read(home: home, now: now.addingTimeInterval(6), metricsOnly: true)
        XCTAssertEqual(named.activities.first?.title, "Random number generator")
    }
    func testFollowedTitlesUseTheFirstExistingRowInsideTheOriginalWindow() throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        func rollout(_ name: String) throws -> URL {
            let url = home.appendingPathComponent("sessions/" + name + ".jsonl")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            return try XCTUnwrap(CodexHookSpool.transcript(url.path, home: home))
        }
        let first = try rollout("2025/01/01/same"), other = try rollout("2026/01/01/same")
        let last = try rollout("2025/01/01/空 # %"), beyond = try rollout("2025/01/01/beyond")
        let parent = "019a0000-0000-7000-8000-000000000001"
        let source = #"{"subAgent":{"threadSpawn":{"parentThreadId":"\#(parent)"}}}"#
        func path(_ url: URL) -> String { url.path.replacingOccurrences(of: "'", with: "''") }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        // Three eligible rows and 252 missing ones place the old rollout exactly at 256.
        let sql = """
        CREATE TABLE threads (rollout_path TEXT, archived INTEGER, recency_at_ms INTEGER, thread_source TEXT,
                              model TEXT, title TEXT, name TEXT, source TEXT);
        INSERT INTO threads VALUES
          ('\(path(first))',1,900,'user',NULL,'archived',NULL,NULL),
          ('\(path(first))',0,800,'guardian_review',NULL,'guardian',NULL,NULL),
          ('\(path(first))',0,700,'auto_review',NULL,'review',NULL,NULL),
          ('\(path(first))',0,600,'autoreview',NULL,'review',NULL,NULL),
          ('\(path(first))',0,500,NULL,'codex-auto-review-small','model',NULL,NULL),
          ('\(path(other))',0,400,NULL,NULL,'same basename',NULL,NULL),
          ('\(path(first))',0,300,NULL,NULL,'original','assigned','\(source)'),
          ('\(path(first))',0,200,NULL,NULL,'duplicate',NULL,NULL),
          ('\(path(last))',0,2,NULL,NULL,'last','  ',NULL),
          ('\(path(beyond))',0,1,NULL,NULL,'outside',NULL,NULL);
        WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<252)
        INSERT INTO threads SELECT '\(path(first)).missing.jsonl',0,100,NULL,NULL,NULL,NULL,NULL FROM seq;
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let all = SessionIndex.entries(home: home)
        XCTAssertEqual(all.map(\.url), [other, first, first, last])
        XCTAssertEqual(SessionIndex.files(home: home), all.map(\.url))
        let selected = SessionIndex.entries(home: home, matching: [beyond, last, first, first])
        XCTAssertEqual(selected.map(\.url), [first, last])
        XCTAssertEqual(selected.map(\.title), ["assigned", "last"])
        XCTAssertEqual(selected.map(\.parentThreadID), [parent, nil])
        try FileManager.default.removeItem(at: first)
        XCTAssertTrue(SessionIndex.entries(home: home, matching: [first, beyond]).isEmpty)
    }

    func testIndexedTitleAndParentSurviveALeadingByteOrderMarkInTheRolloutName() async throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(), id = UUID().uuidString.lowercased(), parent = UUID().uuidString.lowercased()
        let file = home.appendingPathComponent("sessions/\u{FEFF}rollout-\(id).jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try record("event_msg", payload: ["type": "task_started", "turn_id": "turn"], at: now).write(to: file)
        // The name prefilter is POSIX only. Where hook paths cannot name this file (Windows), it is never followed.
        try XCTSkipIf(CodexHookSpool.transcript(file.path, home: home) != file.standardizedFileURL,
                      "This host's hook paths cannot name a rollout that starts with U+FEFF")
        try CodexHookFixture.announce([file], home: home, at: now)
        try database(home: home, rollout: file)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let source = #"{"subagent":{"thread_spawn":{"parent_thread_id":"\#(parent)"}}}"#
        let sql = "ALTER TABLE threads ADD COLUMN source TEXT; UPDATE threads SET source='\(source)'"
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(SessionIndex.entries(home: home).first?.url, file.standardizedFileURL)

        let result = await LocalActivityReader().read(home: home, now: now)
        XCTAssertEqual(result.activities.first?.title, "Resumed analysis")
        XCTAssertEqual(result.activities.first?.parentThreadID, parent)
    }

    func testDiscoveryClassifiesTheRolloutReplacedDuringTitleLookup() async throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(), id = UUID().uuidString.lowercased()
        let file = home.appendingPathComponent("sessions/rollout-\(id).jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: file)
        try CodexHookFixture.announce([file], home: home, turn: "turn", at: now)

        // Only classification can see the ignored header outside the 512 KiB attachment tail.
        let replacement = try record("session_meta", payload: ["id": id, "originator": "fixture-client",
                                                               "cwd": "/fixture/zotero-chat/translate"], at: now)
            + record("ignored", payload: ["padding": String(repeating: "x", count: 600_000)], at: now)
            + record("event_msg", payload: ["type": "task_started", "turn_id": "turn"], at: now)
        let reader = LocalActivityReader(indexEntries: { _, files in
            XCTAssertTrue(files.contains(file.standardizedFileURL))
            do { try replacement.write(to: file, options: .atomic) }
            catch { XCTFail("Replacement failed: \(error)") }
            return []
        })
        let result = await reader.read(home: home, now: now)
        XCTAssertEqual(result.excludedIDs, ["local:" + id])
        XCTAssertTrue(result.activities.isEmpty)
        XCTAssertFalse(result.watchURLs.contains(file.standardizedFileURL))
    }

    func testMetricsDropsWatchesForARolloutDeletedDuringTitleLookup() async throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(), file = home.appendingPathComponent("sessions/rollout-\(UUID().uuidString).jsonl")
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try record("event_msg", payload: ["type": "task_started", "turn_id": "turn"], at: now).write(to: file)
        try CodexHookFixture.announce([file], home: home, turn: "turn", at: now)
        let reader = LocalActivityReader(indexEntries: { home, files in
            let entries = SessionIndex.entries(home: home, matching: files)
            if !entries.isEmpty {
                do { try FileManager.default.removeItem(at: file) }
                catch { XCTFail("Deletion failed: \(error)") }
            }
            return entries
        })
        let first = await reader.read(home: home, now: now)
        XCTAssertEqual(first.activities.first?.phase, .running)
        XCTAssertTrue(first.watchURLs.contains(file.standardizedFileURL))
        XCTAssertTrue(first.watchURLs.contains(directory.standardizedFileURL))

        try database(home: home, rollout: file)
        let lost = await reader.read(home: home, now: now.addingTimeInterval(5), metricsOnly: true)
        XCTAssertEqual(lost.activities.first?.phase, .unknown)
        XCTAssertFalse(lost.watchURLs.contains(file.standardizedFileURL))
        XCTAssertFalse(lost.watchURLs.contains(directory.standardizedFileURL))
    }

    func testDiscoveryRefreshesARunningCursorAfterItsHookAgesOut() async throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(), file = home.appendingPathComponent("sessions/rollout-\(UUID().uuidString).jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try record("event_msg", payload: ["type": "task_started", "turn_id": "turn"], at: now).write(to: file)
        try CodexHookFixture.announce([file], home: home, at: now.addingTimeInterval(1 - LocalActivityReader.recentWindow))
        let reader = LocalActivityReader()
        let first = await reader.read(home: home, now: now)
        XCTAssertEqual(first.activities.first?.phase, .running)
        try database(home: home, rollout: file)
        let refreshed = await reader.read(home: home, now: now.addingTimeInterval(5))
        XCTAssertEqual(refreshed.activities.first?.title, "Resumed analysis")
    }

    func testTitleRefreshReopensTheNewestUsableDatabaseAndFollowsReplacement() async throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent("sessions/2024/01/01", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date(), id = UUID().uuidString.lowercased()
        let reader = LocalActivityReader(fileMetadata: { TestFileSystem().metadata($0) })
        let file = folder.appendingPathComponent("rollout-\(id).jsonl")
        func replace(_ turn: String) throws {
            let log = try record("session_meta", payload: ["id": id, "originator": "codex-tui"], at: now)
                + record("event_msg", payload: ["type": "task_started", "turn_id": turn], at: now)
                + record("turn_context", payload: ["turn_id": turn, "approvals_reviewer": "user"], at: now)
            try log.write(to: file, options: .atomic)
        }
        try replace("one")
        try CodexHookFixture.announce([file], home: home, turn: "one", at: now)
        try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", turn: "one", approval: "exec", at: now)
        let missing = await reader.read(home: home, now: now)
        XCTAssertNil(missing.activities.first?.title)
        XCTAssertEqual(missing.requests.count, 1)
        try database(home: home, rollout: file)
        let soon = await reader.read(home: home, now: now.addingTimeInterval(4.99))
        XCTAssertNil(soon.activities.first?.title)
        let found = await reader.read(home: home, now: now.addingTimeInterval(5), metricsOnly: true)
        XCTAssertEqual(CodexOriginLookup(home: home).lookup(id)?.url.lastPathComponent, file.lastPathComponent)
        XCTAssertEqual(found.activities.first?.title, "Resumed analysis")
        XCTAssertEqual(found.watchURLs, missing.watchURLs)
        XCTAssertEqual(found.requests.map(\.id), missing.requests.map(\.id))

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("state_12.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func execute(_ sql: String) { XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK) }
        let path = file.path.replacingOccurrences(of: "'", with: "''")
        let parent = UUID().uuidString.lowercased()
        let source = #"{"subagent":{"thread_spawn":{"parent_thread_id":"\#(parent)"}}}"#
        execute("CREATE TABLE threads (rollout_path TEXT, name TEXT, source TEXT); INSERT INTO threads VALUES ('\(path)','new','\(source)'); BEGIN EXCLUSIVE")
        let start = ProcessInfo.processInfo.systemUptime
        let locked = await reader.read(home: home, now: now.addingTimeInterval(10), metricsOnly: true)
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start, 0.04, "Allow SQLite its 50 ms busy timeout")
        XCTAssertEqual(locked.activities.first?.title, "Resumed analysis")
        execute("COMMIT")
        let early = await reader.read(home: home, now: now.addingTimeInterval(14.99))
        XCTAssertEqual(early.activities.first?.title, "Resumed analysis")
        let newer = await reader.read(home: home, now: now.addingTimeInterval(15), metricsOnly: true)
        XCTAssertEqual(newer.activities.first?.title, "new")
        XCTAssertEqual(newer.activities.first?.parentThreadID, parent)
        XCTAssertTrue(newer.requests.isEmpty, "A permission request is no longer on a root turn")
        execute("UPDATE threads SET name='renamed'")
        try replace("two")
        let replaced = await reader.read(home: home, now: now.addingTimeInterval(20))
        XCTAssertEqual(replaced.activities.first?.turnID, "two")
        XCTAssertEqual(replaced.activities.first?.parentThreadID, parent)
        XCTAssertEqual(replaced.activities.first?.title, "renamed")
        XCTAssertEqual(replaced.watchURLs, missing.watchURLs)
        XCTAssertTrue(replaced.requests.isEmpty)
        try FileManager.default.removeItem(at: file)
        let lost = await reader.read(home: home, now: now.addingTimeInterval(25), metricsOnly: true)
        XCTAssertEqual(lost.activities.first?.phase, .unknown)
        XCTAssertEqual(lost.activities.first?.title, "renamed")
        XCTAssertFalse(lost.watchURLs.contains(file))
    }

    func testIndexCannotReadPathsOutsideSelectedCodexHome() throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let outside = home.appendingPathComponent("private.jsonl")
        try Data().write(to: outside)
        try database(home: home, rollout: outside)
        XCTAssertTrue(SessionIndex.files(home: home).isEmpty)
    }
    func testRemoteDiscoveryOnlyUsesEnabledConfiguredSafeSshAliases() throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let state: [String:Any] = [
            "codex-managed-remote-connections":[
                ["hostId":"remote-ssh-discovered:one","displayName":"one","source":"discovered","alias":"one"],
                ["hostId":"remote-ssh-discovered:unsafe","displayName":"unsafe","source":"discovered","alias":"-oProxyCommand=bad"],
                ["hostId":"remote-ssh-discovered:off","displayName":"off","source":"discovered","alias":"off"]],
            "remote-connection-auto-connect-by-host-id":["remote-ssh-discovered:one":true,"remote-ssh-discovered:unsafe":true,"remote-ssh-discovered:off":false]]
        try JSONSerialization.data(withJSONObject:state).write(to:home.appendingPathComponent(".codex-global-state.json"))
        XCTAssertEqual(RemoteActivityTarget.configured(home:home).map(\.alias), ["one"])
    }
    func testCodexOffHostsLeaveSlotsForLaterDesktopEntries() throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let aliases = (0..<10).map { "fixture-\($0)" }
        let ids = aliases.map { ConnectionSource.sshPrefix + $0 }
        let rows = zip(ids, aliases).map { ["hostId": $0, "alias": $1, "source": "discovered"] }
        try JSONSerialization.data(withJSONObject: ["codex-managed-remote-connections": rows,
            "remote-connection-auto-connect-by-host-id": Dictionary(uniqueKeysWithValues: ids.map { ($0, true) })])
            .write(to: home.appendingPathComponent(".codex-global-state.json"))
        let off = SSHHostMonitoring(offIDs: Array(ids.prefix(2)))
        for discovered in [RemoteActivityTarget.configured(home: home), RemoteActivityTarget.claudeCodexTargets(home: home)] {
            XCTAssertEqual(off.monitored(discovered).map(\.id), Array(ids.dropFirst(2)))
        }
    }

    func testSSHDiscoveryFollowsTheCurrentDesktopAccount() throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".codex-global-state.json")
        let first = String(repeating: "a", count: 64), second = String(repeating: "b", count: 64)
        let one = "remote-ssh-discovered:one", two = "remote-ssh-discovered:two"
        let flags = "remote-connection-auto-connect-by-host-id"
        let routes = "app-server-migrated-pinned-thread-ids-by-host"
        let owner = "electron-renderer-content-owner"
        var state: [String: Any] = [
            "codex-managed-remote-connections": [
                ["hostId": one, "source": "discovered", "alias": "one"],
                ["hostId": two, "source": "discovered", "alias": "two"]],
            flags: [one: true, two: true],
            routes: [two + ":/legacy/codex": [] as [String]],
            "electron-account-remote-preference:\(flags):\(first)": [one: true, two: false],
            "electron-account-remote-preference:\(flags):\(second)": [one: false, two: true],
            "electron-owner-value:\(routes):\(first)": [
                one + ":/srv/first/codex": [] as [String], two + ":/srv/first/other": [] as [String]]
        ]
        func write(ownerValue: String) throws {
            state[owner] = ownerValue
            try JSONSerialization.data(withJSONObject: state).write(to: file, options: .atomic)
        }
        try write(ownerValue: first)
        var targets = RemoteActivityTarget.configured(home: home)
        XCTAssertEqual(targets.map(\.alias), ["one"])
        XCTAssertEqual(targets.map(\.home), ["/srv/first/codex"])

        try write(ownerValue: second)
        targets = RemoteActivityTarget.configured(home: home)
        XCTAssertEqual(targets.map(\.alias), ["two"])
        XCTAssertEqual(targets.map(\.home), ["~/.codex"])

        try write(ownerValue: String(repeating: "c", count: 64))
        XCTAssertTrue(RemoteActivityTarget.configured(home: home).isEmpty)

        try write(ownerValue: "signed-out")
        XCTAssertTrue(RemoteActivityTarget.configured(home: home).isEmpty)
    }

    func testCodexManagedSSHUsesTheSavedRouteAndCurrentAccount() throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let owner = String(repeating: "a", count: 64)
        let legacy = "remote-ssh-discovered:alias"
        let id = "remote-ssh-codex-managed:019a0000-0000-7000-8000-000000000001"
        let off = "remote-ssh-codex-managed:off"
        let malformed = "remote-ssh-codex-managed:malformed"
        let noOptions = "remote-ssh-codex-managed:defaults"
        let flags = "remote-connection-auto-connect-by-host-id"
        let routes = "app-server-migrated-pinned-thread-ids-by-host"
        let managed: [String: Any] = ["hostId": id, "source": "codex-managed", "alias": NSNull(),
            "displayName": "Build server", "hostname": "fixture@build.example.test", "sshPort": 2222, "identity": "~/fixture key"]
        let other: [[String: Any]] = [
            ["hostId": off, "source": "codex-managed", "hostname": "off.example.test"],
            ["hostId": malformed, "source": "codex-managed", "hostname": "bad.example.test", "sshPort": 65536],
            ["hostId": noOptions, "source": "codex-managed", "hostname": "default.example.test", "sshPort": NSNull(), "identity": NSNull()],
            ["hostId": legacy, "source": "discovered", "alias": "alias"]]
        let state: [String: Any] = [
            "codex-managed-remote-connections": [managed, managed] + other,
            "electron-renderer-content-owner": owner,
            flags: [id: false, off: true],
            "electron-account-remote-preference:\(flags):\(owner)": [legacy: true, id: true, malformed: true, noOptions: true],
            "electron-owner-value:\(routes):\(owner)": [id + ":/srv/codex": [] as [String]]]
        try JSONSerialization.data(withJSONObject: state).write(to: home.appendingPathComponent(".codex-global-state.json"))

        let targets = RemoteActivityTarget.configured(home: home)
        XCTAssertEqual(targets.map(\.id), [legacy, id, noOptions])
        let routed = try XCTUnwrap(targets.first { $0.id == id })
        XCTAssertEqual(routed.name, "Build server")
        XCTAssertEqual(routed.home, "/srv/codex")
        XCTAssertEqual(routed.sshIdentityFile, "~/fixture key")
        let arguments = try XCTUnwrap(routed.sshArguments())
        XCTAssertEqual(Array(arguments.suffix(6)), ["-p", "2222", "-i", ("~/fixture key" as NSString).expandingTildeInPath,
                                                   "--", "fixture@build.example.test"])
        let defaults = try XCTUnwrap(targets.first { $0.id == noOptions })
        XCTAssertNil(defaults.sshPort)
        XCTAssertNil(defaults.sshIdentityFile)
        XCTAssertEqual(defaults.home, "~/.codex")
        let claude = RemoteActivityTarget.claudeCodexTargets(home: home)
        XCTAssertEqual(claude.map(\.id), [legacy, id, noOptions], "Claude follows hosts added in Desktop too")
        let claudeRoute = try XCTUnwrap(claude.first { $0.id == id })
        XCTAssertEqual(claudeRoute.home, "~/.claude")
        XCTAssertEqual(claudeRoute.sshArguments(), routed.sshArguments(), "Claude reaches the host by the same saved route")
    }

    func testSshAndRemoteControlDiscoveryShareOneScanAndFollowEachRewrite() throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".codex-global-state.json")
        func write(_ rows: [Any], flag: Any, padding: Int) throws {
            let state: [String: Any] = [
                "codex-managed-remote-connections": rows,
                "remote-connection-auto-connect-by-host-id": ["remote-ssh-discovered:one": flag],
                "app-server-migrated-pinned-thread-ids-by-host": ["remote-ssh-discovered:one:/srv/codex": [], "remote-control:desk:/": []],
                "thread-project-membership-host-ids": ["019a0000-0000-7000-8000-000000000001": "remote-control:laptop"],
                "unrelated": String(repeating: "x", count: padding)]
            try JSONSerialization.data(withJSONObject: state).write(to: file)
        }
        let row: [String: Any] = ["hostId": "remote-ssh-discovered:one", "displayName": "Build \"one\"", "source": "discovered", "alias": "one"]
        try write([row], flag: true, padding: 1)
        let ssh = try XCTUnwrap(RemoteActivityTarget.readConfiguration(home: home))
        XCTAssertEqual(ssh.map(\.alias), ["one"]); XCTAssertEqual(ssh.first?.home, "/srv/codex"); XCTAssertEqual(ssh.first?.name, "Build \"one\"")
        // A malformed row voids only the SSH list; a non-Boolean flag reads as off.
        try write([row, "not an object"], flag: true, padding: 2)
        XCTAssertNil(RemoteActivityTarget.readConfiguration(home: home))
        try write([row], flag: 1, padding: 3)
        XCTAssertEqual(RemoteActivityTarget.readConfiguration(home: home)?.count, 0)
    }
    func testLocalAndSshFreshRatesAggregateAndOldRatesRemainMarkedWithoutSelection() throws {
        let start = Date(timeIntervalSince1970: 1000000)
        var local = SessionActivity(id: "local")
        var ssh = SessionActivity(id: "ssh", sourceHost: "one")
        for (seconds, count) in [(0.0, 100), (2.0, 120)] {
            if seconds == 0 {
                local.consume(try record("event_msg", payload: ["type":"task_started","turn_id":"local"], at: start))
                ssh.consume(try record("event_msg", payload: ["type":"task_started","turn_id":"ssh"], at: start))
            }
            local.consume(try record("event_msg", payload: ["type":"token_count","info":["total_token_usage":["output_tokens":count]]], at:start.addingTimeInterval(seconds)))
            ssh.consume(try record("event_msg", payload: ["type":"token_count","info":["total_token_usage":["output_tokens":count * 2]]], at:start.addingTimeInterval(seconds)))
        }
        let fresh = ActivityOverview(activities: [local, ssh], at: start.addingTimeInterval(3))
        XCTAssertEqual(fresh.displayedRate, 30)
        XCTAssertTrue(fresh.rateIsFresh)
        let overview = ActivityOverview(activities: [local, ssh], at:start.addingTimeInterval(60))
        XCTAssertEqual(overview.running.count, 2)
        XCTAssertEqual(overview.displayedRate, 30)
        XCTAssertFalse(overview.rateIsFresh)
        XCTAssertNil(overview.tokensPerSecond)
    }
    func testStaleStartupLogsCannotInventRunningTasks() async throws {
        let home=try temp(); defer { try? FileManager.default.removeItem(at:home) }
        let day=home.appendingPathComponent("sessions/2025/01/01")
        try FileManager.default.createDirectory(at:day,withIntermediateDirectories:true)
        let file=day.appendingPathComponent("old.jsonl")
        let now=Date()
        try record("event_msg",payload:["type":"task_started","turn_id":"old"],at:now.addingTimeInterval(-3600)).write(to:file)
        try database(home:home,rollout:file)
        let unnamed=await LocalActivityReader().read(home:home,now:now)
        XCTAssertTrue(unnamed.activities.isEmpty, "A log no hook named is not followed")
        // A start the hook saw an hour ago, then silence: the log alone cannot say it still runs.
        try CodexHookFixture.announce([file], home: home, at: now.addingTimeInterval(-3600))
        let named=await LocalActivityReader().read(home:home,now:now)
        XCTAssertFalse(named.activities.contains { $0.phase == .running })
    }
    func testExperimentalTailKeepsCompleteRecentSamplesAfterPartialStartup() async throws {
        let home = try temp(); defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(), day = home.appendingPathComponent("sessions/2025/01/01")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let file = day.appendingPathComponent("rate.jsonl")
        var bytes = try record("event_msg", payload: ["type":"task_started","turn_id":"rate"], at:now.addingTimeInterval(-20))
        bytes += try record("response_item", payload: ["type":"message","role":"user","content":String(repeating:"padding",count:110000)], at:now.addingTimeInterval(-19))
        for (seconds, count) in [(-10.0, 100), (-5.0, 200)] {
            bytes += try record("event_msg", payload:["type":"token_count","info":["total_token_usage":["output_tokens":count]]], at:now.addingTimeInterval(seconds))
        }
        try bytes.write(to: file); try database(home: home, rollout: file)
        try CodexHookFixture.announceAll(home: home, at: now)
        let result = await LocalActivityReader().read(home: home, now: now, phaseAwareRate: true)
        XCTAssertEqual(result.activities.first?.outputEstimate(at: now)?.value, 20)
    }
}
