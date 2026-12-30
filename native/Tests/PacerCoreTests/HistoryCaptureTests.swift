import XCTest
@testable import PacerCore

final class HistoryCaptureTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let thread = "019a0000-0000-7000-8000-000000000099"
    private var interval: DateInterval { .init(start: start, duration: 3600) }
    private func home() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SENTINEL-path-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func checkPrivacy(_ files: HistoryMemoryFiles, days: [HistoryDay]) throws {
        var csv = Data()
        try HistoryCSV.export(days, in: interval) { _, part in csv.append(part) }
        for data in Array(files.files.values) + [csv] {
            XCTAssertNil(data.range(of: Data("SENTINEL".utf8)))
            XCTAssertNil(data.range(of: Data(thread.utf8)))
        }
    }
    func testLocalCodexReplayRequestPairAndVerifiedRolloutQuota() async throws {
        let root = home(), folder = root.appendingPathComponent("sessions/2027/01/15")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-2027-01-15T08-00-00-\(thread).jsonl")
        let files = HistoryMemoryFiles(), recorder = HistoryRecorder(storage: files, clock: { [start] in start })
        let source = recorder.bind(.codex, home: root)
        let reset = start.addingTimeInterval(30_000)
        let w = QuotaWindow(id: "codex/primary", usedPercent: 39, durationMinutes: 10080, resetsAt: reset)
        source.quota(.init(buckets: [.init(id: "codex", name: nil, plan: nil, windows: [w], credits: nil)],
                           capturedAt: start, accountScope: "SENTINEL-account", resetCredits: nil))
        let format = ISO8601DateFormatter()
        var data = Data()
        func append(_ sec: Double, _ type: String, _ payload: [String: Any]) throws {
            data += try JSONSerialization.data(withJSONObject: ["type": type, "payload": payload,
                "timestamp": format.string(from: start.addingTimeInterval(sec))])
            data.append(10)
        }
        try append(0, "session_meta", ["id": thread, "cwd": "/SENTINEL-path/demo", "title": "SENTINEL-title", "originator": "Codex Desktop"])
        try append(0, "event_msg", ["type": "thread_settings_applied", "thread_id": thread,
                                   "thread_settings": ["service_tier": "priority", "instructions": "SENTINEL"]])
        try append(1, "event_msg", ["type": "task_started", "turn_id": "turn"])
        try append(2, "turn_context", ["model": "gpt-6.3-astra", "turn_id": "turn"])
        try append(3, "response_item", ["type": "message", "role": "user", "content": "SENTINEL-prompt"])
        try append(5, "response_item", ["type": "message", "role": "assistant", "content": "SENTINEL-response"])
        let usage = ["input_tokens": 280000, "cached_input_tokens": 220000, "cache_write_input_tokens": 600,
                     "output_tokens": 200, "reasoning_output_tokens": 80, "total_tokens": 280200]
        let limits: [String: Any] = ["limit_id": "codex", "primary": ["window_minutes": 10080, "used_percent": 40,
                                     "resets_at": Int(reset.timeIntervalSince1970)], "credits": "SENTINEL-credentials"]
        let count: [String: Any] = ["type": "token_count", "info": ["last_token_usage": usage,
            "total_token_usage": usage, "model_context_window": 400000] as [String: Any], "rate_limits": limits]
        try append(6, "event_msg", count)
        try append(7, "token_usage_record", ["turn_id": "turn", "thread_id": thread, "response_id": "r", "usage": usage])
        try append(8, "event_msg", count)
        try append(9, "response_item", ["type": "function_call", "name": "exec_command", "call_id": "call",
                                       "arguments": #"{"cmd":"SENTINEL-command"}"#])
        try append(11, "response_item", ["type": "function_call_output", "call_id": "call", "output": "SENTINEL-output"])
        try append(12, "event_msg", ["type": "task_complete", "turn_id": "turn", "time_to_first_token_ms": 1200])
        try data.write(to: file)
        try CodexHookFixture.announce([file], home: root, turn: "turn", at: start)
        let reader = LocalActivityReader()
        for _ in 0..<2 {
            _ = await reader.read(home: root, now: start.addingTimeInterval(13), phaseAwareRate: true, history: source)
            await reader.reset()
        }
        await recorder.flush()
        let days = await recorder.records(in: interval)
        let s = try XCTUnwrap(days.first?.segments.values.first)
        XCTAssertEqual(s.project, "demo"); XCTAssertEqual(s.requests.count, 1)
        let r = try XCTUnwrap(s.requests.values.first)
        XCTAssertEqual(r.speed, .fast)
        XCTAssertEqual(r.model, "gpt-6.3-astra"); XCTAssertEqual(r.tokens.input, 59400)
        XCTAssertEqual(r.tokens.total, 280200); XCTAssertEqual(r.tokens.output, 200)
        XCTAssertFalse(r.partial); XCTAssertEqual(r.firstOutput, .reported)
        XCTAssertEqual(r.ttft, 1200); XCTAssertEqual(r.capacity, 400000)
        XCTAssertEqual(s.tools.values.first?.name, "exec_command")
        XCTAssertEqual(s.marks.last?.state, .completed)
        XCTAssertEqual(days.flatMap(\.quota).map(\.used), [39,40,40])
        try checkPrivacy(files, days: days)
    }

    func testDelegatedLocalTaskWithoutLedgerSurvivesReloadAndCountsOnce() async throws {
        let root = home(), folder = root.appendingPathComponent("sessions/2027/01/15")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-2027-01-15T08-00-00-\(thread).jsonl")
        var data = Data()
        func line(_ seconds: Double, _ type: String, _ payload: [String: Any]) throws {
            data += try JSONSerialization.data(withJSONObject: ["type": type, "payload": payload,
                "timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(seconds))])
            data.append(10)
        }
        try line(0, "session_meta", ["id": thread, "originator": ClaudeCodexDelegation.originator,
            "cwd": "/SENTINEL-worktree/checkout", "title": "SENTINEL-label"])
        try line(1, "event_msg", ["type": "task_started", "turn_id": "t"])
        try line(2, "turn_context", ["model": "gpt-6.3-astra", "turn_id": "t"])
        try line(3, "response_item", ["type": "message", "role": "user", "content": "SENTINEL-brief"])
        try line(4, "response_item", ["type": "function_call", "name": "exec_command", "arguments": "SENTINEL-command", "call_id": "call"])
        let usage = ["input_tokens": 100, "cached_input_tokens": 20, "output_tokens": 60, "total_tokens": 160]
        let limits = ["primary": ["window_minutes": 10080, "used_percent": 43, "resets_at": Int(start.timeIntervalSince1970) + 90000]]
        try line(5, "event_msg", ["type": "token_count", "info": ["last_token_usage": usage,
            "total_token_usage": usage, "model_context_window": 400000] as [String: Any], "rate_limits": limits])
        let exact: [String: Any] = ["thread_id": thread, "turn_id": "t", "response_id": "SENTINEL-id", "usage": usage]
        try line(5, "token_usage_record", exact)
        try line(5, "token_usage_record", exact)
        try line(6, "response_item", ["type": "function_call_output", "call_id": "call", "output": "SENTINEL-output"])
        try line(7, "event_msg", ["type": "task_complete", "turn_id": "t", "time_to_first_token_ms": 800])
        try data.write(to: file)
        try CodexHookFixture.announce([file], home: root, turn: "t", at: start)
        let files = HistoryMemoryFiles(), recorder = HistoryRecorder(storage: files, clock: { [start] in start })
        let source = recorder.bind(.codex, home: root)
        let window = QuotaWindow(id: "codex/primary", usedPercent: 42, durationMinutes: 10080, resetsAt: start.addingTimeInterval(90000))
        source.quota(.init(buckets: [.init(id: "codex", name: nil, plan: nil, windows: [window], credits: nil)],
                           capturedAt: start, accountScope: "SENTINEL", resetCredits: nil))
        _ = await LocalActivityReader().read(home: root, now: start.addingTimeInterval(8), phaseAwareRate: true, history: source)
        await recorder.flush()
        let recorded = await recorder.records(in: interval)
        XCTAssertNotNil(recorded.first?.segments.values.first?.requests.values.first?.scope)
        let reload = HistoryRecorder(storage: files, clock: { [start] in start })
        let days = await reload.records(in: interval)
        let s = try XCTUnwrap(days.first?.segments.values.first)
        XCTAssertEqual(s.project, "checkout"); XCTAssertEqual(s.origin, .delegated)
        XCTAssertEqual(s.marks.map(\.state), [.running, .completed])
        XCTAssertEqual(s.requests.count, 1)
        XCTAssertEqual(s.tools.count, 1)
        let tool = try XCTUnwrap(s.tools.values.first)
        XCTAssertEqual(tool.name, "exec_command")
        XCTAssertEqual(tool.start, start.historyMS + 4000); XCTAssertEqual(tool.end, start.historyMS + 6000)
        XCTAssertEqual(recorded.flatMap(\.quota).map(\.used), [42, 43])
        let r = try XCTUnwrap(s.requests.values.first)
        XCTAssertEqual(r.origin, .delegated); XCTAssertEqual(r.model, "gpt-6.3-astra")
        XCTAssertEqual(r.tokens.total, 160); XCTAssertNotNil(r.duration)
        XCTAssertEqual(r.ttft, 800); XCTAssertFalse(r.accountingOnly)
        let analytics = try HistoryAnalytics(days: days, query: .init(.day, anchor: start), now: interval.end, pricing: .bundled())
        let day = analytics.dayPage()
        XCTAssertEqual(day.count, 1); XCTAssertEqual(day.summary.usage?.tokens.total, 160)
        let row = try XCTUnwrap(day.tasks.first)
        XCTAssertEqual(row.origin, .delegated); XCTAssertEqual(row.transport, .local)
        XCTAssertEqual(row.result, .completed); XCTAssertEqual(row.project, "checkout")
        XCTAssertEqual(row.usage.runningMS, 6000); XCTAssertNotNil(row.rate.median)
        let detail = try XCTUnwrap(analytics.taskPage(row.id))
        XCTAssertEqual(detail.task.origin, .delegated); XCTAssertEqual(detail.toolCount, 1)
        XCTAssertEqual(detail.requests.first?.context, 160); XCTAssertEqual(detail.requests.first?.capacity, 400000)
        XCTAssertEqual(detail.messages.count, 1)
        var tasks = Data(), requests = Data()
        try HistoryCSV.export(days, in: interval) { table, part in
            if table == .tasks { tasks += part }
            if table == .requests { requests += part }
        }
        XCTAssertEqual(String(decoding: tasks, as: UTF8.self).components(separatedBy: "\r\n").count, 3)
        XCTAssertTrue(String(decoding: requests, as: UTF8.self).contains(#""false","delegated","codex""#))
        XCTAssertNil(try JSONEncoder().encode(day).range(of: Data("SENTINEL".utf8)))
        try checkPrivacy(files, days: days)
    }

    /// Codex writes a reply's counter only once its tools are done.
    func testAReplyIsRecordedOnceHoweverLongItsToolRuns() async throws {
        let root = home(), folder = root.appendingPathComponent("sessions/2027/01/15")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-2027-01-15T08-00-00-\(thread).jsonl")
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [start] in start })
        let source = recorder.bind(.codex, home: root), reader = LocalActivityReader(), format = ISO8601DateFormatter()
        var data = Data(), total = 0
        func append(_ sec: Double, _ type: String, _ payload: [String: Any]) throws {
            data += try JSONSerialization.data(withJSONObject: ["type": type, "payload": payload,
                "timestamp": format.string(from: start.addingTimeInterval(sec))])
            data.append(10)
        }
        let usage = ["input_tokens": 90, "cached_input_tokens": 10, "output_tokens": 20, "total_tokens": 110]
        func reply(_ sec: Double, _ id: String) throws {
            try append(sec - 1, "response_item", ["type": "function_call", "name": "exec_command", "call_id": id])
            try append(sec, "token_usage_record", ["turn_id": "turn", "thread_id": thread, "response_id": id, "usage": usage])
        }
        func counter(_ sec: Double, _ id: String) throws {
            total += 20
            try append(sec, "response_item", ["type": "function_call_output", "call_id": id])
            try append(sec, "event_msg", ["type": "token_count", "info": ["last_token_usage": usage, "total_token_usage": ["output_tokens": total]]])
        }
        func read(_ sec: Double) async throws {
            try data.write(to: file)
            _ = await reader.read(home: root, now: start.addingTimeInterval(sec), phaseAwareRate: true, history: source)
        }
        try append(0, "session_meta", ["id": thread, "cwd": "/tmp/demo", "originator": "Codex Desktop"])
        try append(0, "event_msg", ["type": "thread_settings_applied", "thread_id": thread, "thread_settings": ["service_tier": "fast"]])
        try append(1, "event_msg", ["type": "task_started", "turn_id": "turn"])
        try append(2, "turn_context", ["model": "gpt-6.3-astra", "turn_id": "turn"])
        try reply(5, "short"); try counter(8, "short")
        try reply(10, "long")
        try data.write(to: file)
        try CodexHookFixture.announce([file], home: root, turn: "turn", at: start)
        try await read(11)
        try append(12, "event_msg", ["type": "thread_settings_applied", "thread_id": thread, "thread_settings": ["service_tier": "default"]])
        try counter(130, "long"); try reply(132, "next")
        try await read(133)
        try counter(180, "next")
        try await read(181)
        await recorder.flush()
        let requests = await recorder.records(in: interval).flatMap { $0.segments.values }.flatMap { $0.requests.values }
        XCTAssertEqual(requests.map { ($0.at - start.historyMS) / 1000 }.sorted(), [5, 10, 132])
        XCTAssertEqual(requests.map(\.speed), [.fast, .fast, .fast])
        XCTAssertEqual(requests.compactMap(\.tokens.total), [110, 110, 110])
    }
    func testCodexSpeedIsCapturedAtTurnStartEvenOnAttachAndAfterASkip() async throws {
        let root = home(), folder = root.appendingPathComponent("sessions/2027/01/15")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-2027-01-15T08-00-00-\(thread).jsonl")
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [start] in start })
        let source = recorder.bind(.codex, home: root), reader = LocalActivityReader()
        let format = ISO8601DateFormatter()
        var data = Data()
        func append(_ sec: Double, _ type: String, _ payload: [String: Any]) throws {
            data += try JSONSerialization.data(withJSONObject: ["type": type, "payload": payload,
                "timestamp": format.string(from: start.addingTimeInterval(sec))])
            data.append(10)
        }
        func settings(_ sec: Double, _ tier: Any, owner: String? = nil) throws {
            try append(sec, "event_msg", ["type": "thread_settings_applied", "thread_id": owner ?? thread,
                                          "thread_settings": ["service_tier": tier]])
        }
        func begin(_ sec: Double, _ turn: String) throws {
            try append(sec, "event_msg", ["type": "task_started", "turn_id": turn, "thread_id": thread])
            try append(sec, "turn_context", ["turn_id": turn, "model": "gpt-6.2-astra"])
        }
        func reply(_ sec: Double, _ turn: String) throws {
            try append(sec, "token_usage_record", ["turn_id": turn, "thread_id": thread, "response_id": "r\(sec)",
                       "usage": ["input_tokens": 80, "cached_input_tokens": 20, "output_tokens": 10]])
        }
        func read(_ sec: Double) async throws {
            try data.write(to: file)
            _ = await reader.read(home: root, now: start.addingTimeInterval(sec), history: source)
        }
        try append(-120, "session_meta", ["id": thread, "originator": "Codex Desktop"])
        try settings(-110, "fast")
        try settings(-109, "default", owner: "019a0000-0000-7000-8000-000000000088")
        try begin(-100, "long")
        try settings(-80, "default")
        data += Data(repeating: 32, count: 600_000) + Data([10])
        try reply(1, "long")
        try data.write(to: file)
        try CodexHookFixture.announce([file], home: root, turn: "long", at: start)
        try await read(2)
        try reply(3, "long")
        try begin(4, "ordinary")
        try settings(5, "priority")
        try append(6, "turn_context", ["turn_id": "ordinary"])
        try reply(7, "ordinary")
        try begin(8, "quick")
        try reply(9, "quick")
        try await read(10)
        // The new turn starts in the skipped bytes, just outside the tail.
        try settings(11, "ultrafast")
        try begin(12, "after")
        data += Data(repeating: 32, count: (8 << 20) + 100) + Data([10])
        try reply(13, "after")
        try settings(14, NSNull())
        try begin(15, "unknown")
        try reply(16, "unknown")
        try await read(17)
        let days = await recorder.records(in: interval)
        let requests = HistoryDay.joinedSegments(days).flatMap { $0.requests.values }.sorted { $0.at < $1.at }
        XCTAssertEqual(requests.map(\.speed), [.fast, .fast, .standard, .fast, .ultrafast, .unspecified])
    }

    func testCodexAppendOverEightMiBMarksAGapWithoutRepairingOrReplayingHistory() async throws {
        let root = home(), folder = root.appendingPathComponent("sessions/2027/01/15")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-2027-01-15T08-00-00-\(thread).jsonl")
        let files = HistoryMemoryFiles(), recorder = HistoryRecorder(storage: files, clock: { [start] in start })
        let source = recorder.bind(.codex, home: root), reader = LocalActivityReader()
        func line(_ offset: Double, _ type: String, _ payload: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(offset)),
                                                      "type": type, "payload": payload]) + Data([10])
        }
        try (line(-120, "session_meta", ["id": thread, "originator": "Codex Desktop"]) +
             line(-100, "event_msg", ["type": "task_started", "turn_id": "old"]) +
             line(-10, "event_msg", ["type": "task_complete", "turn_id": "old"]) +
             line(0, "event_msg", ["type": "thread_settings_applied", "thread_id": thread, "thread_settings": ["service_tier": "fast"]]) +
             line(1, "event_msg", ["type": "task_started", "turn_id": "live"])).write(to: file)
        try CodexHookFixture.announce([file], home: root, turn: "live", at: start)
        _ = await reader.read(home: root, now: start.addingTimeInterval(2), history: source)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: line(3, "response_item", ["type": "function_call", "name": "Bash", "call_id": "skipped"]))
        try handle.write(contentsOf: Data(repeating: 32, count: 8 << 20) + Data([10]))
        try handle.write(contentsOf: line(4, "turn_context", ["turn_id": "live"]))
        try handle.write(contentsOf: line(4, "response_item", ["type": "function_call", "name": "Read", "call_id": "kept"]))
        try handle.write(contentsOf: line(4, "token_usage_record", ["turn_id": "live", "thread_id": thread,
            "response_id": "late", "usage": ["output_tokens": 10]]))
        try handle.close()
        _ = await reader.read(home: root, now: start.addingTimeInterval(5), metricsOnly: true, history: source)
        let days = await recorder.records(in: interval)
        XCTAssertEqual(days.first?.segments.count, 1)
        let segment = try XCTUnwrap(days.first?.segments.values.first)
        XCTAssertTrue(segment.incomplete)
        XCTAssertEqual(segment.requests.values.first?.speed, .fast)
        XCTAssertEqual(segment.tools.values.compactMap(\.name), ["Read"])
        XCTAssertEqual(days.first?.gaps[.codex]?.last, start.historyMS + 5000)
        // Only the skipped bytes are lost: the turn is still followed and still running.
        XCTAssertEqual(segment.marks.map(\.state), [.running, .gap, .running])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let page = try HistoryAnalytics(days: days, query: .init(.day, anchor: start), now: start.addingTimeInterval(6),
                                        calendar: calendar, pricing: .bundled()).dayPage()
        XCTAssertEqual(page.tasks.first?.result, .running)
    }

    func testCodexReadsAnAppendWithALongOutputWhole() async throws {
        // A screenshot or a long output in one append hides neither the turn's ending nor what follows it.
        for (ends, size) in [(true, 150_000), (false, 150_000), (true, 7 << 20)] {
            let root = home(), folder = root.appendingPathComponent("sessions/2027/01/15")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("rollout-2027-01-15T08-00-00-\(thread).jsonl")
            let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [start] in start })
            let source = recorder.bind(.codex, home: root), reader = LocalActivityReader()
            func line(_ offset: Double, _ type: String, _ payload: [String: Any]) throws -> Data {
                try JSONSerialization.data(withJSONObject: ["timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(offset)),
                                                          "type": type, "payload": payload]) + Data([10])
            }
            try (line(-120, "session_meta", ["id": thread, "originator": "Codex Desktop"]) +
                 line(1, "event_msg", ["type": "task_started", "turn_id": "live"])).write(to: file)
            try CodexHookFixture.announce([file], home: root, turn: "live", at: start)
            _ = await reader.read(home: root, now: start.addingTimeInterval(2), history: source)
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            if ends { try handle.write(contentsOf: line(3, "event_msg", ["type": "task_complete", "turn_id": "live"])) }
            try handle.write(contentsOf: line(4, "event_msg", ["type": "task_started", "turn_id": "next"]))
            try handle.write(contentsOf: Data(repeating: 32, count: size) + Data([10]))
            for n in 1...2 {
                try handle.write(contentsOf: line(4 + Double(n), "response_item", ["type": "message", "role": "assistant"]))
                try handle.write(contentsOf: line(4 + Double(n), "token_usage_record", ["thread_id": thread, "turn_id": "next",
                    "response_id": "r\(n)", "usage": ["input_tokens": 100, "cached_input_tokens": 90, "output_tokens": 10]]))
            }
            try handle.close()
            _ = await reader.read(home: root, now: start.addingTimeInterval(7), metricsOnly: true, history: source)
            let days = await recorder.records(in: interval), turns = HistoryDay.joinedSegments(days).sorted { $0.start < $1.start }
            XCTAssertEqual(turns.map { $0.marks.map(\.state) }, [ends ? [.running, .completed] : [.running], [.running]])
            XCTAssertEqual(turns.last?.requests.values.map(\.partial), [false, false])
            XCTAssertEqual(days.first?.gaps[.codex], [start.historyMS])
        }
    }

    func testCodexTurnThatEndedInTheUnreadTailIsNotMarkedRunningAgain() async throws {
        // A read of a long rollout, at launch or after a large append, starts inside its last turn. Everything
        // it finds there was already written, the turn's ending included.
        for (followed, ends) in [(false, true), (false, false), (true, true), (true, false)] {
            let root = home(), folder = root.appendingPathComponent("sessions/2027/01/15")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("rollout-2027-01-15T08-00-00-\(thread).jsonl")
            let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [start] in start })
            let source = recorder.bind(.codex, home: root), reader = LocalActivityReader()
            func line(_ offset: Double, _ type: String, _ payload: [String: Any]) throws -> Data {
                try JSONSerialization.data(withJSONObject: ["timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(offset)),
                                                          "type": type, "payload": payload]) + Data([10])
            }
            // Followed: the turn starts after the source and ends in a later append. Otherwise it predates the source.
            let began = followed ? 1.0 : -60, wrote = followed ? 3.0 : -20
            let head = try line(-120, "session_meta", ["id": thread, "originator": "Codex Desktop"]) +
                line(began, "event_msg", ["type": "task_started", "turn_id": "t"])
            var tail = try Data(repeating: 32, count: followed ? 8 << 20 : 600_000) + Data([10]) +
                line(wrote, "turn_context", ["turn_id": "t"]) +
                line(wrote, "event_msg", ["type": "item_completed", "thread_id": thread, "turn_id": "t"])
            if ends { tail += try line(wrote + 1, "event_msg", ["type": "task_complete", "turn_id": "t"]) }
            try CodexHookFixture.announce([file], home: root, turn: "t", at: start.addingTimeInterval(began))
            try (followed ? head : head + tail).write(to: file)
            _ = await reader.read(home: root, now: start.addingTimeInterval(2), history: source)
            if followed {
                try (head + tail).write(to: file)
                _ = await reader.read(home: root, now: start.addingTimeInterval(5), metricsOnly: true, history: source)
            }
            let marks = HistoryDay.joinedSegments(await recorder.records(in: interval)).flatMap(\.marks)
            if ends {
                XCTAssertEqual(marks.map(\.state), followed ? [.running, .completed] : [])
                XCTAssertEqual(marks.last?.at, followed ? start.historyMS + 4000 : nil)
            } else {
                XCTAssertEqual(marks.first.map { $0.at }, start.historyMS + (followed ? 1000 : 0))
                XCTAssertEqual(marks.last?.state, .running)
            }
        }
    }

    func testCodexConversationFirstNamedAtItsEndIsRecordedFromItsStart() async throws {
        // An automation's hooks name its conversation only when the turn ends, with more log than a first read takes.
        let root = home(), folder = root.appendingPathComponent("sessions/2027/01/15")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-2027-01-15T08-00-01-\(thread).jsonl")
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [start] in start })
        let source = recorder.bind(.codex, home: root), reader = LocalActivityReader()
        func line(_ offset: Double, _ type: String, _ payload: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(offset)),
                                                      "type": type, "payload": payload]) + Data([10])
        }
        func call(_ offset: Double, _ name: String) throws -> Data {
            try line(offset, "response_item", ["type": "function_call", "name": name, "call_id": name])
        }
        _ = await reader.read(home: root, now: start, history: source)
        try (line(1, "session_meta", ["id": thread, "originator": "Codex Desktop"]) +
             line(1, "event_msg", ["type": "task_started", "turn_id": "t"]) + call(2, "Bash") +
             Data(repeating: 32, count: 600_000) + Data([10]) + call(3, "Read") +
             line(4, "event_msg", ["type": "task_complete", "turn_id": "t"])).write(to: file)
        try CodexHookFixture.announce([file], home: root, event: "Stop", turn: "t", at: start.addingTimeInterval(4))
        _ = await reader.read(home: root, now: start.addingTimeInterval(5), history: source)
        let days = await recorder.records(in: interval)
        let segment = try XCTUnwrap(HistoryDay.joinedSegments(days).first)
        XCTAssertEqual(segment.marks, [.init(at: start.historyMS + 1000, state: .running), .init(at: start.historyMS + 4000, state: .completed)])
        XCTAssertEqual(segment.tools.values.compactMap(\.name).sorted(), ["Bash", "Read"])
        XCTAssertFalse(segment.partial)
    }

    func testClaudeDiscontinuityAfterTheTurnEndedKeepsItsEnding() async throws {
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [start] in start })
        let source = recorder.bind(.claude, home: home())
        var state = ClaudeActivityState()
        state.history = HistoryBatch()
        state.historySince = source.since
        func send(_ kind: String, _ offset: Int) {
            let record: [String: Any] = ["kind": kind, "sessionId": thread, "origin": "transcript",
                "promptId": "p", "itemId": "call", "at": start.timeIntervalSince1970 + Double(offset)]
            state.consume(ClaudeActivityRecord.encode(record)!, now: start.addingTimeInterval(15), attaching: false)
        }
        send("prompt", 1); send("toolStart", 2); send("stopVerified", 3); send("discontinuity", 5)
        source.submit(try XCTUnwrap(state.history))
        let days = await recorder.records(in: interval)
        let segment = try XCTUnwrap(HistoryDay.joinedSegments(days).first)
        XCTAssertEqual(segment.marks.last?.state, .completed)
        XCTAssertFalse(segment.marks.contains { $0.state == .gap })
        XCTAssertEqual(days.first?.gaps[.claude]?.last, start.historyMS + 5000)
    }

    func testClaudeHistoryAttachRunningFinishedAndQuit() async throws {
        for ending in [-1, 0, 10] {
            let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [start] in start })
            let source = recorder.bind(.claude, home: home())
            var state = ClaudeActivityState()
            state.history = HistoryBatch()
            state.historySince = source.since
            func send(_ kind: String, _ offset: Int) {
                let record: [String: Any] = ["kind": kind, "sessionId": thread, "origin": "transcript",
                    "promptId": "p", "itemId": "call", "at": start.timeIntervalSince1970 + Double(offset)]
                state.consume(ClaudeActivityRecord.encode(record)!, now: start.addingTimeInterval(15), attaching: offset < 0)
            }
            send("prompt", -30)
            if ending < 0 { send("stopVerified", -1) }
            state.finalizeHistoricalBaseline(now: start)
            if ending >= 0 { send("toolStart", 4) }
            if ending > 0 { send("stopVerified", ending) }
            source.submit(try XCTUnwrap(state.history))
            try await checkAttach(recorder, ending: ending)
        }
    }

    func testCodexHistoryAttachRunningFinishedAndQuit() async throws {
        for ending in [-1, 0, 10] {
            let root = home(), folder = root.appendingPathComponent("sessions/2027/01/15")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("rollout-2027-01-15T08-00-00-\(thread).jsonl")
            let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [start] in start })
            let source = recorder.bind(.codex, home: root), reader = LocalActivityReader()
            func line(_ offset: Double, _ kind: String, _ payload: [String: String]) throws -> Data {
                try JSONSerialization.data(withJSONObject: ["timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(offset)),
                    "type": kind, "payload": payload]) + Data([10])
            }
            let stop = ["type": "task_complete", "turn_id": "t"]
            var log = try line(-40, "session_meta", ["id": thread]) + line(-30, "event_msg", ["type": "task_started", "turn_id": "t"])
            if ending < 0 { log += try line(-1, "event_msg", stop) }
            try log.write(to: file)
            try CodexHookFixture.announce([file], home: root, turn: "t", at: start)
            _ = await reader.read(home: root, now: start, history: source)
            if ending >= 0 {
                let handle = try FileHandle(forWritingTo: file)
                try handle.seekToEnd()
                try handle.write(contentsOf: line(4, "response_item", ["type": "function_call", "name": "Read", "call_id": "c"]))
                if ending > 0 { try handle.write(contentsOf: line(10, "event_msg", stop)) }
                try handle.close()
                _ = await reader.read(home: root, now: start.addingTimeInterval(15), history: source)
            }
            try await checkAttach(recorder, ending: ending)
        }
    }

    private func checkAttach(_ recorder: HistoryRecorder, ending: Int) async throws {
        await recorder.flush()
        let days = await recorder.records(in: interval)
        let segments = HistoryDay.joinedSegments(days)
        if ending < 0 { XCTAssertTrue(segments.isEmpty); return }
        let s = try XCTUnwrap(segments.first)
        XCTAssertTrue(s.partial)
        XCTAssertEqual(s.marks.filter { $0.state == .running }, [.init(at: start.historyMS, state: .running)])
        let work = HistoryWork(s, root: s.session, project: nil, gaps: [])
        XCTAssertEqual(work.running, [start.historyMS..<(start.historyMS + max(4, ending) * 1000)])
    }

    func testClaude118RepeatedBlocksAndLateExactSpan() async throws {
        let files = HistoryMemoryFiles(), recorder = HistoryRecorder(storage: files, clock: { [start] in start })
        let source = recorder.bind(.claude, home: home())
        var state = ClaudeActivityState()
        state.history = HistoryBatch()
        func send(_ kind: String, _ seconds: Double, _ fields: [String: Any] = [:]) {
            var row: [String: Any] = ["kind": kind, "sessionId": thread, "promptId": "p", "at": start.timeIntervalSince1970 + seconds, "origin": "hook"]
            row.merge(fields) { _, new in new }
            state.consume(ClaudeActivityRecord.encode(row)!, now: start.addingTimeInterval(250))
        }
        send("prompt", 0)
        let format = ISO8601DateFormatter()
        for i in 1...118 {
            let at = start.addingTimeInterval(Double(i * 2))
            let usage: [String: Any] = ["input_tokens": 101, "cache_read_input_tokens": 100000,
                "cache_creation_input_tokens": 5000, "cache_creation": ["ephemeral_1h_input_tokens": 4900, "ephemeral_5m_input_tokens": 100],
                "speed": "fast", "output_tokens": 80, "inference_geo": "SENTINEL-geo"]
            let content: [[String: Any]] = [["type": "text", "text": "SENTINEL-response"]]
            let message: [String: Any] = ["model": "claude-haiku-5-5", "id": "m\(i)", "usage": usage,
                                           "content": content, "stop_reason": "end_turn"]
            let bytes = try JSONSerialization.data(withJSONObject: ["type": "assistant", "timestamp": format.string(from: at),
                "sessionId": thread, "promptId": "p", "requestId": "r\(i)", "message": message, "sessionTitle": "SENTINEL-title"])
            let fields = try XCTUnwrap(ClaudeTranscriptFields(bytes))
            let rows = ClaudeActivityRecord.transcript(fields, sessionID: thread, history: true)
            for row in rows + rows { state.consume(row, now: at) }
            state.releaseCompletedRequests(now: at)
        }
        send("request", 236, ["origin": "telemetry", "requestId": "r118", "outputTokens": 81, "durationMs": 1800,
                             "startedAt": start.timeIntervalSince1970 + 234.2, "ttftMs": 200])
        send("toolStart", 237, ["itemId": "t"])
        send("approval", 238, ["itemId": "t"])
        send("toolEnd", 239, ["itemId": "t"])
        send("stopVerified", 240, ["origin": "transcript"])
        source.submit(try XCTUnwrap(state.history))
        await recorder.flush()
        let days = await recorder.records(in: interval)
        let segment = try XCTUnwrap(days.first?.segments.values.first)
        XCTAssertEqual(segment.requests.count, 118)
        XCTAssertEqual(segment.requests.values.filter { $0.duration != nil }.count, 118)
        let exact = try XCTUnwrap(segment.requests.values.first { $0.timing == .reported })
        XCTAssertEqual(exact.tokens.total, 105182); XCTAssertEqual(exact.tokens.write5m, 100)
        XCTAssertEqual(exact.tokens.write1h, 4900); XCTAssertEqual(exact.speed, .fast)
        XCTAssertEqual(exact.ttft, 200); XCTAssertEqual(exact.generation, 1600)
        XCTAssertEqual(segment.tools.count, 1)
        XCTAssertTrue(segment.marks.contains { $0.state == .waitingForUser })
        XCTAssertEqual(segment.marks.last?.state, .completed)
        try checkPrivacy(files, days: days)
    }

    func testCodexCompactionTriggerAndDuplicateBoundary() throws {
        let raw: [String: Any] = ["v": 1, "hook": 1, "event": "PreCompact", "turn": "t", "thread": thread,
                                  "at": start.timeIntervalSince1970, "trigger": "auto"]
        let hook = try XCTUnwrap(CodexHookEvent.decode(JSONSerialization.data(withJSONObject: raw)))
        var a = SessionActivity(id: thread, sessionID: thread), batch = HistoryBatch(), cursor = CodexHistoryCursor()
        cursor.pendingHooks = [hook]
        func emit(_ type: String, _ payload: [String: Any], _ seconds: Double) {
            let row: [String: Any] = ["type": type, "payload": payload,
                "timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(seconds))]
            a.consume(row); cursor.consume(row, activity: a, since: start.historyMS, into: &batch)
        }
        emit("event_msg", ["type": "task_started", "turn_id": "t"], 0)
        emit("compacted", ["turn_id": "t"], 1)
        emit("event_msg", ["type": "item_completed", "thread_id": thread, "turn_id": "t",
                           "item": ["type": "ContextCompaction"]], 2)
        let triggers = batch.rows.compactMap { row -> HistoryTrigger? in
            if case let .compact(c) = row.fact { return c.trigger }
            return nil
        }
        XCTAssertEqual(triggers, [.automatic])
    }

    /// Imports have no hooks. /compact runs as a turn of its own, so a turn that called a tool was compacted by Codex.
    func testCodexCompactionWithoutAHookIsAutomaticOnceItsTurnCalledATool() {
        var a = SessionActivity(id: thread, sessionID: thread), batch = HistoryBatch(), cursor = CodexHistoryCursor()
        func emit(_ type: String, _ payload: [String: Any], _ seconds: Double) {
            let row: [String: Any] = ["type": type, "payload": payload,
                "timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(seconds))]
            a.consume(row); cursor.consume(row, activity: a, since: start.historyMS, into: &batch)
        }
        func call(_ id: String, _ seconds: Double) {
            emit("response_item", ["type": "function_call", "name": "read", "call_id": id], seconds)
        }
        emit("event_msg", ["type": "task_started", "turn_id": "one"], 0)
        emit("compacted", [:], 1)
        call("a", 20)
        emit("compacted", [:], 40)
        // An import that stops within the turn goes on from its saved state.
        let saved = cursor.resume
        cursor = CodexHistoryCursor(); cursor.restore(saved, turn: "one")
        emit("compacted", [:], 60)
        emit("event_msg", ["type": "task_complete", "turn_id": "one"], 70)
        emit("event_msg", ["type": "task_started", "turn_id": "two"], 80)
        emit("response_item", ["type": "message", "role": "assistant"], 81)
        emit("compacted", [:], 82)
        let triggers = batch.rows.compactMap { row -> HistoryTrigger? in
            if case let .compact(c) = row.fact { return c.trigger }
            return nil
        }
        XCTAssertEqual(triggers, [.unknown, .automatic, .automatic, .unknown])
    }

    func testDeepSeekStepCostBackgroundAndBaseline() async throws {
        let files = HistoryMemoryFiles(), recorder = HistoryRecorder(storage: files, clock: { [start] in start })
        var state = DeepSeekActivityState()
        state.historySource = recorder.bind(.deepseek, home: home())
        func send(_ i: Int, _ event: DeepSeekLogEvent, historical: Bool = false) {
            state.consume(.init(seq: i, at: start.addingTimeInterval(Double(i)), event: event),
                          session: thread, attaching: historical, now: start.addingTimeInterval(20))
        }
        send(0, .turnStart(1), historical: true); send(1, .turnEnd(turn: 1, outcome: .completed), historical: true)
        send(2, .turnStart(2)); send(3, .stepStart(turn: 2, step: 1))
        send(6, .response(.init(turn: 2, step: 1, model: "deepseek-flash",
            usage: .init(input: 42, cacheRead: 18000, cacheWrite: 500, output: 100),
            firstChunkAt: start.addingTimeInterval(4), lastChunkAt: start.addingTimeInterval(6), hasText: true,
            hasReasoning: false, toolCalls: 1)))
        send(7, .toolCall(turn: 2, call: "c", kind: .search(queries: 1)))
        guard case .tool(let opening) = state.history?.rows.last?.fact else { return XCTFail("Missing tool call") }
        XCTAssertNil(opening.costNanoCNY)
        send(8, .jobStarted(id: "j", owner: thread, rootCall: "c"))
        send(9, .toolResult(call: "c"))
        guard case .tool(let result) = state.history?.rows.last?.fact else { return XCTFail("Missing tool result") }
        XCTAssertEqual(result.end, start.addingTimeInterval(9).historyMS)
        XCTAssertEqual(result.costNanoCNY, 5_000_000)
        send(10, .turnEnd(turn: 2, outcome: .completed))
        send(11, .jobSettled(id: "j", owner: thread))
        _ = state.finishSettledWaits(now: start.addingTimeInterval(35))
        state.publishHistory(); await recorder.flush()
        let days = await recorder.records(in: interval)
        XCTAssertEqual(days.flatMap { $0.segments.values }.count, 1)
        let s = try XCTUnwrap(days.first?.segments.values.first)
        XCTAssertEqual(s.requests.values.first?.ttft, 1000); XCTAssertNotNil(s.requests.values.first?.costNanoCNY)
        XCTAssertEqual(s.tools.count, 2); XCTAssertEqual(s.tools.values.compactMap(\.costNanoCNY), [5000000])
        XCTAssertEqual(s.marks.map(\.state), [.running, .waitingForBackground, .completed])
        try checkPrivacy(files, days: days)
    }
}

extension HistoryCaptureTests {
    func testLiveRunnerAndUnmarkedChildIgnoreAncestorAndResumeAsOneRoot() async throws {
        let root = home(), folder = root.appendingPathComponent("sessions/2027/01/15")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let child = UUID().uuidString.lowercased()
        let runner = folder.appendingPathComponent("rollout-2027-01-15T08-00-00-\(thread).jsonl")
        let worker = folder.appendingPathComponent("rollout-2027-01-15T08-00-02-\(child).jsonl")
        func line(_ at: Int, _ type: String, _ fields: String) -> String {
            let stamp = ISO8601DateFormatter().string(from: start.addingTimeInterval(Double(at)))
            return #"{"type":"\#(type)","timestamp":"\#(stamp)","payload":{\#(fields)}}"#
        }
        let meta = line(0, "session_meta", #""id":"\#(thread)","originator":"Codex Pacer","cwd":"/SENTINEL/root""#)
        let begin = line(1, "event_msg", #""type":"task_started","turn_id":"first""#)
        try ([meta, begin,
              line(9, "event_msg", #""type":"task_complete","turn_id":"first""#),
              line(10, "event_msg", #""type":"task_started","turn_id":"resume""#),
              line(15, "event_msg", #""type":"task_complete","turn_id":"resume""#)]
            .joined(separator: "\n") + "\n").write(to: runner, atomically: false, encoding: .utf8)
        try ([meta, begin,
              line(2, "response_item", #""type":"function_call","name":"SENTINEL","call_id":"foreign""#),
              line(3, "session_meta", #""id":"\#(child)","parent_thread_id":"\#(thread)","cwd":"/SENTINEL/child""#),
              line(4, "event_msg", #""type":"task_started","turn_id":"work""#),
              line(5, "response_item", #""type":"function_call","call_id":"call","name":"Read""#),
              line(6, "response_item", #""type":"function_call_output","call_id":"call","output":"SENTINEL""#),
              line(7, "event_msg", #""type":"task_complete","turn_id":"work""#)]
            .joined(separator: "\n") + "\n").write(to: worker, atomically: false, encoding: .utf8)
        try CodexHookFixture.announce([worker, runner], home: root, at: start)
        let files = HistoryMemoryFiles(), recorder = HistoryRecorder(storage: files, clock: { [start] in start })
        let source = recorder.bind(.codex, home: root)
        _ = await LocalActivityReader().read(home: root, now: start.addingTimeInterval(16), history: source)
        await recorder.flush()
        let days = await recorder.records(in: interval)
        let segments = HistoryDay.joinedSegments(days)
        XCTAssertEqual(segments.count, 3)
        XCTAssertTrue(segments.allSatisfy { $0.origin == .delegated && $0.requests.isEmpty })
        XCTAssertEqual(segments.flatMap { $0.tools.values }.compactMap(\.name), ["Read"])
        let a = try HistoryAnalytics(days: days, query: .init(.day, anchor: start), now: interval.end, pricing: .bundled())
        XCTAssertEqual(a.dayPage().count, 1)
        let row = try XCTUnwrap(a.dayPage().tasks.first)
        XCTAssertEqual(row.project, "root"); XCTAssertEqual(row.origin, .delegated)
        XCTAssertEqual(row.usage.runningMS, 13000)
        XCTAssertEqual(a.taskPage(row.id)?.messages.count, 2)
        try checkPrivacy(files, days: days)
    }

    func testRunnerUnownedTailCannotAttachInferCompletionOrAcceptHooks() throws {
        var a = SessionActivity(id: thread), batch = HistoryBatch(), cursor = CodexHistoryCursor()
        func read(_ type: String, _ p: [String: Any], _ second: Double) {
            let value: [String: Any] = ["timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(second)),
                                        "type": type, "payload": p]
            a.consume(value)
            cursor.live(value, activity: a, since: start.historyMS, into: &batch)
        }
        read("session_meta", ["id": thread, "originator": ClaudeCodexDelegation.originator], -5)
        read("event_msg", ["type": "task_started", "turn_id": "t"], -4)
        XCTAssertTrue(cursor.owns(a))
        cursor.skip()
        read("response_item", ["type": "function_call", "name": "SENTINEL", "call_id": "x"], 1)
        read("event_msg", ["type": "task_complete", "turn_id": "t", "duration_ms": 5000], 2)
        XCTAssertFalse(cursor.owns(a)); XCTAssertTrue(batch.rows.isEmpty)
        read("session_meta", ["id": UUID().uuidString, "originator": ClaudeCodexDelegation.originator], 3)
        read("event_msg", ["type": "task_started", "turn_id": "copied"], 4)
        read("compacted", [:], 5)
        XCTAssertFalse(cursor.owns(a)); XCTAssertTrue(batch.rows.isEmpty)
        read("event_msg", ["type": "task_started", "thread_id": thread, "turn_id": "owned"], 6)
        read("event_msg", ["type": "task_complete", "turn_id": "owned"], 7)
        XCTAssertEqual(batch.rows.map(\.origin), [.delegated, .delegated])
        XCTAssertTrue(batch.rows.allSatisfy { $0.turn == "owned" })
    }

    func testRunnerFollowedAgainAfterSkipMarksItsStateAfterTheSkip() {
        var a = SessionActivity(id: thread), batch = HistoryBatch(), cursor = CodexHistoryCursor()
        func read(_ type: String, _ p: [String: Any], _ second: Double) {
            let value: [String: Any] = ["timestamp": ISO8601DateFormatter().string(from: start.addingTimeInterval(second)),
                                        "type": type, "payload": p]
            a.consume(value)
            cursor.live(value, activity: a, since: start.historyMS, into: &batch)
        }
        read("session_meta", ["id": thread, "originator": ClaudeCodexDelegation.originator], 0)
        read("event_msg", ["type": "task_started", "turn_id": "t"], 1)
        cursor.skip(at: start.addingTimeInterval(3))
        read("event_msg", ["type": "item_completed", "thread_id": thread, "turn_id": "t"], 2)
        cursor.settle(a, since: start.historyMS, into: &batch)
        read("event_msg", ["type": "task_complete", "turn_id": "t"], 4)
        cursor.settle(a, since: start.historyMS, into: &batch)
        let states = batch.rows.compactMap { row -> String? in
            guard case .state(let state) = row.fact else { return nil }
            return "\(state)@\(row.at - start.historyMS)"
        }
        XCTAssertEqual(states, ["running@1000", "running@3001", "completed@4000"])
    }
}

extension HistoryCaptureTests {
    func testClaudeTurnThatEndedBeforeTheBaselineIsNotMarkedRunningAgain() throws {
        // A source start reads the hooks first, which only saw the stop attempt, then the registry's word that the
        // conversation is open, stamped now. The transcript after them says whether the turn ended.
        for (remote, ends) in [(true, true), (true, false), (false, true), (false, false)] {
            var state = remote ? ClaudeActivityState(sourceID: "fixture", sourceName: "SENTINEL") : ClaudeActivityState()
            state.beginRemoteHistory(since: start.historyMS)
            func row(_ kind: String, _ origin: String, _ offset: Double, historical: Bool = true) -> [String: Any] {
                ["kind": kind, "origin": origin, "sessionId": thread, "promptId": "turn", "itemId": "item",
                 "at": start.timeIntervalSince1970 + offset, "historical": historical]
            }
            let rows = [row("prompt", "hook", -60), row("stopRequested", "hook", -30), row("registrationStarted", "reader", 1, historical: false),
                        ends ? row("stopVerified", "transcript", -29) : row("thinking", "transcript", -20)]
            state.consume(try JSONSerialization.data(withJSONObject: ["kind": "claudeBatch", "records": rows, "baselineFinal": true]),
                          now: start.addingTimeInterval(2))
            XCTAssertEqual(state.activities.map(\.phase), [ends ? .completed : .running])
            let states = try XCTUnwrap(state.history).rows.compactMap { row -> String? in
                guard case .state(let state) = row.fact else { return nil }
                return "\(state)@\(row.at - start.historyMS)"
            }
            XCTAssertEqual(states, ends ? [] : ["running@0"])
        }
    }

    func testClaudeTurnStillRunsWhenItsLongTranscriptIsReadFromTheEnd() async throws {
        // Starting Pacer during a long conversation skips all but the end of its transcript. The hooks still
        // follow the turn, so it runs on unless what was read holds its ending.
        for ends in [false, true] {
            let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [start] in start })
            let source = recorder.bind(.claude, home: home())
            var state = ClaudeActivityState()
            state.history = HistoryBatch()
            state.historySince = source.since
            func row(_ kind: String, _ origin: String, _ offset: Double, historical: Bool = true) -> [String: Any] {
                ["kind": kind, "origin": origin, "sessionId": thread, "promptId": "turn", "itemId": "item",
                 "at": start.timeIntervalSince1970 + offset, "historical": historical]
            }
            let rows = [row("prompt", "hook", -60), row("toolStart", "hook", -20), row("discontinuity", "reader", 1, historical: false)] +
                (ends ? [row("stopVerified", "transcript", -10)] : [])
            for (batch, now) in [(rows, 2.0), (ends ? [] : [row("toolStart", "hook", 4, historical: false)], 5)] {
                state.consume(try JSONSerialization.data(withJSONObject: ["kind": "claudeBatch", "records": batch, "baselineFinal": true]),
                              now: start.addingTimeInterval(now))
            }
            source.submit(try XCTUnwrap(state.history))
            let days = await recorder.records(in: interval)
            let marks = HistoryDay.joinedSegments(days).flatMap(\.marks)
            XCTAssertEqual(marks.map(\.state), ends ? [.gap] : [.running, .gap, .running])
            let page = try HistoryAnalytics(days: days, query: .init(.day, anchor: start), now: start.addingTimeInterval(6), pricing: .bundled()).dayPage()
            XCTAssertEqual(page.tasks.map(\.result), ends ? [] : [.running])
        }
    }

    func testClaudeRemoteTicketMatchesLocalFactsAfterSplitReadAndLateTelemetry() async throws {
        let files = HistoryMemoryFiles(), recorder = HistoryRecorder(storage: files, clock: { [start] in start })
        let source = recorder.bind(.claude, home: home())
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.claude])
        let target = RemoteActivityTarget(id: "remote-ssh-discovered:fixture", name: "SENTINEL-host", alias: "fixture", home: "")
        let connection = factory.connect(target, id: UUID())
        let attached = await connection.attach(.claude, root: String(repeating: "a", count: 64), version: 1)
        let ticket = try XCTUnwrap(attached)
        var local = ClaudeActivityState(), remote = ClaudeActivityState(sourceID: target.id, sourceName: target.name)
        var mirror = ClaudeActivityState()
        mirror.history = HistoryBatch()
        mirror.setExcludedSessionIDs([thread])
        local.history = HistoryBatch()
        local.historySince = source.since
        remote.beginRemoteHistory(since: ticket.since)
        remote.setExcludedSessionIDs([thread])
        func batch(_ rows: [[String: Any]], final: Bool = true) throws {
            let data = try JSONSerialization.data(withJSONObject: ["kind": "claudeBatch", "records": rows, "baselineFinal": final])
            let now = start.addingTimeInterval(20)
            local.consume(data, now: now)
            remote.consume(data, now: now)
            mirror.consume(data, now: now)
            source.submit(try XCTUnwrap(local.history))
            ticket.submit(try XCTUnwrap(remote.history))
            remote.history = HistoryBatch()
            local.history = HistoryBatch()
        }
        func row(_ kind: String, _ offset: Int, _ fields: [String: Any] = [:]) -> [String: Any] {
            ["origin": "transcript", "kind": kind, "sessionId": thread, "promptId": "SENTINEL-turn",
             "at": start.timeIntervalSince1970 + Double(offset), "title": "SENTINEL-title", "path": "SENTINEL-path",
             "arguments": "SENTINEL-args", "prompt": "SENTINEL-prompt", "command": "SENTINEL-command", "text": "SENTINEL-response",
             "output": "SENTINEL-output", "scope": "SENTINEL-scope", "host": "SENTINEL-host", "account": "SENTINEL-account"]
                .merging(fields) { _, new in new }
        }
        func block(_ id: String, _ offset: Int, tool: Bool) -> [String: Any] {
            row("modelBlock", offset, ["requestId": id, "messageId": "m-" + id, "outputTokens": 80,
                "toolIds": tool ? ["SENTINEL-tool"] : [], "historyModel": "claude-haiku-5-5", "input": 101, "read": 100000,
                "write": 5000, "write1h": 4900, "write5m": 100, "speed": tool ? "fast" : "standard", "terminal": true])
        }
        try batch([row("metadata", 0, ["project": "demo", "model": "claude-haiku-5-5"]), row("prompt", 0),
                   block("SENTINEL-one", 1, tool: true)], final: false)
        try batch([block("SENTINEL-one", 2, tool: true), block("SENTINEL-one", 2, tool: true),
                   row("toolStart", 2, ["itemId": "SENTINEL-tool", "historyTool": "Bash", "isBackground": true])], final: false)
        try batch([])
        XCTAssertEqual([local, remote].map { $0.activities.first?.speedMode }, [.fast, .fast], "A row goes by its latest reply")
        let settled = HistoryDay.joinedSegments(await recorder.records(in: interval))
        XCTAssertEqual(settled.count, 2)
        XCTAssertTrue(settled.allSatisfy { $0.requests.values.first?.duration == 2000 })
        try batch([row("toolEnd", 4, ["itemId": "SENTINEL-tool", "historyEnd": true]),
                   row("compactBoundary", 5, ["trigger": "auto", "preTokens": 90000, "contextUsed": 100]),
                   block("SENTINEL-two", 6, tool: false), row("stopVerified", 7)])
        try batch([row("request", 2, ["origin": "telemetry", "requestId": "SENTINEL-one", "outputTokens": 81,
            "startedAt": start.timeIntervalSince1970 + 0.2, "durationMs": 1800, "ttftMs": 200])])
        XCTAssertEqual([local, remote].map { $0.activities.first?.speedMode }, [.standard, .standard])
        XCTAssertTrue(mirror.history?.rows.isEmpty == true)
        XCTAssertEqual(remote.activities.first?.title, "SENTINEL-title")
        XCTAssertEqual(remote.activities.first?.project, "demo")
        connection.close()
        await recorder.flush()
        let days = await recorder.records(in: interval)
        let rows = HistoryDay.joinedSegments(days)
        let a = try XCTUnwrap(rows.first { $0.host == nil }), b = try XCTUnwrap(rows.first { $0.host != nil })
        XCTAssertEqual(b.host, ticket.host)
        XCTAssertEqual(b.transport, .ssh)
        XCTAssertNotEqual(a.session, b.session)
        XCTAssertEqual(a.marks, b.marks)
        XCTAssertEqual(b.marks.last?.state, .completed)
        XCTAssertEqual(a.compactions, b.compactions)
        XCTAssertEqual(b.compactions, [.init(at: start.historyMS + 5000, trigger: .automatic, before: 90000, after: 100)])
        XCTAssertEqual(b.project, "demo")
        XCTAssertEqual(b.requests.count, 2)
        XCTAssertEqual(b.tools.count, 1)
        for segment in [a,b] {
            let exact = try XCTUnwrap(segment.requests.values.first { $0.timing == .reported })
            XCTAssertEqual(exact.tokens, .init(input: 101, read: 100000, write: 5000, write5m: 100, write1h: 4900, output: 81))
            XCTAssertEqual(exact.ttft, 200)
            XCTAssertEqual(exact.generation, 1600)
            XCTAssertEqual(exact.speed, .fast)
            XCTAssertEqual(exact.context, 105181)
            XCTAssertNil(exact.scope)
            let observed = try XCTUnwrap(segment.requests.values.first { $0.timing == .observed })
            XCTAssertEqual(observed.duration, 2000)
            XCTAssertEqual(observed.speed, .standard)
            let tool = try XCTUnwrap(segment.tools.values.first)
            XCTAssertEqual(tool.mode, .background)
            XCTAssertEqual(tool.name, "Bash")
            XCTAssertEqual(tool.start, start.historyMS + 2000)
            XCTAssertEqual(tool.end, start.historyMS + 4000)
        }
        try checkPrivacy(files, days: days)
    }
}
