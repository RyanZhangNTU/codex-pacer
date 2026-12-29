import XCTest
@testable import PacerCore

/// Fixture clocks can precede the wall clock of the temporary directory.
final class HistoryImportTestFiles: PlatformFileSystem, @unchecked Sendable {
    var created: (URL, Date) -> Date? = { _, modified in modified.addingTimeInterval(-86400) }
    var reads: [UInt64] = []
    var limits: [Int] = []
    var onRead: ((UInt64) throws -> Void)?
    let fs = TestFileSystem()
    var onList: ((URL) throws -> Void)?
    func entries(in directory: URL) throws -> [URL] {
        try onList?(directory)
        return try fs.entries(in: directory)
    }
    func resolvedDirectory(_ url: URL) -> URL { fs.resolvedDirectory(url) }
    func metadata(_ url: URL, followingSymbolicLinks: Bool) -> PlatformFileMetadata? {
        guard let info = fs.metadata(url) else { return nil }
        return .init(identity: info.identity, size: info.size, modified: info.modified, created: created(url, info.modified),
                     isRegularFile: info.isRegularFile, isDirectory: info.isDirectory)
    }
    func replace(_ url: URL, with data: Data) -> Bool { XCTFail("source write"); return false }
    func read(_ url: URL, offset: UInt64, maximumBytes: Int) throws -> Data {
        reads.append(offset); limits.append(maximumBytes); try onRead?(offset)
        return try fs.read(url, offset: offset, maximumBytes: maximumBytes)
    }
}

extension HistoryImportTestFiles: HistoryOriginalFiles {
    func original(_ file: URL, under home: URL, identity: String, offset: UInt64, limit: Int) throws -> Data {
        try read(file, offset: offset, maximumBytes: limit)
    }
}

final class HistoryImportTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_523_200)
    private let thread = "019a0000-0000-7000-8000-000000000099"
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent("SENTINEL-" + UUID().uuidString)
    private let files = HistoryImportTestFiles()
    private let storage = HistoryMemoryFiles()
    private var interval: DateInterval { .init(start: now.addingTimeInterval(-86400 * 40), end: now.addingTimeInterval(100)) }
    private var sources: HistoryImportSources { .init(homes: [.claude: [home], .codex: [home]], files: files) }
    private func recorder() -> HistoryRecorder { .init(storage: storage, clock: { [now] in now }) }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }
    @discardableResult
    private func write(_ file: String, _ lines: [String]) throws -> Int {
        let url = home.appendingPathComponent(file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        return data.count
    }
    private func stamp(_ seconds: Int) -> String {
        ISO8601DateFormatter().string(from: now.addingTimeInterval(Double(seconds)))
    }
    private func claude(_ at: Int, _ type: String, _ fields: String = "", child: Bool = false) -> String {
        let agent = child ? #","agentId":"child","isSidechain":true"# : ""
        return #"{"type":"\#(type)","sessionId":"\#(thread)","timestamp":"\#(stamp(at))","cwd":"/SENTINEL/private-project"\#(agent),\#(fields)}"#
    }
    private func prompt(_ at: Int, id: String = "turn", child: Bool = false) -> String {
        claude(at, "user", #""promptId":"\#(id)","message":{"role":"user","content":"SENTINEL"}"#, child: child)
    }
    private func reply(_ at: Int, id: String, child: Bool = false) -> String {
        claude(at, "assistant", #""requestId":"\#(id)","message":{"id":"m","model":"claude-opus-5-5","content":[{"type":"tool_use","id":"c","name":"Read","input":{"cmd":"SENTINEL"}}],"usage":{"input_tokens":10,"cache_read_input_tokens":200,"cache_creation_input_tokens":30,"cache_creation":{"ephemeral_5m_input_tokens":20,"ephemeral_1h_input_tokens":10},"output_tokens":60}}"#, child: child)
    }
    func testImportWireValues() throws {
        var estimate = HistoryImportEstimate()
        estimate.files = 2; estimate.bytes = 9_000_000_000; estimate.providers = [.codex, .claude]
        let data = try JSONEncoder().encode(estimate)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["available"])
        let decoded = try JSONDecoder().decode(HistoryImportEstimate.self, from: data)
        XCTAssertTrue(decoded.available); XCTAssertEqual(decoded.providers, estimate.providers)
        for phase in [HistoryImportProgress.Phase.reading, .linking] {
            let progress = HistoryImportProgress(phase: phase, bytes: 5_000_000_000, total: decoded.bytes, files: 1, fileCount: decoded.files)
            let encoded = try JSONEncoder().encode(progress)
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertEqual(raw["phase"] as? String, phase.rawValue)
            let copy = try JSONDecoder().decode(HistoryImportProgress.self, from: encoded)
            XCTAssertEqual(copy.phase, phase); XCTAssertEqual(copy.bytes, progress.bytes)
            XCTAssertEqual(copy.total, progress.total); XCTAssertEqual(copy.fileCount, progress.fileCount)
        }
    }

    func testPostBoundaryFilesStayOutOfEstimatesAndCompletedImports() async throws {
        let recorder = recorder()
        _ = recorder.bind(.claude, home: home)
        _ = recorder.bind(.codex, home: home)
        let bytes = try write("projects/example/\(thread).jsonl", [prompt(-90), reply(-70, id: "original")])
        // Creation at the boundary excludes a file even if it has copied older lines.
        try write("projects/example/new.jsonl", [prompt(-80)])
        files.created = { [thread] url, date in
            url.lastPathComponent == thread + ".jsonl" ? date.addingTimeInterval(-91) : date
        }
        let estimate = try await recorder.estimateImport(sources)
        XCTAssertFalse(estimate.started)
        XCTAssertEqual(estimate.files, 1); XCTAssertEqual(estimate.bytes, Int64(bytes))
        XCTAssertTrue(files.reads.isEmpty)
        let result = try await recorder.startImport(sources)
        XCTAssertEqual(result.requests, 1); XCTAssertEqual(files.reads, [0])
        try write("sessions/2026/12/17/rollout-\(thread).jsonl", [#"{"timestamp":"\#(stamp(5))"}"#])
        try write("projects/example/newer.jsonl", [prompt(5)])
        files.created = { [thread] url, date in
            if url.lastPathComponent == thread + ".jsonl" { return date.addingTimeInterval(-91) }
            return date.addingTimeInterval(5)
        }
        let reopened = HistoryRecorder(storage: storage, clock: { [now] in now.addingTimeInterval(60) })
        let after = try await reopened.estimateImport(sources)
        XCTAssertTrue(after.started)
        XCTAssertEqual(after.completed?.requests, 1)
        XCTAssertEqual(after.bytes, 0); XCTAssertFalse(after.available)
        XCTAssertEqual(files.reads, [0])
    }

    func testMissingCreationTimeProbesOnlyFirstTimestampWithinBudget() async throws {
        let recorder = recorder()
        _ = recorder.bind(.claude, home: home)
        _ = recorder.bind(.codex, home: home)
        files.created = { _, _ in nil }
        let old = try write("projects/example/\(thread).jsonl", [prompt(-15), reply(-5, id: "earlier"), prompt(5)])
        try write("projects/example/new.jsonl", ["{}", "broken", prompt(0), prompt(-90)])
        try write("archived_sessions/rollout-\(thread).jsonl", ["{}", #"{"timestamp":"\#(stamp(1))"}"#])
        let unknown = try write("projects/example/long.jsonl", [String(repeating: "x", count: 70000), prompt(1)])
        let estimate = try await recorder.estimateImport(sources)
        XCTAssertEqual(estimate.files, 2); XCTAssertEqual(estimate.bytes, Int64(old + unknown))
        XCTAssertEqual(files.reads, [0, 0, 0, 0]); XCTAssertEqual(files.limits.max(), 64 << 10)
        let result = try await recorder.startImport(sources)
        XCTAssertEqual(result.requests, 1)
        let after = try await recorder.estimateImport(sources)
        XCTAssertNotNil(after.completed); XCTAssertEqual(after.bytes, 0)
    }

    func testResumedClaudeSessionExcludesCopiedBlocksAndCountsOriginalOnce() async throws {
        let original = [prompt(-90)] + (0..<5).map { reply(-80 + $0, id: "one-request") }
        try write("projects/example/\(thread).jsonl", original)
        try write("projects/example/resumed.jsonl", original)
        let recorder = recorder()
        let result = try await recorder.startImport(sources)
        XCTAssertEqual(result.tasks, 1); XCTAssertEqual(result.requests, 1)
        let days = await recorder.records(in: interval)
        let segments = HistoryDay.joinedSegments(days)
        XCTAssertEqual(segments.count, 1)
        let key = try XCTUnwrap(storage.files["key-v1.bin"])
        XCTAssertEqual(segments.first?.session, HistoryKey(secret: key).session(.claude, home: home, thread: thread))
        XCTAssertEqual(segments.first?.requests.count, 1)
        XCTAssertEqual(segments.first?.requests.values.first?.tokens.total, 300)
    }

    func testClaudeWindowsSurviveResumeAndPowerOnlyThroughput() async throws {
        let first = recorder()
        func block(_ at: Int, _ id: String, usage: Bool = true) -> String {
            let counts = usage ? #","usage":{"input_tokens":100,"output_tokens":60}"# : ""
            return claude(at, "assistant", #""requestId":"\#(id)","message":{"id":"m","model":"claude-opus-5-5","content":[{"type":"text","text":"SENTINEL"}]\#(counts)}"#)
        }
        func result(_ at: Int, _ id: String) -> String {
            claude(at, "user", #""message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(id)"}]}"#)
        }
        try write("projects/a/\(thread).jsonl", [
            prompt(-100), block(-97, "SENTINEL-first"), String(repeating: "x", count: 700000),
            reply(-94, id: "SENTINEL-first"), result(-85, "c"), result(-83, "z"),
            block(-78, "second"), block(-75, "second", usage: false)
        ])
        files.onRead = { if $0 > 0 { first.stopImport() } }
        let stopped = try await first.startImport(sources)
        XCTAssertTrue(stopped.stopped)
        XCTAssertFalse(storage.files.values.contains { $0.range(of: Data("SENTINEL".utf8)) != nil })
        files.onRead = nil
        let resumed = try await recorder().startImport(sources)
        XCTAssertEqual(resumed.requests, 2)
        let reader = recorder()
        let days = await reader.records(in: interval)
        let requests = HistoryDay.joinedSegments(days).flatMap { $0.requests.values }.sorted { $0.at < $1.at }
        XCTAssertEqual(requests.map(\.start), [now.historyMS - 100000, now.historyMS - 83000])
        XCTAssertEqual(requests.map(\.end), [now.historyMS - 94000, now.historyMS - 75000])
        XCTAssertTrue(requests.allSatisfy { $0.imported && $0.timing == .reported && $0.firstOutput == .unavailable && $0.ttft == nil })
        let anchor = now.addingTimeInterval(-60)
        let data = try await reader.analytics(.init(.day, anchor: anchor), now: now)
        let row = try XCTUnwrap(data.dayPage().tasks.first)
        let task = try XCTUnwrap(data.taskPage(row.id))
        XCTAssertEqual(task.lanes.filter { $0.kind == .model && $0.firstOutput == nil }.count, 2)
        XCTAssertEqual(task.split.model, 14000)
        XCTAssertEqual(task.split.tools, 9000)
        XCTAssertEqual(task.split.other, 2000)
        XCTAssertEqual(task.split.total, 25000)
        XCTAssertEqual(task.requests.map(\.rate), [10, 7.5])
        XCTAssertEqual(task.requests.map(\.durationMS), [6000, 8000])
        XCTAssertTrue(task.requests.allSatisfy { $0.ttftMS == nil })
        XCTAssertEqual(row.rate.median, 8.75)
        for period in [HistoryPeriod.week, .month] {
            let page = try await reader.analytics(.init(period, anchor: anchor), now: now).periodPage()
            XCTAssertEqual(page.speed.count, 1)
            // Imported replies count like live ones; only live ones carry TTFT.
            let speed = try XCTUnwrap(page.speed.first)
            XCTAssertEqual(speed.overall.median, 8.75); XCTAssertNil(speed.overall.ttftMS)
            XCTAssertEqual(speed.overall.samples, 2)
            XCTAssertEqual(speed.byDate.compactMap { $0?.median }, [8.75])
            XCTAssertEqual(speed.byHour.compactMap { $0?.median }, [8.75])
        }
    }

    func testInjectedClaudeInputsStartTheNextWindowWithoutStartingNewTurns() async throws {
        try write("projects/a/\(thread).jsonl", [
            prompt(-1100), reply(-1090, id: "first"),
            claude(-802, "user", #""origin":{"kind":"task-notification","producer":"session-task"},"message":{"role":"user","content":"SENTINEL"}"#),
            reply(-800, id: "notification"),
            claude(-505, "attachment", #""attachment":{"type":"hook_blocking_error","hookEvent":"Stop","toolUseID":"hook"}"#),
            reply(-500, id: "hook"),
            claude(-206, "attachment", #""attachment":{"type":"queued_command","commandMode":"prompt","prompt":"SENTINEL"}"#),
            reply(-200, id: "queued"),
            claude(-125, "user", #""isMeta":true,"message":{"role":"user","content":"SENTINEL"}"#),
            reply(-120, id: "meta"),
            claude(-76, "system", #""subtype":"hook_feedback""#),
            claude(-74, "assistant", #""requestId":"blocks","message":{"id":"m","content":[{"type":"thinking"}]}"#),
            claude(-72, "system", #""subtype":"status""#),
            reply(-70, id: "blocks"),
            claude(-60, "system", #""subtype":"status""#).replacingOccurrences(of: thread, with: "copied"),
            reply(-50, id: "last")
        ])
        let reader = recorder()
        _ = try await reader.startImport(sources)
        let days = await reader.records(in: interval)
        let segments = HistoryDay.joinedSegments(days)
        XCTAssertEqual(segments.count, 1)
        let rows = segments.flatMap { $0.requests.values }.sorted { $0.at < $1.at }
        XCTAssertEqual(rows.map(\.duration), [10000, 2000, 5000, 6000, 5000, 6000, 20000])
        XCTAssertTrue(rows.allSatisfy { $0.imported && $0.ttft == nil })
    }

    /// Whatever Claude goes to work on opens a turn: a typed prompt, a message
    /// of another conversation or a background task's report. A local command
    /// such as /model leaves the same record as a prompt, but nothing follows.
    func testClaudesTurnsBeginWithWhatItAnswers() async throws {
        var last = 0
        func link(_ line: String) -> String {
            last += 1
            return line.replacingOccurrences(of: #","sessionId""#, with: #","uuid":"u\#(last)","parentUuid":"u\#(last - 1)","sessionId""#)
        }
        func sent(_ at: Int, _ id: String, by sender: String) -> String {
            link(claude(at, "user", #""promptId":"\#(id)","origin":{"kind":"\#(sender)"},"message":{"role":"user","content":"SENTINEL"}"#))
        }
        func command(_ at: Int, _ id: String) -> [String] {
            ["command-name", "local-command-stdout"].map { link(claude(at, "user", #""promptId":"\#(id)","message":{"role":"user","content":"<\#($0)>SENTINEL"}"#)) }
        }
        func answered(_ at: Int, _ id: String) -> [String] {
            [link(reply(at, id: id)), link(claude(at + 1, "system", #""subtype":"stop_hook_summary","preventedContinuation":false,"hookErrors":[],"hookAdditionalContext":[]"#))]
        }
        let typed = [sent(-9000, "typed", by: "human")] + answered(-8990, "r1"), woken = [sent(-8000, "woken", by: "task-notification")] + answered(-7980, "r2")
        // A typed prompt can have the ID of the command before it.
        let later = command(-5000, "next") + [sent(-1000, "next", by: "human")] + answered(-960, "r4")
        try write("projects/a/\(thread).jsonl", typed + woken + [sent(-7000, "peer", by: "peer")] + answered(-6970, "r3") + later + command(-700, "idle"))
        // Of two that nobody answered yet, one can only be a prompt.
        let other = "019a0000-0000-7000-8000-000000000098"
        let waiting = (command(-300, "command") + [sent(-60, "asked", by: "human")]).map { $0.replacingOccurrences(of: thread, with: other) }
        try write("projects/a/\(other).jsonl", waiting)
        try write("projects/a/019a0000-0000-7000-8000-000000000097.jsonl", Array(waiting.prefix(2)).map { $0.replacingOccurrences(of: other, with: "019a0000-0000-7000-8000-000000000097") })
        let reader = recorder()
        _ = try await reader.startImport(sources)
        let days = await reader.records(in: interval), rows = HistoryDay.joinedSegments(days).sorted { $0.start < $1.start }
        XCTAssertEqual(rows.map { ($0.start - now.historyMS) / 1000 }, [-9000, -8000, -7000, -1000, -60])
        XCTAssertEqual(rows.map(\.continuation), [false, true, false, false, false])
        XCTAssertEqual(rows.map(\.requests.count), [1, 1, 1, 1, 0])
        XCTAssertEqual(rows.map { $0.marks.last?.state }, [.completed, .completed, .completed, .completed, .running])
        XCTAssertFalse(rows.contains(where: \.incomplete))
        XCTAssertEqual(rows.flatMap(\.requests.values).sorted { $0.at < $1.at }.map(\.duration), [10_000, 20_000, 30_000, 40_000])
        XCTAssertEqual(Set(rows.map(\.session)).count, 2)
    }

    /// Not every log says that a turn is over. Then its last words do, if they
    /// end it: a reply, a request that failed for good, or the call with which
    /// a subagent hands its work back.
    func testAClaudeTurnWithoutAStopEndsWithItsLastWords() async throws {
        func said(_ at: Int, _ stop: String, _ content: String, _ more: String = "", child: Bool = false) -> String {
            claude(at, "assistant", #""requestId":"r\#(-at)","message":{"id":"m\#(-at)","model":"claude-opus-5-5","stop_reason":"\#(stop)","content":[\#(content)],"usage":{"input_tokens":10,"output_tokens":60}}\#(more)"#, child: child)
        }
        func tool(_ name: String, _ id: String) -> String { #"{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":{}}"# }
        func result(_ at: Int, _ id: String, _ more: String = "") -> String {
            claude(at, "user", #""message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(id)","content":"SENTINEL"\#(more)}]}"#, child: true)
        }
        let words = #"{"type":"text","text":"SENTINEL"}"#
        try write("projects/a/\(thread).jsonl", [
            prompt(-9000, id: "one"), said(-8990, "end_turn", words),
            prompt(-8000, id: "two"), said(-7990, "stop_sequence", words, #","isApiErrorMessage":true"#),
            // These words were not its last, and the call that followed never came to an end.
            prompt(-7000, id: "three"), said(-6990, "end_turn", words), said(-6980, "tool_use", tool("Read", "c")),
            prompt(-6000, id: "four"), said(-5990, "end_turn", words)
        ])
        try write("projects/a/\(thread)/subagents/agent-child.jsonl", [
            prompt(-5000, id: "four", child: true), said(-4990, "tool_use", tool("SubagentHandback", "refused"), child: true),
            result(-4980, "refused", #","is_error":true"#), said(-4970, "tool_use", tool("SubagentHandback", "back"), child: true), result(-4960, "back")
        ])
        let reader = recorder()
        _ = try await reader.startImport(sources)
        let days = await reader.records(in: interval), rows = HistoryDay.joinedSegments(days).sorted { $0.start < $1.start }
        XCTAssertEqual(rows.map { $0.marks.map(\.state) }, [[.running, .completed], [.running, .failed], [.running], [.running, .completed], [.running, .completed]])
        XCTAssertEqual(rows.map { ($0.marks.last!.at - now.historyMS) / 1000 }, [-8990, -7990, -7000, -5990, -4960])
        XCTAssertEqual(rows.map { $0.parent != nil }, [false, false, false, false, true]); XCTAssertFalse(rows.contains(where: \.incomplete))
    }

    func testCodexInjectedInputsAndCompactionRespectFirstOutputAndAccounting() async throws {
        func line(_ at: Int, _ type: String, _ fields: String) -> String {
            #"{"timestamp":"\#(stamp(at))","type":"\#(type)","payload":{\#(fields)}}"#
        }
        func count(_ at: Int, _ total: Int) -> String {
            line(at, "event_msg", #""type":"token_count","info":{"total_token_usage":{"output_tokens":\#(total)},"last_token_usage":{"output_tokens":20}}"#)
        }
        try write("sessions/rollout-\(thread).jsonl", [
            line(-210, "session_meta", #""id":"\#(thread)","originator":"Codex Desktop""#),
            line(-209, "event_msg", #""type":"task_started","turn_id":"t""#),
            line(-205, "turn_context", #""model":"gpt-6.3-astra","turn_id":"t""#),
            line(-200, "event_msg", #""type":"user_message""#),
            line(-102, "response_item", #""type":"message","role":"developer""#),
            line(-101, "response_item", #""type":"reasoning""#),
            line(-100, "response_item", #""type":"message","role":"system""#),
            count(-98, 20),
            line(-96, "response_item", #""type":"message","role":"assistant""#),
            count(-94, 40),
            line(-26, "compacted", ""),
            line(-24, "response_item", #""type":"message","role":"assistant""#),
            line(-22, "event_msg", #""type":"agent_message""#),
            count(-20, 60)
        ])
        let reader = recorder()
        _ = try await reader.startImport(sources)
        let days = await reader.records(in: interval)
        let rows = HistoryDay.joinedSegments(days).flatMap { $0.requests.values }.sorted { $0.at < $1.at }
        XCTAssertEqual(rows.map(\.duration), [4000, 4000, 6000])
    }

    func testCodexToolResultBeforeTokenCountBelongsToNextRequest() async throws {
        func event(_ at: Int, _ type: String, _ fields: String) -> String {
            #"{"timestamp":"\#(stamp(at))","type":"\#(type)","payload":{\#(fields)}}"#
        }
        func count(_ at: Int, _ total: Int) -> String {
            event(at, "event_msg", #""type":"token_count","info":{"total_token_usage":{"output_tokens":\#(total)},"last_token_usage":{"output_tokens":60}}"#)
        }
        try write("sessions/rollout-\(thread).jsonl", [
            event(-99, "session_meta", #""id":"\#(thread)","originator":"Codex Desktop""#),
            event(-97, "event_msg", #""type":"task_started","turn_id":"t""#),
            event(-96, "turn_context", #""model":"gpt-6.3-astra","turn_id":"t""#),
            event(-80, "response_item", #""type":"function_call","call_id":"c","name":"read""#),
            event(-78, "response_item", #""type":"function_call_output","call_id":"c""#),
            count(-77, 60),
            event(-70, "response_item", #""type":"custom_tool_call","call_id":"d","name":"edit""#),
            event(-69, "token_usage_record", #""turn_id":"t","thread_id":"\#(thread)","response_id":"two","usage":{"output_tokens":60}"#),
            event(-68, "response_item", #""type":"custom_tool_call_output","call_id":"d""#),
            count(-67, 120),
            event(-65, "response_item", #""type":"message","role":"assistant""#),
            count(-64, 180)
        ])
        let reader = recorder()
        _ = try await reader.startImport(sources)
        let days = await reader.records(in: interval)
        let rows = HistoryDay.joinedSegments(days).flatMap { $0.requests.values }.sorted { $0.at < $1.at }
        XCTAssertEqual(rows.map(\.duration), [nil, 8000, 4000])
        XCTAssertEqual(rows.map(\.at), [-77, -69, -64].map { now.historyMS + $0 * 1000 })
    }

    func testImportedWindowsClampStartsAndRejectRegressionsAndLongGaps() async throws {
        try write("projects/a/\(thread).jsonl", [
            prompt(-4000), reply(-2200, id: "limit"), reply(-399, id: "long"),
            prompt(-300, id: "next"), reply(-295, id: "a"),
            claude(-297, "user", #""message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"c"}]}"#),
            // Claude Code writes this before the reply that made the call, with a later time.
            claude(-289, "call-started", #""toolUseId":"d""#),
            reply(-290, id: "b"), reply(-260, id: "regressed"), reply(-265, id: "regressed"),
            prompt(-80, id: "last"), reply(-81, id: "negative")
        ])
        _ = try await recorder().startImport(sources)
        let days = await recorder().records(in: interval)
        let requests = HistoryDay.joinedSegments(days).flatMap { $0.requests.values }.sorted { $0.at < $1.at }
        XCTAssertEqual(requests.map(\.duration), [1800000, nil, 5000, 5000, nil, nil])
        XCTAssertTrue(requests.filter { $0.duration == nil }.allSatisfy { $0.timing == .unavailable })
    }

    func testClaudeHistoryEstimateWindowChildGapHugeLineAndLiveJoin() async throws {
        let recorder = recorder()
        try await recorder.setRetention(.month)
        let source = recorder.bind(.claude, home: home)
        let huge = String(repeating: "x", count: 3 << 20)
        let result = claude(-900, "user", #""message":{"role":"user","content":[{"type":"tool_result","content":"\#(huge)\"SENTINEL","tool_use_id":"c"}]}"#)
        let path = "projects/a/\(thread)"
        let bytes = try write(path + ".jsonl", [
            prompt(-35 * 86400, id: "expired"), reply(-35 * 86400 + 1, id: "expired"), "broken",
            prompt(-920), reply(-910, id: "first"), reply(-910, id: "first"), result,
            claude(-890, "system", #""subtype":"compact_boundary","compactMetadata":{"trigger":"manual","preTokens":99000,"postTokens":800}"#),
            reply(-10, id: "second"), reply(0, id: "live"), reply(1, id: "live2")
        ]) + write(path + "/subagents/agent-child.jsonl", [prompt(-910, child: true), reply(-903, id: "child", child: true)])
        let estimate = try await recorder.estimateImport(sources)
        XCTAssertEqual(estimate.bytes, Int64(bytes)); XCTAssertEqual(estimate.files, 2); XCTAssertTrue(files.reads.isEmpty)
        let live = [HistoryState.running, .completed].enumerated().map { index, state in
            HistoryObservation(thread: thread, turn: "turn", parent: nil, project: "private-project", model: nil,
                started: now.historyMS - 920000, continuation: false, at: now.historyMS + index * 5000, fact: .state(state))
        }
        source.submit(.init(rows: live))
        await recorder.flush()
        let imported = try await recorder.startImport(sources)
        XCTAssertEqual(imported.requests, 3); XCTAssertEqual(imported.skippedLines["malformed"], 1)
        XCTAssertEqual(imported.first, now.historyMS - 920000)
        let reload = self.recorder()
        let days = await reload.records(in: interval)
        let segments = HistoryDay.joinedSegments(days)
        XCTAssertEqual(segments.count, 2)
        let root = try XCTUnwrap(segments.first { $0.parent == nil })
        XCTAssertEqual(segments.first(where: { $0.parent != nil })?.parent, root.session)
        XCTAssertEqual(root.project, "private-project"); XCTAssertEqual(root.requests.count, 2)
        XCTAssertEqual(root.tools.values.first?.end, now.historyMS - 900000)
        XCTAssertEqual(root.requests.values.first?.tokens.total, 300)
        XCTAssertEqual(root.requests.values.first?.tokens.write1h, 10)
        XCTAssertEqual(root.requests.values.compactMap(\.duration).sorted(), [10000, 880000])
        XCTAssertTrue(root.requests.values.allSatisfy { $0.timing == .reported && $0.firstOutput == .unavailable })
        XCTAssertTrue(root.compactions.isEmpty, "/compact is a prompt of its own, typed after the turn")
        XCTAssertEqual(root.marks.last?.state, .completed); XCTAssertTrue(root.partial)
        let work = HistoryWork(root, root: root.session, project: nil, gaps: days.flatMap { $0.gaps[.claude] ?? [] })
        XCTAssertEqual(work.running.reduce(0) { $0 + $1.count }, 35000)
        let reads = files.reads
        let rerun = try await reload.startImport(sources)
        XCTAssertEqual(rerun.requests, 0); XCTAssertEqual(files.reads, reads)
        for data in storage.files.values {
            XCTAssertNil(data.range(of: Data("SENTINEL".utf8)))
            XCTAssertNil(data.range(of: Data(thread.utf8)))
        }
        try await reload.clear()
        let after = try await reload.estimateImport(sources)
        XCTAssertEqual(after.bytes, estimate.bytes)
    }

    func testCodexHistoryRolloutsAndArchivedQuotaOwnership() async throws {
        let recorder = recorder(), source = recorder.bind(.codex, home: home)
        let reset = Int(now.timeIntervalSince1970) + 3600
        func quota(_ deadline: Int, _ account: String, _ offset: Double) -> QuotaSnapshot {
            .init(buckets: [.init(id: "codex", name: nil, plan: "pro", windows: [
                .init(id: "codex/secondary", usedPercent: 17, durationMinutes: 10080, resetsAt: Date(timeIntervalSince1970: Double(deadline)))
            ], credits: nil)], capturedAt: now.addingTimeInterval(offset), accountScope: account, resetCredits: nil)
        }
        source.quota(quota(reset + 3000, "other", 0))
        source.quota(quota(reset, "active", 1))
        var history = QuotaCycleHistory()
        history.record(quota(reset, "active", -40))
        func event(_ at: Int, _ type: String, _ fields: String) -> String {
            #"{"timestamp":"\#(stamp(at))","type":"\#(type)","payload":{\#(fields)}}"#
        }
        func count(_ at: Int, _ deadline: Int, _ plan: String, _ cumulative: Int) -> String {
            event(at, "event_msg", #""type":"token_count","info":{"model_context_window":400000,"total_token_usage":{"output_tokens":\#(cumulative)},"last_token_usage":{"output_tokens":50,"reasoning_output_tokens":10,"input_tokens":800,"cached_input_tokens":600,"total_tokens":850}},"rate_limits":{"limit_id":"codex","plan_type":"\#(plan)","secondary":{"window_minutes":10080,"used_percent":14,"resets_at":\#(deadline)}}"#)
        }
        func start(_ owner: String, origin: String = "Codex Desktop") -> [String] {
            [event(-1000, "session_meta", #""id":"\#(owner)","cwd":"/tmp/demo","originator":"\#(origin)""#),
             event(-990, "event_msg", #""type":"task_started","turn_id":"t""#),
             event(-989, "turn_context", #""model":"gpt-6.3-astra","turn_id":"t""#),
             event(-980, "response_item", #""type":"function_call","call_id":"c","name":"exec_command","arguments":"SENTINEL""#)]
        }
        try write("archived_sessions/older/rollout-\(thread).jsonl", start(thread) + [
            count(-979, reset - 2000, "prolite", 50),
            event(-190, "event_msg", #""type":"exec_command_end","call_id":"c","duration":{"secs":790,"nanos":0},"stdout":"SENTINEL""#),
            event(-185, "compacted", #""turn_id":"t""#),
            count(-180, reset - 1000, "pro", 100), count(-160, reset, "pro", 150),
            event(-150, "event_msg", #""type":"task_complete","turn_id":"t""#)])
        let other = UUID().uuidString.lowercased()
        try write("sessions/2026/12/17/rollout-\(other).jsonl", start(other, origin: ClaudeCodexDelegation.originator)
            + [count(-970, reset + 3000, "pro", 50),
               event(-960, "response_item", #""type":"function_call_output","call_id":"c","output":"SENTINEL""#),
               event(-950, "compacted", #""turn_id":"t""#),
               event(-945, "event_msg", #""type":"task_complete","turn_id":"t""#)])
        let input = HistoryImportSources(homes: [.codex: [home]], files: files, currentCycles: [.codex: history])
        let result = try await recorder.startImport(input)
        XCTAssertEqual(result.unlinkedCycles["conflict"], 1)
        let days = await recorder.records(in: interval)
        let rows = HistoryDay.joinedSegments(days)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(result.tasks, 2); XCTAssertEqual(result.requests, 4)
        let delegated = try XCTUnwrap(rows.first { $0.origin == .delegated })
        XCTAssertFalse(delegated.accountingOnly)
        XCTAssertEqual(delegated.marks.map(\.state), [.running, .completed])
        XCTAssertEqual(delegated.tools.values.first?.start, now.historyMS - 980000)
        XCTAssertEqual(delegated.tools.values.first?.end, now.historyMS - 960000)
        XCTAssertEqual(delegated.project, "demo"); XCTAssertNil(delegated.requests.values.first?.scope)
        XCTAssertEqual(delegated.compactions.map(\.trigger), [.automatic])
        XCTAssertEqual(delegated.requests.values.first?.tokens.total, 850)
        XCTAssertEqual(delegated.requests.values.first?.capacity, 400000)
        XCTAssertEqual(delegated.requests.values.first?.origin, .delegated)
        let task = try XCTUnwrap(rows.first { $0.origin == .direct })
        XCTAssertEqual(task.requests.count, 3)
        XCTAssertTrue(task.requests.values.allSatisfy { $0.scope != nil && $0.timing == .unavailable && $0.tokens.reasoning == 10 })
        XCTAssertEqual(task.compactions.map(\.trigger), [.automatic]); XCTAssertEqual(task.marks.last?.state, .completed)
        XCTAssertEqual(task.tools.values.first?.end, now.historyMS - 190000)
        let work = HistoryWork(task, root: task.session, project: nil, gaps: [])
        XCTAssertEqual(work.running.reduce(0) { $0 + $1.count }, 840000)
        let samples = days.flatMap(\.quota)
        XCTAssertEqual(samples.filter(\.rollout).count, 3)
        XCTAssertEqual(Set(samples.compactMap(\.plan)).count, 2)
        XCTAssertEqual(samples.filter { !$0.rollout && $0.at < now.historyMS }.count, 1)
        XCTAssertEqual(Set(samples.map(\.scope)).count, 1)
    }

    func testCodexTurnEndWithMillisecondsClosesTheImportedTurn() async throws {
        let recorder = recorder()
        _ = recorder.bind(.codex, home: home)
        func event(_ stamp: String, _ type: String, _ fields: String) -> String {
            #"{"timestamp":"\#(stamp)","type":"\#(type)","payload":{\#(fields)}}"#
        }
        // The importer and the activity parse this stamp a few bits apart.
        let end = stamp(-970).replacingOccurrences(of: "Z", with: ".002Z")
        try write("sessions/2026/12/17/rollout-\(thread).jsonl", [
            event(stamp(-1000), "session_meta", #""id":"\#(thread)","cwd":"/tmp/demo","originator":"Codex Desktop""#),
            event(stamp(-990), "event_msg", #""type":"task_started","turn_id":"t""#),
            event(stamp(-989), "turn_context", #""model":"gpt-6.3-astra","turn_id":"t""#),
            event(stamp(-980), "response_item", #""type":"function_call","call_id":"c","name":"exec_command","arguments":"SENTINEL""#),
            event(stamp(-979), "event_msg", #""type":"token_count","info":{"total_token_usage":{"output_tokens":50},"last_token_usage":{"output_tokens":50,"input_tokens":800,"cached_input_tokens":600,"total_tokens":850}}"#),
            event(end, "event_msg", #""type":"task_complete","turn_id":"t""#)])
        _ = try await recorder.startImport(.init(homes: [.codex: [home]], files: files))
        let days = await recorder.records(in: interval)
        let task = try XCTUnwrap(HistoryDay.joinedSegments(days).first)
        XCTAssertEqual(task.marks.map(\.state), [.running, .completed])
        XCTAssertEqual(task.marks.last?.at, now.historyMS - 969998)
    }

    func testHistoryPriorGenerationBindingAndReadFailures() async throws {
        let old = HistoryRecorder(storage: storage, clock: { [now] in now.addingTimeInterval(-60) })
        _ = old.bind(.claude, home: home)
        await old.flush()
        // Simulate a pre-importer manifest. Its first gap still dates the source.
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: storage.files["manifest.json"]!) as? [String: Any])
        manifest["live"] = nil
        storage.files["manifest.json"] = try JSONSerialization.data(withJSONObject: manifest)
        try write("projects/example/\(thread).jsonl", [prompt(-90), reply(-70, id: "before"), reply(-60, id: "at"), reply(-10, id: "after")])
        try write("projects/example/zz.jsonl", [prompt(-50)])
        let next = recorder()
        _ = next.bind(.claude, home: home)
        files.onRead = { [files] _ in if files.reads.count >= 2 { throw CocoaError(.fileReadUnknown) } }
        let result = try await next.startImport(sources)
        files.onRead = nil
        XCTAssertEqual(files.reads, [0, 0, 0, 0])
        XCTAssertEqual(result.requests, 1)
        XCTAssertEqual(result.skippedFiles["unreadable"], 1)
        XCTAssertTrue(result.stopped)
        let left = try await next.estimateImport(sources)
        XCTAssertTrue(left.stopped)
        XCTAssertNil(left.completed)
        XCTAssertEqual(left.files, 1)
        let done = try await next.startImport(sources)
        XCTAssertFalse(done.stopped)
        XCTAssertEqual(done.requests, 1)
        XCTAssertTrue(done.skippedFiles.isEmpty)
        let days = await next.records(in: interval)
        XCTAssertEqual(HistoryDay.joinedSegments(days).first?.last, now.historyMS - 70000)
    }

    func testMovedClaudeLogResumesAnOpenQuestionWithoutRecountingEarlierReplies() async throws {
        let path = "projects/a/\(thread).jsonl", old = home.appendingPathComponent("projects/a")
        let new = home.appendingPathComponent("projects/b")
        let ask = reply(-800, id: "ask").replacingOccurrences(of: #""name":"Read","input""#, with: #""name":"AskUserQuestion","input""#)
            .replacingOccurrences(of: #""id":"c""#, with: #""id":"SENTINEL-question""#)
        let answer = claude(-100, "user", #""message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"SENTINEL-question"}]}"#)
        let prefix = [prompt(-900), reply(-850, id: "first"), ask]
        try write(path, prefix + [String(repeating: "x", count: 600_000), answer, reply(-90, id: "final")])
        files.onRead = { if $0 > 0 { try FileManager.default.moveItem(at: old, to: new) } }
        let first = try await recorder().startImport(sources)
        XCTAssertTrue(first.stopped)
        XCTAssertEqual(first.requests, 1)
        XCTAssertFalse(storage.files.values.contains { $0.range(of: Data("SENTINEL-question".utf8)) != nil })
        let copy = new.appendingPathComponent("\(thread).jsonl")
        try Data(contentsOf: copy).write(to: copy, options: .atomic)
        files.onRead = nil; files.reads = []
        let next = recorder()
        let resumed = try await next.startImport(sources)
        XCTAssertEqual(files.reads.first, UInt64(prefix.joined(separator: "\n").utf8.count + 1))
        XCTAssertEqual([resumed.tasks, resumed.requests], [1, 3])
        let rows = HistoryDay.joinedSegments(await next.records(in: interval))
        XCTAssertEqual(rows.flatMap(\.requests.values).count, 3)
        XCTAssertEqual(rows.first?.marks.map(\.state), [.running, .waitingForUser, .running])
        XCTAssertEqual(rows.first?.partial, false)
    }

    /// The user imports while a task keeps writing its log.
    func testALogThatGrowsWhileItIsReadIsNoFailure() async throws {
        let path = "projects/a/\(thread).jsonl", url = home.appendingPathComponent(path)
        let size = try write(path, [prompt(-900), reply(-850, id: "first"), String(repeating: "x", count: 600_000), reply(-800, id: "second")])
        let more = Data((reply(-700, id: "later") + "\n").utf8)
        files.onRead = { _ in
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd(); try handle.write(contentsOf: more); try handle.close()
        }
        let result = try await recorder().startImport(sources)
        XCTAssertFalse(result.stopped)
        XCTAssertEqual(result.requests, 2)
        XCTAssertTrue(result.skippedFiles.isEmpty)
        XCTAssertEqual(files.limits, [512 << 10, size - (512 << 10)])
    }

    func testAReplacedOrShortenedLogKeepsTheLastCompleteLine() async throws {
        let path = "projects/a/\(thread).jsonl", url = home.appendingPathComponent(path)
        let prefix = [prompt(-900), reply(-850, id: "first"), reply(-840, id: "second")]
        let position = prefix.joined(separator: "\n").utf8.count + 1
        for replace in [false, true] {
            let reader = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [now] in now })
            let size = try write(path, prefix + [String(repeating: "x", count: 600_000), reply(-800, id: "third")])
            files.reads = []
            files.onRead = { [files] offset in
                guard offset > 0 else { return }
                files.onRead = nil
                if replace { try Data(contentsOf: url).write(to: url, options: .atomic) }
                else {
                    let handle = try FileHandle(forWritingTo: url)
                    try handle.truncate(atOffset: UInt64(size - 1)); try handle.close()
                }
            }
            let part = try await reader.startImport(sources)
            XCTAssertTrue(part.stopped)
            XCTAssertEqual(part.skippedFiles, ["unreadable": 1])
            XCTAssertEqual(part.requests, 1)
            XCTAssertEqual(files.reads, [0, 512 << 10])
            let left = try await reader.estimateImport(sources)
            XCTAssertEqual(left.bytes, Int64(size - (replace ? 0 : 1) - position))
            files.reads = []
            let done = try await reader.startImport(sources)
            XCTAssertEqual(files.reads.first, UInt64(position))
            XCTAssertFalse(done.stopped)
            XCTAssertEqual(done.requests, 3)
            let rows = HistoryDay.joinedSegments(await reader.records(in: interval))
            XCTAssertEqual(rows.flatMap(\.requests.values).count, 3)
        }
    }

    func testAnUnreadableDirectoryDoesNotStartAnImport() async throws {
        let reader = recorder()
        try write("projects/locked/other.jsonl", ["{}"])
        files.onList = { if $0.lastPathComponent == "locked" { throw CocoaError(.fileReadNoPermission) } }
        let hidden = try await reader.estimateImport(sources)
        XCTAssertFalse(hidden.started || hidden.stopped || hidden.available)
        XCTAssertNil(hidden.interrupted)
        let bytes = try write("projects/a/\(thread).jsonl", [prompt(-90), reply(-80, id: "one")])
        let idle = try await reader.estimateImport(sources)
        XCTAssertFalse(idle.started || idle.stopped)
        XCTAssertNil(idle.interrupted)
        XCTAssertTrue(idle.available)
        XCTAssertEqual(idle.bytes, Int64(bytes))
        let partial = try await reader.startImport(sources)
        XCTAssertTrue(partial.stopped)
        let retry = try await reader.estimateImport(sources)
        XCTAssertTrue(retry.started && retry.stopped)
        XCTAssertEqual(retry.interrupted?.skippedFiles, ["directory": 1])
        files.onList = nil
        let done = try await reader.startImport(sources)
        XCTAssertFalse(done.stopped)
        XCTAssertEqual(done.requests, 1)
    }

    func testDamagedConversationDoesNotOfferAnotherImport() async throws {
        let sources = HistoryImportSources(homes: [.antigravity: [home]], files: files)
        try write("conversations/\(thread).db", ["broken database"])
        let reader = recorder()
        let result = try await reader.startImport(sources)
        XCTAssertEqual(result.skippedFiles, ["unreadable": 1])
        XCTAssertFalse(result.stopped)
        let after = try await reader.estimateImport(sources)
        XCTAssertNotNil(after.completed)
        XCTAssertFalse(after.available)
    }

    func testCodexWindowsUseLastInputAndTokenCountInEitherAccountingOrder() async throws {
        let usage = #"{"input_tokens":90,"cached_input_tokens":10,"output_tokens":20}"#
        func line(_ at: Int, _ type: String, _ fields: String) -> String {
            #"{"timestamp":"\#(stamp(at))","type":"\#(type)","payload":{\#(fields)}}"#
        }
        func exact(_ at: Int, _ id: String) -> String {
            line(at, "token_usage_record", #""turn_id":"t","thread_id":"\#(thread)","response_id":"\#(id)","usage":\#(usage)"#)
        }
        func count(_ at: Int, _ total: Int) -> String {
            line(at, "event_msg", #""type":"token_count","info":{"total_token_usage":{"output_tokens":\#(total)},"last_token_usage":\#(usage)}"#)
        }
        try write("archived_sessions/rollout-\(thread).jsonl", [
            line(-101, "session_meta", #""id":"\#(thread)","originator":"Codex Pacer""#),
            line(-99, "event_msg", #""type":"task_started","turn_id":"t""#),
            line(-98, "turn_context", #""model":"gpt-6.3-astra","turn_id":"t""#),
            line(-90, "response_item", #""type":"message","role":"user""#),
            line(-87, "response_item", #""type":"function_call","call_id":"c","name":"read""#),
            exact(-86, "one"), count(-85, 20),
            line(-79, "response_item", #""type":"function_call_output","call_id":"c""#),
            line(-76, "response_item", #""type":"function_call_output","call_id":"d""#),
            line(-73, "response_item", #""type":"message","role":"assistant""#),
            count(-72, 40), exact(-71, "two"), exact(-70, "two"),
            line(-68, "response_item", #""type":"function_call_output","call_id":"e""#),
            exact(-67, "three"), line(-66, "event_msg", #""type":"token_count","rate_limits":{}"#),
            line(-65, "response_item", #""type":"function_call_output","call_id":"f""#),
            line(-61, "response_item", #""type":"function_call","call_id":"g","name":"exec_command""#),
            exact(-60, "four"),
            line(-20, "response_item", #""type":"function_call_output","call_id":"g""#), count(-20, 80),
            line(-19, "response_item", #""type":"message","role":"assistant""#), exact(-18, "five"), count(-18, 100)
        ])
        let result = try await recorder().startImport(sources)
        XCTAssertEqual(result.requests, 5); XCTAssertEqual(result.tasks, 1)
        let days = await recorder().records(in: interval)
        let rows = HistoryDay.joinedSegments(days).flatMap { $0.requests.values }.sorted { $0.at < $1.at }
        XCTAssertEqual(rows.map { now.historyMS - ($0.start ?? 0) }, [90000, 76000, 68000, 65000, 20000])
        XCTAssertEqual(rows.map { now.historyMS - ($0.end ?? 0) }, [86000, 72000, 67000, 60000, 18000])
        XCTAssertEqual(rows.map(\.tokensPerSecond), [5, 5, 20, 4, 10])
        XCTAssertTrue(rows.allSatisfy { $0.tokens.total == 110 && $0.origin == .delegated })
        XCTAssertTrue(rows.allSatisfy { $0.timing == .reported && $0.firstOutput == .unavailable && $0.generation == nil })
    }

    private func removeSpeedCheckpoint() throws {
        let checkpoint = try XCTUnwrap(storage.files.keys.first { $0.hasSuffix(".checkpoints") })
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: storage.read(checkpoint)) as? [String: Any])
        var entries = try XCTUnwrap(saved["files"] as? [String: [String: Any]])
        for id in entries.keys {
            entries[id]?["speedOnlyThrough"] = nil
            if var cursor = entries[id]?["cursor"] as? [String: Any] {
                cursor["speedMode"] = nil; cursor["nextSpeedMode"] = nil
                entries[id]?["cursor"] = cursor
            }
        }
        saved["files"] = entries
        storage.files[checkpoint] = try JSONSerialization.data(withJSONObject: saved)
    }

    func testContinueRepairsOldStagedSpeedsAndImportsOnlyTheUnreadSuffix() async throws {
        let file = name(-90_000), reader = recorder()
        let lines = conversation
        try write(file, lines)
        files.onRead = { if $0 > 0 { reader.stopImport() } }
        let first = try await reader.startImport(sources)
        XCTAssertTrue(first.stopped)
        XCTAssertEqual(first.requests, 9)
        try removeSpeedCheckpoint()
        let base = HistoryStore.day(now.historyMS - 89_000_000)
        for name in storage.files.keys where name.hasPrefix("stage.") {
            var day = try HistoryShard.decode(storage.read(name), base: base)
            for (id, segment) in day.segments {
                for key in segment.requests.keys { day.segments[id]?.requests[key]?.speed = .unspecified }
            }
            storage.files[name] = try HistoryShard.encode(day, base: base)
        }
        try compress(file)
        files.onRead = nil
        let reload = recorder(), result = try await reload.startImport(sources)
        XCTAssertEqual([result.tasks, result.requests], [1, 18])
        let turns = HistoryDay.joinedSegments(await reload.records(in: interval))
        XCTAssertEqual(turns.map { $0.requests.count }, [9, 9])
        XCTAssertEqual(turns.map { Set($0.requests.values.map(\.speed)) }, [[.fast], [.standard]])
    }

    func testImportRepairsOnlyMissingCodexSpeedsOnce() async throws {
        let usage = #"{"input_tokens":100,"cached_input_tokens":80,"output_tokens":20}"#
        let file = name(-105)
        try write(file, [
            rollout(-105, "session_meta", #""id":"\#(thread)""#),
            rollout(-104, "event_msg", #""type":"thread_settings_applied","thread_id":"\#(thread)","thread_settings":{"service_tier":"ultrafast","instructions":"SENTINEL"}"#),
            rollout(-100, "event_msg", #""type":"task_started","turn_id":"turn""#),
            rollout(-99, "turn_context", #""turn_id":"turn","model":"gpt-6.2-astra""#),
            rollout(-95, "event_msg", #""type":"user_message""#),
            rollout(-94, "response_item", #""type":"message","role":"assistant""#),
            rollout(-90, "event_msg", #""type":"token_count","info":{"total_token_usage":\#(usage),"last_token_usage":\#(usage)}"#),
            rollout(-89, "token_usage_record", #""thread_id":"\#(thread)","turn_id":"turn","response_id":"one","usage":\#(usage)"#)])
        let result = try await recorder().startImport(sources)
        try removeSpeedCheckpoint()
        let name = try XCTUnwrap(storage.files.keys.first { $0.hasPrefix("import.") && !$0.hasSuffix(".checkpoints") })
        let base = HistoryStore.day(now.historyMS - 90_000)
        var day = try HistoryShard.decode(storage.read(name), base: base)
        let turn = try XCTUnwrap(day.segments.keys.first), id = try XCTUnwrap(day.segments[turn]?.requests.keys.first)
        var original = try XCTUnwrap(day.segments[turn]?.requests[id])
        XCTAssertEqual(original.speed, .ultrafast)
        original.speed = .unspecified
        original.scope = HistoryKey(secret: Data(repeating: 1, count: 32)).digest("account", "original")
        original.start = original.at - 3000
        day.segments[turn]?.requests[id] = original
        storage.files[name] = try HistoryShard.encode(day, base: base)
        try compress(file)
        let reload = recorder()
        let estimate = try await reload.estimateImport(sources)
        XCTAssertEqual(estimate.files, 1)
        let repaired = try await reload.startImport(sources)
        XCTAssertEqual([result.requests, repaired.requests, repaired.tasks], [1, 1, 1])
        // The public query hides accounts other than the one currently verified.
        let stored = reload.queue.sync { reload.store.snapshots(from: base, until: now.historyMS) }
        let requests = HistoryDay.joinedSegments(stored).flatMap { $0.requests.values }
        var request = try XCTUnwrap(requests.first)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(request.speed, .ultrafast)
        request.speed = .unspecified
        XCTAssertEqual(request, original)
        files.reads.removeAll()
        let after = try await recorder().estimateImport(sources)
        XCTAssertFalse(after.available)
        XCTAssertTrue(files.reads.isEmpty)
    }

    func testHistoryCodexJoinWithPairedUsageAcrossResume() async throws {
        let recorder = recorder(), source = recorder.bind(.codex, home: home)
        let path = "sessions/2026/12/17/rollout-\(thread).jsonl"
        let usage = #"{"input_tokens":100,"cached_input_tokens":80,"output_tokens":20,"reasoning_output_tokens":7}"#
        try write(path, [
            #"{"timestamp":"\#(stamp(-200))","type":"session_meta","payload":{"id":"\#(thread)","originator":"Codex Pacer","cwd":"/tmp/project"}}"#,
            rollout(-101, "event_msg", #""type":"thread_settings_applied","thread_id":"\#(thread)","thread_settings":{"service_tier":"priority","cwd":"SENTINEL"}"#),
            #"{"timestamp":"\#(stamp(-100))","type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}}"#,
            #"{"timestamp":"\#(stamp(-99))","type":"turn_context","payload":{"turn_id":"turn","model":"gpt-6.3-astra"}}"#,
            #"{"timestamp":"\#(stamp(-95))","type":"event_msg","payload":{"type":"user_message"}}"#,
            #"{"timestamp":"\#(stamp(-90))","type":"token_usage_record","payload":{"turn_id":"turn","thread_id":"\#(thread)","response_id":"SENTINEL-id","usage":\#(usage)}}"#,
            rollout(-90, "event_msg", #""type":"thread_settings_applied","thread_id":"\#(thread)","thread_settings":{"service_tier":"default"}"#),
            #"{"timestamp":"\#(stamp(-90))","type":"ignored","payload":{"text":"\#(String(repeating: "x", count: 800000))"}}"#,
            #"{"timestamp":"\#(stamp(-89))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":\#(usage),"last_token_usage":\#(usage)}}}"#
        ])
        files.onRead = { if $0 > 0 { recorder.stopImport() } }
        _ = try await recorder.startImport(sources)
        files.onRead = nil
        source.submit(.init(rows: [HistoryState.running, .completed].enumerated().map { i, state in
            .init(thread: thread, turn: "turn", parent: nil, project: "project", model: nil,
                  started: now.historyMS - 100000, continuation: false, at: now.historyMS + i * 5000, fact: .state(state))
        }))
        let total = try await recorder.startImport(sources)
        XCTAssertEqual(total.requests, 1)
        XCTAssertEqual(total.tasks, 1)
        let days = await recorder.records(in: interval)
        let segments = HistoryDay.joinedSegments(days)
        XCTAssertEqual(segments.count, 1)
        let task = try XCTUnwrap(segments.first)
        XCTAssertEqual(task.origin, .delegated)
        XCTAssertEqual(task.requests.values.first?.origin, .delegated)
        XCTAssertEqual(task.requests.count, 1)
        XCTAssertEqual(task.requests.values.first?.model, "gpt-6.3-astra")
        XCTAssertEqual(task.requests.values.first?.speed, .fast)
        XCTAssertEqual(task.requests.values.first?.duration, 5000)
        XCTAssertEqual(task.marks.last?.state, .completed)
        XCTAssertEqual(HistoryWork(task, root: task.session, project: nil, gaps: []).running.reduce(0) { $0 + $1.count }, 105000)
        XCTAssertFalse(storage.files.values.contains { $0.range(of: Data("SENTINEL".utf8)) != nil })
    }

    /// The week that Pacer already drew for Antigravity counts for both of its quotas.
    func testAntigravityWeeksJoinTheImportEachInItsQuota() async throws {
        let recorder = recorder(), source = recorder.bind(.antigravity, home: home), reset = now.addingTimeInterval(86400 * 3)
        func quota(_ offset: Double, _ gemini: Double, _ other: Double, account: String = "fixture") -> QuotaSnapshot {
            func bucket(_ id: String, _ used: Double) -> QuotaBucket {
                .init(id: id, name: id, plan: nil, windows: [
                    .init(id: "antigravity:\(id)-5h", usedPercent: used, durationMinutes: 300, resetsAt: now.addingTimeInterval(3600)),
                    .init(id: "antigravity:\(id)-weekly", usedPercent: used, durationMinutes: 10080, resetsAt: reset)], credits: nil)
            }
            return .init(buckets: [bucket("gemini", gemini), bucket("3p", other)], capturedAt: now.addingTimeInterval(offset),
                         accountScope: account, resetCredits: nil)
        }
        var history = QuotaCycleHistory()
        for i in 0..<4 { history.record(quota(Double(i * 3600 - 14400), Double(i), Double(10 + 2 * i))) }
        source.quota(quota(0, 4, 18))
        try write("projects/private/\(thread).jsonl", [prompt(-1000), reply(-995, id: "r")])
        _ = try await recorder.startImport(.init(homes: [.claude: [home], .antigravity: [home]], files: files, currentCycles: [.antigravity: history]))
        let days = await recorder.records(in: interval)
        let weekly = days.flatMap(\.quota).filter { $0.minutes == 10080 }.sorted { $0.at < $1.at }
        XCTAssertEqual(weekly.filter { $0.group == "gemini" }.map(\.used), [0, 1, 2, 3, 4])
        XCTAssertEqual(weekly.filter { $0.group == "3p" }.map(\.used), [10, 12, 14, 16, 18])
        XCTAssertTrue(weekly.allSatisfy(\.serviceWide))
        XCTAssertEqual(Set(weekly.map(\.scope)).count, 1)
        // One series per quota, live and drawn before.
        XCTAssertEqual(Set(weekly.map { [$0.group, $0.window] }).count, 2)
    }

    func testRolloutScopeAndCrossingsSurviveCheckpointsAndMidnight() async throws {
        let recorder = recorder(), source = recorder.bind(.codex, home: home)
        let reset = Int(now.timeIntervalSince1970) + 86_400
        let window = QuotaWindow(id: "codex/secondary", usedPercent: 11, durationMinutes: 10080,
                                 resetsAt: Date(timeIntervalSince1970: Double(reset)))
        source.quota(.init(buckets: [.init(id: "codex", name: nil, plan: "pro", windows: [window], credits: nil)],
                           capturedAt: now, accountScope: "fixture", resetCredits: nil))
        let midnight = (HistoryStore.day(now.historyMS) - now.historyMS) / 1000 - 86400
        func line(_ t: Int, _ type: String, _ fields: String) -> String {
            #"{"timestamp":"\#(stamp(midnight + t))","type":"\#(type)","payload":{\#(fields)}}"#
        }
        func request(_ t: Int, _ i: Int) -> String {
            line(t, "token_usage_record", #""thread_id":"\#(thread)","turn_id":"t","response_id":"r\#(i)","usage":{"input_tokens":5000,"cached_input_tokens":3000,"output_tokens":100}"#)
        }
        // The first part has only usage. Force a second checkpoint between
        // two rises, then split the remaining chain over two UTC shards.
        let padding = line(-390, "event_msg", #""type":"agent_message""#)
        var lines = [line(-420, "session_meta", #""id":"\#(thread)","originator":"Codex Pacer""#),
                     line(-410, "event_msg", #""type":"task_started","turn_id":"t""#),
                     line(-409, "turn_context", #""turn_id":"t","model":"gpt-6.3-astra""#),
                     request(-400, -1)]
        lines += Array(repeating: padding, count: 520)
        lines.append(line(-390, "event_msg", #""type":"agent_message","message":"\#(String(repeating: "x", count: 550_000))""#))
        for i in 0...11 {
            let t = (i - 6) * 60
            lines.append(request(t - 1, i))
            lines.append(line(t, "event_msg", #""type":"token_count","rate_limits":{"limit_id":"codex","plan_type":"pro","secondary":{"window_minutes":10080,"used_percent":\#(i),"resets_at":\#(reset + i % 3)}}"#))
            if i == 3 { lines += Array(repeating: line(t, "event_msg", #""type":"agent_message""#), count: 520) }
        }
        try write("sessions/2026/12/15/rollout-\(thread).jsonl", lines)
        // The estimate that every page shares, which an open page has asked for before the import.
        func estimated() async throws -> Int {
            let context = HistoryRollupCache.Context(await recorder.currentEpoch(), calendar: .current, pricing: try .current())
            return try await recorder.prices(now: now, calendar: .current, context: context).windows.count
        }
        let none = try await estimated()
        XCTAssertEqual(none, 0)
        let result = try await recorder.startImport(sources)
        XCTAssertTrue(result.unlinkedCycles.isEmpty)
        let days = await recorder.records(in: interval)
        let readings = days.flatMap(\.quota).filter(\.rollout)
        XCTAssertEqual(readings.count, 12)
        let scope = try XCTUnwrap(readings.first?.scope)
        let requests = HistoryDay.joinedSegments(days).flatMap { $0.requests.values }
        XCTAssertEqual(requests.count, 13)
        XCTAssertTrue(requests.allSatisfy { $0.scope == scope && $0.origin == .delegated })
        let query = HistoryQuery(.day, anchor: now, provider: .codex)
        let data = try await recorder.analytics(query, now: now)
        let cycle = try XCTUnwrap(data.weekly(.codex)?.cycles.last)
        XCTAssertEqual(cycle.observations.filter(\.usable).count, 10)
        let full = try HistoryAnalytics(days: days, query: query, now: now, pricing: .bundled())
        XCTAssertEqual(cycle.observations.map(\.weight.raw), full.weekly(.codex)?.cycles.last?.observations.map(\.weight.raw))
        XCTAssertLessThan(data.work.reduce(0) { $0 + $1.segment.requests.count }, requests.count)

        let known = try await estimated()
        XCTAssertEqual(known, 1)
        // The task runs past midnight in UTC, but not eight hours further east. Its
        // page shows what its row in the list does, also when that is one day of it.
        func shares(_ range: HistoryTaskRange = .sevenDays, _ sort: HistoryTaskSort = .newest, hours: Int = 0) async throws -> [Double] {
            var calendar = Calendar(identifier: .gregorian), query = HistoryTaskQuery(), result = [Double]()
            calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: hours * 3600))
            query.range = range; query.sort = sort
            for row in try await recorder.taskIndex(query, now: now, calendar: calendar).rows {
                let day = query.dayQuery(row.day, through: sort == .newest ? nil : row.last, calendar: calendar)
                let page = try await recorder.analytics(day, now: now, calendar: calendar, shared: true).dayPage()
                let shown = try XCTUnwrap(page.tasks.first { $0.id == row.id })
                XCTAssertEqual(row.usage.share.points, shown.usage.share.points, accuracy: 0.001)
                result.append((row.usage.share.points * 1000).rounded() / 1000)
            }
            return result
        }
        let first = now.historyMS + (midnight - 60) * 1000
        let imported = [try await shares(), try await shares(.sevenDays, .value), try await shares(.day(first), .value),
                        try await shares(hours: 8), try await shares(.day(first), .value, hours: 8)]
        XCTAssertEqual(imported, [[5, 6], [11], [6], [11], [11]])

        // Nobody reads the meter between Clear and the next import.
        try await recorder.clear()
        let cleared = try await estimated()
        XCTAssertEqual(cleared, 0)
        files.onRead = { if $0 > 0 { throw CocoaError(.fileReadUnknown) } }
        let part = try await recorder.startImport(sources)
        XCTAssertTrue(part.stopped)
        XCTAssertEqual(part.requests, 1)
        files.onRead = nil
        let again = try await recorder.startImport(sources)
        XCTAssertEqual([again.requests, again.unlinkedCycles.count], [13, 0])
        let resumed = HistoryDay.joinedSegments(await recorder.records(in: interval)).flatMap(\.requests.values)
        XCTAssertEqual(resumed.count, 13)
        XCTAssertTrue(resumed.allSatisfy { $0.scope == scope && $0.origin == .delegated })
        let repeated = try await shares()
        XCTAssertEqual(repeated, imported.first)
    }

    func testResetJitterDoesNotOrphanLinkedFilesOrHideConflictingAccounts() {
        let live = HistoryQuota(provider: .codex, scope: "a", window: "weekly", minutes: 10080,
                                reset: 900000000, at: 400000000, used: 1)
        var older = live
        older.reset = 850000000
        var peer = older
        peer.reset = 850003000
        var graph = HistoryImportQuota()
        graph.observe(live)
        graph.observe(live, file: "bridge")
        graph.observe(older, file: "bridge")
        graph.observe(peer, file: "peer")
        var conflict = graph
        graph.resolve(scope: "a") { false }
        XCTAssertEqual(graph.linkedFiles, ["bridge", "peer"])
        peer.scope = "b"
        conflict.observe(peer)
        conflict.resolve(scope: "a") { false }
        XCTAssertTrue(conflict.linkedFiles.isEmpty)
        XCTAssertTrue(conflict.linked.isEmpty)

        var request = HistoryRequest(id: "r", at: 1, tokens: .init())
        var correction = request
        correction.scope = "a"
        request.merge(correction)
        XCTAssertEqual(request.scope, "a")
    }

    func testShortWindowLinksAndAmbiguousPredecessor() {
        var graph = HistoryImportQuota()
        let length = 300 * 60000
        func sample(_ reset: Int) -> HistoryQuota {
            .init(provider: .codex, scope: "a", window: "primary", minutes: 300, reset: reset, at: reset - 60000, used: 9)
        }
        graph.observe(sample(9 * length))
        graph.observe(sample(9 * length + 60000), file: "1")
        graph.observe(sample(8 * length - 120000), file: "edge")
        graph.resolve(scope: "a") { false }
        XCTAssertEqual(graph.linkedFiles, ["1", "edge"])

        var chain = HistoryImportQuota()
        chain.observe(sample(9 * length))
        chain.observe(sample(7 * length), file: "7")
        chain.resolve(scope: "a") { false }
        XCTAssertTrue(chain.linkedFiles.isEmpty, "A missing cycle cannot be skipped")
        chain.observe(sample(8 * length), file: "8")
        chain.observe(sample(6 * length), file: "6")
        chain.observe(sample(6 * length - 200000), file: "overlap")
        chain.resolve(scope: "a") { false }
        XCTAssertEqual(chain.linkedFiles, ["7", "8"])
        XCTAssertTrue(chain.conflicts.contains(.init(sample(6 * length))))
    }

    func testConsolidationSurvivesOverlapAfterReplacementAndResumesWithoutReadingLogs() async throws {
        let day = HistoryStore.day(now.historyMS), at = now.historyMS - 60000
        let seed = HistoryStore(storage)
        seed.open(now: now.historyMS)
        let key = try XCTUnwrap(seed.key)
        let quota = HistoryQuota(provider: .codex, scope: key.digest("quota", "fixture"),
            window: key.digest("window", "secondary"), minutes: 10080, reset: at + 80000, at: at, used: 25)
        let extra = HistoryDay(quota: [quota], gaps: [.codex: [at]])
        let prefix = "import.\(seed.generation).\(day)."
        try seed.publishImport(HistoryShard.encode(extra, base: day), day: day, name: prefix + "original")
        // A single response, its tool and the final block span multiple checkpoints.
        let blocks = Array(repeating: reply(-85, id: "same"), count: 300)
        try write("projects/a/\(thread).jsonl", [prompt(-90)] + blocks + [
            claude(-70, "user", #""message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"c"}]}"#),
            claude(-60, "system", #""subtype":"compact_boundary","compactMetadata":{"trigger":"auto","precomputed":true}"#),
            claude(-50, "result", #""subtype":"success""#)])
        storage.failRemovals = true
        do {
            _ = try await recorder().startImport(sources)
            XCTFail("Expected a failure between replacement and cleanup")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileWriteNoPermission) }
        storage.failRemovals = false
        let remaining = storage.files.keys.filter { $0.hasPrefix(prefix) }
        XCTAssertGreaterThan(remaining.count, 3)
        let replacement = try XCTUnwrap(remaining.first { $0.contains(".merged-") })
        let expected = try HistoryShard.decode(try storage.read(replacement), base: day)
        XCTAssertEqual(expected.segments.count, 1)
        let task = try XCTUnwrap(expected.segments.values.first)
        XCTAssertEqual(task.requests.count, 1); XCTAssertEqual(task.compactions.map(\.trigger), [.automatic])
        XCTAssertEqual(task.tools.count, 1); XCTAssertEqual(task.tools.values.first?.end, now.historyMS - 70000)
        XCTAssertEqual(task.marks.map(\.state), [.running, .completed])
        XCTAssertEqual(expected.gaps, extra.gaps); XCTAssertEqual(expected.quota, [quota])

        let restarted = recorder()
        let initial = restarted.queue.sync { restarted.store.snapshots(from: day, until: day + HistoryShard.span) }
        XCTAssertEqual(initial, [expected])
        let pending = try await restarted.estimateImport(sources)
        XCTAssertTrue(pending.stopped); XCTAssertEqual(pending.bytes, 0)
        let reads = files.reads
        let result = try await restarted.startImport(sources)
        XCTAssertEqual(files.reads, reads)
        XCTAssertEqual(result.requests, 1); XCTAssertFalse(result.stopped)
        XCTAssertEqual(storage.files.keys.filter { $0.hasPrefix(prefix) }.count, 1)
        let cold = HistoryStore(storage)
        cold.open(now: now.historyMS)
        XCTAssertEqual(cold.snapshots(from: day, until: day + HistoryShard.span), [expected])
    }

    func testStopResumeQuitAndClearDuringRead() async throws {
        let input = sources
        let size = try write("projects/example/\(thread).jsonl", [prompt(-100), reply(-90, id: "r1"),
            String(repeating: "x", count: 3 << 20), reply(-80, id: "r2")])
        let first = recorder()
        files.onRead = { if $0 > 0 { first.stopImport() } }
        let result = try await first.startImport(input)
        XCTAssertTrue(result.stopped)
        let next = recorder()
        let left = try await next.estimateImport(input)
        XCTAssertTrue(left.stopped); XCTAssertLessThan(left.bytes, Int64(size))
        files.onRead = nil; files.reads.removeAll()
        let finished = try await next.startImport(input)
        XCTAssertFalse(finished.stopped); XCTAssertEqual(files.reads.first, UInt64(Int64(size) - left.bytes))
        let days = await next.records(in: interval)
        XCTAssertEqual(HistoryDay.joinedSegments(days).first?.requests.count, 2)
        for action in ["quit", "retention", "clear"] {
            try await next.clear()
            let reading = expectation(description: "read")
            let resume = DispatchSemaphore(value: 0)
            files.onRead = { offset in
                if offset == 0 { reading.fulfill(); _ = resume.wait(timeout: .now() + 2) }
            }
            let job = Task { try await next.startImport(input) }
            await fulfillment(of: [reading], timeout: 2)
            do { _ = try await next.startImport(input); XCTFail("concurrent import") } catch {}
            switch action {
            case "clear": try await next.clear()
            case "retention": try await next.setRetention(.quarter)
            default: next.stopImport()
            }
            resume.signal()
            let complete = await ShutdownDeadline().perform([{ await next.finishImportOnQuit() }, { await next.flush() }])
            XCTAssertTrue(complete)
            let stopped = try await job.value
            XCTAssertTrue(stopped.stopped)
            if action == "clear" {
                XCTAssertFalse(storage.files.keys.contains { $0.hasPrefix("import.") || $0.hasPrefix("stage.") })
            }
        }
    }
}

extension HistoryImportTests {
    private func rollout(_ at: Int, _ type: String, _ fields: String) -> String {
        #"{"timestamp":"\#(stamp(at))","type":"\#(type)","payload":{\#(fields)}}"#
    }

    /// Two turns with long outputs, about a megabyte in more than one part.
    private var conversation: [String] {
        let output = String(repeating: "x", count: 60_000)
        func turn(_ at: Int, _ id: String) -> [String] {
            var lines = [rollout(at, "event_msg", #""type":"task_started","turn_id":"\#(id)""#),
                         rollout(at + 1, "turn_context", #""turn_id":"\#(id)","model":"gpt-6.3-astra""#)]
            if id == "a" { lines.append(rollout(-88_999, "event_msg", #""type":"thread_settings_applied","thread_id":"\#(thread)","thread_settings":{"service_tier":"default"}"#)) }
            for n in 1...9 {
                let call = #""call_id":"\#(id)\#(n)""#, time = at + n * 10
                lines.append(rollout(time, "response_item", #""type":"function_call","name":"Read",\#(call),"arguments":"SENTINEL""#))
                lines.append(rollout(time + 1, "token_usage_record", #""thread_id":"\#(thread)","turn_id":"\#(id)","response_id":"\#(id)\#(n)","usage":{"input_tokens":90,"cached_input_tokens":10,"output_tokens":\#(n)}"#))
                lines.append(rollout(time + 5, "response_item", #""type":"function_call_output",\#(call),"output":"\#(output)""#))
            }
            lines += Array(repeating: rollout(at + 97, "event_msg", #""type":"agent_message""#), count: 520)
            lines.append(rollout(at + 98, "event_msg", #""type":"task_complete","turn_id":"\#(id)""#))
            return lines
        }
        return [rollout(-90_000, "session_meta", #""id":"\#(thread)","cwd":"/SENTINEL/work""#),
                rollout(-89_100, "event_msg", #""type":"thread_settings_applied","thread_id":"\#(thread)","thread_settings":{"service_tier":"fast"}"#)] + turn(-89_000, "a") + turn(-400, "b")
    }
    private func name(_ at: Int, _ id: String? = nil) -> String {
        "sessions/rollout-" + stamp(at).dropLast().replacingOccurrences(of: ":", with: "-") + "-" + (id ?? thread) + ".jsonl"
    }
    /// What Codex does with a rollout it has not used for a while.
    @discardableResult
    private func compress(_ file: String, cut: Int = 0) throws -> Int {
        let url = home.appendingPathComponent(file), data = zstdFrame(try Data(contentsOf: url)).dropLast(cut)
        try FileManager.default.removeItem(at: url)
        try data.write(to: url.appendingPathExtension("zst"))
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path + ".zst")
        return data.count
    }

    func testACompressedRolloutImportsLikeItsOriginal() async throws {
        // It is created when Codex compresses it, which can be after the first start of Pacer.
        files.created = { [now] url, _ in now.addingTimeInterval(url.pathExtension == "zst" ? 50 : -90_000) }
        let recorder = recorder(), file = name(-90_000)
        _ = recorder.bind(.codex, home: home)
        try write(file, conversation)
        let original = try await recorder.startImport(sources)
        XCTAssertEqual([original.tasks, original.requests], [1, 18])
        let plain = HistoryDay.joinedSegments(await recorder.records(in: interval))
        XCTAssertEqual(plain.count, 2); XCTAssertTrue(plain.allSatisfy { $0.tools.count == 9 && $0.marks.last?.state == .completed })

        try await recorder.clear()
        let size = try compress(file)
        for (at, id) in [(400_000, UUID()), (10, UUID())] { // both began later, one on another day
            let late = name(at, id.uuidString.lowercased())
            try write(late, [rollout(at, "session_meta", #""id":"\#(id.uuidString.lowercased())""#)]); try compress(late)
        }
        files.reads = []; files.limits = []
        let estimate = try await recorder.estimateImport(sources)
        XCTAssertEqual([estimate.files, Int(estimate.bytes)], [1, size])
        XCTAssertEqual(files.reads, [0, 0], "Only names near the boundary need a look inside")
        let result = try await recorder.startImport(sources)
        XCTAssertEqual([result.tasks, result.requests, result.skippedFiles.count], [1, 18, 0])
        let same = HistoryDay.joinedSegments(await recorder.records(in: interval))
        XCTAssertTrue(same == plain)
        let after = try await recorder.estimateImport(sources)
        XCTAssertNotNil(after.completed)
        // The conversation goes on: Codex writes its text out again.
        try FileManager.default.removeItem(at: home.appendingPathComponent(file + ".zst"))
        try write(file, conversation + [rollout(20, "event_msg", #""type":"task_started","turn_id":"c""#)])
        let continued = try await recorder.estimateImport(sources)
        XCTAssertFalse(continued.available, "The live reader has what follows")
    }

    func testReadFailureThenArchiveAndCompressionResumeAtLastLine() async throws {
        let file = name(-90_000)
        files.created = { [now] _, _ in now.addingTimeInterval(-90_000) }
        try write(file, conversation)
        let original = recorder()
        files.onRead = { if $0 > 0 { throw CocoaError(.fileReadNoPermission) } }
        let part = try await original.startImport(sources)
        XCTAssertTrue(part.stopped)
        XCTAssertEqual(part.requests, 9)
        XCTAssertEqual(files.reads, [0, 512 << 10])
        files.onRead = nil
        let suffix = try await original.estimateImport(sources)
        XCTAssertTrue(suffix.stopped)
        XCTAssertEqual(suffix.files, 1)
        let total = try XCTUnwrap(files.metadata(home.appendingPathComponent(file))).size
        XCTAssertTrue((1..<Int64(total)).contains(suffix.bytes))
        try compress(file)
        let archive = home.appendingPathComponent("archived_sessions")
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let url = home.appendingPathComponent(file + ".zst")
        try FileManager.default.moveItem(at: url, to: archive.appendingPathComponent(url.lastPathComponent))
        let next = recorder()
        let result = try await next.startImport(sources)
        XCTAssertFalse(result.stopped)
        XCTAssertEqual([result.tasks, result.requests, result.skippedFiles.count], [1, 18, 0])
        let rows = HistoryDay.joinedSegments(await next.records(in: interval))
        XCTAssertEqual(rows.map { [$0.requests.count, $0.tools.count, $0.marks.count] }, [[9, 9, 2], [9, 9, 2]])
        let after = try await next.estimateImport(sources)
        XCTAssertNotNil(after.completed)
    }

    func testAnImportGoesOnInAFileThatWasCompressedOrContinuedMeanwhile() async throws {
        files.created = { [now] _, _ in now.addingTimeInterval(-90_000) }
        let recorder = recorder(), file = name(-90_000)
        let lines = conversation
        _ = recorder.bind(.codex, home: home)
        let size = try write(file, lines)
        files.onRead = { if $0 > 0 { recorder.stopImport() } }
        var part = try await recorder.startImport(sources)
        XCTAssertTrue(part.stopped); XCTAssertEqual(part.requests, 9)
        let compressed = try compress(file)
        var left = try await recorder.estimateImport(sources)
        XCTAssertTrue(left.stopped); XCTAssertEqual(Int(left.bytes), compressed, "It is decompressed from the start")
        files.reads = []
        files.onRead = { if $0 == 1 << 20 { recorder.stopImport() } }
        part = try await recorder.startImport(sources)
        XCTAssertTrue(part.stopped); XCTAssertEqual(files.reads, [0, 0, 1 << 19, 1 << 20], "One look inside, then all of it")
        try FileManager.default.removeItem(at: home.appendingPathComponent(file + ".zst"))
        try write(file, lines)
        left = try await recorder.estimateImport(sources)
        XCTAssertLessThan(Int(left.bytes), size - (900 << 10))
        files.onRead = nil
        let result = try await recorder.startImport(sources)
        XCTAssertEqual([result.tasks, result.requests, result.skippedFiles.count], [1, 18, 0])
        let rows = HistoryDay.joinedSegments(await recorder.records(in: interval))
        XCTAssertEqual(rows.map { Set($0.requests.values.map(\.speed)) }, [[.fast], [.standard]])
        XCTAssertEqual(rows.map { [$0.requests.count, $0.tools.count, $0.marks.count] }, [[9, 9, 2], [9, 9, 2]])
    }

    func testAFileCompressedAfterTheScanIsStillReadAndADamagedOneIsCounted() async throws {
        files.created = { [now] _, _ in now.addingTimeInterval(-90_000) }
        let recorder = recorder(), file = name(-90_000), first = name(-95_000, UUID().uuidString.lowercased())
        _ = recorder.bind(.codex, home: home)
        try write(first, ["{}"])
        try write(file, conversation)
        var failure: Error?
        files.onRead = { [files] _ in
            guard files.reads.count == 1 else { return }
            do { try self.compress(file) } catch { failure = error }
        }
        let result = try await recorder.startImport(sources)
        XCTAssertNil(failure)
        XCTAssertEqual([result.requests, result.skippedFiles.count], [18, 0])
        let done = try await recorder.estimateImport(sources)
        XCTAssertNotNil(done.completed)

        try await recorder.clear()
        files.onRead = nil
        try FileManager.default.removeItem(at: home.appendingPathComponent(file + ".zst"))
        try write(file, conversation)
        try compress(file, cut: 500_000)
        let cut = try await recorder.startImport(sources)
        XCTAssertTrue((9..<18).contains(cut.requests), "What came before the damage counts")
        XCTAssertEqual(cut.skippedFiles, ["unreadable": 1])
        let after = try await recorder.estimateImport(sources)
        XCTAssertNotNil(after.completed, "Trying again would not help")
    }

    func testChildFirstStagesInheritRunnerAcrossDaysAndRejectIgnoredAndInternalReviews() async throws {
        let ignored = UUID().uuidString.lowercased()
        let run = rollout(-100, "event_msg", #""type":"task_started","turn_id":"t""#)
        let end = rollout(-80, "event_msg", #""type":"task_complete","turn_id":"t""#)
        let tool = rollout(-95, "response_item", #""type":"function_call","name":"Read","call_id":"c","arguments":"SENTINEL""#)
        func child(_ parent: String, _ extra: String = "", model: String = "gpt-6.3-astra") throws {
            let id = UUID().uuidString.lowercased()
            try write("sessions/rollout-\(id).jsonl", [
                rollout(-110, "session_meta", #""id":"\#(id)","parent_thread_id":"\#(parent)","cwd":"/SENTINEL/work"\#(extra)"#),
                rollout(-109, "event_msg", #""type":"thread_settings_applied","thread_id":"\#(id)","thread_settings":{"service_tier":"\#(model == "codex-auto-review" ? "priority" : "default")"}"#),
                run, rollout(-99, "turn_context", #""turn_id":"t","model":"\#(model)""#), tool,
                rollout(-90, "token_usage_record", #""thread_id":"\#(id)","turn_id":"t","response_id":"SENTINEL","usage":{"input_tokens":90,"cached_input_tokens":10,"output_tokens":20}"#),
                rollout(-85, "response_item", #""type":"function_call_output","call_id":"c","output":"SENTINEL""#), end])
        }
        try child(thread)
        try child(thread, #","source":{"subagent":"review"}"#)
        try child(ignored, #","originator":"Codex Pacer""#)
        try child(thread, #","thread_source":"guardian_review""#, model: "codex-auto-review")
        try child(thread, #","thread_source":"guardian_review""#)
        try child(UUID().uuidString.lowercased(), #","source":{"subagent":"review"}"#)
        try write("archived_sessions/rollout-\(ignored).jsonl", [
            rollout(-120, "session_meta", #""id":"\#(ignored)","originator":"Codex Pacer","cwd":"/tmp/zotero-chat/translate""#),
            run, tool, end])
        try write("archived_sessions/rollout-\(thread).jsonl", [
            rollout(-86500, "session_meta", #""id":"\#(thread)","originator":"Codex Pacer","cwd":"/SENTINEL/worktree""#),
            rollout(-86498, "event_msg", #""type":"task_started","turn_id":"root""#),
            rollout(-86490, "event_msg", #""type":"task_complete","turn_id":"root""#)])
        let reader = recorder()
        let result = try await reader.startImport(sources)
        XCTAssertEqual(result.tasks, 1); XCTAssertEqual(result.requests, 3)
        let days = await reader.records(in: interval)
        let joined = HistoryDay.joinedSegments(days)
        XCTAssertEqual(joined.count, 4)
        XCTAssertTrue(days.flatMap { $0.segments.values }.allSatisfy { $0.origin == .delegated })
        XCTAssertTrue(joined.flatMap { $0.requests.values }.allSatisfy { $0.origin == .delegated })
        let guardian = try XCTUnwrap(joined.first(where: \.accountingOnly))
        XCTAssertEqual(guardian.requests.values.first?.speed, .fast)
        XCTAssertTrue(joined.filter { !$0.accountingOnly }.flatMap { $0.requests.values }.allSatisfy { $0.speed == .standard })
        XCTAssertTrue(guardian.tools.isEmpty && guardian.marks.isEmpty); XCTAssertNil(guardian.project)
        let parent = try XCTUnwrap(joined.first { $0.parent == nil })
        XCTAssertTrue(parent.requests.isEmpty)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let a = try HistoryAnalytics(days: days, query: .init(.day, anchor: now.addingTimeInterval(-100)), now: now, calendar: calendar, pricing: .bundled())
        let row = try XCTUnwrap(a.dayPage().tasks.first)
        XCTAssertEqual(row.id, parent.session); XCTAssertEqual(row.project, "worktree")
        XCTAssertEqual(row.origin, .delegated); XCTAssertEqual(row.usage.runningMS, 20000)
        XCTAssertEqual(row.usage.tokens.total, 220); XCTAssertEqual(a.dayPage().summary.usage?.tokens.total, 330)
        XCTAssertEqual(a.taskPage(row.id)?.toolCount, 2)
        XCTAssertFalse(storage.files.values.contains { $0.range(of: Data("SENTINEL".utf8)) != nil })
    }

    func testForeignPrefixAcrossCheckpointCannotReopenTurnOrSupplyQuotaAndDuration() async throws {
        let reader = recorder()
        let reset = Int(now.timeIntervalSince1970) + 3600
        let source = reader.bind(.codex, home: home)
        let window = QuotaWindow(id: "codex/primary", usedPercent: 3, durationMinutes: 300, resetsAt: now.addingTimeInterval(3600))
        source.quota(.init(buckets: [.init(id: "codex", name: nil, plan: nil, windows: [window], credits: nil)],
                           capturedAt: now, accountScope: "SENTINEL", resetCredits: nil))
        let header = rollout(-500, "session_meta", #""id":"\#(thread)","originator":"Codex Pacer","source":{"subagent":"review"}"#)
        let bogus = rollout(-70, "event_msg", #""type":"exec_command_end","duration_ms":35000,"call_id":"SENTINEL""#)
        let quota = rollout(-60, "event_msg", #""type":"token_count","rate_limits":{"primary":{"window_minutes":300,"used_percent":1,"resets_at":\#(reset)}}"#)
        try write("sessions/rollout-\(thread).jsonl", [
            header, rollout(-490, "event_msg", #""type":"task_started","turn_id":"t""#),
            rollout(-480, "session_meta", #""id":"\#(UUID().uuidString)","originator":"Codex Pacer","cwd":"/tmp/SENTINEL""#),
            rollout(-470, "event_msg", #""type":"task_started","turn_id":"copied""#),
            rollout(-465, "ignored", #""content":"\#(String(repeating: "x", count: 800000))""#),
            bogus, quota, rollout(-55, "event_msg", #""type":"task_complete","turn_id":"t""#),
            rollout(-50, "response_item", #""type":"message","thread_id":"\#(thread)","role":"assistant""#), bogus,
            rollout(-40, "event_msg", #""type":"task_started","thread_id":"\#(thread)","turn_id":"new""#),
            rollout(-30, "event_msg", #""type":"exec_command_end","turn_id":"copied","duration_ms":30000,"call_id":"c""#),
            rollout(-25, "event_msg", #""type":"task_complete","thread_id":"\#(UUID().uuidString)","turn_id":"new""#),
            rollout(-20, "event_msg", #""type":"task_complete","turn_id":"new""#)])
        files.onRead = { if $0 > 0 { reader.stopImport() } }
        let stop = try await reader.startImport(sources)
        XCTAssertTrue(stop.stopped); XCTAssertEqual(stop.tasks, 1)
        files.onRead = nil
        let result = try await reader.startImport(sources)
        XCTAssertEqual(result.tasks, 1); XCTAssertEqual(result.requests, 0)
        let days = await reader.records(in: interval)
        XCTAssertTrue(days.flatMap(\.quota).filter(\.rollout).isEmpty)
        let rows = HistoryDay.joinedSegments(days)
        XCTAssertEqual(rows.map(\.last), [now.historyMS - 490000, now.historyMS - 20000])
        XCTAssertEqual(rows.map { $0.marks.map(\.state) }, [[.running], [.running, .completed]])
        XCTAssertTrue(rows.allSatisfy { $0.origin == .delegated && $0.tools.isEmpty && $0.project == nil })
        XCTAssertFalse(storage.files.values.contains { $0.range(of: Data("SENTINEL".utf8)) != nil })
    }

    func testContinueV2DelegatedStageKeepsUsageAndOnlyAddsNewEvidence() async throws {
        let reader = recorder()
        let usage = #"{"input_tokens":100,"cached_input_tokens":80,"output_tokens":20}"#
        try write("sessions/rollout-\(thread).jsonl", [
            rollout(-200, "session_meta", #""id":"\#(thread)","originator":"Codex Pacer","cwd":"/SENTINEL/checkout""#),
            rollout(-100, "event_msg", #""type":"task_started","turn_id":"t""#),
            rollout(-99, "turn_context", #""turn_id":"t","model":"gpt-6.3-astra""#),
            rollout(-95, "event_msg", #""type":"user_message""#),
            rollout(-90, "token_usage_record", #""thread_id":"\#(thread)","turn_id":"t","response_id":"SENTINEL","usage":\#(usage)"#),
            rollout(-90, "ignored", #""text":"\#(String(repeating: "x", count: 800000))""#),
            rollout(-89, "event_msg", #""type":"token_count","info":{"total_token_usage":\#(usage),"last_token_usage":\#(usage)}"#),
            rollout(-80, "response_item", #""type":"function_call","name":"Read","call_id":"c""#),
            rollout(-78, "response_item", #""type":"function_call_output","call_id":"c""#),
            rollout(-75, "event_msg", #""type":"task_complete","turn_id":"t""#)])
        files.onRead = { if $0 > 0 { reader.stopImport() } }
        let stopped = try await reader.startImport(sources)
        XCTAssertTrue(stopped.stopped); XCTAssertEqual(stopped.requests, 1); XCTAssertEqual(stopped.tasks, 1)
        files.onRead = nil
        // Reproduce the old request-only part and old cursor without any v3 fields.
        let stage = try XCTUnwrap(storage.files.keys.first { $0.hasPrefix("stage.") })
        let base = HistoryStore.day(now.historyMS - 100000)
        var part = try HistoryShard.decode(storage.read(stage), base: base)
        let id = try XCTUnwrap(part.segments.keys.first)
        part.segments[id]?.marks.removeAll()
        part.segments[id]?.project = nil
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: HistoryShard.encode(part, base: base)) as? [String: Any])
        var row = try XCTUnwrap(Data(base64Encoded: wire["segments"] as! String))
        row.removeLast(2); row[0] = 14
        wire["version"] = 2; wire["segments"] = row.base64EncodedString()
        storage.files[stage] = try JSONSerialization.data(withJSONObject: wire)
        let journal = try XCTUnwrap(storage.files.keys.first { $0.hasSuffix(".checkpoints") })
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: storage.read(journal)) as? [String: Any])
        var checkpoints = try XCTUnwrap(saved["files"] as? [String: [String: Any]])
        let file = try XCTUnwrap(checkpoints.keys.first)
        var cursor = try XCTUnwrap(checkpoints[file]?["cursor"] as? [String: Any])
        for key in ["owned", "partial", "review", "guardian"] { cursor[key] = nil }
        var pending = try XCTUnwrap(cursor["usage"] as? [String: Any])
        pending["recent"] = nil; cursor["usage"] = pending
        checkpoints[file]?["cursor"] = cursor
        for key in ["owner", "stagedRequests", "countedSession"] { checkpoints[file]?[key] = nil }
        saved["files"] = checkpoints
        var result = try XCTUnwrap(saved["result"] as? [String: Any])
        result["tasks"] = 0; saved["result"] = result
        storage.files[journal] = try JSONSerialization.data(withJSONObject: saved)
        files.reads.removeAll()
        let reload = recorder()
        let resumed = try await reload.startImport(sources)
        XCTAssertEqual(resumed.requests, 1); XCTAssertEqual(resumed.tasks, 1)
        XCTAssertGreaterThan(try XCTUnwrap(files.reads.first), 0)
        let days = await reload.records(in: interval)
        let segment = try XCTUnwrap(HistoryDay.joinedSegments(days).first)
        XCTAssertEqual(segment.origin, .delegated); XCTAssertTrue(segment.partial)
        XCTAssertEqual(segment.marks.map(\.state), [.completed])
        XCTAssertEqual(segment.tools.count, 1); XCTAssertEqual(segment.project, "checkout")
        XCTAssertEqual(segment.requests.count, 1)
        let request = try XCTUnwrap(segment.requests.values.first)
        XCTAssertEqual(request.tokens.total, 120); XCTAssertEqual(request.duration, 5000)
        XCTAssertEqual(request.origin, .delegated); XCTAssertFalse(request.partial); XCTAssertNil(request.ttft)
        let reads = files.reads
        let again = try await reload.startImport(sources)
        XCTAssertEqual(again.requests, 0); XCTAssertEqual(files.reads, reads)
        XCTAssertFalse(storage.files.values.contains { $0.range(of: Data("SENTINEL".utf8)) != nil })
    }

    func testClaudeInvocationAndRunnerKeepSeparateUsageWithMatchingThreadAndTurnIDs() async throws {
        let invocation = reply(-90, id: "same").replacingOccurrences(of: "Read", with: "Bash")
        try write("projects/demo/\(thread).jsonl", [
            prompt(-100), invocation, invocation,
            claude(-83, "user", #""message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"c","content":"SENTINEL runner usage 999999 tokens"}]}"#),
            claude(-80, "result", #""subtype":"success""#)])
        try write("sessions/rollout-\(thread).jsonl", [
            rollout(-100, "session_meta", #""id":"\#(thread)","originator":"Codex Pacer","cwd":"/SENTINEL/worktree""#),
            rollout(-89, "event_msg", #""type":"task_started","turn_id":"turn""#),
            rollout(-86, "token_usage_record", #""thread_id":"\#(thread)","turn_id":"turn","response_id":"same","usage":{"input_tokens":90,"cached_input_tokens":10,"output_tokens":20}"#),
            rollout(-84, "event_msg", #""type":"task_complete","turn_id":"turn""#)])
        let reader = recorder()
        let result = try await reader.startImport(sources)
        XCTAssertEqual(result.tasks, 2); XCTAssertEqual(result.requests, 2)
        let days = await reader.records(in: interval)
        let rows = HistoryDay.joinedSegments(days)
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.parent == nil })
        let caller = try XCTUnwrap(rows.first { $0.provider == .claude })
        let runner = try XCTUnwrap(rows.first { $0.provider == .codex })
        XCTAssertNotEqual(caller.id, runner.id)
        XCTAssertEqual(caller.origin, .direct); XCTAssertEqual(runner.origin, .delegated)
        XCTAssertEqual(caller.tools.values.first?.name, "Bash"); XCTAssertTrue(runner.tools.isEmpty)
        XCTAssertEqual(caller.requests.values.first?.tokens.total, 300)
        XCTAssertEqual(runner.requests.values.first?.tokens.total, 110)
        let query = HistoryQuery(.day, anchor: now.addingTimeInterval(-100))
        let page = try HistoryAnalytics(days: days, query: query, now: now, pricing: .bundled()).dayPage()
        XCTAssertEqual(page.count, 2); XCTAssertEqual(page.summary.usage?.tokens.total, 410)
        XCTAssertEqual(page.summary.usage?.runningMS, 25000)
        XCTAssertFalse(storage.files.values.contains { $0.range(of: Data("SENTINEL".utf8)) != nil })
    }

    func testHeaderOnlyRunnerGroupsSiblingsWithoutInventingAParentTurn() async throws {
        for _ in 0..<2 {
            let child = UUID().uuidString.lowercased()
            try write("sessions/rollout-\(child).jsonl", [
                rollout(-120, "session_meta", #""id":"\#(child)","parent_thread_id":"\#(thread)""#),
                rollout(-110, "event_msg", #""type":"task_started","turn_id":"work""#),
                rollout(-90, "event_msg", #""type":"task_complete","turn_id":"work""#)])
        }
        try write("archived_sessions/rollout-\(thread).jsonl", [
            rollout(-125, "session_meta", #""id":"\#(thread)","originator":"Codex Pacer""#)])
        let reader = recorder()
        let result = try await reader.startImport(sources)
        XCTAssertEqual(result.tasks, 1); XCTAssertEqual(result.requests, 0)
        let days = await reader.records(in: interval)
        let segments = HistoryDay.joinedSegments(days)
        XCTAssertEqual(segments.count, 2)
        let query = HistoryQuery(.day, anchor: now.addingTimeInterval(-120))
        let a = try HistoryAnalytics(days: days, query: query, now: now, pricing: .bundled())
        let row = try XCTUnwrap(a.dayPage().tasks.first)
        XCTAssertEqual(row.id, segments.first?.parent); XCTAssertEqual(row.origin, .delegated)
        XCTAssertEqual(a.dayPage().count, 1); XCTAssertEqual(row.usage.runningMS, 20000)
        XCTAssertTrue(try XCTUnwrap(a.taskPage(row.id)).messages.isEmpty)
    }
}

extension HistoryImportTests {
    func testWorkflowAgentsImportUnderTheirSession() async throws {
        let path = "projects/demo/\(thread)"
        try write(path + ".jsonl", [prompt(-10), reply(-8, id: "one")])
        try write(path + "/subagents/workflows/wf_run/agent-child.jsonl", [prompt(-9, child: true), reply(-7, id: "two", child: true)])
        let recorder = recorder()
        let result = try await recorder.startImport(sources)
        XCTAssertEqual(result.requests, 2)
        let segments = HistoryDay.joinedSegments(await recorder.records(in: interval))
        let root = try XCTUnwrap(segments.first { $0.parent == nil })
        let agent = try XCTUnwrap(segments.first { $0.parent != nil })
        XCTAssertEqual(agent.parent, root.session)
        XCTAssertEqual(agent.requests.count, 1)
    }

    func testRemoteClaudeMirrorAndItsAgentsStayOutOfLocalImport() async throws {
        let path = "projects/demo/\(thread)"
        try write(path + ".jsonl", [prompt(-10), reply(-8, id: "one")])
        try write(path + "/subagents/agent-child.jsonl", [prompt(-9, child: true), reply(-7, id: "two", child: true)])
        let source = HistoryImportSources(homes: [.claude: [home]], files: files, excludedClaude: { [thread] _ in [thread] })
        let result = try await recorder().startImport(source)
        XCTAssertEqual(result.requests, 0)
    }
}
