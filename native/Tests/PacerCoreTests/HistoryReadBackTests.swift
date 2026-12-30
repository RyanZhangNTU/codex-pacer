import XCTest
@testable import PacerCore

/// What this Mac's tasks do while Pacer is closed is read from their logs once
/// it runs again. It joins what was recorded before and after.
final class HistoryReadBackTests: XCTestCase {
    fileprivate static let zero = Date(timeIntervalSince1970: 1_800_000_000)
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("SENTINEL-" + UUID().uuidString)
    private var storage = HistoryMemoryFiles(), clock = HookTestClock()
    private let files = HistoryImportTestFiles(), logs = Logs()
    private var excluded = Set<String>()
    /// When each conversation's log was created, for which the file system has
    /// the time of this test, and which Codex processes are gone.
    fileprivate final class Logs: @unchecked Sendable {
        var created: [String: Date] = [:]
        var closed = Set<String>()
    }
    override func setUp() {
        files.created = { [logs] url, modified in logs.created.first { url.path.contains($0.key) }?.value ?? modified }
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private static func date(_ seconds: Double) -> Date { zero.addingTimeInterval(seconds) }
    private static func at(_ seconds: Double) -> Int { zero.historyMS + Int(seconds * 1000) }
    private static func thread(_ n: Int) -> String { String(format: "019b0000-0000-7000-8000-%012d", n) }

    fileprivate enum Event {
        /// Begins a turn.
        case prompt(String)
        /// A finished reply, one that calls a tool, and the tool's result.
        case reply(String), call(String, String? = nil), result(String)
        case approval(String, Bool), nested(String, String, Bool)
        case compact, end
        /// Ends while a background task of Claude's runs, whose report opens a turn.
        case wait, wake(String)
    }

    /// One conversation in a log like those its service writes.
    fileprivate final class Conversation {
        let provider: AgentProvider, thread: String, parent: String?, home: URL, logs: Logs
        /// The rest of a rollout's first record.
        let meta: String
        var model = "gpt-6.3-astra"
        /// Whether Claude's hooks tell of it as well, which can say more than the log.
        var hooks = false
        /// How long the results of its tools are.
        var output = 0
        private var turn = "", turns = 0, lines = 0, total = 0, last = ""
        var url: URL {
            switch provider {
            case .codex: home.appendingPathComponent("sessions/2027/01/15/rollout-2027-01-15T08-00-00-\(thread).jsonl")
            case .claude: home.appendingPathComponent("projects/sample/" + (parent.map { $0 + "/subagents/agent-" } ?? "") + thread + ".jsonl")
            default: home.appendingPathComponent("sessions/workspace/session-\(thread)/" + DeepSeekSessionReader.logName)
            }
        }
        init(_ provider: AgentProvider, _ n: Int, under parent: Conversation? = nil, meta: String, in root: URL, _ logs: Logs) {
            self.logs = logs; self.provider = provider; self.parent = parent?.thread; self.meta = meta
            thread = HistoryReadBackTests.thread(n); home = root.appendingPathComponent(provider.rawValue, isDirectory: true)
        }

        private func claude(_ stamp: String, _ type: String, _ fields: String) -> String {
            let link = lines == 0 ? "null" : "\"u\(lines)\""
            lines += 1
            return #"{"type":"\#(type)","uuid":"u\#(lines)","parentUuid":\#(link),"sessionId":"\#(parent ?? thread)","timestamp":"\#(stamp)","cwd":"/SENTINEL/sample","# +
                (parent == nil ? "" : #""agentId":"\#(thread)","isSidechain":true,"#) + fields + "}"
        }
        private func codex(_ stamp: String, _ type: String, _ fields: String) -> String {
            #"{"timestamp":"\#(stamp)","type":"\#(type)","payload":{\#(fields)}}"#
        }
        private func deepseek(_ seconds: Double, _ type: String, _ fields: String) -> String {
            lines += 1
            return #"{"type":"\#(type)","seq":\#(lines),"time":\#(HistoryReadBackTests.at(seconds)),"data":{"turn":\#(turns)\#(fields)}}"#
        }
        func text(_ event: Event, at seconds: Double) -> [String] {
            let stamp = ISO8601DateFormatter().string(from: HistoryReadBackTests.date(seconds))
            switch event {
            case .prompt(let id), .wake(let id): turn = id; turns += 1
            default: break
            }
            switch (provider, event) {
            case (.claude, .prompt): return [claude(stamp, "user", #""promptId":"\#(turn)","message":{"role":"user","content":"SENTINEL"}"#)]
            case (.claude, .wake):
                return [claude(stamp, "user", #""promptId":"\#(turn)","origin":{"kind":"task-notification","producer":"session-task"},"promptSource":"system","message":{"role":"user","content":"SENTINEL"}"#)]
            case (.claude, .reply(let id)), (.claude, .call(let id, _)):
                var stop = "end_turn", content = #"{"type":"text","text":"SENTINEL"}"#, tool = parent == nil ? nil : "SubagentHandback"
                if case .call(_, let name) = event { tool = name ?? "Read" }
                if let tool { stop = "tool_use"; content = #"{"type":"tool_use","id":"\#(id)","name":"\#(tool)","input":{"file":"SENTINEL"}}"# }
                last = id
                return [claude(stamp, "assistant", #""requestId":"\#(id)","message":{"id":"m-\#(id)","role":"assistant","model":"claude-opus-5-5","stop_reason":"\#(stop)","content":[\#(content)],"usage":{"input_tokens":10,"cache_read_input_tokens":200,"cache_creation_input_tokens":0,"output_tokens":\#(id.utf8.count + 50)}}"#)]
            case (.claude, .result(let id)):
                return [claude(stamp, "user", #""promptId":"\#(turn)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(id)","content":"SENTINEL\#(String(repeating: "x", count: output))"}]}"#)]
            case (.claude, .compact):
                return [claude(stamp, "system", #""subtype":"compact_boundary","compactMetadata":{"trigger":"auto","preTokens":99000,"postTokens":800}"#)]
            case (.claude, .end) where parent != nil: return text(.result(last), at: seconds)
            case (.claude, .end), (.claude, .wait):
                return [claude(stamp, "system", #""subtype":"stop_hook_summary","preventedContinuation":false,"hookErrors":[],"hookAdditionalContext":[]"#)]
            case (.codex, .prompt):
                return [codex(stamp, "event_msg", #""type":"task_started","turn_id":"\#(turn)""#),
                        codex(stamp, "turn_context", #""turn_id":"\#(turn)","model":"\#(model)""#),
                        codex(stamp, "response_item", #""type":"message","role":"user","content":"SENTINEL""#)]
            case (.codex, .reply(let id)), (.codex, .call(let id, _)):
                let output = id.utf8.count + 50
                total += output
                func usage(_ n: Int) -> String { #"{"input_tokens":\#(n * 4),"cached_input_tokens":\#(n),"output_tokens":\#(n),"total_tokens":\#(n * 5)}"# }
                var item = #""type":"message","role":"assistant","content":"SENTINEL""#
                if case .call(_, let name) = event { item = #""type":"function_call","name":"\#(name ?? "Read")","call_id":"\#(id)","arguments":"SENTINEL""# }
                return [codex(stamp, "response_item", item),
                        codex(stamp, "token_usage_record", #""thread_id":"\#(thread)","turn_id":"\#(turn)","response_id":"\#(id)","usage":\#(usage(output))"#),
                        codex(stamp, "event_msg", #""type":"token_count","info":{"last_token_usage":\#(usage(output)),"total_token_usage":\#(usage(total)),"model_context_window":400000}"#)]
            case (.codex, .result(let id)):
                return [codex(stamp, "response_item", #""type":"function_call_output","call_id":"\#(id)","output":"SENTINEL\#(String(repeating: "x", count: output))""#)]
            case (.codex, .compact): return [codex(stamp, "compacted", #""message":"SENTINEL""#)]
            case (.codex, .end): return [codex(stamp, "event_msg", #""type":"task_complete","turn_id":"\#(turn)""#)]
            case (_, .prompt): return [deepseek(seconds, "turn/start", ""), deepseek(seconds, "step/start", #","step":1"#)]
            case (_, .reply(let id)), (_, .call(let id, _)):
                let reply = deepseek(seconds, "assistant/message", #","step":1,"message":{"role":"assistant","content":[],"source":{"kind":"model","provider":"deepseek-account","model":"deepseek-flash"},"id":"9a6f2bcb-a9c6-4a16-9927-52787f4bf06d"},"usage":{"inputTokens":100,"outputTokens":\#(id.utf8.count + 50),"cacheReadTokens":400,"cacheWriteTokens":0,"totalTokens":600},"stream":[]"#)
                guard case .call(_, let name) = event else { return [reply] }
                return [reply, deepseek(seconds, "tool/call", #","step":1,"callId":"\#(id)","name":"\#(name ?? "bash")","arguments":"SENTINEL""#)]
            case (_, .nested(let root, let id, let opening)):
                return [deepseek(seconds, opening ? "tool/ptc-dispatch-start" : "tool/ptc-dispatch",
                                 #","rootCallId":"\#(root)","subCallId":"\#(id)","name":"ask_user""#)]
            case (_, .approval(let id, let opening)):
                return [deepseek(seconds, opening ? "approval/asked" : "approval/decided", #","id":"\#(id)""#)]
            case (_, .result(let id)): return [deepseek(seconds, "tool/result", #","step":1,"message":{"role":"tool","toolCallId":"\#(id)","content":"SENTINEL","isError":false}"#)]
            case (_, .end): return [deepseek(seconds, "turn/end", #","reason":{"kind":"completed"}"#)]
            case (_, .compact), (_, .wait), (_, .wake): return []
            }
        }
        private func announce(_ event: Event, at seconds: Double) throws {
            let rows: [(String, [String: Any])]
            switch event {
            case .prompt: rows = [("prompt", [:])]
            case .wake: rows = [("prompt", ["wake": true])]
            case .call(let id, _): rows = [("toolStart", ["itemId": id, "attention": "none"])]
            case .result(let id): rows = [("toolEnd", ["itemId": id])]
            case .end: rows = [("waiting", ["background": [String](), "wakeups": 0]), ("stopRequested", ["agents": 0])]
            case .wait: rows = [("waiting", ["background": ["shell"], "wakeups": 0]), ("stopRequested", ["agents": 0])]
            case .reply, .compact, .approval, .nested: return
            }
            let common: [String: Any] = ["origin": "hook", "sessionId": thread, "promptId": turn, "at": HistoryReadBackTests.date(seconds).timeIntervalSince1970]
            let spool = home.appendingPathComponent("pacer/events.jsonl")
            try FileManager.default.createDirectory(at: spool.deletingLastPathComponent(), withIntermediateDirectories: true)
            var data = (try? Data(contentsOf: spool)) ?? Data()
            if data.isEmpty { logs.created["pacer/events.jsonl"] = HistoryReadBackTests.date(seconds) }
            for (kind, fields) in rows {
                data += try JSONSerialization.data(withJSONObject: common.merging(fields) { _, new in new }.merging(["kind": kind]) { _, new in new }) + [10]
            }
            try data.write(to: spool)
            try FileManager.default.setAttributes([.modificationDate: HistoryReadBackTests.date(seconds)], ofItemAtPath: spool.path)
        }
        func write(_ event: Event, at seconds: Double) throws {
            var added = [String]()
            if turns == 0 {
                logs.created[thread] = HistoryReadBackTests.date(seconds)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let stamp = ISO8601DateFormatter().string(from: HistoryReadBackTests.date(seconds))
                if provider == .codex { added.append(codex(stamp, "session_meta", #""id":"\#(thread)",\#(parent.map { #""parent_thread_id":"\#($0)","# } ?? "")\#(meta)"#)) }
                if provider == .deepseek {
                    let ancestry = parent.map { #","parentSession":"\#($0)""# } ?? ""
                    added.append(#"{"type":"session","version":4,"id":"session-\#(thread)","createdAt":\#(HistoryReadBackTests.at(seconds)),"cwd":"/SENTINEL/sample","delegationDepth":0\#(ancestry)}"#)
                }
            }
            added += text(event, at: seconds)
            let data = Data(added.map { $0 + "\n" }.joined().utf8)
            if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }
            let file = try FileHandle(forWritingTo: url)
            try file.seekToEnd()
            try file.write(contentsOf: provider == .deepseek ? zstdFrame(data) : data)
            try file.close()
            try FileManager.default.setAttributes([.modificationDate: HistoryReadBackTests.date(seconds)], ofItemAtPath: url.path)
            if provider == .codex, case .prompt(let turn) = event {
                try CodexHookFixture.announce([url], home: home, turn: turn, at: HistoryReadBackTests.date(seconds))
            }
            if hooks { try announce(event, at: seconds) }
        }
    }

    /// Pacer from its start until it quits, with the readers it follows this Mac's logs with.
    fileprivate final class Run {
        let recorder: HistoryRecorder
        private let root: URL, clock: HookTestClock, files: HistoryImportTestFiles, logs: Logs
        private(set) var sources: [AgentProvider: HistorySource] = [:]
        private var claude: ClaudeActivityReader, deepseek: DeepSeekSessionReader
        private var claudeState = ClaudeActivityState(), deepseekState = DeepSeekActivityState(), attaching = true
        private var codex: LocalActivityReader
        private var now: Date { HistoryReadBackTests.date(clock.now) }

        init(_ storage: HistoryMemoryFiles, root: URL, clock: HookTestClock, files: HistoryImportTestFiles, logs: Logs) {
            self.root = root; self.clock = clock; self.files = files; self.logs = logs
            claude = ClaudeActivityReader(files: files); deepseek = DeepSeekSessionReader(files: files)
            codex = Self.codex(logs)
            recorder = HistoryRecorder(storage: storage, clock: { HistoryReadBackTests.date(clock.now) })
        }
        private static func codex(_ logs: Logs) -> LocalActivityReader {
            .init(writerProbe: { file, _ in !logs.closed.contains { file.path.contains($0) } })
        }
        func follow(_ provider: AgentProvider, home: URL? = nil) async {
            let source = recorder.bind(provider, home: home ?? root.appendingPathComponent(provider.rawValue, isDirectory: true))
            sources[provider] = source
            try? FileManager.default.createDirectory(at: source.home.appendingPathComponent("sessions"), withIntermediateDirectories: true)
            switch provider {
            case .claude:
                claude = ClaudeActivityReader(files: files); claudeState = ClaudeActivityState()
                claude.projectsHistory = true; claudeState.historySince = source.since; claudeState.history = HistoryBatch()
            case .codex: codex = Self.codex(logs)
            default:
                deepseek = DeepSeekSessionReader(files: files); deepseekState = DeepSeekActivityState()
                deepseekState.historySource = source; attaching = true
            }
            await read()
        }
        func read() async {
            if let source = sources[.claude] {
                var result: ClaudeActivityReader.Result
                repeat {
                    result = claude.read(home: source.home, discover: true, retaining: claudeState.openTranscriptIDs, now: now)
                    for bytes in result.records { claudeState.consume(bytes, now: now) }
                } while !result.caughtUp
                claudeState.releaseCompletedRequests(now: now)
                claudeState.finalizeHistoricalBaseline(now: now)
                if let batch = claudeState.history { source.submit(batch); claudeState.history = HistoryBatch() }
            }
            if let source = sources[.codex] { _ = await codex.read(home: source.home, now: now, phaseAwareRate: true, history: source) }
            if let source = sources[.deepseek] {
                let result = deepseek.read(home: source.home, discover: true, retaining: deepseekState.openSessions(now: now), now: now)
                for line in result.lines { deepseekState.consume(line.record, session: line.session, attaching: line.attaching, now: now) }
                if attaching { attaching = false; deepseekState.finalizeHistoricalBaseline(live: deepseekState.openSessions(now: now)) }
                deepseekState.publishHistory()
            }
        }
        func stop(_ pause: HistoryPause = .quit, _ providers: [AgentProvider]? = nil) async {
            for provider in providers ?? Array(sources.keys) where sources.removeValue(forKey: provider) != nil {
                recorder.invalidate(provider, pause)
            }
            await recorder.flush()
        }
    }

    private func conversation(_ provider: AgentProvider, _ n: Int, under parent: Conversation? = nil, meta: String = #""cwd":"/SENTINEL/sample""#) -> Conversation {
        Conversation(provider, n, under: parent, meta: meta, in: root, logs)
    }
    /// Another start of Pacer on what the last one stored.
    private func open(_ providers: AgentProvider...) async -> Run {
        let run = Run(storage, root: root, clock: clock, files: files, logs: logs)
        for provider in providers { await run.follow(provider) }
        return run
    }
    private func readBack(_ run: Run) {
        run.recorder.readBack(.init(homes: [:], files: files, excludedClaude: { [excluded] _ in excluded }))
        run.recorder.importQueue.sync {}
    }
    private func reach(_ seconds: Double) { clock.advance(seconds - clock.now) }

    private typealias Script = [(at: Double, log: Conversation, event: Event)]
    private func play(_ script: Script, beside run: Run? = nil) async throws {
        for step in script {
            reach(step.at)
            try step.log.write(step.event, at: step.at)
            await run?.read()
        }
    }
    /// Plays a script beside a Pacer that quits and starts again, or never
    /// does. It reads what it missed some time after its start.
    private func record(_ script: Script, closed: Range<Double>? = nil, until end: Double, _ provider: AgentProvider,
                        meanwhile: () throws -> Void = {}) async throws -> Run {
        reach(0)
        var run = await open(provider)
        guard let closed else { try await play(script, beside: run); reach(end); return run }
        try await play(script.filter { $0.at < closed.lowerBound }, beside: run)
        reach(closed.lowerBound); await run.stop()
        try meanwhile()
        try await play(script.filter { closed.contains($0.at) })
        reach(closed.upperBound); run = await open(provider)
        let read = closed.upperBound + 20
        try await play(script.filter { $0.at >= closed.upperBound && $0.at < read }, beside: run)
        reach(read); readBack(run)
        try await play(script.filter { $0.at >= read }, beside: run)
        reach(end)
        return run
    }
    /// A new home, record and clock, with the same key.
    private func startOver() {
        try? FileManager.default.removeItem(at: root)
        storage = HistoryMemoryFiles(); clock = HookTestClock(); logs.closed = []
        storage.files["key-v1.bin"] = Data(repeating: 7, count: 32)
    }

    private func days(_ recorder: HistoryRecorder) async -> [HistoryDay] {
        await recorder.records(in: .init(start: Self.date(-86_400 * 40), end: Self.date(86_400 * 40)))
    }
    private func segments(_ recorder: HistoryRecorder) async -> [HistorySegment] {
        HistoryDay.joinedSegments(await days(recorder)).sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }
    /// What is known of each turn, however it was observed.
    private func facts(_ recorder: HistoryRecorder) async -> [HistorySegment] {
        await segments(recorder).map { s in
            var s = s
            s.marks = []
            s.requests = s.requests.mapValues { .init(id: $0.id, at: $0.at, model: $0.model, tokens: $0.tokens, speed: $0.speed, context: $0.context) }
            return s
        }
    }
    /// All that a page tells of each task.
    private struct Shown: Equatable {
        let id: String
        let project: String?
        let result: HistoryResult
        let running, requests, tools, agents: Int
        let tokens: Int
    }
    private func shown(_ recorder: HistoryRecorder) async throws -> [Shown] {
        let analytics = try HistoryAnalytics(days: await days(recorder), query: .init(.month, anchor: Self.zero), now: Self.date(clock.now), pricing: .bundled())
        return analytics.dayPage().tasks.map { task in
            Shown(id: task.id, project: task.project, result: task.result, running: task.usage.runningMS / 1000, requests: task.usage.requests,
                  tools: analytics.taskPage(task.id)?.toolCount ?? 0, agents: task.agents, tokens: task.usage.tokens.total)
        }.sorted { $0.id < $1.id }
    }
    private func lost(_ run: Run, _ provider: AgentProvider) async -> [Range<Double>] {
        (await run.recorder.lostTimes(now: Self.date(clock.now))[provider] ?? []).map {
            Double($0.lowerBound - Self.zero.historyMS) / 1000..<Double($0.upperBound - Self.zero.historyMS) / 1000
        }
    }
}

extension HistoryReadBackTests {
    /// Two conversations: a turn before, one across both the end and the next
    /// start of Pacer, one while it is closed and one across its start.
    private func day(_ provider: AgentProvider) -> Script {
        let a = conversation(provider, 1), b = conversation(provider, 2)
        return [
            (10, a, .prompt("one")), (20, a, .call("a1")), (30, a, .result("a1")), (40, a, .reply("a2")), (41, a, .end),
            (100, a, .prompt("two")), (110, a, .call("b1")), (120, a, .result("b1")), (140, a, .call("b2")),
            (200, a, .result("b2")), (300, a, .call("b3")),
            (310, b, .prompt("three")), (320, b, .call("c1")), (400, b, .result("c1")), (410, b, .compact), (420, b, .reply("c2")), (421, b, .end),
            (600, a, .result("b3")), (700, a, .call("b4")), (900, b, .prompt("four")), (910, b, .call("d1")), (1000, b, .result("d1")),
            (1105, a, .result("b4")), (1110, a, .call("b5")), (1130, b, .reply("d2")), (1131, b, .end),
            (1180, a, .result("b5")), (1200, a, .reply("b6")), (1201, a, .end)]
    }
    private static let local: [AgentProvider] = [.claude, .codex, .deepseek]

    func testLiveImportAndReadBackAgreeOnUserWaitsAcrossMidnight() async throws {
        let midnight = Double(HistoryStore.day(Self.at(0)) + HistoryShard.span - Self.at(0)) / 1000
        for (provider, name) in [(AgentProvider.claude, "AskUserQuestion"), (.claude, "ExitPlanMode"),
                                 (.deepseek, "ask_user_question"), (.deepseek, "approval"), (.codex, "functions.request_user_input")] {
            startOver()
            let log = conversation(provider, 1)
            let opening: Event = name == "approval" ? .approval("ask", true) : .call("ask", name)
            let closing: Event = name == "approval" ? .approval("ask", false) : .result("ask")
            let script: Script = [(midnight - 15, log, .prompt("p")), (midnight - 10, log, opening),
                                  (midnight + 290, log, closing), (midnight + 295, log, .reply("final")), (midnight + 296, log, .end)]
            func times(_ recorder: HistoryRecorder) async throws -> [Int] {
                let rows = await segments(recorder)
                let turn = try XCTUnwrap(rows.first)
                let work = HistoryWork(turn, root: turn.session, project: nil, gaps: [])
                var waiting = 0
                for (mark, next) in zip(turn.marks, turn.marks.dropFirst()) where mark.state == .waitingForUser {
                    waiting += next.at - mark.at
                }
                return [work.running.reduce(0) { $0 + $1.count }, waiting]
            }
            let live = try await record(script, until: midnight + 320, provider)
            let expected = try await times(live.recorder)
            XCTAssertEqual(expected, [11_000, 300_000], name)
            let imported = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { Self.date(midnight + 320) })
            _ = try await imported.startImport(.init(homes: [provider: [log.home]], files: files))
            let actual = try await times(imported)
            XCTAssertEqual(actual, expected, name)
            storage = HistoryMemoryFiles()
            reach(0)
            let before = await open(provider)
            reach(10); await before.stop()
            reach(midnight + 320)
            let after = await open(provider)
            readBack(after)
            let recovered = try await times(after.recorder)
            XCTAssertEqual(recovered, expected, name)
        }
    }

    func testOverlappingSubagentQuestionsAndAnOpenWaitAtEOF() async throws {
        for provider in [AgentProvider.claude, .deepseek] {
            startOver()
            let root = conversation(provider, 1), child = conversation(provider, 2, under: root)
            let name = provider == .claude ? "AskUserQuestion" : "question"
            let script: Script = [(10, root, .prompt("root")), (15, root, .call("open", name)),
                                  (20, child, .prompt("child")), (25, child, .call("one", name)),
                                  (30, child, provider == .claude ? .call("two", "ExitPlanMode") : .approval("two", true)),
                                  (40, child, .result("one")), (750, child, provider == .claude ? .result("two") : .approval("two", false)),
                                  (755, child, .reply("answer")), (756, child, .end)]
            try await play(script)
            let imported = HistoryRecorder(storage: storage, clock: { Self.date(900) })
            _ = try await imported.startImport(.init(homes: [provider: [root.home]], files: files))
            let turns = await segments(imported)
            XCTAssertEqual(turns.count, 2)
            XCTAssertEqual(turns.first?.marks.map(\.state), [.running, .waitingForUser])
            XCTAssertEqual(turns.last?.parent, turns.first?.session)
            XCTAssertEqual(turns.last?.marks.map(\.state), [.running, .waitingForUser, .running, .completed])
            XCTAssertEqual(turns.last?.marks.map(\.at), [20, 25, 750, 756].map(Self.at))
            XCTAssertFalse(turns.contains(where: \.incomplete))
        }
    }

    func testDeepSeekProgramQuestionsCloseOnTheirAnswerOrTheProgramResult() async throws {
        startOver()
        let a = conversation(.deepseek, 1)
        let script: Script = [(10, a, .prompt("turn")), (12, a, .call("program", "run_code")),
                              (15, a, .nested("program", "q", true)), (16, a, .nested("other", "q", false)),
                              (20, a, .nested("program", "q", false)), (30, a, .nested("program", "r", true)),
                              (50, a, .result("program")), (60, a, .end)]
        let live = try await record(script, until: 80, .deepseek)
        let imported = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { Self.date(80) })
        _ = try await imported.startImport(.init(homes: [.deepseek: [a.home]], files: files))
        let expected = await segments(live.recorder).first?.marks
        let actual = await segments(imported).first?.marks
        XCTAssertEqual(expected?.map(\.at), [10, 15, 20, 30, 50, 60].map(Self.at))
        XCTAssertEqual(actual, expected)
    }

    func testTasksThatRanWhilePacerWasClosedLookAsIfItHadBeenOpen() async throws {
        for provider in Self.local {
            startOver()
            let whole = try await record(day(provider), until: 1300, provider)
            let live = try await shown(whole.recorder), expected = await facts(whole.recorder)
            XCTAssertEqual(live.map(\.requests).sorted(), [4, 8], "\(provider)")
            startOver()
            var run = try await record(day(provider), closed: 150..<1100, until: 1300, provider)
            var tasks = try await shown(run.recorder), known = await facts(run.recorder), without = await lost(run, provider)
            XCTAssertEqual(tasks, live, "\(provider)"); XCTAssertEqual(known, expected, "\(provider)")
            XCTAssertEqual(without, [], "\(provider)")
            XCTAssertFalse(known.contains { $0.incomplete || $0.requests.values.contains(where: \.partial) })
            // The logs also say when a reply was asked for, and Pacer knows where Claude compacts.
            let requests = await segments(run.recorder).flatMap(\.requests.values).filter(\.imported)
            XCTAssertEqual(requests.count, provider == .deepseek ? 0 : 5, "\(provider)")
            XCTAssertTrue(requests.allSatisfy { $0.tokensPerSecond != nil && $0.capacity == 400_000 }, "\(provider)")

            // Nothing happened during the next pause, so no log is read again.
            reach(2000); await run.stop(); reach(3000)
            run = await open(provider)
            files.reads = []
            readBack(run)
            XCTAssertEqual(files.reads, [], "\(provider)")
            tasks = try await shown(run.recorder); known = await facts(run.recorder); without = await lost(run, provider)
            XCTAssertEqual(tasks, live, "\(provider)"); XCTAssertEqual(known, expected, "\(provider)")
            XCTAssertEqual(without, [], "\(provider)")
        }
    }
}

extension HistoryReadBackTests {
    /// A crash of the Mac ends the tasks, too. Their logs only stop.
    func testATaskThatDiedWhilePacerWasClosedStaysUnconfirmed() async throws {
        for provider in Self.local {
            startOver(); reach(0)
            let a = conversation(provider, 1), b = conversation(provider, 2)
            let first = await open(provider)
            try await play([(10, a, .prompt("one")), (20, a, .call("a1")), (30, a, .result("a1"))], beside: first)
            reach(35); await first.stop()
            try await play([(40, a, .call("a2")), (50, a, .result("a2")), (60, b, .prompt("two")), (70, b, .call("b1"))])
            reach(9000)
            logs.closed = [a.thread, b.thread]
            let run = await open(provider)
            readBack(run)
            let tasks = try await shown(run.recorder)
            XCTAssertEqual(tasks.map(\.result), [.unconfirmed, .unconfirmed], "\(provider)")
            XCTAssertEqual(tasks.map(\.running).sorted(), [10, 40], "\(provider)")
            XCTAssertEqual(tasks.map(\.requests).sorted(), [1, 2], "\(provider)")
        }
    }

    /// The Mac slept, or was off, through the night and the task went on.
    func testAQuietPauseIsNoRunningTimeAndLeavesTheTaskWhole() async throws {
        for (provider, pause) in Self.local.flatMap({ [($0, HistoryPause.sleep), ($0, .quit)] }) {
            startOver(); reach(0)
            let a = conversation(provider, 1)
            var run = await open(provider)
            try await play([(100, a, .prompt("one")), (110, a, .call("a1")), (120, a, .result("a1"))], beside: run)
            reach(150); await run.stop(pause); reach(30_000)
            if pause == .sleep { await run.follow(provider) } else { run = await open(provider) }
            let pending = await lost(run, provider)
            XCTAssertEqual(pending, pause == .sleep ? [] : [150..<30_000])
            readBack(run)
            try await play([(30_010, a, .call("a2")), (30_020, a, .result("a2")), (30_030, a, .reply("a3")), (30_031, a, .end)], beside: run)
            let tasks = try await shown(run.recorder), without = await lost(run, provider), rows = await segments(run.recorder)
            XCTAssertEqual(tasks.map(\.result), [.completed], "\(provider) \(pause)")
            XCTAssertEqual(tasks.map(\.running), [50 + 21], "\(provider) \(pause)")
            XCTAssertEqual(tasks.map(\.requests), [3]); XCTAssertEqual(without, [])
            XCTAssertFalse(rows.contains(where: \.incomplete), "\(provider) \(pause)")
        }
    }

    func testPausesAddUpUntilTheyAreRead() async throws {
        for provider in Self.local {
            startOver()
            let whole = try await record(day(provider), until: 1300, provider), expected = await facts(whole.recorder)
            let live = try await shown(whole.recorder)
            startOver(); reach(0)
            let script = day(provider)
            var run = await open(provider)
            func play(_ times: Range<Double>, beside run: Run? = nil) async throws {
                try await self.play(script.filter { times.contains($0.at) }, beside: run)
            }
            try await play(0..<150, beside: run)
            reach(150); await run.stop()
            try await play(150..<500)
            // Pacer quits again before it has read what it missed.
            reach(500); run = await open(provider)
            try await play(500..<650, beside: run)
            reach(650); await run.stop()
            try await play(650..<1100)
            reach(1100); run = await open(provider)
            let pending = await lost(run, provider)
            XCTAssertEqual(pending, [150..<500, 650..<1100], "\(provider)")
            readBack(run)
            try await play(1100..<1300, beside: run)
            reach(1300)
            let tasks = try await shown(run.recorder), known = await facts(run.recorder), without = await lost(run, provider)
            XCTAssertEqual(tasks, live, "\(provider)"); XCTAssertEqual(known, expected, "\(provider)")
            XCTAssertEqual(without, [])
        }
    }

    /// Reading must not be able to keep Pacer from running.
    func testAReadThatEndsPacerThreeTimesIsGivenUp() async throws {
        startOver(); reach(0)
        let a = conversation(.codex, 1)
        var run = await open(.codex)
        try await play([(100, a, .prompt("one")), (110, a, .call("a1")), (120, a, .result("a1"))], beside: run)
        reach(150); await run.stop()
        try await play([(200, a, .call("a2")), (300, a, .result("a2"))])
        for attempt in 0..<3 {
            reach(400 + Double(attempt) * 10)
            run = await open(.codex)
            // Pacer ends here. What is on the disk at this moment is what remains.
            var saved: [String: Data]?
            files.onRead = { [storage] _ in saved = saved ?? storage.files }
            readBack(run)
            files.onRead = nil
            storage = HistoryMemoryFiles(); storage.files = try XCTUnwrap(saved, "attempt \(attempt)")
        }
        reach(500); run = await open(.codex)
        files.reads = []
        readBack(run)
        XCTAssertEqual(files.reads, [])
        try await play([(510, a, .reply("a3")), (511, a, .end)], beside: run)
        let without = await lost(run, .codex), rows = await segments(run.recorder)
        XCTAssertEqual(without, [150..<500]); XCTAssertTrue(rows.allSatisfy(\.incomplete))
        XCTAssertEqual(rows.flatMap(\.requests.values).count, 2)
        // The next pause is read again.
        reach(600); await run.stop()
        let b = conversation(.codex, 2)
        try await play([(610, b, .prompt("two")), (620, b, .reply("b1")), (621, b, .end)])
        reach(700); run = await open(.codex); readBack(run)
        let tasks = try await shown(run.recorder), after = await lost(run, .codex)
        XCTAssertEqual(tasks.map(\.requests).sorted(), [1, 2]); XCTAssertEqual(after, [150..<500])
    }

    func testAModuleThatWasOffAndAnotherHomeAreNotReadLater() async throws {
        startOver(); reach(0)
        let a = conversation(.codex, 1), b = conversation(.codex, 2)
        var run = await open(.codex)
        reach(100); await run.stop(.off)
        try await play([(110, a, .prompt("one")), (120, a, .reply("a1")), (121, a, .end)])
        reach(200); await run.follow(.codex)
        files.reads = []; readBack(run)
        XCTAssertEqual(files.reads, [])
        // Pacer quits, and starts with another folder.
        reach(300); await run.stop(); reach(400)
        run = Run(storage, root: root, clock: clock, files: files, logs: logs)
        await run.follow(.codex, home: root.appendingPathComponent("elsewhere"))
        readBack(run)
        reach(500); await run.stop()
        try await play([(510, b, .prompt("two")), (520, b, .reply("b1")), (521, b, .end)])
        reach(600); run = await open(.codex); readBack(run)
        XCTAssertEqual(files.reads, [])
        let without = await lost(run, .codex), rows = await segments(run.recorder)
        XCTAssertEqual(without, [100..<200, 300..<400, 500..<600]); XCTAssertEqual(rows, [])
    }

    func testClearingAndQuittingStopARead() async throws {
        startOver(); reach(0)
        let a = conversation(.codex, 1), b = conversation(.codex, 2)
        var run = await open(.codex)
        reach(100); await run.stop()
        try await play([(110, a, .prompt("one")), (120, a, .reply("a1")), (121, a, .end), (130, b, .prompt("two")), (140, b, .reply("b1")), (141, b, .end)])
        reach(200); run = await open(.codex)
        files.onRead = { [run] _ in run.recorder.invalidate(.codex, .quit) }
        readBack(run)
        files.onRead = nil
        await run.stop()
        let quit = await segments(run.recorder)
        XCTAssertEqual(quit, [])
        reach(300); run = await open(.codex)
        let pending = await lost(run, .codex)
        XCTAssertEqual(pending, [100..<300])
        // Clear is an action of its own on the recorder's queue.
        let cleared = DispatchSemaphore(value: 0)
        files.onRead = { [run, files] _ in
            files.onRead = nil
            Task { try? await run.recorder.clear(); cleared.signal() }
            cleared.wait()
        }
        readBack(run); readBack(run)
        let rows = await segments(run.recorder), without = await lost(run, .codex)
        XCTAssertEqual(rows, []); XCTAssertEqual(without, [])
    }
}

extension HistoryReadBackTests {
    /// Subagents and Codex's own threads belong to the task that started them.
    func testSubagentsJoinTheirTask() async throws {
        for provider in [AgentProvider.claude, .codex] {
            func script() -> Script {
                let a = conversation(provider, 1), one = conversation(provider, 2, under: a), two = conversation(provider, 3, under: a)
                return [
                    (100, a, .prompt("p")), (110, a, .call("a1")), (111, one, .prompt("p")), (120, one, .call("b1")), (130, one, .result("b1")),
                    (200, one, .call("b2")), (300, one, .result("b2")), (310, one, .reply("b3")), (311, one, .end), (320, a, .result("a1")),
                    (330, a, .call("a2")), (331, two, .prompt("p")), (340, two, .call("c1")), (350, two, .result("c1")), (900, two, .call("c2")),
                    (1110, two, .result("c2")), (1115, two, .call("c3")), (1130, two, .result("c3")), (1160, two, .reply("c4")), (1161, two, .end),
                    (1170, a, .result("a2")), (1180, a, .reply("a3")), (1181, a, .end)]
            }
            startOver()
            let whole = try await record(script(), until: 1300, provider), live = try await shown(whole.recorder), expected = await facts(whole.recorder)
            XCTAssertEqual(live.map(\.agents), [2], "\(provider)"); XCTAssertEqual(live.map(\.requests), [10], "\(provider)")
            startOver()
            let run = try await record(script(), closed: 150..<1100, until: 1300, provider)
            let tasks = try await shown(run.recorder), known = await facts(run.recorder)
            XCTAssertEqual(tasks, live, "\(provider)")
            XCTAssertEqual(known.map(\.id), expected.map(\.id)); XCTAssertEqual(known.map(\.parent), expected.map(\.parent))
            XCTAssertEqual(known.map(\.requests), expected.map(\.requests)); XCTAssertEqual(known.map(\.tools), expected.map(\.tools))
            XCTAssertFalse(known.contains(where: \.incomplete), "\(provider)")
        }
    }

    /// A background task's report wakes Claude, which goes on with the request
    /// in a turn of its own.
    func testWorkAfterABackgroundReportIsATurnOfItsOwn() async throws {
        func script() -> Script {
            let a = conversation(.claude, 1)
            a.hooks = true
            return [(10, a, .prompt("one")), (20, a, .call("a1")), (21, a, .result("a1")), (30, a, .reply("a2")), (31, a, .wait),
                    (100, a, .wake("two")), (110, a, .call("b1")), (200, a, .result("b1")), (210, a, .reply("b2")), (211, a, .wait),
                    (400, a, .wake("three")), (410, a, .call("c1")), (500, a, .result("c1")), (510, a, .reply("c2")), (511, a, .end)]
        }
        startOver()
        let whole = try await record(script(), until: 1300, .claude), live = try await shown(whole.recorder), expected = await segments(whole.recorder)
        XCTAssertEqual(expected.map(\.continuation), [false, true, true])
        XCTAssertEqual(live.map(\.running), [21 + 111 + 111]); XCTAssertEqual(live.map(\.result), [.completed])
        // The reports come while Pacer is closed, before and after it, and in the middle of what they lead to.
        for closed in [40..<300.0, 40..<450, 150..<450, 230..<390, 25..<600] {
            startOver()
            let run = try await record(script(), closed: closed, until: 1300, .claude)
            let tasks = try await shown(run.recorder), known = await segments(run.recorder)
            XCTAssertEqual(tasks, live, "\(closed)")
            XCTAssertEqual(known.map(\.id), expected.map(\.id)); XCTAssertEqual(known.map(\.continuation), expected.map(\.continuation))
            XCTAssertEqual(known.map(\.tools), expected.map(\.tools)); XCTAssertEqual(known.map { $0.requests.keys.sorted() }, expected.map { $0.requests.keys.sorted() })
            XCTAssertFalse(known.contains(where: \.incomplete), "\(closed)")
        }
    }

    /// A reader enters a long log near its end. What it skips there was before
    /// it, so it leaves no gap in the turn that runs, whose prompt can be out
    /// of its reach also in the hooks' file, which is replaced when it is long.
    func testAReaderThatBeginsInALongLogMissesNothingOfTheTurn() async throws {
        for (provider, hooks, replaced) in [(.claude, false, false), (.claude, true, false), (.claude, true, true), (.codex, false, false)] as [(AgentProvider, Bool, Bool)] {
            func script() -> Script {
                let a = conversation(provider, 1)
                a.hooks = hooks; a.output = ClaudeActivityReader.initialReadBudget
                return [(10, a, .prompt("one")), (20, a, .call("a1")), (60, a, .result("a1")), (61, a, .call("a2")), (290, a, .result("a2")),
                        (291, a, .call("a3")), (500, a, .result("a3")), (510, a, .reply("a4")), (511, a, .end)]
            }
            startOver()
            let whole = try await record(script(), until: 1300, provider), live = try await shown(whole.recorder)
            XCTAssertEqual(live.map(\.running), [501]); XCTAssertEqual(live.map(\.result), [.completed]); XCTAssertEqual(live.map(\.requests), [4])
            for closed in [100..<101.0, 100..<300, 295..<400] {
                startOver()
                let hooksFile = root.appendingPathComponent("claude/pacer/events.jsonl")
                let run = try await record(script(), closed: closed, until: 1300, provider) {
                    if replaced { try FileManager.default.removeItem(at: hooksFile) }
                }
                let tasks = try await shown(run.recorder), known = await segments(run.recorder), days = await days(run.recorder)
                let state = "\(provider) \(hooks) \(replaced) \(closed)"
                XCTAssertEqual(tasks, live, state)
                XCTAssertFalse(known.contains(where: \.incomplete), state)
                XCTAssertFalse(days.contains { !($0.skips[provider] ?? []).isEmpty }, state)
            }
        }
    }

    func testAPositionThatAnotherVersionWroteCostsNoMoreThanItself() async throws {
        startOver(); reach(0)
        let a = conversation(.claude, 1)
        var run = await open(.claude)
        try await play([(10, a, .prompt("one")), (20, a, .reply("a1")), (21, a, .end)], beside: run)
        reach(30); await run.stop()
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: storage.files["manifest.json"]!) as? [String: Any])
        var resume = try XCTUnwrap(manifest["resume"] as? [String: Any])
        XCTAssertNotNil((resume["local"] as? [String: Any])?["claude"])
        resume["local"] = ["claude": ["home": "x", "through": 5]]
        manifest["resume"] = resume
        storage.files["manifest.json"] = try JSONSerialization.data(withJSONObject: manifest)
        try await play([(40, a, .prompt("two")), (50, a, .reply("a2")), (51, a, .end)])
        reach(100); run = await open(.claude)
        reach(120); readBack(run)
        let status = await run.recorder.status(), known = await segments(run.recorder)
        XCTAssertEqual(status.damaged, 0); XCTAssertEqual(known.map(\.requests.count), [1])
    }

    /// Whose thread a rollout is decides whether it counts, as in the import.
    /// The rollouts of its ancestors need not have changed since.
    func testCodexThreadsCountByTheirAncestors() async throws {
        startOver()
        let work = #""cwd":"/SENTINEL/sample""#
        let ordinary = conversation(.codex, 1), delegated = conversation(.codex, 2, meta: #""originator":"Codex Pacer","# + work)
        let ignored = conversation(.codex, 3, meta: #""originator":"Codex Pacer","cwd":"/tmp/zotero-chat/translate""#)
        for (n, parent) in [ordinary, delegated, ignored].enumerated() {
            let at = -9000 + Double(n) * 100
            try await play([(at, parent, .prompt("p")), (at + 10, parent, .reply("x")), (at + 11, parent, .end)])
        }
        // Codex has compressed one of them.
        let packed = ordinary.url.appendingPathExtension("zst")
        try zstdFrame(Data(contentsOf: ordinary.url)).write(to: packed)
        try FileManager.default.removeItem(at: ordinary.url)
        try FileManager.default.setAttributes([.modificationDate: Self.date(-8990)], ofItemAtPath: packed.path)
        reach(0)
        var run = await open(.codex)
        reach(100); await run.stop()
        let guardian = conversation(.codex, 8, under: ordinary, meta: #""thread_source":"guardian_review","# + work)
        guardian.model = "codex-auto-review"
        let children = [conversation(.codex, 4, under: ordinary), conversation(.codex, 5, under: delegated), conversation(.codex, 6, under: ignored),
                        conversation(.codex, 7, meta: #""source":{"subagent":"review"},"# + work), guardian]
        for (n, child) in children.enumerated() {
            let at = 110 + Double(n) * 10
            try await play([(at, child, .prompt("q")), (at + 1, child, .call("y")), (at + 2, child, .result("y")), (at + 3, child, .reply("z")), (at + 4, child, .end)])
        }
        reach(200); run = await open(.codex); readBack(run)
        let rows = await segments(run.recorder), key = await run.recorder.lookupKey()
        let session = try XCTUnwrap(key).session(.codex, home: root.appendingPathComponent("codex", isDirectory: true))
        XCTAssertEqual(rows.map(\.session), [4, 5, 8].map { session(Self.thread($0)) })
        XCTAssertEqual(rows.map(\.parent), [1, 2, 1].map { session(Self.thread($0)) })
        XCTAssertEqual(rows.map(\.origin), [.direct, .delegated, .direct]); XCTAssertEqual(rows.map(\.accountingOnly), [false, false, true])
        XCTAssertEqual(rows.map(\.requests.count), [2, 2, 2]); XCTAssertEqual(rows.map(\.tools.count), [1, 1, 0])
    }

    /// The readers name some turns after the moment they met them. What the
    /// logs say of such a turn is known already.
    func testWhatWasRecordedUnderAnotherNameCountsOnce() async throws {
        startOver(); reach(0)
        let a = conversation(.claude, 1), child = conversation(.claude, 2, under: a)
        var run = await open(.claude)
        let source = try XCTUnwrap(run.sources[.claude])
        func row(_ at: Double, _ fact: HistoryObservation.Fact) -> HistoryObservation {
            .init(thread: child.thread, turn: "p.run105000", parent: a.thread, project: "sample", model: "claude-opus-5-5",
                  started: Self.at(105), continuation: false, at: Self.at(at), fact: fact)
        }
        func reply(_ at: Double, _ id: String) -> HistoryObservation {
            row(at, .request(.init(id: id, at: Self.at(at), model: "claude-opus-5-5", tokens: .init(input: 10, read: 200, write: 0, output: id.utf8.count + 50))))
        }
        source.submit(.init(rows: [row(105, .state(.running)), reply(110, "c1"), row(110, .tool(.init(id: "c1", name: "Read", start: Self.at(110)))),
                                   row(120, .tool(.init(id: "c1", end: Self.at(120)))), reply(130, "c2")]))
        try await play([(105, child, .prompt("p")), (110, child, .call("c1")), (120, child, .result("c1")), (130, child, .call("c2"))])
        reach(150); await run.stop()
        try await play([(160, child, .result("c2")), (170, child, .reply("c3"))])
        reach(1000); run = await open(.claude); readBack(run)
        let rows = await segments(run.recorder)
        XCTAssertEqual(rows.flatMap(\.requests.values).map(\.at).sorted(), [110, 130, 170].map(Self.at))
        XCTAssertEqual(rows.flatMap(\.tools.values).filter { $0.name == "Read" }.map(\.start), [Self.at(110)])
        XCTAssertEqual(Set(rows.map(\.session)).count, 1)
    }

    func testGrowingLogsCloseThePauseAndLeaveNewRepliesToTheLiveReader() async throws {
        for provider in [AgentProvider.claude, .deepseek] {
            startOver(); reach(0)
            let log = conversation(provider, 1)
            var run = await open(provider)
            reach(20); await run.stop()
            try await play([(30, log, .prompt("one")), (40, log, .call("first")), (50, log, .result("first"))])
            reach(100); run = await open(provider)
            try await play([(105, log, .call("second")), (110, log, .result("second"))], beside: run)
            reach(120)
            let size = try XCTUnwrap(files.metadata(log.url)).size
            files.reads = []; files.limits = []
            files.onRead = { [files] _ in
                if files.reads.count == 1 {
                    try log.write(.reply("last"), at: 115)
                    try log.write(.end, at: 116)
                }
                if provider == .deepseek, files.reads.count < 3 { throw CocoaError(.fileReadUnknown) }
            }
            readBack(run)
            files.onRead = nil
            let attempts = provider == .deepseek ? 3 : 1
            XCTAssertEqual(files.reads, Array(repeating: 0, count: attempts))
            XCTAssertEqual(files.limits, Array(repeating: Int(size), count: attempts))
            let recovered = await days(run.recorder), missing = await lost(run, provider)
            XCTAssertEqual(missing, [], "\(provider)")
            XCTAssertEqual(HistoryDay.filled(recovered)[provider], [Self.at(20), Self.at(100)])
            let prior = HistoryDay.joinedSegments(recovered).flatMap(\.requests.values).map(\.at)
            XCTAssertTrue(prior.contains(Self.at(40)))
            XCTAssertFalse(prior.contains(Self.at(115)))
            await run.read()
            let rows = await segments(run.recorder)
            XCTAssertEqual(rows.flatMap(\.requests.values).map(\.at).sorted(), [40, 105, 115].map(Self.at), "\(provider)")
        }
    }

    private func quota(_ at: Double, _ used: Double) -> QuotaSnapshot {
        let window = QuotaWindow(id: "seven_day", usedPercent: used, durationMinutes: 10080, resetsAt: Self.date(400_000))
        return .init(buckets: [.init(id: "claude", name: "Claude", plan: nil, windows: [window], credits: nil)],
                     capturedAt: Self.date(at), accountScope: "account", resetCredits: nil)
    }
    /// What a service used is only known once the usage of the pause is, too.
    func testReadErrorsLeaveThePauseAndQuotaOpenUntilTheNextSuccessfulRead() async throws {
        startOver(); reach(0)
        var run = await open(.claude)
        reach(10); run.sources[.claude]?.quota(quota(10, 10))
        reach(20); await run.stop()
        let a = conversation(.claude, 1), b = conversation(.claude, 2)
        try await play([(30, a, .prompt("one")), (40, a, .reply("a1")), (41, a, .end),
                        (50, b, .prompt("two")), (60, b, .reply("b1")), (61, b, .end)])
        reach(100); run = await open(.claude)
        run.sources[.claude]?.quota(quota(100, 12))
        for attempt in 1...2 {
            files.reads = []
            files.onRead = { [files] _ in if files.reads.count == attempt { throw CocoaError(.fileReadNoPermission) } }
            readBack(run)
            files.onRead = nil
            XCTAssertEqual(files.reads, [0, 0])
            let paused = await days(run.recorder)
            XCTAssertEqual(HistoryDay.joinedSegments(paused).flatMap(\.requests.values).count, attempt)
            XCTAssertEqual(storage.files.keys.filter { $0.hasPrefix("import.") }.count, 1)
            XCTAssertEqual(paused.flatMap(\.quota).map(\.gap), Array(repeating: true, count: attempt + 1))
            XCTAssertTrue(HistoryDay.filled(paused).isEmpty)
            await run.stop()
            reach(100 + Double(attempt) * 10); run = await open(.claude)
            run.sources[.claude]?.quota(quota(clock.now, 12))
        }
        readBack(run)
        let restored = await days(run.recorder)
        XCTAssertEqual(restored.flatMap(\.quota).map(\.gap), [true, false, false, false])
        XCTAssertEqual(HistoryDay.joinedSegments(restored).flatMap(\.requests.values).count, 2)
        let missing = await lost(run, .claude)
        XCTAssertEqual(missing, [])
        files.reads = []
        readBack(run)
        XCTAssertEqual(files.reads, [])
    }

    func testPermanentlyUnreadableFileOrDirectoryHasABoundedNumberOfReads() async throws {
        for directory in [false, true] {
            startOver(); reach(0)
            var run = await open(.claude)
            reach(10); run.sources[.claude]?.quota(quota(10, 10))
            reach(20); await run.stop()
            let a = conversation(.claude, 1), b = conversation(.claude, 2)
            try await play([(30, a, .prompt("one")), (40, a, .reply("a1")), (41, a, .end),
                            (50, b, .prompt("two")), (60, b, .reply("b1")), (61, b, .end)])
            var scans = 0
            for attempt in 0...HistoryUnread.attempts {
                reach(100 + Double(attempt) * 10); run = await open(.claude)
                run.sources[.claude]?.quota(quota(clock.now, 12))
                files.reads = []
                files.onList = { url in
                    guard url.lastPathComponent == "sample" else { return }
                    scans += 1
                    if directory { throw CocoaError(.fileReadNoPermission) }
                }
                files.onRead = { [files] _ in if files.reads.count == 2 { throw CocoaError(.fileReadNoPermission) } }
                readBack(run)
                if attempt + 1 == HistoryUnread.attempts { readBack(run) }
                files.onList = nil; files.onRead = nil
                XCTAssertEqual(files.reads, directory || attempt == HistoryUnread.attempts ? [] : [0, 0])
                let paused = await days(run.recorder)
                XCTAssertEqual(paused.flatMap(\.quota).map(\.gap), Array(repeating: true, count: attempt + 2))
                XCTAssertTrue(HistoryDay.filled(paused).isEmpty)
                XCTAssertEqual(HistoryDay.joinedSegments(paused).flatMap(\.requests.values).count, directory ? 0 : 1)
                if attempt < HistoryUnread.attempts { await run.stop() }
            }
            XCTAssertEqual(scans, HistoryUnread.attempts)
            await run.recorder.flush()
            let position = try XCTUnwrap(run.recorder.queue.sync { run.recorder.store.resume.local[AgentProvider.claude.rawValue] })
            XCTAssertTrue(position.pauses.isEmpty)
            XCTAssertEqual(position.tries, 0)
            XCTAssertEqual(position.lost, [Self.at(20)..<Self.at(clock.now)])
        }
    }

    func testTheMeterCountsAcrossAPauseThatWasRead() async throws {
        func gaps(_ run: Run) async -> [Bool] { await days(run.recorder).flatMap(\.quota).map(\.gap) }
        for (off, waiting) in [(false, false), (false, true), (true, false)] {
            startOver(); reach(0)
            var run = await open(.claude)
            let host = RemoteActivityTarget(id: "remote-ssh-discovered:a", name: "a", alias: "a", home: "~/.claude")
            if waiting {
                let connection = RemoteHistoryFactory(recorder: run.recorder, providers: [.claude]).connect(host, id: UUID())
                _ = try await connection.ticket(.claude)
                reach(10); connection.close()
            }
            reach(20); run.sources[.claude]?.quota(quota(20, 10))
            reach(100); await run.stop(off ? .off : .quit)
            let a = conversation(.claude, 1)
            try await play([(110, a, .prompt("one")), (120, a, .reply("a1")), (121, a, .end)])
            reach(200); run = await open(.claude)
            run.sources[.claude]?.quota(quota(200, 12))
            let before = await gaps(run)
            XCTAssertEqual(before, [true, true])
            readBack(run)
            var after = await gaps(run)
            XCTAssertEqual(after, [true, off || waiting], "off \(off), waiting \(waiting)")
            guard waiting else { continue }
            // The host is back and has told what it did.
            reach(210)
            let ticket = try await RemoteHistoryFactory(recorder: run.recorder, providers: [.claude]).connect(host, id: UUID()).ticket(.claude)
            ticket.recover(.init()); ticket.recovered(complete: true)
            after = await gaps(run)
            XCTAssertEqual(after, [true, false])
        }
        // The first reading after the read goes on from the last one before the pause.
        startOver(); reach(0)
        var run = await open(.claude)
        reach(20); run.sources[.claude]?.quota(quota(20, 10))
        reach(100); await run.stop()
        reach(200); run = await open(.claude); readBack(run)
        reach(210); run.sources[.claude]?.quota(quota(210, 12))
        let readings = await gaps(run)
        XCTAssertEqual(readings, [true, false])
    }

    func testTheImportKeepsToTheTimeBeforeTheFirstStart() async throws {
        for provider in Self.local {
            startOver()
            let old = conversation(provider, 9)
            try await play([(-5000, old, .prompt("zero")), (-4990, old, .call("o1")), (-4980, old, .result("o1")), (-4970, old, .reply("o2")), (-4969, old, .end)])
            let run = try await record(day(provider), closed: 150..<1100, until: 1300, provider), read = await facts(run.recorder)
            let home = root.appendingPathComponent(provider.rawValue, isDirectory: true)
            for _ in 0..<2 {
                _ = try await run.recorder.startImport(.init(homes: [provider: [home]], files: files))
                let rows = await facts(run.recorder)
                XCTAssertEqual(Array(rows.dropFirst()), read, "\(provider)")
                XCTAssertEqual(rows.first?.requests.values.map(\.at).sorted(), [-4990, -4970].map(Self.at), "\(provider)")
            }
        }
    }

    /// One conversation can grow over a gigabyte.
    func testALongConversationIsReadFromNearItsEnd() async throws {
        startOver()
        let a = conversation(.claude, 1)
        try await play([(-90_000, a, .prompt("zero")), (-89_000, a, .reply("o1")), (-88_999, a, .end)])
        let filler = Data((#"{"type":"user","timestamp":"\#(ISO8601DateFormatter().string(from: Self.date(-80_000)))","text":""# + String(repeating: "x", count: 1 << 16) + "\"}\n").utf8)
        let file = try FileHandle(forWritingTo: a.url)
        try file.seekToEnd()
        for _ in 0..<272 { try file.write(contentsOf: filler) }
        try file.close()
        reach(0)
        var run = await open(.claude)
        try await play([(10, a, .prompt("one")), (20, a, .call("a1"))], beside: run)
        reach(30); await run.stop()
        try await play([(40, a, .result("a1")), (50, a, .reply("a2")), (51, a, .end)])
        reach(1000); run = await open(.claude)
        files.reads = []
        readBack(run)
        XCTAssertGreaterThan(try XCTUnwrap(files.reads.min()), 0)
        let tasks = try await shown(run.recorder)
        XCTAssertEqual(tasks.map(\.requests), [2]); XCTAssertEqual(tasks.map(\.running), [41]); XCTAssertEqual(tasks.map(\.result), [.completed])
    }
}
