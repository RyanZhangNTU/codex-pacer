import Foundation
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
               role: String? = nil, model: String = "Gemini Test") throws {
        let db = cli.appendingPathComponent("conversations/\(id).db")
        try sql("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS trajectory_meta(trajectory_id TEXT, cascade_id TEXT, trajectory_type INTEGER, source INTEGER, PRIMARY KEY(trajectory_id));
            CREATE TABLE IF NOT EXISTS steps(idx INTEGER, step_type INTEGER NOT NULL DEFAULT 0, status INTEGER NOT NULL DEFAULT 0,
                has_subtrajectory NUMERIC NOT NULL DEFAULT false, metadata BLOB, error_details BLOB, permissions BLOB, task_details BLOB,
                render_info BLOB, step_payload BLOB, step_format INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(idx));
            CREATE TABLE IF NOT EXISTS gen_metadata(idx INTEGER, data BLOB, size INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(idx));
            CREATE TABLE IF NOT EXISTS trajectory_metadata_blob(id TEXT DEFAULT "main", data BLOB, PRIMARY KEY(id));
            DELETE FROM trajectory_meta; DELETE FROM steps; DELETE FROM gen_metadata; DELETE FROM trajectory_metadata_blob;
            INSERT INTO trajectory_meta VALUES('\(trajectoryID(id))','\(id)',4,17);
            """, at: db)
        var generator = 0
        for (index, step) in steps.enumerated() {
            var owner = PB().string(1, trajectoryID(id))
            if index > 0 { owner = owner.int(2, index) }
            var meta = PB().time(1, step.second).string(12, "execution-1")
            if step.type == 15 {
                meta = meta.time(6, step.second + 1)
                if step.status == 3 {
                    meta = meta.time(7, step.second + 3)
                    if generator > 0 { owner = owner.int(3, generator) }
                    let model = PB().message(4, PB().int(3, 120)).message(9, PB().message(10, PB().int(1, 20_000 + index).int(4, 512_000)))
                        .message(11, PB().int(1, 1)).message(12, PB().int(1, 2)).string(19, "gemini-test-high").string(21, model)
                        .message(1, PB().string(1, "private-system-prompt-sentinel"))
                    let record = PB().message(1, model).packed(2, [index]).string(4, "execution-1")
                    try sql("INSERT INTO gen_metadata VALUES(\(generator),\(hex(record.data)),\(record.data.count))", at: db)
                    generator += 1
                }
            } else if step.status == 3 { meta = meta.time(8, step.second + 1) }
            if let tool = step.tool { meta = meta.message(4, PB().string(1, "call-\(index)").string(2, tool).string(3, "{\"private\":1}")) }
            meta = meta.message(20, owner.string(4, id)).message(26, PB().message(1, PB().int(1, step.status).time(2, step.second + 1)))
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
        let input = steps.lastIndex { $0.type == 14 }.map { steps[$0].second }
        try summary(id, in: cli, label: "antigravity-cli", state: state, at: at, steps: steps.count, parent: parent, input: input)
        if files.metadata(app) != nil {
            try summary(id, in: app, label: "antigravity-cli", state: state, at: at, steps: steps.count, parent: parent, input: input)
        }
    }

    /// An App conversation the App's service has gone quiet about, and agy's index row for it.
    func writeApp(_ id: String, at: Int) throws {
        let db = app.appendingPathComponent("conversations/\(id).db")
        try sql("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS trajectory_meta(trajectory_id TEXT, cascade_id TEXT);
            CREATE TABLE IF NOT EXISTS steps(idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, step_payload BLOB);
            DELETE FROM trajectory_meta; DELETE FROM steps;
            INSERT INTO trajectory_meta VALUES('\(trajectoryID(id))','\(id)');
            INSERT INTO steps VALUES(0,14,3,x'ffff'); INSERT INTO steps VALUES(1,15,3,x'ffff');
            """, at: db)
        try summary(id, in: app, label: "antigravity", state: "IDLE", at: at, steps: 2, input: at - 5)
        try summary(id, in: cli, label: "antigravity", state: "IDLE", at: at, steps: 2, input: at - 5)
    }

    func monitor(cliHome: Bool = true) throws -> any LocalHarnessMonitor {
        var modules = LocalHarnessMonitors(platform: .macOS, io: .init(files: files, events: NoEvents(), antigravity: host,
            antigravityCLIHome: cliHome ? cli : nil, now: { cliEpoch }))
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
