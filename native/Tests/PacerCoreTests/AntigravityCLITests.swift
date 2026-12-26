import Foundation
#if canImport(PacerMacSupport)
import PacerMacSupport
#endif
import SQLite3
import XCTest
@testable import PacerCore

private let cliRoot = "44444444-4444-4444-8444-444444444444"
private let cliChild = "55555555-5555-4555-8555-555555555555"
private let appTask = "66666666-6666-4666-8666-666666666666"
private let cliEpoch = Date(timeIntervalSince1970: 1_800_000_000)
private func cliTime(_ second: Int) -> String { ISO8601DateFormatter().string(from: cliEpoch.addingTimeInterval(Double(second))) }
private func trajectoryID(_ conversation: String) -> String { "7777777" + conversation.dropFirst(7) }

/// Protobuf wire encoding for synthetic agy records.
private struct PB {
    private(set) var data = Data()
    static func varint(_ value: UInt64) -> Data {
        var value = value, out = Data()
        repeat {
            var byte = UInt8(value & 0x7f)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            out.append(byte)
        } while value != 0
        return out
    }
    private func appending(_ number: Int, _ wire: UInt64, _ value: Data) -> PB {
        var copy = self
        copy.data += Self.varint(UInt64(number) << 3 | wire) + value
        return copy
    }
    func int(_ number: Int, _ value: Int) -> PB { appending(number, 0, Self.varint(UInt64(value))) }
    func bytes(_ number: Int, _ value: Data) -> PB { appending(number, 2, Self.varint(UInt64(value.count)) + value) }
    func string(_ number: Int, _ value: String) -> PB { bytes(number, Data(value.utf8)) }
    func message(_ number: Int, _ value: PB) -> PB { bytes(number, value.data) }
    func time(_ number: Int, _ second: Int) -> PB { message(number, PB().int(1, 1_800_000_000 + second)) }
    func packed(_ number: Int, _ values: [Int]) -> PB { bytes(number, values.reduce(into: Data()) { $0 += Self.varint(UInt64($1)) }) }
}

/// One agy step: its SQL columns, `CortexStepMetadata` and `Step` payload.
private struct CLIStep {
    var type: Int, status: Int, second: Int
    var tool: String?
    var payload = PB()
    var execution = "execution-1"
    /// Its status transitions, if not one a second after it began.
    var changes: [(status: Int, second: Int)]?
    init(_ type: Int, _ status: Int, _ second: Int, tool: String? = nil, payload: PB = PB()) {
        self.type = type; self.status = status; self.second = second; self.tool = tool; self.payload = payload
    }
    static func input(_ second: Int) -> CLIStep { CLIStep(14, 3, second, payload: PB().message(19, PB().string(1, "private-prompt-sentinel"))) }
    static func planner(_ second: Int, status: Int = 3) -> CLIStep { CLIStep(15, status, second) }
    static func report(_ arguments: String, at second: Int, server: String = "codex-pacer_pacer_progress") -> CLIStep {
        let args = [("ServerName", server), ("ToolName", "report_progress"), ("Arguments", arguments)]
        let generic = args.reduce(PB()) { $0.message(1, PB().string(1, $1.0).string(2, $1.1)) }
        return CLIStep(132, 3, second, tool: "call_mcp_tool", payload: PB().message(140, generic.string(2, "private-tool-sentinel")))
    }
    static func waiting(_ second: Int, interaction: PB) -> CLIStep {
        CLIStep(132, 9, second, tool: "call_mcp_tool", payload: PB().message(56, interaction))
    }
}

private final class CLIHost: AntigravityLocalHost, @unchecked Sendable {
    private let lock = NSLock()
    private var holding: Set<String>?
    private(set) var lookups = 0
    /// File names an agy process holds; nil when the host cannot look.
    func hold(_ names: Set<String>?) { lock.withLock { holding = names } }
    func hubChangeTime(_ hub: URL) -> UInt64? { nil }
    func processIdentity(pid: Int32) -> String? { nil }
    func serverIdentity(hub: URL, pid: Int32, httpPort: UInt16) -> String? { nil }
    func post(_ request: AntigravityLocalRequest) async throws -> (Int, Data) { throw URLError(.cannotConnectToHost) }
    func cliHolders(_ files: [String: [URL]]) -> [String: Int32]? {
        lock.withLock {
            lookups += 1
            guard let holding else { return nil }
            return files.filter { $0.value.contains { holding.contains($0.lastPathComponent) } }.mapValues { _ in 7 }
        }
    }
}

private final class CLIFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var app: URL { root.appendingPathComponent("antigravity", isDirectory: true) }
    var cli: URL { root.appendingPathComponent("antigravity-cli", isDirectory: true) }
    let host = CLIHost()
    let files = TestFileSystem()
    private var connections: [String: OpaquePointer] = [:]
    struct NoEvents: ActivityFileEvents {
        func watch(_ url: URL, isDirectory: Bool, changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
    }

    init(appFolder: Bool = false) throws {
        for home in appFolder ? [cli, app] : [cli] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent("conversations"), withIntermediateDirectories: true)
            try sql("""
                PRAGMA journal_mode=WAL;
                CREATE TABLE conversation_summaries(conversation_id TEXT PRIMARY KEY, title TEXT, step_count INTEGER, last_modified_time TEXT,
                    status TEXT, parent_conversation_id TEXT, nesting_depth INTEGER, last_user_input_time TEXT, not_fully_idle INTEGER,
                    last_user_input_step_index INTEGER, app_data_dir TEXT NOT NULL DEFAULT '', raw_summary BLOB)
                """, at: home.appendingPathComponent("conversation_summaries.db"))
        }
    }
    deinit {
        for db in connections.values { sqlite3_close(db) }
        try? FileManager.default.removeItem(at: root)
    }
    func sql(_ query: String, at url: URL) throws {
        if connections[url.path] == nil {
            var connection: OpaquePointer?
            guard sqlite3_open(url.path, &connection) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            connections[url.path] = connection
        }
        guard sqlite3_exec(connections[url.path], query, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "sqlite", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(connections[url.path]))])
        }
    }
    /// Windows does not change the times of a file that is still open. The next `sql` opens it again.
    func close(_ url: URL) {
        if let db = connections.removeValue(forKey: url.path) { sqlite3_close(db) }
    }
    private func hex(_ data: Data) -> String { "x'" + data.map { String(format: "%02x", $0) }.joined() + "'" }

    func summary(_ id: String, in home: URL, label: String, state: String, at: Int, steps: Int, parent: String? = nil, input: Int? = nil) throws {
        try sql("""
            INSERT OR REPLACE INTO conversation_summaries VALUES('\(id)','Synthetic CLI task',\(steps),'\(cliTime(at))',
                'CASCADE_RUN_STATUS_\(state)','\(parent ?? "")',\(parent == nil ? 0 : 1),'\(input.map(cliTime) ?? "0001-01-01 00:00:00+00:00")',
                0,-1,'\(label)',x'ffff')
            """, at: home.appendingPathComponent("conversation_summaries.db"))
    }

    /// Writes an agy conversation and its row in agy's summaries, plus an index row
    /// for it in the App's summaries when that folder exists, as each program keeps.
    func write(_ steps: [CLIStep], id: String = cliRoot, parent: String? = nil, state: String = "RUNNING", at: Int,
               role: String? = nil, model: String = "Gemini Test", folder: String? = nil, runs: [(last: Int, reason: Int)] = [],
               executions: [String] = []) throws {
        let db = cli.appendingPathComponent("conversations/\(id).db")
        try sql("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS trajectory_meta(trajectory_id TEXT, cascade_id TEXT, trajectory_type INTEGER, source INTEGER, PRIMARY KEY(trajectory_id));
            CREATE TABLE IF NOT EXISTS steps(idx INTEGER, step_type INTEGER NOT NULL DEFAULT 0, status INTEGER NOT NULL DEFAULT 0,
                has_subtrajectory NUMERIC NOT NULL DEFAULT false, metadata BLOB, error_details BLOB, permissions BLOB, task_details BLOB,
                render_info BLOB, step_payload BLOB, step_format INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(idx));
            CREATE TABLE IF NOT EXISTS gen_metadata(idx INTEGER, data BLOB, size INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(idx));
            CREATE TABLE IF NOT EXISTS trajectory_metadata_blob(id TEXT DEFAULT "main", data BLOB, PRIMARY KEY(id));
            CREATE TABLE IF NOT EXISTS executor_metadata(idx INTEGER PRIMARY KEY, data BLOB);
            DELETE FROM trajectory_meta; DELETE FROM steps; DELETE FROM gen_metadata; DELETE FROM trajectory_metadata_blob; DELETE FROM executor_metadata;
            INSERT INTO trajectory_meta VALUES('\(trajectoryID(id))','\(id)',4,17);
            """, at: db)
        for (index, run) in runs.enumerated() {
            var data = PB().int(1, run.reason).int(3, run.last)
            if executions.indices.contains(index) { data = data.string(9, executions[index]) }
            try sql("INSERT INTO executor_metadata VALUES(\(index),\(hex(data.data)))", at: db)
        }
        var generator = 0
        for (index, step) in steps.enumerated() {
            var owner = PB().string(1, trajectoryID(id))
            if index > 0 { owner = owner.int(2, index) }
            var meta = PB().time(1, step.second).string(12, step.execution)
            if step.type == 15 {
                meta = meta.time(6, step.second + 1)
                if step.status == 3 {
                    meta = meta.time(7, step.second + 3)
                    if generator > 0 { owner = owner.int(3, generator) }
                    let model = PB().message(4, PB().int(2, 1_000).int(3, 120).int(5, 19_000).int(9, 40)).message(9, PB().message(10, PB().int(1, 20_000 + index).int(4, 512_000)))
                        .message(11, PB().int(1, 1)).message(12, PB().int(1, 2)).string(19, "gemini-test-high").string(21, model)
                        .message(1, PB().string(1, "private-system-prompt-sentinel"))
                    let record = PB().message(1, model).packed(2, [index]).string(4, step.execution)
                    try sql("INSERT INTO gen_metadata VALUES(\(generator),\(hex(record.data)),\(record.data.count))", at: db)
                    generator += 1
                }
            } else if step.status == 3 { meta = meta.time(8, step.changes?.last?.second ?? step.second + 1) }
            if let tool = step.tool { meta = meta.message(4, PB().string(1, "call-\(index)").string(2, tool).string(3, "{\"private\":1}")) }
            meta = meta.message(20, owner.string(4, id)).message(26, (step.changes ?? [(step.status, step.second + 1)])
                .reduce(PB()) { $0.message(1, PB().int(1, $1.status).time(2, $1.second)) })
            var payload = PB().int(1, step.type)
            if step.status != 0 { payload = payload.int(4, step.status) }
            let full = Data(payload.data + step.payload.data)
            try sql("INSERT INTO steps(idx, step_type, status, metadata, step_payload) VALUES(\(index),\(step.type),\(step.status),\(hex(meta.data)),\(hex(full)))", at: db)
        }
        if let parent {
            var spec = PB().string(1, "research").string(3, "private-child-sentinel")
            if let role { spec = spec.string(2, role) }
            let metadata = PB().time(2, 0).string(5, parent).string(6, parent).message(8, spec).int(17, 1)
            try sql("INSERT INTO trajectory_metadata_blob(id, data) VALUES('main',\(hex(metadata.data)))", at: db)
        }
        if parent == nil, let folder {
            try sql("INSERT INTO trajectory_metadata_blob(id, data) VALUES('main',\(hex(PB().time(2, 0).string(7, folder).data)))", at: db)
        }
        let input = steps.lastIndex { $0.type == 14 }.map { steps[$0].second }
        try summary(id, in: cli, label: "antigravity-cli", state: state, at: at, steps: steps.count, parent: parent, input: input)
        if files.metadata(app) != nil {
            try summary(id, in: app, label: "antigravity-cli", state: state, at: at, steps: steps.count, parent: parent, input: input)
        }
    }

    /// An App conversation the App's service has gone quiet about, and agy's index row for it;
    /// `waiting` leaves it on a tool call that waits for approval.
    func writeApp(_ id: String, at: Int, waiting: Bool = false) throws {
        let db = app.appendingPathComponent("conversations/\(id).db")
        try sql("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS trajectory_meta(trajectory_id TEXT, cascade_id TEXT);
            CREATE TABLE IF NOT EXISTS steps(idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, step_payload BLOB);
            DELETE FROM trajectory_meta; DELETE FROM steps;
            INSERT INTO trajectory_meta VALUES('\(trajectoryID(id))','\(id)');
            INSERT INTO steps VALUES(0,14,3,x'ffff'); INSERT INTO steps VALUES(1,15,3,x'ffff');
            \(waiting ? "INSERT INTO steps VALUES(2,132,9,x'ffff');" : "")
            """, at: db)
        let state = waiting ? "RUNNING" : "IDLE", steps = waiting ? 3 : 2
        try summary(id, in: app, label: "antigravity", state: state, at: at, steps: steps, input: at - 5)
        try summary(id, in: cli, label: "antigravity", state: state, at: at, steps: steps, input: at - 5)
    }

    func monitor(cliHome: Bool = true, remote: AntigravityRemoteIO? = nil,
                 now: @escaping @Sendable () -> Date = { cliEpoch }) throws -> any LocalHarnessMonitor {
        var modules = LocalHarnessMonitors(platform: .macOS, io: .init(files: files, events: NoEvents(), antigravity: host,
            antigravityCLIHome: cliHome ? cli : nil, antigravityRemote: remote, now: now))
        return modules.monitor(for: try XCTUnwrap(modules.definition(for: .antigravity)))
    }
}

private actor CLIUpdates {
    private(set) var last = HarnessActivity()
    func receive(_ value: HarnessActivity) { last = value }
}

final class AntigravityCLITests: XCTestCase {
    private let pacerApproval = PB().message(21, PB().message(1, PB().string(1, "mcp").string(2, "codex-pacer_pacer_progress/report_progress")))

    func testWireReaderReadsOnlyWellFormedFields() throws {
        let record = PB().int(1, 15).string(2, "name").message(3, PB().int(1, 7)).packed(4, [1, 300, 2]).int(4, 9).time(5, 10)
        let wire = try AntigravityWire(record.data)
        XCTAssertEqual(try wire.integer(1), 15)
        XCTAssertEqual(try wire.string(2, limit: 4), "name")
        XCTAssertNil(try wire.string(2, limit: 3), "a longer value is left unread")
        XCTAssertTrue(try wire.matches(2, "name")); XCTAssertFalse(try wire.matches(2, "nam"))
        XCTAssertEqual(try wire.message(3)?.integer(1), 7)
        XCTAssertEqual(try wire.unsignedList(4, maximumCount: 8), [1, 300, 2, 9])
        XCTAssertThrowsError(try wire.unsignedList(4, maximumCount: 3))
        XCTAssertEqual(try wire.timestamp(5), cliEpoch.addingTimeInterval(10))
        XCTAssertThrowsError(try AntigravityWire(PB().int(1, 1).int(1, 2).data).integer(1), "a repeated singular field is refused")
        XCTAssertThrowsError(try AntigravityWire(Data([0x12, 0x05, 0x61])), "a length past the end")
        XCTAssertThrowsError(try AntigravityWire(Data([0x0b])), "groups are not read")
        XCTAssertThrowsError(try AntigravityWire(Data([0x08] + [UInt8](repeating: 0xff, count: 10) + [0x01])), "an overlong varint")
        var nested = PB().int(1, 1)
        for _ in 0..<10 { nested = PB().message(1, nested) }
        var depth = try AntigravityWire(nested.data)
        XCTAssertThrowsError(try { for _ in 0..<10 { if let next = try depth.message(1) { depth = next } } }())
    }

    func testCLITaskReadsItsOwnRecords() async throws {
        let f = try CLIFixture(), m = try f.monitor(), updates = CLIUpdates()
        f.host.hold(["\(cliRoot).lock"])
        // A report already written when Pacer starts is history, not progress.
        try f.write([.input(-9), .planner(-8), .report(#"{"percent":70}"#, at: -6), .planner(-5, status: 8)], at: -4)
        // agy also indexes App conversations; they are the App folder's to show.
        try f.summary(appTask, in: f.cli, label: "antigravity", state: "RUNNING", at: 11, steps: 4, input: 3)
        await m.start(home: f.app, policy: .collapsed) { await updates.receive($0) }
        var snapshot = await updates.last
        XCTAssertNil(snapshot.activities.first?.currentProgress)
        try f.write([.input(1), .planner(2), .report(#"{"percent":40}"#, at: 6), .report(#"{"percent":90}"#, at: 7, server: "other"),
                     .planner(9, status: 8)], at: 10)
        await m.refresh(); snapshot = await updates.last
        XCTAssertEqual(snapshot.status, .ready)
        XCTAssertEqual(snapshot.activities.map(\.threadID), ["cli-" + cliRoot])
        let task = try XCTUnwrap(snapshot.activities.first)
        XCTAssertEqual(task.id, "antigravity:local:cli-" + cliRoot)
        XCTAssertEqual(task.phase, .running)
        XCTAssertEqual(task.currentProgress?.percent, 40)
        XCTAssertEqual(task.currentProgress?.reportedAt, cliEpoch.addingTimeInterval(7))
        XCTAssertEqual(task.modelName, "Gemini Test")
        XCTAssertEqual(task.turnStartedAt, cliEpoch.addingTimeInterval(1))
        XCTAssertEqual(snapshot.scope, CompletionDismissalStore.digest(["antigravity-home", f.app.standardizedFileURL.path]))
        XCTAssertTrue(snapshot.requests.isEmpty)
        await m.stop()
    }

    func testCLIWaitsForApprovalAndQuestions() async throws {
        let f = try CLIFixture(), m = try f.monitor(), updates = CLIUpdates()
        f.host.hold(["\(cliRoot).lock"])
        try f.write([.input(1), .planner(2), .waiting(5, interaction: pacerApproval)], at: 6)
        await m.start(home: f.app, policy: .collapsed) { await updates.receive($0) }
        var snapshot = await updates.last
        var request = try XCTUnwrap(snapshot.requests.first)
        XCTAssertEqual(request.kind, .approval); XCTAssertTrue(request.requestsProgressApproval)
        XCTAssertEqual(request.threadID, "cli-" + cliRoot)
        XCTAssertEqual(snapshot.activities.first?.phase, .waitingForInput)
        // agy asks in its terminal: the guide words that, without the app's card.
        let guide = HarnessProgressGuide(setup: .configured, connection: nil, reported: false, ringOn: true, name: "Antigravity",
                                         pluginPlatform: .macOS, requestsApproval: snapshot.requestsProgressApproval,
                                         approvalInTerminal: snapshot.requestsProgressApprovalInTerminal)
        XCTAssertEqual(guide?.stage, .allowTool)
        XCTAssertNil(guide?.picture); XCTAssertNil(guide?.floatPicture)
        XCTAssertEqual(guide?.floatTitle, L10n.text("progress_guide.plugin.allow_terminal"))
        XCTAssertEqual(guide?.summary, L10n.text("progress_guide.plugin.allow_hint_terminal"))
        try f.write([.input(1), .planner(2), .waiting(5, interaction: PB().message(22, PB().string(1, "private-question-sentinel")))], at: 7)
        await m.refresh(); snapshot = await updates.last
        request = try XCTUnwrap(snapshot.requests.first)
        XCTAssertEqual(request.kind, .input); XCTAssertFalse(request.requestsProgressApproval)
        await m.stop()
    }

    func testCLITurnWithoutItsProcessIsNotRunning() async throws {
        let f = try CLIFixture(), m = try f.monitor(), updates = CLIUpdates()
        f.host.hold([])
        try f.write([.input(1), .planner(2), .waiting(5, interaction: pacerApproval)], at: 6)
        await m.start(home: f.app, policy: .collapsed) { await updates.receive($0) }
        var snapshot = await updates.last
        XCTAssertEqual(snapshot.activities.first?.phase, .unknown)
        XCTAssertTrue(snapshot.requests.isEmpty)
        f.host.hold(["\(cliRoot).db"])
        await m.refresh(); snapshot = await updates.last
        XCTAssertEqual(snapshot.activities.first?.phase, .waitingForInput)
        // A host that cannot look leaves the files in charge.
        f.host.hold(nil)
        try f.write([.input(1), .planner(2), .planner(8, status: 8)], at: 9)
        await m.refresh(); snapshot = await updates.last
        XCTAssertEqual(snapshot.activities.first?.phase, .running)
        await m.stop()
    }

    func testCLISubagentKeepsItsParentAndRole() async throws {
        let f = try CLIFixture(), m = try f.monitor(), updates = CLIUpdates()
        f.host.hold(["\(cliRoot).lock"])
        try f.write([.input(1), .planner(2), CLIStep(132, 2, 4)], at: 10)
        try f.write([CLIStep(101, 3, 4), .planner(5, status: 8)], id: cliChild, parent: cliRoot, at: 6, role: "Check the parser tests")
        await m.start(home: f.app, policy: .collapsed) { await updates.receive($0) }
        try f.write([CLIStep(101, 3, 4), .planner(5), .report(#"{"percent":60}"#, at: 7), .planner(8, status: 8)], id: cliChild,
                    parent: cliRoot, at: 9, role: "Check the parser tests")
        await m.refresh()
        let snapshot = await updates.last
        let child = try XCTUnwrap(snapshot.activities.first { $0.threadID == "cli-" + cliChild })
        XCTAssertEqual(child.parentThreadID, "cli-" + cliRoot)
        XCTAssertEqual(child.subagentDisplay?.title, "Check the parser tests")
        XCTAssertEqual(child.subagentDisplay?.typeTag, "research")
        XCTAssertEqual(child.currentProgress?.percent, 60)
        XCTAssertEqual(child.phase, .running)
        XCTAssertEqual(snapshot.activities.first { $0.threadID == "cli-" + cliRoot }?.phase, .running)
        await m.stop()
    }

    func testCLISettledStatusesEndTheTurn() async throws {
        let f = try CLIFixture(), m = try f.monitor(), updates = CLIUpdates()
        f.host.hold(["\(cliRoot).lock"])
        // agy marks a refused tool call INVALID (4) and moves on.
        try f.write([.input(1), .planner(2), CLIStep(132, 4, 4), CLIStep(132, 5, 5), .planner(6)], state: "IDLE", at: 10)
        await m.start(home: f.app, policy: .collapsed) { await updates.receive($0) }
        var snapshot = await updates.last
        XCTAssertEqual(snapshot.activities.first?.phase, .completed)
        try f.write([.input(1), .planner(2), CLIStep(132, 12, 4)], state: "IDLE", at: 11)
        await m.refresh(); snapshot = await updates.last
        XCTAssertEqual(snapshot.activities.first?.phase, .interrupted)
        await m.stop()
    }

    func testAppAndCLIFoldersShareOneFeed() async throws {
        let f = try CLIFixture(appFolder: true), m = try f.monitor(), updates = CLIUpdates()
        f.host.hold(["\(cliRoot).lock"])
        try f.writeApp(appTask, at: 20)
        try f.write([.input(1), .planner(2), .planner(4, status: 8)], at: 10)
        await m.start(home: f.app, policy: .collapsed) { await updates.receive($0) }
        var snapshot = await updates.last
        XCTAssertEqual(Set(snapshot.activities.compactMap(\.threadID)), [appTask, "cli-" + cliRoot])
        XCTAssertEqual(snapshot.activities.first { $0.threadID == "cli-" + cliRoot }?.phase, .running)
        XCTAssertEqual(snapshot.scope, CompletionDismissalStore.digest(["antigravity-home", f.app.standardizedFileURL.path]))
        // Without agy's folder, only the App's own rows are read.
        await m.stop()
        let appOnly = try f.monitor(cliHome: false)
        await appOnly.start(home: f.app, policy: .collapsed) { await updates.receive($0) }
        snapshot = await updates.last
        XCTAssertEqual(snapshot.activities.compactMap(\.threadID), [appTask])
        await appOnly.stop()
    }

    func testChoosingAgyFolderAsTheAppFolderReadsItOnce() async throws {
        let f = try CLIFixture(), m = try f.monitor(), updates = CLIUpdates()
        f.host.hold(["\(cliRoot).lock"])
        try f.write([.input(1), .planner(2), .planner(4, status: 8)], at: 10)
        await m.start(home: f.cli, policy: .collapsed) { await updates.receive($0) }
        let snapshot = await updates.last
        XCTAssertEqual(snapshot.activities.compactMap(\.threadID), ["cli-" + cliRoot])
        await m.stop()
    }

    func testSessionSpelling() {
        XCTAssertEqual(AntigravitySession.cliConversation("cli-" + cliRoot), cliRoot)
        XCTAssertNil(AntigravitySession.cliConversation(cliRoot))
        XCTAssertNil(AntigravitySession.cliConversation("cli-AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"))
        XCTAssertNil(AntigravitySession.cliConversation("cli-../" + cliRoot))
        let files = AntigravitySession.cliFiles("cli-" + cliRoot, cliHome: URL(fileURLWithPath: "/h/.gemini/antigravity-cli"))
        XCTAssertEqual(files?.map(\.path), ["/h/.gemini/antigravity-cli/presence/\(cliRoot).lock",
                                            "/h/.gemini/antigravity-cli/conversations/\(cliRoot).db"])
        XCTAssertEqual(AgentProvider.antigravity.validatedSessionID("cli-" + cliRoot), "cli-" + cliRoot)
    }
}

/// A host's helper that sends what a test gives it.
private final class ScriptedHost: ChildProcessConnection, @unchecked Sendable {
    let output: @Sendable (Data) async -> Void
    let ended: @Sendable () async -> Void
    let exited = ShutdownSignal(), ioClosed = ShutdownSignal()
    private let lock = NSLock()
    private var running = true, closes = 0, lines: [Data] = []
    init(output: @escaping @Sendable (Data) async -> Void, ended: @escaping @Sendable () async -> Void) {
        self.output = output; self.ended = ended
    }
    var isRunning: Bool { lock.withLock { running } }
    var terminationStatus: Int32? { isRunning ? nil : 0 }
    var closeCount: Int { lock.withLock { closes } }
    var written: [Data] { lock.withLock { lines } }
    func errorMessage() -> String { "" }
    func write(_ data: Data) throws { lock.withLock { lines.append(data) } }
    func close() { lock.withLock { closes += 1; running = false }; exited.finish(); ioClosed.finish() }
    func terminateImmediately() { close() }
    func send(_ json: String) async { await output(Data((json + "\n").utf8)) }
}

private final class MovableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = cliEpoch
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

private final class ScriptedLauncher: HelperProcessLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(command: String, host: ScriptedHost)] = []
    func launch(_ request: ChildProcessRequest, output: @escaping @Sendable (Data) async -> Void,
                ended: @escaping @Sendable () async -> Void) throws -> any ChildProcessConnection {
        let child = ScriptedHost(output: output, ended: ended)
        lock.withLock { values.append((request.arguments.last ?? "", child)) }
        return child
    }
    var children: [ScriptedHost] { lock.withLock { values.map(\.host) } }
    var commands: [String] { lock.withLock { values.map(\.command) } }
}

/// Runs the host helper on this Mac in place of ssh, with a fixture as its home.
private final class HelperHereLauncher: HelperProcessLauncher, @unchecked Sendable {
    let home: URL
    init(home: URL) { self.home = home }
    func launch(_ request: ChildProcessRequest, output: @escaping @Sendable (Data) async -> Void,
                ended: @escaping @Sendable () async -> Void) throws -> any ChildProcessConnection {
        // `python3 -I -u -c '<helper>' <interval> <names>` runs the bundled helper.
        let command = request.arguments.last ?? ""
        guard let quote = command.range(of: "' ", options: .backwards) else { throw CocoaError(.fileReadCorruptFile) }
        let tail = command[quote.upperBound...].split(separator: " ").map(String.init)
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        #if canImport(PacerMacSupport)
        return try MacHelperProcessLauncher().launch(.init(executable: PythonFixture.executable,
            arguments: ["-I", "-u", "-c", AntigravityRemoteProbe.script] + tail, environment: environment), output: output, ended: ended)
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }
}

final class AntigravityRemoteTests: XCTestCase {
    private let gpu = RemoteActivityTarget(id: "remote-ssh-discovered:gpu", name: "GPU box", alias: "gpu", home: "~/.gemini/antigravity")
    private func remote(_ launcher: any HelperProcessLauncher) -> AntigravityRemoteIO {
        AntigravityRemoteIO(sshExecutable: URL(fileURLWithPath: "/fixture/ssh"), processes: launcher, sshArguments: { ["-T", "--", $0.alias] })
    }
    private func local() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-agy-local-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func until(_ updates: CLIUpdates, _ condition: (HarnessActivity) -> Bool) async throws -> HarnessActivity {
        for _ in 0..<200 {
            let value = await updates.last
            if condition(value) { return value }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let value = await updates.last
        XCTFail("no matching update: \(value.activities.map(\.id))")
        return value
    }

    /// A running agy turn on the host: input, a planner, a report and a planner still writing.
    private let running = #"""
    {"kind":"root","owner":"cli","status":"ready","now":1800000000,"rows":[{"id":"44444444-4444-4444-8444-444444444444","title":"Synthetic CLI task",
    "count":4,"updated":1800000009,"status":"CASCADE_RUN_STATUS_RUNNING","parent":null,"depth":0,"background":false,"inputTime":1800000001,"inputIndex":0,
    "record":{"identity":"1:2","trajectory":{"id":"77777774-4444-4444-8444-444444444444","anchor":[0,14,3],"first":1,
    "tail":[[0,14,3],[1,15,3],[2,132,3],[3,15,8]],"open":[[3,15,8]]},"error":null,"evidenceError":null,"live":true,
    "evidence":{"steps":[{"i":0,"t":14,"s":3,"m":{"created":1800000001,"execution":"execution-1","generator":0},"p":null},
    {"i":1,"t":15,"s":3,"m":{"created":1800000002,"viewable":1800000003,"finished":1800000005,"execution":"execution-1","generator":0},"p":null},
    {"i":2,"t":132,"s":3,"m":{"created":1800000006,"completed":1800000007,"execution":"execution-1","generator":0,"tool":"call_mcp_tool"},
    "p":{"wait":null,"asks":false,"server":true,"unidentified":false,"args":"{\"percent\":40}"}},
    {"i":3,"t":15,"s":8,"m":{"created":1800000008,"execution":"execution-1","generator":1},"p":null}],
    "calls":[{"indices":[1],"execution":"execution-1","model":"gemini-test-high","display":"Gemini Test","tokens":120,"duration":3.0,"used":20001,"capacity":512000}],
    "child":null,"conflictingFamily":false}}}]}
    """#.replacingOccurrences(of: "\n", with: "")

    func testHostHistoryWaitsForTheSameSubagentAsTheIsland() async throws {
        let f = try CLIFixture(), launcher = ScriptedLauncher(), updates = CLIUpdates(), clock = MovableClock()
        let m = try f.monitor(cliHome: false, remote: remote(launcher), now: { clock.now })
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock.now })
        await m.record(in: nil, remote: RemoteHistoryFactory(recorder: recorder, providers: [.antigravity]))
        await m.start(home: f.app, policy: .collapsed) { await updates.receive($0) }
        await m.updateRemoteTargets([gpu])
        let host = try XCTUnwrap(launcher.children.first), root = String(repeating: "ab", count: 32)
        await host.send(#"{"kind":"historyHello","version":1,"root":"\#(root)","at":1800000000000}"#)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(host.written.last)) as? [String: [String: Int]])
        let id = try XCTUnwrap(request["history"]?["id"])
        let parent = """
        {"id":"\(cliRoot)","count":2,"updated":1800000005,"status":"CASCADE_RUN_STATUS_IDLE","depth":0,"background":false,
        "inputTime":1800000001,"inputIndex":0,"record":{"trajectory":{"id":"\(trajectoryID(cliRoot))","anchor":[0,14,3],
        "first":1,"tail":[[0,14,3],[1,15,3]],"open":[]}}}
        """.replacingOccurrences(of: "\n", with: "")
        func frame(_ child: Bool) -> String {
            let row = #"{"id":"\#(cliChild)","count":1,"updated":1800000008,"status":"CASCADE_RUN_STATUS_RUNNING","depth":1,"parent":"\#(cliRoot)","inputIndex":0,"record":{"trajectory":{"id":"\#(trajectoryID(cliChild))","tail":[[0,15,8]],"open":[[0,15,8]]},"live":true}}"#
            return #"{"kind":"root","owner":"cli","status":"ready","rows":["# + parent + (child ? "," + row : "") + "]}"
        }
        clock.advance(10)
        let history = #"{"kind":"history","request":\#(id),"owner":"cli","id":"\#(cliRoot)","background":false,"steps":[[0,14,3,"one",1800000001000,null,1800000001000,[],null,null],[1,15,3,"one",1800000002000,1800000005000,null,[],null,["gemini",1,0,0,2,0,3,100,1,2]]],"runs":[[1,4]]}"#
        await host.send(frame(true) + "\n" + history)
        await m.refresh()
        let shown = await updates.last
        XCTAssertNotNil(shown.activities.first { $0.threadID == "cli-" + cliRoot }?.currentBackgroundWait)
        let before = await recorder.records(in: .init(start: cliEpoch, duration: 60))
        XCTAssertEqual(HistoryDay.joinedSegments(before).first?.marks.map(\.state), [.running, .waitingForBackground])
        clock.advance(10)
        await host.send(frame(false))
        let after = await recorder.records(in: .init(start: cliEpoch, duration: 60))
        XCTAssertEqual(HistoryDay.joinedSegments(after).first?.marks.map(\.at), [1, 5, 20].map { cliEpoch.historyMS + $0 * 1000 })

        // The next report and reply can both finish before their history frame arrives.
        clock.advance(10)
        await host.send(frame(true))
        await host.send(history.replacingOccurrences(of: "one", with: "two")
            .replacingOccurrences(of: "180000000", with: "180000002"))
        clock.advance(10)
        await host.send(frame(false).replacingOccurrences(of: #""count":2"#, with: #""count":4"#)
            .replacingOccurrences(of: "[1,15,3]", with: "[1,15,3],[2,101,3],[3,15,3]"))
        await host.send(#"{"kind":"history","request":\#(id),"owner":"cli","id":"\#(cliRoot)","background":false,"steps":[[2,101,3,"wake",1800000032000,null,1800000032000,[],null,null],[3,15,3,"wake",1800000033000,1800000035000,null,[],null,null]],"runs":[[3,4]]}"#)
        let final = await recorder.records(in: .init(start: cliEpoch, duration: 60))
        let turns = HistoryDay.joinedSegments(final).sorted { $0.start < $1.start }
        XCTAssertEqual(turns.count, 3)
        XCTAssertEqual(turns.dropFirst().first?.marks.map(\.at), [21, 25, 32].map { cliEpoch.historyMS + $0 * 1000 })
        await m.stop()
    }

    func testHostTasksCarryTheirHostUntilItsHelperGoes() async throws {
        let f = try CLIFixture(), launcher = ScriptedLauncher(), updates = CLIUpdates()
        let m = try f.monitor(cliHome: false, remote: remote(launcher))
        await m.start(home: try local(), policy: .collapsed) { await updates.receive($0) }
        await m.updateRemoteTargets([gpu])
        let host = try XCTUnwrap(launcher.children.first)
        XCTAssertTrue(try XCTUnwrap(launcher.commands.first).hasPrefix("python3 -I -u -c '"))
        await host.send(#"{"kind":"status","roots":{"app":false,"cli":true},"now":1800000000}"#)
        await host.send(running)
        var snapshot = await updates.last
        var task = try XCTUnwrap(snapshot.activities.first)
        XCTAssertEqual(task.threadID, "cli-" + cliRoot)
        XCTAssertEqual(task.sourceHostID, gpu.id); XCTAssertEqual(task.sourceHost, "GPU box")
        XCTAssertEqual(task.id, AgentProvider.antigravity.activityID(sessionID: "cli-" + cliRoot, sourceHostID: gpu.id))
        XCTAssertEqual(task.phase, .running)
        XCTAssertEqual(task.modelName, "Gemini Test")
        XCTAssertEqual(task.reasoningEffort, "high")
        XCTAssertEqual(task.currentProgress?.percent, 40)
        var status = try XCTUnwrap(snapshot.remoteStatuses[gpu.id])
        XCTAssertTrue(status.connected); XCTAssertEqual(status.sourceAvailable, true); XCTAssertEqual(status.sourceName, "GPU box")
        // Rows repeat in every frame; an unchanged record is not sent again.
        let cut = try XCTUnwrap(running.range(of: #","record":"#))
        let unchanged = String(running[..<cut.lowerBound]) + "}]}"
        XCTAssertFalse(unchanged.contains("record"))
        await host.send(unchanged)
        snapshot = await updates.last
        XCTAssertEqual(snapshot.activities.first?.phase, .running)
        XCTAssertEqual(snapshot.activities.first?.currentProgress?.percent, 40)
        // The helper reads as often as this Mac does.
        await m.updatePolicy(.expanded)
        XCTAssertEqual(host.written.last.flatMap { String(data: $0, encoding: .utf8) }, "{\"interval\":1}\n")
        // Without its helper nothing on the host can be shown running.
        await host.ended()
        snapshot = await updates.last
        task = try XCTUnwrap(snapshot.activities.first)
        XCTAssertEqual(task.phase, .unknown)
        status = try XCTUnwrap(snapshot.remoteStatuses[gpu.id])
        XCTAssertFalse(status.connected)
        await m.updateRemoteTargets([])
        snapshot = await updates.last
        XCTAssertTrue(snapshot.activities.isEmpty); XCTAssertTrue(snapshot.remoteStatuses.isEmpty)
        await m.stop()
    }

    func testHostThatStopsWritingIsNotRunningAndHostWithoutFoldersParks() async throws {
        let f = try CLIFixture(), launcher = ScriptedLauncher(), updates = CLIUpdates()
        let m = try f.monitor(cliHome: false, remote: remote(launcher))
        await m.start(home: try local(), policy: .collapsed) { await updates.receive($0) }
        await m.updateRemoteTargets([gpu])
        let host = try XCTUnwrap(launcher.children.first)
        await host.send(running.replacingOccurrences(of: #""live":true"#, with: #""live":false"#))
        var snapshot = await updates.last
        XCTAssertEqual(snapshot.activities.first?.phase, .unknown, "agy no longer holds the conversation")
        XCTAssertTrue(snapshot.requests.isEmpty)
        // A host without Antigravity releases its helper and is looked at again later.
        await host.send(#"{"kind":"status","roots":{"app":false,"cli":false},"now":1800000000}"#)
        snapshot = await updates.last
        XCTAssertEqual(host.closeCount, 1)
        XCTAssertTrue(snapshot.activities.isEmpty)
        let status = try XCTUnwrap(snapshot.remoteStatuses[gpu.id])
        XCTAssertEqual(status.sourceAvailable, false); XCTAssertEqual(status.remoteHostOnline, true); XCTAssertFalse(status.hasConnectionFailure)
        await m.refresh()
        XCTAssertEqual(launcher.children.count, 1)
        await m.stop()
    }

    func testHostsWithAntigravityGetThePluginOnceForEachRingState() async throws {
        let f = try CLIFixture(), launcher = ScriptedLauncher(), updates = CLIUpdates(), clock = MovableClock()
        let m = try f.monitor(cliHome: false, remote: remote(launcher), now: { clock.now })
        await m.start(home: try local(), policy: .collapsed) { await updates.receive($0) }
        await m.updateRemoteTargets([gpu])
        let helper = try XCTUnwrap(launcher.children.first)
        await helper.send(#"{"kind":"status","roots":{"app":false,"cli":true},"now":1800000000}"#)
        await m.refresh()
        XCTAssertEqual(launcher.children.count, 1, "Nothing is set up before the app states the ring")
        await m.updateRemoteProgress(true)
        XCTAssertEqual(launcher.commands.count, 2)
        XCTAssertEqual(launcher.commands[1], AntigravityRemoteProgress.command(enabled: true))
        await launcher.children[1].send(#"{"configured":true,"conflict":false,"connection":null}"#)
        await launcher.children[1].ended()
        await m.refresh(); await m.refresh()
        XCTAssertEqual(launcher.children.count, 2, "A host stays quiet until the ring or Pacer's files change")

        // A failed run waits 15 minutes, and the host keeps what it has meanwhile.
        await m.updateRemoteProgress(false)
        XCTAssertEqual(launcher.commands.last, AntigravityRemoteProgress.command(enabled: false))
        await launcher.children[2].ended()
        await m.updateRemoteProgress(true)
        await m.updateRemoteProgress(false)
        XCTAssertEqual(launcher.children.count, 3)
        clock.advance(901)
        await helper.send(#"{"kind":"status","roots":{"app":false,"cli":true},"now":1800000901}"#)
        await m.refresh()
        XCTAssertEqual(launcher.commands.count, 4)
        XCTAssertEqual(launcher.commands.last, AntigravityRemoteProgress.command(enabled: false))
        await launcher.children[3].send(#"{"configured":false,"conflict":false,"connection":null}"#)
        await launcher.children[3].ended()

        // A host without Antigravity is never set up.
        await m.updateRemoteTargets([])
        await m.updateRemoteTargets([gpu])
        XCTAssertEqual(launcher.children.count, 5)
        await launcher.children[4].send(#"{"kind":"status","roots":{"app":false,"cli":false},"now":1800000901}"#)
        await m.updateRemoteProgress(true)
        await m.refresh()
        XCTAssertEqual(launcher.children.count, 5)
        await m.stop()
    }

    func testFramesRefuseMalformedRowsAndKeepRowsWhileRetrying() throws {
        let frame = #"""
        {"kind":"root","owner":"app","status":"ready","rows":[{"id":"../x","count":1,"status":"S","depth":0,"inputIndex":-1},
        {"id":"66666666-6666-4666-8666-666666666666","title":null,"count":2,"updated":1800000000,"status":"CASCADE_RUN_STATUS_IDLE",
        "parent":null,"depth":0,"background":false,"inputTime":null,"inputIndex":-1,"record":{"trajectory":null,"error":"retry"}}]}
        """#.replacingOccurrences(of: "\n", with: "")
        guard case .root(let root) = try XCTUnwrap(AntigravityRemoteFrame.decode(Data(frame.utf8))) else { return XCTFail() }
        XCTAssertEqual(root.owner, .app); XCTAssertEqual(root.rows.map(\.summary.id), [appTask])
        XCTAssertEqual(root.rows.first?.record??.error, .retrySoon)
        let retry = #"{"kind":"root","owner":"cli","status":"retry","rows":[]}"#
        guard case .root(let waiting) = try XCTUnwrap(AntigravityRemoteFrame.decode(Data(retry.utf8))) else { return XCTFail() }
        XCTAssertTrue(waiting.retrying)
        XCTAssertNil(AntigravityRemoteFrame.decode(Data(#"{"kind":"root","owner":"other","status":"ready","rows":[]}"#.utf8)))
        XCTAssertNil(AntigravityRemoteFrame.decode(Data("not json".utf8)))
        // An evidence tail that does not match its trajectory is dropped.
        let mismatched = running.replacingOccurrences(of: #"{"i":3,"t":15"#, with: #"{"i":4,"t":15"#)
        guard case .root(let value) = try XCTUnwrap(AntigravityRemoteFrame.decode(Data(mismatched.utf8))) else { return XCTFail() }
        XCTAssertNotNil(value.rows.first?.record??.trajectory)
        XCTAssertNil(value.rows.first?.record??.evidence)
    }

    func testCapKeepsLiveTasksAndTheParentsTheyShowUnder() {
        var value = HarnessActivity()
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<600 {
            var row = SessionActivity.observedSession(provider: .antigravity, session: String(format: "%08d-0000-4000-8000-000000000000", index),
                                                      stage: .thinking, at: at.addingTimeInterval(Double(index)))
            if index != 0 && index != 1 { row.applyObservedTurn(.finished, id: "t\(index)", started: at, at: at.addingTimeInterval(Double(index)), live: false) }
            if index == 1 { row.updateParent(String(format: "%08d-0000-4000-8000-000000000000", 2)) }
            value.activities.append(row)
        }
        AntigravityMonitor.cap(&value)
        XCTAssertEqual(value.activities.count, AntigravityMonitor.maximumRows)
        let kept = Set(value.activities.compactMap(\.threadID))
        // The oldest rows are live, so they stay, and so does the parent a live child shows under.
        XCTAssertTrue(kept.contains(String(format: "%08d-0000-4000-8000-000000000000", 0)))
        XCTAssertTrue(kept.contains(String(format: "%08d-0000-4000-8000-000000000000", 1)))
        XCTAssertTrue(kept.contains(String(format: "%08d-0000-4000-8000-000000000000", 2)))
        XCTAssertTrue(kept.contains(String(format: "%08d-0000-4000-8000-000000000000", 599)))
        XCTAssertFalse(kept.contains(String(format: "%08d-0000-4000-8000-000000000000", 3)))
    }

    /// The bundled helper itself, run here against a synthetic host home.
    func testHelperReadsAHostsAppAndAgyFolders() async throws {
        #if !canImport(PacerMacSupport)
        throw XCTSkip("SSH hosts run the helper; Windows pipes cannot be polled by it.")
        #else
        let f = try CLIFixture(appFolder: true), updates = CLIUpdates()
        try f.write([.input(1), .planner(2), .report(#"{"percent":40}"#, at: 6), .waiting(8, interaction: PB().message(21,
            PB().message(1, PB().string(1, "mcp").string(2, "codex-pacer_pacer_progress/report_progress"))))], at: 9)
        try f.writeApp(appTask, at: 11)
        let home = try local()
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".gemini"), withDestinationURL: f.root)
        let m = try f.monitor(cliHome: false, remote: remote(HelperHereLauncher(home: home)))
        await m.start(home: try local(), policy: .collapsed) { await updates.receive($0) }
        await m.updateRemoteTargets([gpu])
        let snapshot = try await until(updates) { $0.activities.filter { $0.sourceHostID == self.gpu.id }.count == 2 }
        let agy = try XCTUnwrap(snapshot.activities.first { $0.threadID == "cli-" + cliRoot })
        XCTAssertEqual(agy.sourceHost, "GPU box"); XCTAssertEqual(agy.phase, .waitingForInput)
        XCTAssertEqual(agy.currentProgress?.percent, 40)
        let request = try XCTUnwrap(snapshot.requests.first)
        XCTAssertEqual(request.kind, .approval); XCTAssertTrue(request.requestsProgressApproval); XCTAssertEqual(request.sourceHostID, gpu.id)
        let app = try XCTUnwrap(snapshot.activities.first { $0.threadID == appTask })
        XCTAssertEqual(app.phase, .completed); XCTAssertEqual(app.sourceHostID, gpu.id)
        XCTAssertEqual(snapshot.remoteStatuses[gpu.id]?.connected, true)
        await m.stop()
        #endif
    }

    /// While an App turn waits for approval, the host's Antigravity server holds only the
    /// conversation's presence lock, so that lock alone keeps the turn running.
    func testHelperCountsTheAppServersPresenceLock() throws {
        #if !canImport(PacerMacSupport)
        throw XCTSkip("SSH hosts run the helper; it is checked on the Mac.")
        #else
        let f = try CLIFixture(appFolder: true)
        try f.writeApp(appTask, at: 11, waiting: true)
        // The helper's own pass, with the server's open files given instead of read from /proc.
        let driver = """
        import json, sys
        helper = {'__name__': 'antigravity_activity'}
        exec(sys.stdin.read(), helper)
        class Server(object):
            def __init__(self, paths): self.paths = paths
            def scan(self, names): return dict((path, 7) for path in self.paths) if names == ('language_server*',) else {}
        live = []
        for held in ('presence', 'database', 'nothing'):
            root = helper['Root']('app', sys.argv[1])
            paths = {'presence': [root.presence(sys.argv[2])], 'database': [root.conversation(sys.argv[2])], 'nothing': []}[held]
            root.poll(Server(paths))
            live.append(root.records[sys.argv[2]]['live'])
        print(json.dumps(live))
        """
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = PythonFixture.executable
        process.arguments = ["-I", "-c", driver, f.app.path, appTask]
        process.standardInput = input; process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(Data(AntigravityRemoteProbe.script.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(try JSONDecoder().decode([Bool?].self, from: data), [true, true, false])
        #endif
    }

    func testHelperPicksUpCompletedModelsAfterBusyFirstPass() throws {
        let f = try CLIFixture()
        try f.write([.input(1), .planner(2)], id: cliRoot, at: 8)
        try f.write([.input(3), .planner(4)], id: cliChild, state: "IDLE", at: 10)
        // Exercise the bundled reader without a live SSH process. One slot
        // forces the completed conversation to wait for the second poll.
        let process = Process(), output = Pipe()
        let driver = """
        import json, os, sys
        helper = {'__name__': 'antigravity_activity'}
        exec(sys.argv[1], helper)
        helper['EVIDENCE_ROWS'] = 1
        os.chdir(sys.argv[2])
        root = helper['Root']('cli', '.')
        class Writers:
            def scan(self, names): return {}
        def models():
            root.poll(Writers())
            return sorted(key for key, record in root.records.items()
                          if record['evidence'] and record['evidence']['calls'])
        print(json.dumps([models(), models(), models()]))
        """
        process.arguments = ["-I", "-c", driver, AntigravityRemoteProbe.script, f.cli.path]
        let fixture = try PythonFixture.prepare(process)
        defer { fixture.remove() }
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let both = [cliRoot, cliChild]
        XCTAssertEqual(try JSONDecoder().decode([[String]].self, from: data), [[cliRoot], both, both])
        withExtendedLifetime(f) {}
    }

    private func monitorWithCatalog(_ launcher: ScriptedLauncher, updates: CLIUpdates,
                                    beforeReply: @escaping @Sendable () async -> Void = {}) async throws -> any LocalHarnessMonitor {
        final class CatalogHost: AntigravityLocalHost, @unchecked Sendable {
            let beforeReply: @Sendable () async -> Void
            init(_ beforeReply: @escaping @Sendable () async -> Void) { self.beforeReply = beforeReply }
            func hubChangeTime(_ hub: URL) -> UInt64? { 1 }
            func processIdentity(pid: Int32) -> String? { pid == 42 ? "42:1" : nil }
            func serverIdentity(hub: URL, pid: Int32, httpPort: UInt16) -> String? { processIdentity(pid: pid) }
            func post(_ request: AntigravityLocalRequest) async throws -> (Int, Data) {
                guard request.path.hasSuffix("/GetUserStatus") else { return (404, Data()) }
                await beforeReply()
                let payload: [String: Any] = ["userStatus": ["cascadeModelConfigData": ["groupedModels": [
                    "MODEL_PLACEHOLDER_99": ["displayName": "Catalog Placeholder", "supportedThinkingLevels": [["thinkingSuffix": "high"]]]
                ]]]]
                return (200, try JSONSerialization.data(withJSONObject: payload))
            }
        }
        let localHome = try local()
        let daemon = localHome.appendingPathComponent("daemon", isDirectory: true)
        try FileManager.default.createDirectory(at: daemon, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["httpPort": 34001, "pid": 42, "csrfToken": "synthetic-token"])
            .write(to: daemon.appendingPathComponent("hub_34001.json"), options: .atomic)
        let io = LocalHarnessIO(files: TestFileSystem(), events: CLIFixture.NoEvents(), antigravity: CatalogHost(beforeReply),
                                antigravityCLIHome: nil, antigravityRemote: remote(launcher), now: { cliEpoch })
        var modules = LocalHarnessMonitors(platform: .macOS, io: io)
        let m = modules.monitor(for: try XCTUnwrap(modules.definition(for: .antigravity)))
        await m.start(home: localHome, policy: .collapsed) { await updates.receive($0) }
        await m.updateRemoteTargets([gpu])
        return m
    }

    func testRemovingHostDuringCatalogLookupDoesNotRestoreItsTasks() async throws {
        let launcher = ScriptedLauncher(), updates = CLIUpdates()
        let entered = expectation(description: "Reading the local model catalog")
        let (gate, release) = AsyncStream<Void>.makeStream()
        let monitor = try await monitorWithCatalog(launcher, updates: updates) {
            entered.fulfill()
            for await _ in gate { break }
        }
        let host = try XCTUnwrap(launcher.children.first)
        await host.send(#"{"kind":"status","roots":{"app":false,"cli":true},"now":1800000000}"#)
        let frame = running
        let delivery = Task { await host.send(frame) }
        await fulfillment(of: [entered], timeout: 5)
        await monitor.updateRemoteTargets([])
        XCTAssertEqual(host.closeCount, 1)
        release.finish()
        await delivery.value
        await monitor.refresh()
        let snapshot = await updates.last
        XCTAssertTrue(snapshot.remoteStatuses.isEmpty)
        XCTAssertTrue(snapshot.activities.isEmpty)
        await monitor.stop()
    }

    func testHostModelsFromTranscriptDisplayEffortAndLocalCatalog() async throws {
        let launcher = ScriptedLauncher(), updates = CLIUpdates()
        let m = try await monitorWithCatalog(launcher, updates: updates)
        let host = try XCTUnwrap(launcher.children.first)
        await host.send(#"{"kind":"status","roots":{"app":true,"cli":false},"now":1800000000}"#)

        // 1. Completed App task with no evidence: model and effort come from transcript.
        let transcriptOnly = #"""
        {"kind":"root","owner":"app","status":"ready","now":1800000000,"rows":[{"id":"66666666-6666-4666-8666-666666666666","title":"Transcript task",
        "count":2,"updated":1800000005,"status":"CASCADE_RUN_STATUS_IDLE","parent":null,"depth":0,"background":false,"inputTime":1800000001,"inputIndex":0,
        "record":{"identity":"1:1","trajectory":{"id":"77777776-6666-4666-8666-666666666666","anchor":[0,14,3],"first":1,
        "tail":[[0,14,3],[1,15,3]],"open":[]},"error":null,"evidence":null,"evidenceError":null,"live":null,
        "transcript":[[0,"USER_INPUT",1800000001,null],[1,"PLANNER_RESPONSE",1800000002,"gemini-4-neon-high"]]}}]}
        """#.replacingOccurrences(of: "\n", with: "")
        await host.send(transcriptOnly)
        var snapshot = await updates.last
        var task = try XCTUnwrap(snapshot.activities.first { $0.threadID == appTask })
        XCTAssertEqual(task.phase, .completed)
        XCTAssertEqual(task.modelName, "Gemini 4 Neon")
        XCTAssertEqual(task.reasoningEffort, "high")

        // 2. Call record with no effort suffix in model ID: effort comes from display name.
        let callDisplayEffort = #"""
        {"kind":"root","owner":"app","status":"ready","now":1800000000,"rows":[{"id":"66666666-6666-4666-8666-666666666666","title":"Display task",
        "count":2,"updated":1800000006,"status":"CASCADE_RUN_STATUS_IDLE","parent":null,"depth":0,"background":false,"inputTime":1800000001,"inputIndex":0,
        "record":{"identity":"1:2","trajectory":{"id":"77777776-6666-4666-8666-666666666666","anchor":[0,14,3],"first":1,
        "tail":[[0,14,3],[1,15,3]],"open":[]},"error":null,"evidenceError":null,"live":null,"transcript":null,
        "evidence":{"steps":[{"i":0,"t":14,"s":3,"m":{"created":1800000001,"execution":"execution-1","generator":0},"p":null},
        {"i":1,"t":15,"s":3,"m":{"created":1800000002,"viewable":1800000003,"finished":1800000005,"execution":"execution-1","generator":0},"p":null}],
        "calls":[{"indices":[1],"execution":"execution-1","model":"gemini-4-carbon","display":"Gemini 4 Carbon (Medium)","tokens":80,"duration":3.0,"used":1000,"capacity":512000}],
        "child":null,"conflictingFamily":false}}}]}
        """#.replacingOccurrences(of: "\n", with: "")
        await host.send(callDisplayEffort)
        snapshot = await updates.last
        task = try XCTUnwrap(snapshot.activities.first { $0.threadID == appTask })
        XCTAssertEqual(task.modelName, "Gemini 4 Carbon")
        XCTAssertEqual(task.reasoningEffort, "medium")

        func withTranscript(_ id: String) -> String {
            callDisplayEffort.replacingOccurrences(of: #""transcript":null"#,
                with: #""transcript":[[1,"PLANNER_RESPONSE",1800000002,"\#(id)"]]"#)
        }
        await host.send(withTranscript("gemini-4-carbon"))
        snapshot = await updates.last
        XCTAssertEqual(snapshot.activities.first?.reasoningEffort, "medium", "The matching call supplies missing effort")
        await host.send(withTranscript("gemini-4-neon"))
        snapshot = await updates.last
        XCTAssertEqual(snapshot.activities.first?.modelName, "Gemini 4 Neon")
        XCTAssertNil(snapshot.activities.first?.reasoningEffort, "Do not borrow another model's effort")
        await host.send(withTranscript("gemini-4-carbon-high"))
        snapshot = await updates.last
        XCTAssertEqual(snapshot.activities.first?.reasoningEffort, "high", "An explicit transcript suffix wins")

        // 3. Placeholder ID resolved through the local Antigravity server's model catalog.
        let placeholderTask = #"""
        {"kind":"root","owner":"app","status":"ready","now":1800000000,"rows":[{"id":"66666666-6666-4666-8666-666666666666","title":"Placeholder task",
        "count":2,"updated":1800000007,"status":"CASCADE_RUN_STATUS_IDLE","parent":null,"depth":0,"background":false,"inputTime":1800000001,"inputIndex":0,
        "record":{"identity":"1:3","trajectory":{"id":"77777776-6666-4666-8666-666666666666","anchor":[0,14,3],"first":1,
        "tail":[[0,14,3],[1,15,3]],"open":[]},"error":null,"evidenceError":null,"live":null,"transcript":null,
        "evidence":{"steps":[{"i":0,"t":14,"s":3,"m":{"created":1800000001,"execution":"execution-1","generator":0},"p":null},
        {"i":1,"t":15,"s":3,"m":{"created":1800000002,"viewable":1800000003,"finished":1800000005,"execution":"execution-1","generator":0},"p":null}],
        "calls":[{"indices":[1],"execution":"execution-1","model":"MODEL_PLACEHOLDER_99","display":null,"tokens":80,"duration":3.0,"used":1000,"capacity":512000}],
        "child":null,"conflictingFamily":false}}}]}
        """#.replacingOccurrences(of: "\n", with: "")
        await host.send(placeholderTask)
        snapshot = await updates.last
        task = try XCTUnwrap(snapshot.activities.first { $0.threadID == appTask })
        XCTAssertEqual(task.modelName, "Catalog Placeholder")
        XCTAssertNil(task.reasoningEffort)
        await m.stop()
    }
}

/// The task records of Antigravity: this Mac's databases, an import and a host's
/// helper have to tell the same story.
final class AntigravityHistoryTests: XCTestCase {
    private static func at(_ second: Double) -> Int { cliEpoch.historyMS + Int(second * 1000) }
    private func at(_ second: Double) -> Int { Self.at(second) }
    private func step(_ index: Int, _ type: Int, _ created: Double, status: Int = 3, run: String = "one", done: Double? = nil,
                      changes: [(Int, Double)] = [], tool: String? = nil, tokens: Int? = nil, context: Int? = nil) -> AntigravityHistory.Step {
        var step = AntigravityHistory.Step(index: index, type: type, status: status, execution: run, created: at(created))
        if type == 15 { step.finished = done.map(at) } else { step.completed = done.map(at) }
        step.changes = changes.map { .init(status: $0.0, at: at($0.1)) }
        step.tool = tool
        if let tokens { step.call = .init(model: "gemini-4-carbon", input: 100, read: 900, output: tokens, used: context, capacity: 512_000, first: 0.5, streaming: 1) }
        return step
    }
    private func translator(parent: String? = nil) -> AntigravityHistory { .init(thread: cliRoot, parent: parent, project: "sample", owner: .app) }
    private func states(_ rows: [HistoryObservation]) -> [String] {
        rows.compactMap { row in
            guard case .state(let state) = row.fact else { return nil }
            return "\(state) \((row.at - at(0)) / 1000)"
        }
    }
    private func story(_ recorder: HistoryRecorder) async -> [String] { await recorder.story(from: cliEpoch) }

    func testARunWithAnApprovalACompactionAndUsage() {
        var history = translator()
        let rows = history.consume(.init(steps: [
            step(0, 14, 0, done: 0), step(1, 15, 1, done: 4, tokens: 60, context: 200_000),
            step(2, 132, 5, done: 32, changes: [(9, 5), (2, 30), (3, 32)], tool: "run_command"),
            step(3, 23, 33, done: 35), step(4, 15, 36, done: 40, tokens: 0, context: 20_000)
        ], runs: [.init(last: 4, reason: 4)]))
        XCTAssertEqual(states(rows), ["running 0", "waitingForUser 5", "running 30", "completed 40"])
        let requests = rows.compactMap { row -> HistoryRequest? in if case .request(let request) = row.fact { return request } else { return nil } }
        XCTAssertEqual(requests.map(\.tokens.total), [1_060, 1_000], "A reply without words still used its prompt")
        XCTAssertEqual(requests.first?.ttft, 500); XCTAssertEqual(requests.first?.timing, .reported)
        XCTAssertEqual(requests.first?.start, at(1)); XCTAssertEqual(requests.first?.end, at(4))
        let ends = rows.compactMap { row -> HistoryTool? in if case .tool(let tool) = row.fact, tool.end != nil { return tool } else { return nil } }
        XCTAssertEqual(ends.map(\.start), [at(30)], "The wait for the user is not the command's time")
        let compactions = rows.compactMap { row -> HistoryCompaction? in if case .compact(let value) = row.fact { return value } else { return nil } }
        XCTAssertEqual(compactions.map(\.before), [200_000])
        XCTAssertFalse(history.isOpen)
    }

    /// Reason 2 is the user, 1 an error; a run after a report belongs to the turn before it.
    func testHowRunsEndAndGoOn() {
        for (reason, end) in [(1, "failed 2"), (2, "interrupted 2"), (3, "interrupted 2"), (12, "completed 2")] {
            var history = translator()
            XCTAssertEqual(states(history.consume(.init(steps: [step(0, 14, 0, done: 0), step(1, 15, 1, done: 2, tokens: 5)], runs: [.init(last: 1, reason: reason)]))),
                           ["running 0", end])
        }
        var history = translator()
        let first = history.consume(.init(steps: [step(0, 14, 0, done: 0), step(1, 15, 1, done: 2, tokens: 5)], runs: [.init(last: 1, reason: 4)]), background: true)
        XCTAssertEqual(states(first), ["running 0", "waitingForBackground 2"])
        XCTAssertTrue(history.isOpen)
        let second = history.consume(.init(steps: [step(2, 101, 50, run: "two", done: 50), step(3, 15, 51, run: "two", done: 53, tokens: 5)],
                                           runs: [.init(last: 3, reason: 4)]))
        XCTAssertEqual(states(second), ["completed 50", "running 50", "completed 53"])
        XCTAssertEqual(second.first?.turn, "one")
        XCTAssertTrue(second.dropFirst().allSatisfy(\.continuation)); XCTAssertEqual(Set(second.dropFirst().map(\.turn)), ["two"])
        // A subagent begins with its task from the parent: that is no report.
        var child = translator(parent: cliChild)
        XCTAssertFalse(child.consume(.init(steps: [step(0, 101, 0, done: 0)])).contains(where: \.continuation))
        // Background work that ends without waking the agent.
        var quiet = translator()
        _ = quiet.consume(.init(steps: [step(0, 14, 0, done: 0), step(1, 15, 1, done: 2, tokens: 5)], runs: [.init(last: 1, reason: 4)]), background: true)
        XCTAssertEqual(states(quiet.conclude(background: true, task: nil, now: at(60))), [])
        XCTAssertEqual(states(quiet.conclude(background: false, task: nil, now: at(90))), ["completed 90"])

        var baseline = translator()
        let two = baseline.consume(.init(steps: [step(0, 14, 0), step(1, 15, 1, done: 2, tokens: 5),
            step(2, 14, 100, run: "two"), step(3, 15, 101, run: "two", done: 103, tokens: 5)],
            runs: [.init(last: 1, reason: 4), .init(last: 3, reason: 4)]), background: true)
        XCTAssertEqual(states(two), ["running 0", "completed 2", "running 100", "waitingForBackground 103"])

        // The follow-up was visible before the previous execution's ending.
        var quick = translator()
        var rows = quick.consume(.init(steps: [step(0, 14, 1), step(1, 15, 2, done: 4, tokens: 5)]))
        rows += quick.consume(.init(steps: [step(2, 14, 5, run: "two")]))
        let ending = quick.consume(.init(runs: [.init(last: 1, reason: 4, execution: "one")]))
        XCTAssertEqual(ending.map(\.turn), ["one"])
        XCTAssertEqual(states(ending), ["completed 4"])
        XCTAssertTrue(quick.isOpen)
        XCTAssertNil(quick.standing(at: at(5)))
        XCTAssertTrue(quick.consume(.init(runs: [.init(last: 1, reason: 1, execution: "one")])).isEmpty)
        rows += ending
        rows += quick.consume(.init(steps: [step(3, 15, 6, run: "two", done: 9, tokens: 10)],
                                    runs: [.init(last: 3, reason: 2, execution: "two")]))
        XCTAssertEqual(states(rows.filter { $0.turn == "one" }), ["running 1", "completed 4"])
        XCTAssertEqual(states(rows.filter { $0.turn == "two" }), ["running 5", "interrupted 9"])

        var overlap = translator()
        _ = overlap.consume(.init(steps: [step(0, 14, 1), step(1, 15, 2, status: 8), step(2, 14, 5, run: "two")]))
        let delayed = overlap.consume(.init(steps: [step(1, 15, 2, done: 4, tokens: 5)],
                                           runs: [.init(last: 1, reason: 4, execution: "one")]))
        XCTAssertEqual(delayed.map(\.turn), ["one", "one"])
        XCTAssertEqual(states(delayed), ["completed 4"])
        XCTAssertTrue(overlap.isOpen)
        XCTAssertEqual(overlap.standing(at: at(6))?.turn, "two")
    }

    func testAStoppedReplyWithoutUsageStillHasAnEnd() throws {
        var history = translator()
        let stopped = history.consume(.init(steps: [step(0, 14, 1), step(1, 15, 2, status: 6, done: 15)],
                                            runs: [.init(last: 1, reason: 2)]))
        XCTAssertEqual(states(stopped), ["running 1", "interrupted 15"])
        XCTAssertEqual(stopped.count, 2)
        let late = history.consume(.init(steps: [step(1, 15, 2, status: 6, done: 20, changes: [(9, 16), (2, 17)], tokens: 4)]))
        XCTAssertEqual(late.map(\.turn), ["one"])
        XCTAssertEqual(states(late), [])
        guard case .request(let reply) = late.first?.fact else { return XCTFail("Missing late usage") }
        XCTAssertEqual(reply.tokens.output, 4)
        XCTAssertEqual(reply.at, at(20))
        XCTAssertFalse(history.isOpen)
        let next = history.consume(.init(steps: [step(2, 14, 30, run: "two")]))
        XCTAssertEqual(states(next), ["running 30"])
        XCTAssertTrue(history.consume(.init(steps: [step(1, 15, 2, done: 35)])).isEmpty)

        let f = try CLIFixture(), store = AntigravityStore(home: f.cli, files: f.files, owner: .cli)
        var cancelled = CLIStep.planner(2, status: 6)
        cancelled.changes = [(8, 2), (6, 15)]
        try f.write([.input(1), cancelled], state: "IDLE", at: 15, runs: [(1, 2)])
        var cursor: AntigravityHistoryCursor?, live = translator()
        let records = try store.history(cliRoot, from: &cursor, since: at(0))
        XCTAssertEqual(states(live.consume(records)), ["running 1", "interrupted 15"])
    }

    func testBindingInAnOpenRunAndWhileASubagentWorks() async throws {
        let f = try CLIFixture(), clock = MovableClock(), updates = CLIUpdates()
        let m = try f.monitor(now: { clock.now })
        try f.write([.input(1), .planner(2)], state: "IDLE", at: 5, runs: [(1, 4)])
        try f.write([CLIStep(101, 3, 4), .planner(5, status: 8)], id: cliChild, parent: cliRoot, at: 6)
        try f.write([.input(1), CLIStep(132, 9, 4, tool: "run_command")], id: appTask, at: 5)
        clock.advance(10)
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock.now })
        let source = recorder.bind(.antigravity, home: f.app)
        await m.record(in: source, remote: nil)
        await m.start(home: f.app, policy: .collapsed) { await updates.receive($0) }
        await m.refresh()
        let shown = await updates.last
        XCTAssertNotNil(shown.activities.first { $0.threadID == "cli-" + cliRoot }?.currentBackgroundWait)
        let baseline = await recorder.records(in: .init(start: cliEpoch, duration: 60))
        let segments = HistoryDay.joinedSegments(baseline)
        XCTAssertEqual(segments.count, 3)
        XCTAssertTrue(segments.allSatisfy { $0.partial && $0.marks.map(\.at) == [source.since] })
        XCTAssertEqual(Set(segments.flatMap(\.marks).map(\.state)), [.waitingForBackground, .running, .waitingForUser])
        clock.advance(10)
        try f.write([CLIStep(101, 3, 4), .planner(5)], id: cliChild, parent: cliRoot, state: "IDLE", at: 19, runs: [(1, 4)])
        await m.refresh()
        await m.stop()
        let days = await recorder.records(in: .init(start: cliEpoch, duration: 60))
        let parent = HistoryDay.joinedSegments(days).first { $0.marks.first?.state == .waitingForBackground }
        XCTAssertEqual(parent?.marks.map(\.state), [.waitingForBackground, .completed])
        XCTAssertEqual(parent?.marks.last?.at, at(20))
    }

    func testAParentWaitsForItsSubagentUntilTheReport() async throws {
        let f = try CLIFixture(), clock = MovableClock(), m = try f.monitor(now: { clock.now })
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock.now })
        await m.record(in: recorder.bind(.antigravity, home: f.app), remote: nil)
        clock.advance(10)
        try f.write([.input(1), .planner(2)], state: "IDLE", at: 5, runs: [(1, 4)])
        try f.write([CLIStep(101, 3, 4), .planner(5, status: 8)], id: cliChild, parent: cliRoot, at: 6)
        await m.start(home: f.app, policy: .collapsed) { _ in }
        await m.refresh()
        let initial = await recorder.records(in: .init(start: cliEpoch, duration: 60))
        XCTAssertEqual(HistoryDay.joinedSegments(initial).first { $0.parent == nil }?.marks.map(\.state), [.running, .waitingForBackground])
        clock.advance(20)
        var report = CLIStep(101, 3, 20), reply = CLIStep.planner(21)
        report.execution = "wake"; reply.execution = "wake"
        try f.write([CLIStep(101, 3, 4), .planner(5)], id: cliChild, parent: cliRoot, state: "IDLE", at: 19, runs: [(1, 4)])
        try f.write([.input(1), .planner(2), report, reply], state: "IDLE", at: 24, runs: [(1, 4), (3, 4)])
        await m.refresh()
        await m.stop()
        let days = await recorder.records(in: .init(start: cliEpoch, duration: 60))
        let parents = HistoryDay.joinedSegments(days).filter { $0.parent == nil }.sorted { $0.start < $1.start }
        XCTAssertEqual(parents.map { $0.marks.map(\.state) }, [[.running, .waitingForBackground, .completed], [.running, .completed]])
        XCTAssertEqual(parents.first?.marks.last?.at, at(20))
    }

    /// The live reader sees each step again until it is settled.
    func testStepsThatArriveInPartsReadLikeTheWholeRun() {
        let whole = [step(0, 14, 0, done: 0), step(1, 15, 1, done: 4, tokens: 60),
                     step(2, 132, 5, done: 32, changes: [(9, 5), (2, 30), (3, 32)], tool: "run_command"), step(3, 15, 33, done: 40, tokens: 7)]
        let runs = [AntigravityHistory.Run(last: 3, reason: 4)]
        var once = translator(), live = translator()
        let expected = once.consume(.init(steps: whole, runs: runs))
        var rows = live.consume(.init(steps: [whole[0], step(1, 15, 1, status: 8)]))
        rows += live.consume(.init(steps: [whole[1], step(2, 132, 5, status: 9, changes: [(9, 5)], tool: "run_command")]))
        XCTAssertEqual(live.standing(at: at(20)).map { states([$0]) }, ["waitingForUser 20"])
        rows += live.consume(.init(steps: [step(2, 132, 5, status: 2, changes: [(9, 5), (2, 30)], tool: "run_command")]))
        rows += live.consume(.init(steps: [whole[2], step(3, 15, 33, status: 8)]))
        rows += live.consume(.init(steps: [whole[3]], runs: runs))
        XCTAssertEqual(states(rows), states(expected))
        func facts(_ rows: [HistoryObservation]) -> Set<String> {
            Set(rows.compactMap { row in
                switch row.fact {
                case .request(let request): "request \(request.id) \(request.at) \(request.tokens)"
                case .tool(let tool): tool.end == nil ? nil : "tool \(tool.id) \(tool.start ?? 0) \(tool.end ?? 0)"
                default: nil
                }
            })
        }
        XCTAssertEqual(facts(rows), facts(expected))
        XCTAssertNil(live.standing(at: at(60)))

        // Field 7 is when the command went into the background. Field 8
        // arrives after the planner's end, together with the report or separately.
        var command = step(1, 132, 5.7, status: 2, changes: [(1, 5.7), (2, 5.7)], tool: "run_command")
        command.finished = at(5.7)
        var settled = step(1, 132, 5.7, done: 26.7, changes: [(1, 5.7), (2, 5.7), (3, 26.7)], tool: "run_command")
        settled.finished = command.finished
        let report = step(3, 101, 26.7, run: "two")
        for reads in [[[settled, report]], [[settled], [report]], [[report], [settled]]] {
            var history = translator()
            var observations = history.consume(.init(steps: [step(0, 14, 1), command, step(2, 15, 6, done: 20, tokens: 5)],
                runs: [.init(last: 2, reason: 4, execution: "one")]), background: true)
            for steps in reads { observations += history.consume(.init(steps: steps)) }
            let old = observations.filter { $0.turn == "one" }, wake = observations.filter { $0.turn == "two" }
            let tools = old.compactMap { row -> HistoryTool? in if case .tool(let tool) = row.fact { return tool }; return nil }
            XCTAssertEqual(tools.map(\.start), [at(5.7), at(5.7)])
            XCTAssertEqual(tools.map(\.end), [nil, at(26.7)])
            XCTAssertEqual(tools.map(\.id), ["1", "1"])
            XCTAssertEqual(states(old), ["running 1", "waitingForBackground 20", "completed 26"])
            XCTAssertEqual(old.first(where: \.ends)?.at, at(26.7))
            XCTAssertEqual(states(wake), ["running 26"])
            XCTAssertEqual(wake.map(\.at), [at(26.7)])
            XCTAssertTrue(history.isOpen)
        }
    }

    func testARunWithoutAnEndEndsWithItsProgram() throws {
        var initial = translator()
        let opening = initial.consume(.init(steps: [step(0, 14, 0, done: 0), step(1, 15, 1, done: 4, tokens: 60)]))
        func stored(_ rows: [HistoryObservation]) throws -> HistorySegment {
            let key = HistoryKey(secret: Data(repeating: 7, count: 32)), base = HistoryStore.day(at(0))
            let id = key.digest("segment", "one")
            var s = HistorySegment(id: id, session: key.digest("session", cliRoot), provider: .antigravity,
                                   start: at(0), last: at(0), partial: false)
            for row in opening + rows { s.apply(row, key: key, floor: at(0), scope: nil) }
            let data = try HistoryShard.encode(.init(segments: [id: s]), base: base)
            return try XCTUnwrap(HistoryDay.joinedSegments([try HistoryShard.decode(data, base: base)]).first)
        }
        func task(_ state: SessionActivity.ObservedTurnState, lost: Bool = false) -> SessionActivity {
            let began = cliEpoch, seen = cliEpoch.addingTimeInterval(20)
            var task = SessionActivity.observedSession(provider: .antigravity, session: cliRoot, stage: .thinking, at: began)
            task.applyObservedTurn(state, id: "one", started: began, at: seen, live: true)
            if lost { task.markSourceUnavailable() }
            return task
        }
        for (task, end) in [(task(.finished), "completed 20"), (task(.interrupted(failed: false)), "interrupted 20"),
                            (task(.interrupted(failed: true)), "failed 20"), (task(.working(.thinking), lost: true), "gap 4")] {
            var history = initial
            XCTAssertEqual(states(history.conclude(background: false, task: task, now: at(22))), [], "Its records can still come")
            let guess = history.conclude(background: false, task: task, now: at(30))
            XCTAssertEqual(states(guess), [end])
            XCTAssertFalse(history.isOpen)
            let stop = try XCTUnwrap(guess.last?.at)
            // A reply received late, up to and including the recorded end, is only a fact.
            for time in stop == at(4) ? [3.0, 4] : [19.0, 20] {
                let late = history.consume(.init(steps: [step(2, 15, 2, done: time, tokens: 5)]))
                XCTAssertEqual(late.map(\.at), [at(time)])
                XCTAssertTrue(states(late).isEmpty)
            }
            XCTAssertFalse(history.isOpen)

            // With no further work, a matching end is silent and a correction
            // wins at the same instant, even after the record is read back.
            var confirmed = history
            let actual = AntigravityHistory.Records(runs: [.init(last: 2, reason: 4, execution: "one")])
            let correction = confirmed.consume(actual)
            XCTAssertEqual(correction.map(\.at), task.phase == .completed ? [] : [stop])
            XCTAssertEqual(try stored(guess + correction).outcome, HistoryMark(at: stop, state: .completed))
            XCTAssertTrue(confirmed.consume(actual).isEmpty)
            let late = confirmed.consume(.init(steps: [step(2, 15, 2, done: 35, tokens: 5)]))
            XCTAssertEqual(late.map(\.at), [at(35)])
            XCTAssertTrue(states(late).isEmpty)
            XCTAssertFalse(confirmed.isOpen)

            // The same execution can instead resume, wait for approval and finish.
            var resumed = history.consume(.init(steps: [step(3, 15, 31, status: 8)]))
            XCTAssertEqual(states(resumed), ["running 31"])
            XCTAssertTrue(history.isOpen)
            resumed += history.consume(.init(steps: [step(3, 15, 31, done: 35, tokens: 5),
                step(4, 132, 36, status: 9, changes: [(9, 36)], tool: "run_command")]))
            resumed += history.consume(.init(steps: [step(4, 132, 36, done: 45, changes: [(9, 36), (2, 40), (3, 45)], tool: "run_command")],
                                             runs: [.init(last: 4, reason: 4, execution: "one")]))
            XCTAssertEqual(states(resumed), ["running 31", "waitingForUser 36", "running 40", "completed 45"])
            XCTAssertTrue(resumed.allSatisfy { $0.turn == "one" && $0.started == at(0) })
            XCTAssertFalse(history.isOpen)
            let segment = try stored(guess + resumed)
            let work = HistoryWork(segment, root: segment.session, project: nil, gaps: [])
            XCTAssertEqual(work.running.filter { $0.lowerBound >= at(31) }, [at(31)..<at(36), at(40)..<at(45)])
        }
        var history = initial
        XCTAssertEqual(states(history.conclude(background: false, task: task(.working(.thinking)), now: at(300))), [])
        _ = history.conclude(background: false, task: task(.interrupted(failed: false)), now: at(30))
        let tool = step(2, 132, 12, done: 39, changes: [(9, 12), (2, 35), (3, 39)], tool: "run_command")
        let resumed = history.consume(.init(steps: [tool], runs: [.init(last: 2, reason: 4)]))
        XCTAssertEqual(states(resumed), ["running 35", "completed 39"])
        XCTAssertEqual(resumed.map(\.at), [at(35), at(35), at(39), at(39)])

        // Rereading an unchanged open step cannot bridge the gap. Its first
        // new evidence puts running before the reply at the same timestamp.
        var lost = initial
        let writing = step(2, 15, 6, status: 8, changes: [(8, 6)])
        _ = lost.consume(.init(steps: [writing]))
        _ = lost.conclude(background: false, task: task(.working(.thinking), lost: true), now: at(30))
        XCTAssertTrue(lost.consume(.init(steps: [writing])).isEmpty)
        let reply = lost.consume(.init(steps: [step(2, 15, 6, done: 35, changes: [(8, 6)], tokens: 5)]))
        XCTAssertEqual(reply.map(\.at), [at(35), at(35)])
        XCTAssertEqual(states(Array(reply.prefix(1))), ["running 35"])
        guard case .request = reply.last?.fact else { return XCTFail("Missing resumed reply") }
    }

    /// An approval, a run that a report from the background started, and a tool of an MCP server.
    private func sample(_ fixture: CLIFixture, whole: Bool = true) throws {
        var command = CLIStep(132, whole ? 3 : 9, 8, tool: "run_command")
        command.changes = whole ? [(9, 8), (2, 20), (3, 22)] : [(9, 8)]
        var steps: [CLIStep] = [.input(1), .planner(2), .report("{\"percent\":10}", at: 6), command]
        if whole { steps += [.planner(23), CLIStep(101, 3, 40), .planner(41)] }
        for index in steps.indices where index > 4 { steps[index].execution = "execution-2" }
        try fixture.write(steps, state: whole ? "IDLE" : "RUNNING", at: whole ? 44 : 9, folder: "file:///work/sample%20app", runs: whole ? [(4, 4), (6, 4)] : [])
        for suffix in ["", "-wal"] {
            try? FileManager.default.setAttributes([.modificationDate: cliEpoch.addingTimeInterval(44)],
                ofItemAtPath: fixture.cli.appendingPathComponent("conversations/\(cliRoot).db" + suffix).path)
        }
    }
    private static let told = [
        "sample app | new | whole | running@1 waitingForUser@8 running@20 completed@26 | gemini-test 2-5 1000/19000/120 ttft 1000 | " +
            "gemini-test 23-26 1000/19000/120 ttft 1000 | mcp__codex-pacer_pacer_progress__report_progress 6-7 | run_command 20-22",
        "sample app | goes on | whole | running@40 completed@44 | gemini-test 41-44 1000/19000/120 ttft 1000"]

    func testAConversationIsRecordedLiveAndImportedAlike() async throws {
        let f = try CLIFixture(appFolder: true), clock = MovableClock(), home = f.app
        let live = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock.now })
        clock.advance(-10)
        let source = live.bind(.antigravity, home: home)
        _ = await live.records(in: .init(start: cliEpoch, end: cliEpoch))
        clock.advance(20)
        try sample(f, whole: false)
        let m = try f.monitor(now: { clock.now })
        await m.record(in: source, remote: nil)
        await m.start(home: home, policy: .expanded) { _ in }
        clock.advance(60)
        try sample(f)
        await m.refresh()
        await m.stop()
        let recorded = await story(live)
        XCTAssertEqual(recorded, Self.told)

        clock.advance(100)
        let files = HistoryImportTestFiles(), later = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock.now })
        _ = later.bind(.antigravity, home: home)
        let sources = HistoryImportSources(homes: [.antigravity: [home]], antigravityCLI: f.cli, files: files)
        let estimate = try await later.estimateImport(sources)
        XCTAssertEqual(estimate.files, 1); XCTAssertEqual(estimate.providers, [.antigravity])
        let result = try await later.startImport(sources)
        XCTAssertEqual(result.requests, 3)
        let imported = await story(later)
        XCTAssertEqual(imported, Self.told)
        let task = await later.records(in: .init(start: cliEpoch, duration: 3600)), known = await live.records(in: .init(start: cliEpoch, duration: 3600))
        XCTAssertEqual(HistoryDay.joinedSegments(task).map(\.origin), [.direct, .direct])
        XCTAssertEqual(HistoryDay.joinedSegments(known).count, 2)

        // Its name and its commands are looked up where Antigravity keeps them.
        let lookup = HistoryDetailLookup(recorder: later, homes: [.antigravity: home], antigravityCLI: f.cli, files: files)
        let segments = HistoryDay.joinedSegments(task), detail = await lookup.detail(for: segments, hideProjectNames: false)
        XCTAssertEqual(detail.title, "Synthetic CLI task")
    }

    func testReplacedStepsKeepTheEarlierRunsAndCountEachReplacementOnce() async throws {
        let f = try CLIFixture(), store = AntigravityStore(home: f.cli, files: f.files, owner: .cli)
        for (length, sawRemoval) in [(4, false), (5, false), (6, false), (4, true)] {
            try sample(f)
            var cursor: AntigravityHistoryCursor?, history = translator()
            func read() throws -> AntigravityHistory.Records { try store.history(cliRoot, from: &cursor, since: at(0)) }
            let earlier = history.consume(try read())
            if sawRemoval {
                try f.write([.input(1), .planner(2)], at: 50)
                XCTAssertTrue(try read().isEmpty)
            }
            var replacement = [CLIStep.input(60), .planner(61), CLIStep(132, 3, 65, tool: "run_command"), .planner(67), .planner(71), .planner(75)]
            for i in replacement.indices { replacement[i].execution = "replacement" }
            // Old endings can outlive their steps, with a reused index or
            // an index past the new end. Also keep the legacy two-field case.
            let old = sawRemoval ? [] : [(4, 1), (6, 2)]
            try f.write([.input(1), .planner(2)] + replacement.prefix(length), state: "IDLE", at: 80,
                        runs: old + [(length + 1, 4)], executions: sawRemoval ? [] : ["execution-1", "execution-2", "replacement"])
            let changed = try read()
            XCTAssertEqual(changed.steps.map(\.index), Array(2..<(2 + length)))
            XCTAssertEqual(changed.runs, [.init(last: length + 1, reason: 4, execution: sawRemoval ? nil : "replacement")])
            var baseline: AntigravityHistoryCursor?
            let recent = try store.history(cliRoot, from: &baseline, since: at(68))
            XCTAssertEqual(recent.steps.first { $0.execution == "replacement" }?.index, 2)
            let new = history.consume(changed)
            XCTAssertEqual(states(new), ["running 60", "completed \(replacement[length - 1].second + 3)"])
            XCTAssertTrue(new.allSatisfy { $0.turn == "replacement" })
            XCTAssertEqual(new.filter { if case .request = $0.fact { true } else { false } }.count, length - 2)
            XCTAssertEqual(new.filter { if case .tool = $0.fact { true } else { false } }.count, 1)
            XCTAssertTrue(try read().isEmpty)
            // The reader missed the replacement's first reply and tool. The
            // read-back overlaps both the old history and the new live tail.
            let clock = MovableClock(), live = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock.now })
            let source = live.bind(.antigravity, home: f.cli)
            clock.advance(45)
            source.submit(.init(rows: earlier))
            live.invalidate(.antigravity, .sleep)
            clock.advance(23)
            let resumed = live.bind(.antigravity, home: f.cli)
            clock.advance(20)
            resumed.submit(.init(rows: new))
            f.close(store.conversationURL(cliRoot))
            try FileManager.default.setAttributes([.modificationDate: clock.now], ofItemAtPath: store.conversationURL(cliRoot).path)
            live.readBack(.init(homes: [:], files: HistoryImportTestFiles()))
            live.importQueue.sync {}
            let days = await live.records(in: .init(start: cliEpoch, duration: 90))
            let turns = HistoryDay.joinedSegments(days).sorted { $0.start < $1.start }
            XCTAssertEqual(turns.map(\.requests.count), [2, 1, length - 2])
            XCTAssertEqual(turns.map(\.tools.count), [2, 0, 1])
            XCTAssertEqual(turns.last?.marks.last?.state, .completed)
        }
    }

    func testTheHostsHelperReadsWhatThisMacReads() throws {
        #if !canImport(PacerMacSupport)
        throw XCTSkip("SSH hosts run the helper; it is checked on the Mac.")
        #else
        let f = try CLIFixture()
        try sample(f)
        let replacement = try CLIFixture()
        var steps = [CLIStep.input(60), .planner(61), CLIStep(132, 3, 65, tool: "run_command"), .planner(67), .planner(71)]
        for i in steps.indices { steps[i].execution = "replacement" }
        try replacement.write([.input(1), .planner(2)] + steps, state: "IDLE", at: 80,
                              runs: [(4, 1), (8, 2), (6, 4)], executions: ["execution-1", "execution-2", "replacement"])
        let driver = """
        import sys
        helper = {'__name__': 'antigravity_activity'}
        exec(sys.stdin.read(), helper)
        class Nobody(object):
            def scan(self, names): return None
        root = helper['Root']('cli', sys.argv[1])
        root.poll(Nobody())
        lines = []
        for request, since in enumerate(map(int, sys.argv[3:])):
            history = helper['History'](request, since, [root])
            while history.step([root], lines.append): pass
            history.step([root], lines.append)
            if request == 0:
                changed = helper['Root']('cli', sys.argv[2])
                changed.poll(Nobody())
                history.request = 3
                history.step([changed], lines.append)
                history.step([changed], lines.append)
                recent = helper['History'](4, \(at(68)), [changed])
                recent.step([changed], lines.append)
        for line in lines: print(helper['json'].dumps(line))
        """
        let since = [0, at(30), at(100)], process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = PythonFixture.executable
        process.arguments = ["-I", "-c", driver, f.cli.path, replacement.cli.path] + since.map(String.init)
        process.standardInput = input; process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(Data(AntigravityRemoteProbe.script.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private"), "No content leaves the host")
        var parts: [Int: [AntigravityRemoteFrame.History]] = [:], finished: [Int] = []
        for line in data.split(separator: 10) {
            switch AntigravityRemoteFrame.decode(Data(line)) {
            case .history(let part): parts[part.request, default: []].append(part)
            case .historyRead(let request, let complete): XCTAssertTrue(complete); finished.append(request)
            default: XCTFail("unexpected frame")
            }
        }
        XCTAssertEqual(finished, [0, 4, 1, 2])
        let store = AntigravityStore(home: f.cli, files: f.files, owner: .cli)
        for (request, since) in since.enumerated() {
            var cursor: AntigravityHistoryCursor?
            let records = try store.history(cliRoot, from: &cursor, since: since)
            XCTAssertEqual(parts[request]?.flatMap(\.records.steps) ?? [], records.steps)
            XCTAssertEqual(parts[request]?.flatMap(\.records.runs) ?? [], records.runs)
        }
        XCTAssertEqual(parts[1]?.first?.records.steps.first?.index, 5, "A finished run is not sent again")
        XCTAssertEqual(parts[0]?.first?.project, "sample app"); XCTAssertEqual(parts[0]?.first?.more, false)
        XCTAssertNil(parts[2])
        XCTAssertEqual(parts[3]?.flatMap(\.records.steps).map(\.index), Array(2...6))
        for request in [3, 4] {
            XCTAssertEqual(parts[request]?.flatMap(\.records.runs), [.init(last: 6, reason: 4, execution: "replacement")])
            XCTAssertEqual(parts[request]?.flatMap(\.records.steps).first { $0.execution == "replacement" }?.index, 2)
        }
        withExtendedLifetime(replacement) {}
        #endif
    }

    /// A host's task keeps its host, ends in a gap when its helper goes, and is
    /// filled in once the helper has read what happened meanwhile.
    func testAHostsTasksAreRecordedAcrossConnections() async throws {
        let f = try CLIFixture(), launcher = ScriptedLauncher(), clock = MovableClock()
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock.now })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.antigravity])
        let gpu = RemoteActivityTarget(id: "remote-ssh-discovered:gpu", name: "GPU box", alias: "gpu", home: "~/.gemini/antigravity")
        let m = try f.monitor(cliHome: false, remote: .init(sshExecutable: URL(fileURLWithPath: "/fixture/ssh"), processes: launcher,
                                                           sshArguments: { ["-T", "--", $0.alias] }), now: { clock.now })
        await m.record(in: nil, remote: factory)
        await m.start(home: f.app, policy: .collapsed) { _ in }
        await m.updateRemoteTargets([gpu])
        let first = try XCTUnwrap(launcher.children.first), root = String(repeating: "ab", count: 32)
        func hello(_ second: Double) -> String { #"{"kind":"historyHello","version":1,"root":"\#(root)","at":\#(at(second))}"# }
        func asked(_ host: ScriptedHost) throws -> (id: Int, since: Int) {
            let line = try XCTUnwrap(host.written.last), value = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: [String: Int]])
            return (try XCTUnwrap(value["history"]?["id"]), try XCTUnwrap(value["history"]?["since"]))
        }
        func part(_ request: Int, steps: [String], runs: String = "") -> String {
            #"{"kind":"history","request":\#(request),"owner":"cli","id":"\#(cliRoot)","parent":null,"project":"sample","background":false,"more":false,"steps":["# +
                steps.joined(separator: ",") + #"],"runs":["# + runs + "]}"
        }
        func reply(_ index: Int, _ from: Double, _ to: Double) -> String {
            #"[\#(index),15,3,"run-1",\#(at(from)),\#(at(to)),null,[],null,["gemini-4-carbon",100,900,null,50,10,1050,512000,0.5,1.5]]"#
        }
        // The turn began before Pacer listened.
        clock.advance(10)
        await first.send(hello(10))
        let start = try asked(first)
        XCTAssertEqual(start.since, at(10))
        await first.send(part(start.id, steps: [#"[0,14,3,"run-1",\#(at(1)),null,\#(at(1)),[],null,null]"#, reply(1, 2, 5)]))
        clock.advance(10)
        await first.send(part(start.id, steps: [reply(2, 12, 15)]))
        await first.send(part(start.id + 7, steps: [reply(9, 12, 16)]))
        var recorded = await story(recorder)
        XCTAssertEqual(recorded, ["sample | new | partial | running@10 | gemini-4-carbon 12-15 100/900/50 ttft 500"])
        let candidate = HistoryLiveCandidate(provider: .antigravity, thread: "cli-" + cliRoot, id: "shown", remote: true)
        let ids = await recorder.remoteTaskIDs([candidate])
        XCTAssertEqual(ids.values.first, "shown")

        await first.ended()
        await recorder.flush()
        recorded = await story(recorder)
        XCTAssertEqual(recorded, ["sample | new | partial | running@10 gap@20 | gemini-4-carbon 12-15 100/900/50 ttft 500"])
        clock.advance(100)
        await m.refresh()
        let second = try XCTUnwrap(launcher.children.last)
        XCTAssertFalse(second === first)
        await second.send(hello(120))
        let again = try asked(second)
        XCTAssertLessThanOrEqual(again.since, at(20))
        await second.send(part(again.id, steps: [#"[0,14,3,"run-1",\#(at(1)),null,\#(at(1)),[],null,null]"#, reply(1, 2, 5), reply(2, 12, 15), reply(3, 60, 70)],
                               runs: "[3,4]"))
        await second.send(#"{"kind":"historyRead","request":\#(again.id),"complete":true}"#)
        await recorder.flush()
        let days = await recorder.records(in: .init(start: cliEpoch, duration: 3600)), segment = try XCTUnwrap(HistoryDay.joinedSegments(days).first)
        XCTAssertEqual(segment.requests.count, 2, "Each reply counts once")
        XCTAssertEqual(segment.marks.last { $0.state != .gap }?.state, .completed)
        XCTAssertEqual(segment.filled, [at(20)], "The gap was read later")
        XCTAssertNotNil(segment.host); XCTAssertEqual(segment.transport, .ssh)

        // A command on the host settles after its run, in the same frame as the wake.
        clock.advance(40)
        let opening = #"[4,14,3,"next",\#(at(121)),null,null,[],null,null]"#
        let command = #"[5,132,2,"next",\#(at(125)),\#(at(125)),null,[[2,\#(at(125))]],"run_command",null]"#
        let planner = reply(6, 127, 140).replacingOccurrences(of: "run-1", with: "next")
        await second.send(part(again.id, steps: [opening, command, planner], runs: #"[6,4,"next"]"#)
            .replacingOccurrences(of: #""background":false"#, with: #""background":true"#))
        let result = #"[5,132,3,"next",\#(at(125)),\#(at(125)),\#(at(147)),[[2,\#(at(125))],[3,\#(at(147))]],"run_command",null]"#
        let report = #"[7,101,3,"wake",\#(at(147)),null,null,[],null,null]"#
        await second.send(part(again.id, steps: [result, report]))
        let after = await recorder.records(in: .init(start: cliEpoch, duration: 3600))
        let turns = HistoryDay.joinedSegments(after)
        let old = try XCTUnwrap(turns.first { $0.start == at(121) })
        XCTAssertEqual(old.marks.map(\.state), [.running, .waitingForBackground, .completed])
        XCTAssertEqual(old.marks.map(\.at), [at(121), at(140), at(147)])
        XCTAssertEqual(old.tools.values.map(\.start), [at(125)])
        XCTAssertEqual(old.tools.values.map(\.end), [at(147)])
        XCTAssertEqual(turns.first { $0.start == at(147) }?.marks.map(\.state), [.running])
        await m.stop()
    }
}
