import Foundation
import SQLite3
import XCTest
@testable import PacerCore

final class OpenCodeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: OpenCode Go usage

    private func goJSON(rolling: String = #"{"percent":30,"limited":false,"resetsAt":1800000300000}"#,
                        weekly: String = #"{"percent":100,"limited":true,"resetsAt":1800604800000}"#,
                        go: Bool = true, data: Bool = true) -> Data {
        let payload = data ? (go
            ? #"{"workspace":{"id":"ws_example","name":"Private name","usageURL":"https://opencode.ai/console/example"},"go":{"rolling":\#(rolling),"weekly":\#(weekly),"monthly":{"percent":50,"limited":false,"resetsAt":1802500000000}},"budgets":[]}"#
            : #"{"workspace":{"id":"ws_example","usageURL":"https://opencode.ai/console/example"},"budgets":[]}"#) : "null"
        return Data(#"{"location":{"directory":"/example"},"data":\#(payload)}"#.utf8)
    }

    func testGoUsageMapsRollingAndWeeklyMeters() throws {
        let decoded = try OpenCodeGoUsage.decode(goJSON(), scope: "scope", at: now)
        guard case .snapshot(let snapshot, let workspace) = decoded else { return XCTFail("expected a snapshot") }
        XCTAssertEqual(workspace, "ws_example")
        XCTAssertEqual(snapshot.accountScope, "scope")
        XCTAssertEqual(snapshot.buckets.count, 1)
        let bucket = try XCTUnwrap(snapshot.buckets.first)
        XCTAssertEqual(bucket.id, "opencode")
        XCTAssertEqual(bucket.windows.map(\.id), ["opencode:5h", "opencode:7d"])
        XCTAssertEqual(bucket.windows.map(\.durationMinutes), [300, 10080])
        XCTAssertEqual(bucket.windows[0].usedPercent, 30)
        XCTAssertEqual(bucket.windows[0].remainingPercent, 70)
        XCTAssertEqual(bucket.windows[1].usedPercent, 100)
        XCTAssertEqual(bucket.windows[1].remainingPercent, 0)
        XCTAssertEqual(bucket.windows[0].resetsAt, Date(timeIntervalSince1970: 1_800_000_300))
        XCTAssertEqual(bucket.windows[1].resetsAt, Date(timeIntervalSince1970: 1_800_604_800))
        XCTAssertEqual(bucket.name, "Go", "the shared Go plan labels the ring under OpenCode")
    }

    func testGoUsageTreatsLimitedAsExhausted() throws {
        let data = goJSON(rolling: #"{"percent":99,"limited":true,"resetsAt":1800000300000}"#)
        guard case .snapshot(let snapshot, _) = try OpenCodeGoUsage.decode(data, scope: nil, at: now) else { return XCTFail("expected a snapshot") }
        XCTAssertEqual(snapshot.windows.first?.usedPercent, 100)
        XCTAssertEqual(snapshot.windows.first?.remainingPercent, 0)
    }

    func testGoUsageDistinguishesSignedOutAndNoPlan() throws {
        XCTAssertEqual(try OpenCodeGoUsage.decode(goJSON(data: false), scope: nil, at: now), .signedOut)
        XCTAssertEqual(try OpenCodeGoUsage.decode(goJSON(go: false), scope: nil, at: now), .noPlan)
    }

    func testGoUsageRejectsMalformedOrOutOfRangeMeters() {
        XCTAssertThrowsError(try OpenCodeGoUsage.decode(Data("[]".utf8), scope: nil, at: now))
        XCTAssertThrowsError(try OpenCodeGoUsage.decode(goJSON(rolling: #"{"percent":130,"limited":false,"resetsAt":1800000300000}"#, weekly: #"{"percent":-1,"limited":false,"resetsAt":1800604800000}"#), scope: nil, at: now))
    }

    func testOpenCodeDesktopConversationLinksMatchTheAppsDeepLinkContract() throws {
        let session = "ses_0123456789abcdefABCDEF-_."
        XCTAssertTrue(OpenCodeHarness.isValidSessionID(session))
        let url = try XCTUnwrap(OpenCodeHarness.conversationURL(for: session))
        XCTAssertEqual(url.scheme, "opencode")
        XCTAssertEqual(url.host, "session")
        XCTAssertEqual(url.path, "/" + session)
        XCTAssertEqual(url.absoluteString, "opencode://session/" + session)
        for invalid in ["", "ses", "ses_", "thread_123", "ses_a/b", "ses_a..b", "ses_a b", "ses_\(String(repeating: "a", count: 253))"] {
            XCTAssertFalse(OpenCodeHarness.isValidSessionID(invalid), invalid)
            XCTAssertNil(OpenCodeHarness.conversationURL(for: invalid), invalid)
        }
    }

    func testExpandedPanelAndSettingsIncludeOpenCodeBlockAndPeriodPreference() throws {
        let automatic = ExpandedPanelLayout.automatic(providers: [.antigravity, .opencode], deepseekDetailed: false)
        XCTAssertTrue(automatic.blocks.contains(.opencode))
        XCTAssertEqual(ExpandedPanelLayout.Block(rawValue: "opencode")?.provider, .opencode)
        var options = ExpandedPanelOptions()
        options.setPeriods(.fiveHour, for: .opencode)
        XCTAssertEqual(options.periods(for: .opencode), .fiveHour)
        let decoded = try XCTUnwrap(ExpandedPanelOptions.decode(options.json))
        XCTAssertEqual(decoded.periods(for: .opencode), .fiveHour)
        XCTAssertEqual(decoded.periods(for: .antigravity), .both)
        // A layout saved before OpenCode existed gains its block at the usual place.
        let old = try XCTUnwrap(ExpandedPanelLayout.decode(#"{"version":1,"blocks":["tasks","antigravity"],"known":["tasks","codex","claude","deepseek","workbuddy","workbuddy-ai","antigravity"]}"#))
        XCTAssertTrue(old.blocks.contains(.opencode))
        let sections = ExpandedPanelPresentation.sections(layout: old, providers: [.opencode], options: options, budgetDial: false)
        XCTAssertTrue(sections.contains { $0.kind == .quota && $0.providers == [.opencode] })
        let header = ExpandedPanelPresentation.header(.init(kind: .quota, providers: [.opencode]), budgetDial: false)
        XCTAssertEqual(header.detail, "OpenCode")
        XCTAssertEqual(L10n.text("panel.block.opencode", language: .english), "OpenCode Go quota")
    }

    private struct FixedHost: OpenCodeLocalHost {
        let outcome: OpenCodeCommandOutcome
        func runOpenCode(_ arguments: [String], timeout: TimeInterval) async -> OpenCodeCommandOutcome { outcome }
    }

    private actor QuotaOutput {
        var states: [LocalHarnessQuotaState] = []
        func receive(_ state: LocalHarnessQuotaState) { states.append(state) }
    }

    func testQuotaRefreshAlwaysPublishesIdleAfterSuccessAndFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("opencode-quota-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let credential = DeepSeekHistoryCredential(loadSalt: { Data(repeating: 7, count: 32) }, saveSalt: { _ in })
        let store = QuotaHistoryStore(directory: root.appendingPathComponent("history"))
        let data = goJSON(), now = self.now
        let success = QuotaOutput()
        let coordinator = OpenCodeGoQuotaCoordinator(host: FixedHost(outcome: .output(data, status: 0)), home: root,
            credential: credential, history: store, now: { now }) { state, _ in await success.receive(state) }
        await coordinator.refresh(expanded: true, force: true)
        let states = await success.states
        XCTAssertGreaterThanOrEqual(states.count, 1)
        XCTAssertEqual(states.map(\.refreshing), [true, false], "a finished refresh must clear the busy state")
        XCTAssertEqual(states.last?.snapshot?.buckets.first?.name, "Go")
        XCTAssertNil(states.last?.error)

        let failed = QuotaOutput()
        let failing = OpenCodeGoQuotaCoordinator(host: FixedHost(outcome: .timedOut), home: root, credential: credential,
            history: store, now: { now }) { state, _ in await failed.receive(state) }
        await failing.refresh(expanded: true, force: true)
        let failedStates = await failed.states
        XCTAssertEqual(failedStates.last?.refreshing, false)
        XCTAssertEqual(failedStates.last?.failures, 1)
    }

    // MARK: Plugin journal

    private func parse(_ json: String) -> OpenCodeJournalRecord? { OpenCodeJournal.parse(Data(json.utf8)) }

    func testJournalParsesOnlyBoundedRoutingAndNumbers() {
        guard case .progress(let id, let session, let percent, let at) = parse(#"{"v":1,"event":"progress","id":"call_1#p","session":"ses_1","message":"msg_1","percent":42,"at":1800000000000}"#) else { return XCTFail("progress") }
        XCTAssertEqual(id, "call_1#p"); XCTAssertEqual(session, "ses_1"); XCTAssertEqual(percent, 42)
        XCTAssertEqual(at, Date(timeIntervalSince1970: 1_800_000_000))

        guard case .output(_, let outputSession, let tokens, _, let final) = parse(#"{"event":"output","id":"evt_1#o","session":"ses_1","tokens":150,"at":1800000000100,"final":true}"#) else { return XCTFail("output") }
        XCTAssertEqual(outputSession, "ses_1"); XCTAssertEqual(tokens, 150); XCTAssertTrue(final)

        guard case .stepStarted(_, _, _, let limit) = parse(#"{"event":"step.started","id":"evt_2","session":"ses_1","limit":200000,"at":1800000000200}"#) else { return XCTFail("step started") }
        XCTAssertEqual(limit, 200_000)

        guard case .stepEnded(_, _, _, let tokens) = parse(#"{"event":"step.ended","id":"evt_3","session":"ses_1","at":1800000000300,"tokens":{"input":100,"output":50,"reasoning":20,"cache":{"read":1000,"write":0}}}"#) else { return XCTFail("step ended") }
        XCTAssertEqual(tokens?.used, 1170)

        guard case .permissionAsked(let permission, _, _) = parse(#"{"event":"permission.asked","id":"per_1","session":"ses_1","at":1800000000400}"#) else { return XCTFail("permission") }
        XCTAssertEqual(permission, "per_1")
        guard case .permissionReplied(let replied, _, _) = parse(#"{"event":"permission.replied","id":"per_1","session":"ses_1","at":1800000000500}"#) else { return XCTFail("reply") }
        XCTAssertEqual(replied, "per_1")
        guard case .formCreated(let form, _, _) = parse(#"{"event":"form.created","id":"form_1","session":"ses_1","at":1800000000600}"#) else { return XCTFail("form") }
        XCTAssertEqual(form, "form_1")
        guard case .formClosed = parse(#"{"event":"form.replied","id":"form_1","session":"ses_1","at":1800000000700}"#) else { return XCTFail("form reply") }
        guard case .compactionStarted = parse(#"{"event":"compaction.started","id":"evt_4","session":"ses_1","at":1800000000800}"#) else { return XCTFail("compaction") }
        guard case .compactionEnded(_, _, _, let failed) = parse(#"{"event":"compaction.failed","id":"evt_5","session":"ses_1","at":1800000000900}"#) else { return XCTFail("compaction end") }
        XCTAssertTrue(failed)
    }

    func testJournalRejectsPrivatePayloadsUnknownEventsAndOversizeLines() {
        XCTAssertNil(parse(#"{"event":"progress","id":"call_1","session":"ses_1","percent":120,"at":1800000000000}"#))
        XCTAssertNil(parse(#"{"event":"progress","id":"call_1","session":"ses_1","percent":42}"#))
        XCTAssertNil(parse(#"{"event":"session.text.delta","id":"evt_1","session":"ses_1","delta":"private","at":1800000000000}"#))
        XCTAssertNil(OpenCodeJournal.parse(Data(repeating: 0x61, count: OpenCodeJournal.maximumLineBytes + 1)))
        // The journal record has no content field, and private fields from the
        // provider event are not carried by the parser.
        guard case .permissionAsked(_, let session, _) = parse(#"{"event":"permission.asked","id":"per_1","session":"ses_1","at":1800000000000,"action":"secret","resources":["secret"]}"#) else { return XCTFail("permission") }
        XCTAssertEqual(session, "ses_1")
    }

    // MARK: Local database projection

    private final class Fixture {
        let home: URL
        var db: OpaquePointer?
        init() throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent("opencode-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            guard sqlite3_open(home.appendingPathComponent("opencode.db").path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        func exec(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        func close() { sqlite3_close(db); db = nil; try? FileManager.default.removeItem(at: home) }
    }

    func testStoreProjectsOnlyRunningAndRecentRowsWithProgressAndContext() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.exec("""
            CREATE TABLE session_v2 (id TEXT PRIMARY KEY, parent_id TEXT, fork_session_id TEXT, title TEXT, directory TEXT,
              time_created INTEGER, time_updated INTEGER, time_busy INTEGER, time_idle INTEGER,
              time_compacting INTEGER, time_archived INTEGER, idle_outcome TEXT, model TEXT, agent TEXT,
              cost REAL, tokens_input INTEGER, tokens_output INTEGER, tokens_reasoning INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER);
            CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, time_updated INTEGER, data TEXT);
            CREATE TABLE session_part (message_id TEXT, session_id TEXT, ordinal INTEGER, type TEXT, call_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
            """)
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        let start = ms - 5_000
        try fixture.exec("""
            INSERT INTO session_v2 VALUES ('ses_run', NULL, NULL, 'Fix the tests', '/tmp/project', \(start - 1000), \(ms - 500), \(start), NULL, NULL, NULL, NULL, '{"id":"kimi-k3","providerID":"opencode-go","variant":"high"}', 'build', 0.01, 100, 50, 20, 1000, 0);
            INSERT INTO session_v2 VALUES ('ses_old', NULL, NULL, 'Old task', '/tmp/old', \(start - 90_000_000), \(start - 90_000_000), \(start - 90_000_000), \(start - 89_000_000), NULL, NULL, 'succeeded', NULL, NULL, 0, 0, 0, 0, 0, 0);
            INSERT INTO session_message VALUES ('msg_u', 'ses_run', 'user', 1, \(start), \(start), '{"text":"private prompt"}');
            INSERT INTO session_message VALUES ('msg_a', 'ses_run', 'assistant', 2, \(start + 100), \(ms - 1000), '{"model":{"id":"kimi-k3","providerID":"opencode-go"},"time":{"created":\(start + 100),"firstToken":\(start + 300)},"tokens":{"input":100,"output":50,"reasoning":20,"cache":{"read":1000,"write":0}},"finish":null,"content":[]}');
            INSERT INTO session_part VALUES ('msg_a', 'ses_run', 0, 'reasoning', NULL, \(start + 100), \(start + 200), '{"type":"reasoning","text":"private reasoning"}');
            INSERT INTO session_part VALUES ('msg_a', 'ses_run', 1, 'tool', 'call_1', \(start + 200), \(ms - 400), '{"type":"tool","name":"report_progress","state":{"status":"completed","input":{"percent":64},"metadata":{}}}');
            INSERT INTO session_part VALUES ('msg_a', 'ses_run', 2, 'tool', 'call_2', \(start + 300), \(ms - 300), '{"type":"tool","name":"shell","state":{"status":"running","input":{"command":"private command"},"metadata":{}}}');
            """)
        let result = OpenCodeStore(url: fixture.home.appendingPathComponent("opencode.db")).read(now: now, maximum: 8)
        guard case .snapshot(let snapshot) = result else { return XCTFail("expected a snapshot") }
        XCTAssertEqual(snapshot.sessions.map(\.id), ["ses_run"])
        let row = try XCTUnwrap(snapshot.sessions.first)
        XCTAssertTrue(row.isRunning)
        let detail = try XCTUnwrap(snapshot.details["ses_run"])
        XCTAssertEqual(detail.progress?.percent, 64)
        XCTAssertEqual(detail.part?.type, "tool")
        XCTAssertEqual(detail.part?.toolStatus, "running")
        XCTAssertEqual(detail.assistant?.firstToken, Date(timeIntervalSince1970: Double(start + 300) / 1000))
        XCTAssertEqual(detail.assistant?.input, 100)
        XCTAssertEqual(detail.assistant?.cacheRead, 1000)

        let history = try XCTUnwrap(OpenCodeStore(url: fixture.home.appendingPathComponent("opencode.db")).readHistory(floor: start - 1_000, now: now))
        XCTAssertEqual(history.map(\.id), ["ses_run"])
        XCTAssertEqual(history.first?.messages.filter { $0.type == "assistant" }.count, 1)
        XCTAssertEqual(history.first?.messages.first { $0.type == "assistant" }?.output, 50)
        XCTAssertEqual(history.first?.messages.first { $0.type == "assistant" }?.reasoning, 20)
        XCTAssertEqual(history.first?.tools.map(\.name), ["report_progress", "shell"])
        XCTAssertEqual(history.first?.tools.last?.endedAt, nil, "a running tool remains open")
        XCTAssertEqual(history.first?.tools.first?.endedAt, ms - 400)
    }

    func testStoreReportsIncompatibleSchemaInsteadOfEmptyTasks() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.exec("CREATE TABLE session_v2 (id TEXT PRIMARY KEY, title TEXT);")
        guard case .incompatible = OpenCodeStore(url: fixture.home.appendingPathComponent("opencode.db")).read(now: now) else {
            return XCTFail("a partial schema must report incompatible")
        }
    }
}
