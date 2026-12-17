import XCTest
@testable import PacerCore

/// Fixture clocks can precede the wall clock of the temporary directory.
final class HistoryImportTestFiles: PlatformFileSystem, @unchecked Sendable {
    var created: (URL, Date) -> Date? = { _, modified in modified.addingTimeInterval(-86400) }
    var reads: [UInt64] = []
    var limits: [Int] = []
    var onRead: ((UInt64) throws -> Void)?
    let fs = TestFileSystem()
    func entries(in directory: URL) throws -> [URL] { try fs.entries(in: directory) }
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
        XCTAssertTrue(root.requests.values.allSatisfy { $0.duration == nil && $0.timing == .unavailable })
        XCTAssertEqual(root.compactions.first?.trigger, .manual)
        XCTAssertEqual(root.marks.last?.state, .completed); XCTAssertTrue(root.partial)
        let work = HistoryWork(root, root: root.session, project: nil, gaps: days.flatMap { $0.gaps[.claude] ?? [] })
        XCTAssertEqual(work.running.reduce(0) { $0 + $1.count }, 45000)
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
            + [count(-970, reset + 3000, "pro", 50)])
        let input = HistoryImportSources(homes: [.codex: [home]], files: files, currentCycles: [.codex: history])
        let result = try await recorder.startImport(input)
        XCTAssertEqual(result.unlinkedCycles["conflict"], 1)
        let days = await recorder.records(in: interval)
        let rows = HistoryDay.joinedSegments(days)
        XCTAssertEqual(rows.count, 2)
        let delegated = try XCTUnwrap(rows.first(where: \.accountingOnly))
        XCTAssertTrue(delegated.marks.isEmpty && delegated.tools.isEmpty)
        XCTAssertNil(delegated.project); XCTAssertNil(delegated.requests.values.first?.scope)
        let task = try XCTUnwrap(rows.first { !$0.accountingOnly })
        XCTAssertEqual(task.requests.count, 3)
        XCTAssertTrue(task.requests.values.allSatisfy { $0.scope != nil && $0.timing == .unavailable && $0.tokens.reasoning == 10 })
        XCTAssertEqual(task.compactions.count, 1); XCTAssertEqual(task.marks.last?.state, .completed)
        XCTAssertEqual(task.tools.values.first?.end, now.historyMS - 190000)
        let work = HistoryWork(task, root: task.session, project: nil, gaps: [])
        XCTAssertEqual(work.running.reduce(0) { $0 + $1.count }, 840000)
        let samples = days.flatMap(\.quota)
        XCTAssertEqual(samples.filter(\.rollout).count, 3)
        XCTAssertEqual(Set(samples.compactMap(\.plan)).count, 2)
        XCTAssertEqual(samples.filter { !$0.rollout && $0.at < now.historyMS }.count, 1)
        XCTAssertEqual(Set(samples.map(\.scope)).count, 1)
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
        files.onRead = { [files] _ in if files.reads.count == 2 { throw CocoaError(.fileReadUnknown) } }
        let result = try await next.startImport(sources)
        files.onRead = nil
        XCTAssertEqual(result.requests, 1)
        XCTAssertEqual(result.skippedFiles["unreadable"], 1)
        let days = await next.records(in: interval)
        XCTAssertEqual(HistoryDay.joinedSegments(days).first?.last, now.historyMS - 70000)
    }

    func testHistoryCodexJoinWithPairedUsageAcrossResume() async throws {
        let recorder = recorder(), source = recorder.bind(.codex, home: home)
        let path = "sessions/2026/12/17/rollout-\(thread).jsonl"
        let usage = #"{"input_tokens":100,"cached_input_tokens":80,"output_tokens":20,"reasoning_output_tokens":7}"#
        try write(path, [
            #"{"timestamp":"\#(stamp(-200))","type":"session_meta","payload":{"id":"\#(thread)","cwd":"/tmp/project"}}"#,
            #"{"timestamp":"\#(stamp(-100))","type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}}"#,
            #"{"timestamp":"\#(stamp(-99))","type":"turn_context","payload":{"turn_id":"turn","model":"gpt-6.3-astra"}}"#,
            #"{"timestamp":"\#(stamp(-90))","type":"token_usage_record","payload":{"turn_id":"turn","thread_id":"\#(thread)","response_id":"SENTINEL-id","usage":\#(usage)}}"#,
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
        XCTAssertEqual(task.requests.count, 1)
        XCTAssertEqual(task.requests.values.first?.model, "gpt-6.3-astra")
        XCTAssertEqual(task.marks.last?.state, .completed)
        XCTAssertEqual(HistoryWork(task, root: task.session, project: nil, gaps: []).running.reduce(0) { $0 + $1.count }, 105000)
        XCTAssertFalse(storage.files.values.contains { $0.range(of: Data("SENTINEL".utf8)) != nil })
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
        var lines = [line(-420, "session_meta", #""id":"\#(thread)","originator":"Codex Desktop""#),
                     line(-410, "event_msg", #""type":"task_started","turn_id":"t""#),
                     line(-409, "turn_context", #""turn_id":"t","model":"gpt-6.3-astra""#),
                     request(-400, -1)]
        lines += Array(repeating: padding, count: 520)
        for i in 0...11 {
            let t = (i - 6) * 60
            lines.append(request(t - 1, i))
            lines.append(line(t, "event_msg", #""type":"token_count","rate_limits":{"limit_id":"codex","plan_type":"pro","secondary":{"window_minutes":10080,"used_percent":\#(i),"resets_at":\#(reset + i % 3)}}"#))
            if i == 3 { lines += Array(repeating: line(t, "event_msg", #""type":"agent_message""#), count: 520) }
        }
        try write("sessions/2026/12/15/rollout-\(thread).jsonl", lines)
        let result = try await recorder.startImport(sources)
        XCTAssertTrue(result.unlinkedCycles.isEmpty)
        let days = await recorder.records(in: interval)
        let readings = days.flatMap(\.quota).filter(\.rollout)
        XCTAssertEqual(readings.count, 12)
        let scope = try XCTUnwrap(readings.first?.scope)
        let requests = HistoryDay.joinedSegments(days).flatMap { $0.requests.values }
        XCTAssertEqual(requests.count, 13)
        XCTAssertTrue(requests.allSatisfy { $0.scope == scope })
        let query = HistoryQuery(.day, anchor: now, provider: .codex)
        let data = try await recorder.analytics(query, now: now)
        let cycle = try XCTUnwrap(data.weekly(.codex)?.cycles.last)
        XCTAssertEqual(cycle.spans.count, 10)
        let full = try HistoryAnalytics(days: days, query: query, now: now, pricing: .bundled())
        XCTAssertEqual(cycle.spans.map(\.weight.raw), full.weekly(.codex)?.cycles.last?.spans.map(\.weight.raw))
        XCTAssertLessThan(data.work.reduce(0) { $0 + $1.segment.requests.count }, requests.count)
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
            claude(-60, "system", #""subtype":"compact_boundary","compactMetadata":{"trigger":"auto"}"#),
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
        XCTAssertEqual(task.requests.count, 1); XCTAssertEqual(task.compactions.count, 1)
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
