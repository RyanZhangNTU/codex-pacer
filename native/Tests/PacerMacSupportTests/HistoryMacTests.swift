import SQLite3
import XCTest
@testable import PacerCore
@testable import PacerMacSupport

final class HistoryMacTests: XCTestCase {
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    func testPrivateAtomicReplacementAndLinkRefusal() throws {
        let root = try folder(), files = MacHistoryStorage(root: root)
        try files.prepare()
        let directory = root.appendingPathComponent("History")
        try files.replace("day", with: Data([1,2])); try files.replace("day", with: Data([3]))
        XCTAssertEqual(try files.read("day"), Data([3]))
        func mode(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        XCTAssertEqual(try mode(directory), 0o700)
        XCTAssertEqual(try mode(directory.appendingPathComponent("day")), 0o600)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("unsafe"), withDestinationURL: directory.appendingPathComponent("day"))
        XCTAssertThrowsError(try files.read("unsafe")); XCTAssertThrowsError(try files.replace("unsafe", with: Data()))
        XCTAssertThrowsError(try files.remove("unsafe")); XCTAssertThrowsError(try files.remove("../day"))
        XCTAssertEqual(try files.read("day"), Data([3]))
    }

    func testLargeImportCheckpointSurvivesStopAndReopen() async throws {
        struct Logs: PlatformFileSystem {
            let now: Date
            let stop: HistoryRecorder?
            func entries(in directory: URL) throws -> [URL] {
                (0...10_001).map {
                    directory.appendingPathComponent(String(format: "rollout-2026-12-01T00-00-00-019a0000-0000-7000-8000-%012d.jsonl", $0))
                }
            }
            func metadata(_ url: URL, followingSymbolicLinks: Bool) -> PlatformFileMetadata? {
                if url.lastPathComponent == "archived_sessions" { return nil }
                let file = url.pathExtension == "jsonl"
                return .init(identity: url.lastPathComponent, size: 3, modified: now, created: now.addingTimeInterval(-60),
                             isRegularFile: file, isDirectory: !file)
            }
            func read(_ url: URL, offset: UInt64, maximumBytes: Int) throws -> Data {
                if url.lastPathComponent.hasSuffix("10001.jsonl") { stop?.stopImport() }
                return Data("{}\n".utf8)
            }
            func replace(_ url: URL, with data: Data) -> Bool { XCTFail("source write"); return false }
        }
        let root = try folder(), storage = MacHistoryStorage(root: root), now = Date()
        let recorder = HistoryRecorder(storage: storage, clock: { now })
        let stopped = try await recorder.startImport(.init(homes: [.codex: [root]], files: Logs(now: now, stop: recorder)))
        XCTAssertTrue(stopped.stopped)
        let name = try XCTUnwrap(storage.names().first { $0.hasSuffix(".checkpoints") })
        let url = root.appendingPathComponent("History/" + name)
        XCTAssertGreaterThan(try Data(contentsOf: url).count, 2 << 20)
        let next = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { now })
        let sources = HistoryImportSources(homes: [.codex: [root]], files: Logs(now: now, stop: nil))
        let estimate = try await next.estimateImport(sources)
        XCTAssertTrue(estimate.stopped)
        XCTAssertEqual(estimate.files, 1)
        XCTAssertEqual(estimate.bytes, 3)
        let result = try await next.startImport(sources)
        XCTAssertFalse(result.stopped)
        XCTAssertEqual(result.skippedLines["malformed"], 10_002)
        let done = try await next.estimateImport(sources)
        XCTAssertNotNil(done.completed)
        XCTAssertThrowsError(try storage.replace("day", with: Data(count: (2 << 20) + 1)))
        XCTAssertThrowsError(try storage.replace(name, with: Data(count: (64 << 20) + 1)))
        let saved = try storage.read(name)
        XCTAssertGreaterThan(saved.count, 2 << 20)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: (64 << 20) + 1)
        try file.close()
        XCTAssertThrowsError(try storage.read(name))
    }

    func testTitlesAndCommandsAreOnlyReadLiveForMatchingSource() async throws {
        let home = try folder(), storage = MacHistoryStorage(root: home)
        let recorder = HistoryRecorder(storage: storage)
        let keyValue = await recorder.lookupKey()
        let key = try XCTUnwrap(keyValue)
        let lookup = HistoryDetailLookup(recorder: recorder, homes: [.claude: home], files: MacFileSystem())
        let session = key.session(.claude, home: home, thread: "fixture")
        let segment = key.digest("segment", session, "prompt")
        let call = key.digest("tool", segment, "c")
        var row = HistorySegment(id: segment, session: session, provider: .claude, project: "project", start: 1, last: 2, partial: false)
        row.tools[call] = HistoryTool(id: call, name: "Bash")
        let folder = home.appendingPathComponent("projects/demo")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("fixture.jsonl")
        let text = """
        {"type":"custom-title","sessionId":"fixture","customTitle":"SENTINEL-title"}
        {"type":"assistant","sessionId":"fixture","message":{"content":[{"type":"tool_use","name":"Bash","id":"c","input":{"command":"SENTINEL-command"}}]}}
        """ + "\n"
        try Data(text.utf8).write(to: file)
        let before = try storage.names()
        var page: [HistorySegment] = []
        for i in 0..<65 {
            var item = row
            item.session = "missing-\(i)"
            page.append(item)
        }
        let bounded = await lookup.titles(for: page, hideProjectNames: false)
        XCTAssertEqual(bounded.count, 60)
        let cancelled = Task { () -> [String: String] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await lookup.titles(for: page, hideProjectNames: false)
        }
        let omitted = await cancelled.value
        XCTAssertTrue(omitted.isEmpty)
        let titles = await lookup.titles(for: [row], hideProjectNames: false)
        XCTAssertEqual(titles[session], "SENTINEL-title")
        let detail = await lookup.detail(for: [row], hideProjectNames: false)
        XCTAssertEqual(detail.commands[call], "SENTINEL-command")
        XCTAssertEqual(try storage.names(), before)
        for name in before { XCTAssertNil(try storage.read(name).range(of: Data("SENTINEL".utf8))) }
        let none = await lookup.titles(for: [row], hideProjectNames: true)
        let hidden = await lookup.detail(for: [row], hideProjectNames: true)
        XCTAssertTrue(none.isEmpty); XCTAssertNil(hidden.title); XCTAssertTrue(hidden.commands.isEmpty)
        try FileManager.default.removeItem(at: file)
        let missing = await lookup.detail(for: [row], hideProjectNames: false)
        XCTAssertEqual(missing.title, "project"); XCTAssertTrue(missing.commands.isEmpty)
    }

    func testSubagentNamesAreReadLiveFromTheirOwnFiles() async throws {
        let home = try folder(), codex = try folder()
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: try folder()))
        let keyValue = await recorder.lookupKey()
        let key = try XCTUnwrap(keyValue)
        let lookup = HistoryDetailLookup(recorder: recorder, homes: [.claude: home, .codex: codex], files: MacFileSystem())
        func write(_ path: String, _ text: String, in root: URL) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        func row(_ provider: AgentProvider, _ home: URL, _ thread: String, parent: String? = nil) -> HistorySegment {
            let session = key.session(provider, home: home, thread: thread), now = Date().historyMS
            var segment = HistorySegment(id: session + "-s", session: session, provider: provider, project: "project",
                                         start: now, last: now + 1, partial: false)
            segment.parent = parent
            return segment
        }
        // Claude Code: a description beside each transcript, also in a Workflow run.
        try write("projects/demo/fixture.jsonl", #"{"type":"custom-title","sessionId":"fixture","customTitle":"Main"}"# + "\n", in: home)
        try write("projects/demo/fixture/subagents/agent-helper.meta.json", #"{"agentType":"Explore","description":"Check the old format"}"#, in: home)
        try write("projects/demo/fixture/subagents/workflows/wf_1/agent-flow.meta.json",
                  #"{"agentType":"general-purpose","description":"Write the summary"}"#, in: home)
        let main = row(.claude, home, "fixture")
        let helper = row(.claude, home, "helper", parent: main.session), flow = row(.claude, home, "flow", parent: main.session)
        let claude = await lookup.detail(for: [main, helper, flow], hideProjectNames: false)
        XCTAssertEqual(claude.title, "Main")
        XCTAssertEqual(claude.agents[helper.session], HistoryAgentName(title: "Check the old format", type: "Explore"))
        XCTAssertEqual(claude.agents[flow.session], HistoryAgentName(title: "Write the summary", type: nil))
        let hidden = await lookup.detail(for: [main, helper], hideProjectNames: true)
        XCTAssertTrue(hidden.agents.isEmpty)

        // Codex: the first line of the subagent's own rollout, even without the main one.
        let day = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date())
        let folder = String(format: "sessions/%04d/%02d/%02d/", day.year!, day.month!, day.day!)
        let parent = UUID().uuidString.lowercased(), first = UUID().uuidString.lowercased(), second = UUID().uuidString.lowercased()
        for (thread, path) in [(first, "root/fix_login"), (second, "root/add_tests")] {
            try write(folder + "rollout-2026-12-14T09-00-00-\(thread).jsonl",
                      #"{"type":"session_meta","payload":{"id":"\#(thread)","source":{"subagent":{"thread_spawn":{"parent_thread_id":"\#(parent)","depth":1,"agent_path":"\#(path)","agent_role":"explorer"}}}}}"# + "\n",
                      in: codex)
        }
        let left = row(.codex, codex, first, parent: parent), right = row(.codex, codex, second, parent: parent)
        let codexNames = await lookup.detail(for: [left, right], hideProjectNames: false)
        XCTAssertEqual(codexNames.agents[left.session], HistoryAgentName(title: "Fix login", type: "explorer"))
        XCTAssertEqual(codexNames.agents[right.session], HistoryAgentName(title: "Add tests", type: "explorer"))
    }

    /// Codex keeps naming a conversation it archived, and compresses rollouts
    /// it has not written to for some days.
    func testArchivedAndCompressedCodexConversationsKeepTitlesCommandsAndAgentNames() async throws {
        let codex = try folder(), recorder = HistoryRecorder(storage: MacHistoryStorage(root: try folder()))
        let keyValue = await recorder.lookupKey()
        let key = try XCTUnwrap(keyValue)
        let lookup = HistoryDetailLookup(recorder: recorder, homes: [.codex: codex], files: MacFileSystem())
        func thread(_ n: Int) -> String { String(format: "019b0000-0000-7000-8000-%012d", n) }
        func name(_ n: Int) -> String { "rollout-2026-12-01T09-00-00-\(thread(n)).jsonl" }
        func write(_ path: String, _ bytes: Data) throws {
            let url = codex.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
        }
        func row(_ n: Int, parent: String? = nil) -> (HistorySegment, call: String, early: String) {
            let session = key.session(.codex, home: codex, thread: thread(n)), segment = key.digest("segment", session, "turn")
            let call = key.digest("tool", segment, "c"), early = key.digest("tool", segment, "old")
            var row = HistorySegment(id: segment, session: session, provider: .codex, project: "project", start: 1, last: 2, partial: false)
            row.parent = parent
            for id in [call, early] { row.tools[id] = HistoryTool(id: id, name: "exec_command") }
            return (row, call, early)
        }
        // What `zstd` makes of a rollout with one call, and of one with 8 MB between its two calls.
        let short = try XCTUnwrap(Data(base64Encoded: """
        KLUv/SDZrQQAggkeHXCn1QHmX/Wb7RtdezRJkhz//1ZHsGPWeUnVCecFQ4yPT6uxpCCgwQj6iUBPi/VpOXpDt5wMIHlzVTdfLpmfKt2CPfpyupu3lgrVJQYvZGrb\
        vaMXGWJ8QU8AwOCccwoBwjn6Yl/QV76m5HHzhMvKPda9ffQ9FPglCgAGIyKg4ewIWkcWUCH/FHTh6kAwECJwFSg=
        """))
        let long = try XCTUnwrap(Data(base64Encoded: """
        KLUv/YBoD2SHAFwEAHJHFhGgb+CRfTypQsh6UAGkUFSMK7bHvyujvhXqIOfOTeS7DDKt+k3CaILaaYJfOm9TRcMeWgU509o75bj1Zhxj5hT3ljxuptHIPHYNbNHN5Sr+7sH32KMdXtk4\
        EQBK+zDkHJDH1QEEuABogRH0wgnzEakAt4bC1YQzM8A8YYAKQE5IOoMBgK9SqCdcAAAAAgDY/SAHERUAAlwAAAACADn8IIfgFQACXAAAAAIAx/4ghxkVAAFcAAAAAgAo/SAHaRUAAkwA\
        AAh4AQD8/zkQAlwAAAACABf+IIdxFQABXAAAAAIAePwgB8EVAAJMAAAIeAEA/P85EAJcAAAAAgBn/SCHSRUAAlQAAAABAP3/df25BgJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA\
        /f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJE\
        AAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9\
        /zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQA\
        AAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/\
        OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAA\
        AAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACRAAAAAEA/f85AAJEAAAAAQD9/zkAAkQAAAABAP3/OQACDQMAQsUQEbA9M881kVlPmkhuByU+uuQloNatO85S0QSIlHw7gthxnHfQ\
        B789Jlf4KHK+uDMm3NPLr1WYPFOQP6L1hor0e9ZeuwkAM4GLCVyeMEAFICf4NPI1AOCjIdPKOJYDIA==
        """))
        let plain = #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","call_id":"c","input":"await tools.exec_command({cmd: 'make test'})"}}"#
        try write("archived_sessions/" + name(1), Data((plain + "\n").utf8))
        try write("sessions/2026/12/01/" + name(2) + ".zst", short)
        try write("archived_sessions/" + name(3) + ".zst", long)
        let agent = #"{"subagent":{"thread_spawn":{"parent_thread_id":"\#(thread(1))","depth":1,"agent_path":"root/fix_login","agent_role":"explorer"}}}"#
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(codex.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        let sessions = codex.path + "/sessions/2026/12/01/", archived = codex.path + "/archived_sessions/"
        // Hundreds of newer conversations come first.
        let sql = """
        CREATE TABLE threads (rollout_path TEXT, archived INTEGER, recency_at_ms INTEGER, thread_source TEXT, title TEXT, source TEXT);
        WITH RECURSIVE seq(i) AS (VALUES(100) UNION ALL SELECT i+1 FROM seq WHERE i<699)
        INSERT INTO threads SELECT '\(sessions)rollout-2026-12-01T09-00-00-019b0000-0000-7000-8000-000000000'||i||'.jsonl',0,1000+i,'user','Other',NULL FROM seq;
        INSERT INTO threads VALUES
          ('\(archived + name(1))',1,50,'user','Archived',NULL),
          ('\(sessions + name(2))',0,40,'user','Compressed',NULL),
          ('\(sessions + name(3))',1,30,'user','Moved',NULL),
          ('\(sessions + name(4))',0,20,'user','Gone',NULL),
          ('\(archived + name(5)).zst',1,10,'subagent','','\(agent)');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let rows = (1...4).map { row($0) }
        let titles = await lookup.titles(for: rows.map(\.0), hideProjectNames: false)
        XCTAssertEqual(rows.map { titles[$0.0.session] }, ["Archived", "Compressed", "Moved", "Gone"])
        for (n, command) in [(0, "make test"), (1, "swift build"), (2, "swift build")] {
            let detail = await lookup.detail(for: [rows[n].0], hideProjectNames: false)
            XCTAssertEqual(detail.commands, [rows[n].call: command], "Only the end of a long rollout is read")
        }
        let gone = await lookup.detail(for: [rows[3].0], hideProjectNames: false)
        XCTAssertEqual(gone.title, "Gone"); XCTAssertTrue(gone.commands.isEmpty)
        let helper = row(5, parent: rows[0].0.session).0
        let named = await lookup.detail(for: [rows[0].0, helper], hideProjectNames: false)
        XCTAssertEqual(named.agents, [helper.session: HistoryAgentName(title: "Fix login", type: "explorer")])
    }

    func testAScriptThatOnlyRunsACommandGoesByIt() {
        func command(_ script: String) -> String? { HistoryDetailLookup.scriptCommand(script) }
        XCTAssertEqual(command(#"const r = await tools.exec_command({"cmd": "echo \"a\" && python tools.py", workdir: dir}); text(r)"#), #"echo "a" && python tools.py"#)
        XCTAssertEqual(command("await tools.mcp__pacer_progress__report_progress({percent: 5}); await tools.exec_command({ cmd: `make ${target}` })"), "make ${target}")
        XCTAssertNil(command(#"await tools.exec_command({cmd: "ls"}); await tools.exec_command({cmd: "pwd"})"#), "It does more than one thing")
        XCTAssertNil(command(#"await tools.exec_command({cmd: line})"#))
        XCTAssertNil(command(#"await tools.web__run({cmd: "ls"})"#))
    }

    /// However many projects there are, every conversation is found; one that
    /// went on in another folder counts where it was written last.
    func testTitlesAreFoundAmongManyProjects() async throws {
        let home = try folder(), recorder = HistoryRecorder(storage: MacHistoryStorage(root: try folder()))
        let keyValue = await recorder.lookupKey()
        let key = try XCTUnwrap(keyValue)
        let lookup = HistoryDetailLookup(recorder: recorder, homes: [.claude: home], files: MacFileSystem())
        func write(_ thread: String, _ title: String, project: String, modified: Date = Date()) throws {
            let folder = home.appendingPathComponent("projects/" + project), file = folder.appendingPathComponent(thread + ".jsonl")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data((#"{"type":"custom-title","sessionId":"\#(thread)","customTitle":"\#(title)"}"# + "\n").utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        }
        var rows: [HistorySegment] = []
        for i in 0..<80 {
            try write("task-\(i)", "Title \(i)", project: "project-\(i)")
            let session = key.session(.claude, home: home, thread: "task-\(i)")
            rows.append(HistorySegment(id: "s\(i)", session: session, provider: .claude, project: "project", start: 1, last: 2, partial: false))
        }
        let first = await lookup.titles(for: Array(rows.prefix(40)), hideProjectNames: false)
        let rest = await lookup.titles(for: Array(rows.suffix(40)), hideProjectNames: false)
        XCTAssertEqual(rows.compactMap { first[$0.session] ?? rest[$0.session] }, (0..<80).map { "Title \($0)" })
        try write("task-0", "Newest", project: "moved")
        try write("task-0", "Older", project: "another", modified: Date().addingTimeInterval(-600))
        let moved = await lookup.titles(for: [rows[0]], hideProjectNames: false)
        XCTAssertEqual(moved[rows[0].session], "Newest")
    }

    /// Overview asks again and again while a task runs: its transcript is found
    /// once, and a call that started long ago is read from further back.
    func testRunningCallsReadFromTheEndOfTheTranscript() async throws {
        let home = try folder()
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: try folder()))
        let keyValue = await recorder.lookupKey()
        let key = try XCTUnwrap(keyValue)
        let lookup = HistoryDetailLookup(recorder: recorder, homes: [.claude: home], files: MacFileSystem())
        let session = key.session(.claude, home: home, thread: "fixture"), segment = key.digest("segment", session, "prompt")
        func call(_ name: String) -> String { key.digest("tool", segment, name) }
        var row = HistorySegment(id: segment, session: session, provider: .claude, project: "project", start: 1, last: 2, partial: false)
        for name in ["old", "new", "none"] { row.tools[call(name)] = HistoryTool(id: call(name), name: "Bash") }
        var helper = HistorySegment(id: "helper", session: key.session(.claude, home: home, thread: "helper"), provider: .claude,
                                    project: "project", start: 1, last: 2, partial: false)
        helper.parent = session
        func use(_ id: String) -> String {
            #"{"type":"assistant","sessionId":"fixture","message":{"content":[{"type":"tool_use","name":"Bash","id":"\#(id)","input":{"command":"run \#(id)"}}]}}"#
        }
        let filler = #"{"type":"progress","sessionId":"fixture","text":"\#(String(repeating: "x", count: 1_000))"}"#
        let text = ([use("old")] + Array(repeating: filler, count: 700) + [use("new")]).joined(separator: "\n") + "\n"
        let project = home.appendingPathComponent("projects/demo"), other = home.appendingPathComponent("projects/other")
        for url in [project.appendingPathComponent("fixture/subagents"), other] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try Data(text.utf8).write(to: project.appendingPathComponent("fixture.jsonl"))
        try Data(#"{"agentType":"Explore","description":"Check the old format"}"#.utf8)
            .write(to: project.appendingPathComponent("fixture/subagents/agent-helper.meta.json"))

        let ids = await lookup.liveTaskIDs([.init(provider: .claude, thread: "fixture", id: "shown")])
        XCTAssertEqual(ids, [session: "shown"])
        func ask(_ names: String..., agents: Set<String> = [], hidden: Bool = false) async -> HistoryLiveDetail {
            await lookup.running(session, segments: [row, helper], calls: Set(names.map(call)), agents: agents, hideProjectNames: hidden)
        }
        let near = await ask("new")
        XCTAssertEqual(near.commands[call("new")], "run new")
        XCTAssertNil(near.commands[call("old")], "The end of the file was enough")
        let far = await ask("old", agents: [helper.session])
        XCTAssertEqual(far.commands[call("old")], "run old")
        XCTAssertEqual(far.agents, [helper.session: HistoryAgentName(title: "Check the old format", type: "Explore")])
        let none = await ask("none")
        XCTAssertNil(none.commands[call("none")])
        let hidden = await ask("new", agents: [helper.session], hidden: true)
        XCTAssertTrue(hidden.commands.isEmpty && hidden.agents.isEmpty)
        // The conversation went on in another folder.
        _ = await ask("new")
        try FileManager.default.moveItem(at: project.appendingPathComponent("fixture.jsonl"), to: other.appendingPathComponent("fixture.jsonl"))
        let moved = await ask("new")
        XCTAssertEqual(moved.commands[call("new")], "run new")
    }

    func testCollaborationRunsKeepTheirFolderAndTitlesKeepTheirFirstLine() async throws {
        let home = try folder()
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: home))
        let keyValue = await recorder.lookupKey()
        let key = try XCTUnwrap(keyValue)
        let lookup = HistoryDetailLookup(recorder: recorder, homes: [.claude: home], files: MacFileSystem())
        let folder = home.appendingPathComponent("projects/demo")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var rows: [HistorySegment] = []
        for (thread, origin) in [("direct", HistoryOrigin.direct), ("delegated", .delegated)] {
            let session = key.session(.claude, home: home, thread: thread)
            let segment = key.digest("segment", session, "prompt")
            var row = HistorySegment(id: segment, session: session, provider: .claude, project: "project", start: 1, last: 2, partial: false)
            row.origin = origin
            row.tools[key.digest("tool", segment, "c")] = HistoryTool(id: key.digest("tool", segment, "c"), name: "Bash")
            rows.append(row)
            let text = """
            {"type":"custom-title","sessionId":"\(thread)","customTitle":"\\n  First line\\n\\nHow this run works"}
            {"type":"assistant","sessionId":"\(thread)","message":{"content":[{"type":"tool_use","name":"Bash","id":"c","input":{"command":"ls"}}]}}
            """ + "\n"
            try Data(text.utf8).write(to: folder.appendingPathComponent(thread + ".jsonl"))
        }
        let titles = await lookup.titles(for: rows, hideProjectNames: false)
        XCTAssertEqual(titles, [rows[0].session: "First line"])
        let direct = await lookup.detail(for: [rows[0]], hideProjectNames: false)
        XCTAssertEqual(direct.title, "First line")
        // The run's own commands still show; only Claude's brief stays out of the title.
        let delegated = await lookup.detail(for: [rows[1]], hideProjectNames: false)
        XCTAssertEqual(delegated.title, "project")
        XCTAssertEqual(Array(delegated.commands.values), ["ls"])
        XCTAssertEqual(HistoryDetailLookup.titleLine("Run ls\r\n\nHow this run works (set by Codex Pacer):"), "Run ls")
        XCTAssertEqual(HistoryDetailLookup.titleLine(String(repeating: "x", count: 300))?.count, 240)
        XCTAssertNil(HistoryDetailLookup.titleLine(" \n\t\n"))
    }
}

extension HistoryMacTests {
    func testRemoteWorkNeverResolvesAMatchingLocalTranscriptOrAddsImportSources() async throws {
        let root = try folder()
        let home = root.appendingPathComponent("home")
        let projects = home.appendingPathComponent("projects/sample-app")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
        let text = """
        {"type":"custom-title","sessionId":"fixture","customTitle":"SENTINEL"}
        {"timestamp":"\(stamp)","type":"user","sessionId":"fixture","promptId":"turn","origin":{"kind":"human"},"message":{"role":"user"}}
        """ + "\n"
        try Data(text.utf8).write(to: projects.appendingPathComponent("fixture.jsonl"))
        let now = Date().addingTimeInterval(1)
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { now })
        let lookup = HistoryDetailLookup(recorder: recorder, homes: [.claude: home], files: MacFileSystem())
        let secret = await recorder.lookupKey()
        let key = try XCTUnwrap(secret)
        let session = key.session(.claude, home: home, thread: "fixture")
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.claude])
        for transport in [HistoryTransport.ssh, .wsl] {
            let id = transport == .ssh ? "ssh:dev-box" : "wsl:Ubuntu"
            let pipe = factory.connect(.init(id: id, name: "dev-box", alias: "dev-box", home: home.path), id: UUID())
            let attached = await pipe.attach(.claude, root: "fixture", version: 1)
            let ticket = try XCTUnwrap(attached)
            let item = HistorySegment(id: "turn", session: session, provider: .claude, host: ticket.host,
                project: "sample-app", start: 1, last: 2, partial: false, transport: transport)
            let titles = await lookup.titles(for: [item], hideProjectNames: false)
            let detail = await lookup.detail(for: [item], hideProjectNames: false)
            XCTAssertTrue(titles.isEmpty)
            XCTAssertNil(detail.title)
            XCTAssertTrue(detail.commands.isEmpty)
        }
        let remote = try XCTUnwrap(URL(string: "ssh://dev-box" + home.path))
        let excluded = HistoryImportSources(homes: [.claude: [remote]], files: MacFileSystem())
        let empty = try await recorder.estimateImport(excluded)
        XCTAssertEqual(empty.files, 0)
        let sources = HistoryImportSources(homes: [.claude: [home, remote]], files: MacFileSystem())
        let estimate = try await recorder.estimateImport(sources)
        XCTAssertEqual(estimate.files, 1)
        XCTAssertEqual(estimate.bytes, Int64(text.utf8.count))
        let result = try await recorder.startImport(sources)
        XCTAssertEqual(result.tasks, 1)
        let days = await recorder.records(in: DateInterval(start: now.addingTimeInterval(-120), end: now))
        let segments = HistoryDay.joinedSegments(days)
        XCTAssertEqual(segments.count, 1)
        XCTAssertTrue(segments.allSatisfy { $0.host == nil && $0.transport == .local })
    }
}
