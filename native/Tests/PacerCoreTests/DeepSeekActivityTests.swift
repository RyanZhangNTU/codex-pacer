#if canImport(PacerMacSupport)
import PacerMacSupport
#else
@testable import PacerEngineSupport
#endif
import XCTest
@testable import PacerCore

final class DeepSeekActivityTests: XCTestCase {
    private let session = "11111111-2222-4333-8444-555555555555"
    /// Tuesday 2026-10-27 10:00 in Beijing, inside the morning peak.
    private let peak = Date(timeIntervalSince1970: 1_793_066_400)
    private var key: String { AgentProvider.deepseek.activityID(sessionID: session) }
    /// Frames as Harness appends them: a header and an open step, then a response and its end.
    private let opening = Data(base64Encoded: "KLUv/WRCAN0FACILJCBAa6sDOMsVMmq/zdtikXbdhXVLIbH4kVZqUH1nFD3MgYemSepUyfvGJqkbarasOVH6wm3CI2QbjwUy9tAg9cG+EyyMW2ZwxZvzUcES6vb2F0Tn9CpHYOA7h4xlcInjLfZYUJxoJQlCBACSegfalx0qTiPOWivgIAiyjlJKnXSacy6FV3B6YVyMj1b/NawbARAAXgkCvAMJA5mREElVweNxJGZueLWHZVZQCkGC0AKzcBn73KJtaQL7UWPk")!
    private let closing = Data(base64Encoded: "KLUv/WQ7AmUNABbZSiMwa6wDQduvkGtvgCw8ZAn3XbDix4kFSVwYlHgfgDpYGKQ4BD4AQQBCAAZfDNwI6/24H2RPj6D8Y0Xu+ZSsP0n7j/XtbU9KKUUdGEYJNOxw/YRI1hV4Pp0Tdk52BPTbnm7O/TrHhv4jCMOaRRiMoTzMNu6pVqdOiMGI0dsGDRtFlk9vzI2eRyFji0DMMzK3r0tubgHK+PSIG3R8vT0HMUnhfHLqFwkFQSLtObk9kbWoQ482mGNZ9nyqSi1LtA37SXE7eXBoywpusGVLU5isz8cQXDSNz/2x6FN9Y9TDODyIAYSyIAilaRAm2UMAtdY3bo6iA7IH57JMBgKepA1Q3x7HuF+PBcz2kdSp9Y3pnnuaJnG+SDxdQfD0hMGTo5SSlEqaUhalJpJqXTBwNCBQomEIyQeAYlSTA5Sn5e21tG1lELVQkyFWATFRbLAFIJLcQDie04XMrSRr0hLKBTB6Lm+3XnBprbdL94uYQznQCQfY9eeCN/9zwjdS/UXbbfz9fN0zjizKis2uzLJ2o1lgEeEyljohR8H4mdirtVyAtB96qjgC4txTLV4G3P8VVg==")!

    /// Harness writes keys in a fixed order, which the baseline parser relies on.
    private func json(_ value: Any) -> String {
        switch value {
        case let pairs as KeyValuePairs<String, Any>: "{" + pairs.map { "\"\($0.key)\":" + json($0.value) }.joined(separator: ",") + "}"
        case let list as [Any]: "[" + list.map(json).joined(separator: ",") + "]"
        default: String(decoding: try! JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
        }
    }
    private func line(_ type: String, seq: Int, at offset: Double, _ data: KeyValuePairs<String, Any>) -> Data {
        Data(json(["type": type, "seq": seq, "time": (peak.timeIntervalSince1970 + offset) * 1000, "data": data] as KeyValuePairs<String, Any>).utf8)
    }
    private func response(step: Int, at offset: Double, output: Int, tool: Bool = false, model: String = "deepseek-flash") -> Data {
        let start = Int((peak.timeIntervalSince1970 + offset - 1.5) * 1000), at = Int((peak.timeIntervalSince1970 + offset) * 1000)
        let blocks = tool ? #"[{"type":"reasoning","signature":"x"},{"type":"tool-call"}]"# : #"[{"type":"text"}]"#
        return Data(("""
        {"type":"assistant/message","seq":\(10 + step),"time":\(at),"data":{"turn":1,"step":\(step),"message":{"role":"assistant",\
        "content":[{"type":"text","text":"PRIVATE_ANSWER"}],"source":{"kind":"model","provider":"deepseek-account","model":"\(model)",\
        "replayState":{"blocks":\(blocks)}},"id":"9a6f2bcb-a9c6-4a16-9927-52787f4bf06d"},\
        "usage":{"inputTokens":1000,"outputTokens":\(output),"cacheReadTokens":4000,"cacheWriteTokens":0,"totalTokens":5000},\
        "stream":[{"type":"chunk","time":\(start),"chunk":{"type":"block-start"}},\
        {"type":"text-chunks","time0":\(start + 250),"dt":[100,150],"texts":["PRIVATE","_","TEXT"]},\
        {"type":"chunk","time":\(start + 1400),"chunk":{"type":"finish"}}]},"surfaceOp":"append"}
        """).utf8)
    }
    private func feed(_ state: inout DeepSeekActivityState, _ lines: [Data], attaching: Bool = false, now: Date? = nil) {
        for raw in lines {
            guard let record = DeepSeekSessionLog.parse(raw, light: attaching) else { continue }
            state.consume(record, session: session, attaching: attaching, now: now ?? peak.addingTimeInterval(120))
        }
    }
    private var header: Data {
        Data(json(["type": "session", "version": 4, "id": "session-" + session, "createdAt": Int(peak.timeIntervalSince1970 * 1000),
            "cwd": "/Users/fixture/Projects/demo-app", "delegationDepth": 0] as KeyValuePairs<String, Any>).utf8)
    }

    func testParserKeepsLifecycleAndNumbersButNeverText() throws {
        let full = try XCTUnwrap(DeepSeekSessionLog.parse(response(step: 1, at: 3, output: 300)))
        guard case .response(let value) = full.event else { return XCTFail("not a response") }
        XCTAssertEqual(value.usage, DeepSeekUsage(input: 1000, cacheRead: 4000, output: 300))
        XCTAssertEqual(value.model, "deepseek-flash")
        XCTAssertEqual(value.firstChunkAt?.timeIntervalSince1970 ?? 0, peak.timeIntervalSince1970 + 1.75, accuracy: 0.001)
        XCTAssertEqual(value.lastChunkAt?.timeIntervalSince1970 ?? 0, peak.timeIntervalSince1970 + 2.9, accuracy: 0.001)
        XCTAssertTrue(value.hasText)
        XCTAssertFalse(String(describing: full).contains("PRIVATE"))
        // A baseline read skips the stream but keeps usage and model.
        let light = try XCTUnwrap(DeepSeekSessionLog.parse(response(step: 1, at: 3, output: 300), light: true))
        guard case .response(let quick) = light.event else { return XCTFail("not a response") }
        XCTAssertEqual(quick.usage, value.usage); XCTAssertEqual(quick.model, "deepseek-flash"); XCTAssertNil(quick.firstChunkAt)
        let call = try XCTUnwrap(DeepSeekSessionLog.parse(line("tool/call", seq: 8, at: 4, ["turn": 1, "step": 1, "callId": "call_1",
            "name": "bash", "arguments": "{\"command\":\"PRIVATE_COMMAND\"}"])))
        XCTAssertEqual(call.event, .toolCall(turn: 1, call: "call_1", kind: .other))
        let result = try XCTUnwrap(DeepSeekSessionLog.parse(line("tool/result", seq: 9, at: 5, ["turn": 1, "step": 1,
            "message": ["role": "tool", "toolCallId": "call_1", "content": "PRIVATE_OUTPUT", "isError": false] as KeyValuePairs<String, Any>])))
        XCTAssertEqual(result.event, .toolResult(call: "call_1"))
        let header = try XCTUnwrap(DeepSeekSessionLog.parse(header))
        XCTAssertEqual(header.event, .header(.init(session: session, createdAt: peak, project: "demo-app", parent: nil)))
        // Only version 4 logs are read.
        XCTAssertNil(DeepSeekSessionLog.parse(Data(#"{"type":"session","version":5,"id":"session-11111111-2222-4333-8444-555555555555","createdAt":1793066400000}"#.utf8)))
    }

    func testServerSearchReadsOnlyTheEnvelope() throws {
        let raw = line("web/deepseek-search-llm-request", seq: 12, at: 3, ["query": "PRIVATE_QUERY"])
        let expected = DeepSeekLogRecord(seq: 12, at: peak.addingTimeInterval(3), event: .serverSearch)
        for light in [false, true] {
            XCTAssertEqual(DeepSeekSessionLog.parse(raw, light: light), expected)
            // Even an unreadable body cannot affect the count.
            XCTAssertEqual(DeepSeekSessionLog.parse(Data(raw.dropLast(5)), truncated: true, light: light), expected)
            let arguments = ["queries": ["PRIVATE", "PRIVATE", "PRIVATE"]]
            let call = line("tool/call", seq: 13, at: 4, ["turn": 1, "callId": "q", "name": "web_search", "arguments": arguments])
            let record = try XCTUnwrap(DeepSeekSessionLog.parse(call, light: light))
            XCTAssertEqual(record.event, .toolCall(turn: 1, call: "q", kind: .search(queries: 3)))
            XCTAssertFalse(String(describing: record).contains("PRIVATE"))
        }
    }

    func testParallelServerSearchesCostTheirQueriesAtBillingStart() throws {
        let start = Date(timeIntervalSince1970: 1_793_462_400)
        var searches = DeepSeekPricing.Searches()
        searches.start("early", queries: 1)
        searches.serverRequest()
        XCTAssertNil(searches.finish("early", isError: false, at: start.addingTimeInterval(-1)))
        searches.start("a", queries: 1)
        searches.serverRequest()
        searches.start("b", queries: 3)
        for _ in 0..<3 { searches.serverRequest() }
        let b = try XCTUnwrap(searches.finish("b", isError: false, at: start))
        let a = try XCTUnwrap(searches.finish("a", isError: false, at: start))
        XCTAssertEqual(b.cny, 0.015, accuracy: 1e-12)
        XCTAssertEqual(a.cny, 0.005, accuracy: 1e-12)
        XCTAssertEqual(a.usd + b.usd, 0.003, accuracy: 1e-12)
        XCTAssertNil(searches.finish("a", isError: false, at: start))
    }

    // Record 10 lands exactly at noon in Beijing on 18 November.
    private let searchBase = Date(timeIntervalSince1970: 1_794_974_390)
    private var searchLog: [Data] {
        let offset = searchBase.timeIntervalSince(peak)
        func call(_ seq: Int, _ id: String, _ name: String = "web_search", arguments: Any = ["queries": ["PRIVATE"]]) -> Data {
            line("tool/call", seq: seq, at: offset + Double(seq), ["turn": 1, "step": 1, "callId": id, "name": name, "arguments": arguments])
        }
        func server(_ seq: Int) -> Data {
            line("web/deepseek-search-llm-request", seq: seq, at: offset + Double(seq), ["query": "PRIVATE_QUERY"])
        }
        func result(_ seq: Int, _ id: String, error: Bool = false) -> Data {
            line("tool/result", seq: seq, at: offset + Double(seq), ["turn": 1, "step": 1,
                "message": ["role": "tool", "toolCallId": id, "content": String(repeating: "PRIVATE", count: 640),
                            "isError": error] as KeyValuePairs<String, Any>])
        }
        let three = ["queries": ["PRIVATE_A", "PRIVATE_B", "PRIVATE_C"]]
        return [header, line("turn/start", seq: 1, at: offset + 1, ["turn": 1]),
                call(2, "earlier", arguments: ["queries": ["PRIVATE_A", "PRIVATE_B"]]), server(3), server(4), result(5, "earlier"),
                call(6, "atNoon"), server(7), result(10, "atNoon"),
                call(11, "left"), call(12, "right"), server(13), server(14), result(15, "right"), result(16, "left"),
                call(17, "one", "search"), call(18, "three", arguments: json(three)), result(19, "three"), result(20, "one"),
                call(21, "failed"), result(22, "failed", error: true),
                call(23, "page", "web_fetch"), result(24, "page"), call(25, "alias", "fetch"), result(26, "alias"),
                call(27, "fallback", arguments: "{}"), result(28, "fallback"), call(29, "unfinished"),
                line("model/selection", seq: 30, at: offset + 30, ["provider": "openrouter", "model": "deepseek-flash"]),
                call(31, "thirdParty"), result(32, "thirdParty"),
                line("turn/end", seq: 33, at: offset + 33, ["turn": 1, "reason": ["kind": "completed"]])]
    }

    func testSearchChargesOnlySuccessfulResultsAndReplaysOnce() throws {
        var state = DeepSeekActivityState()
        let log = searchLog, now = searchBase.addingTimeInterval(40)
        feed(&state, Array(log.prefix(5)), now: now)
        XCTAssertTrue(state.ledger.isEmpty)
        feed(&state, Array(log.dropFirst(5)), now: now)
        let ledger = state.ledger
        XCTAssertEqual(ledger.earliestEntryAt, searchBase.addingTimeInterval(5))
        var expected = DeepSeekSpendLedger()
        let billed: [(String, Double, Double)] = [("earlier", 5, 2), ("three", 19, 3), ("one", 20, 1), ("fallback", 28, 1)]
        for (id, second, count) in billed {
            expected.record(id: session + ":tool:" + id, at: searchBase.addingTimeInterval(second),
                            cost: count * 0.005, costUSD: count * 0.00075, task: session, turnID: "1.1")
        }
        XCTAssertEqual(ledger, expected)
        XCTAssertEqual(try XCTUnwrap(state.activities.first?.turnCost), 0.035, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(state.activities.first?.turnCostUSD), 0.00525, accuracy: 1e-12)
        feed(&state, log, attaching: true, now: now)
        XCTAssertEqual(state.ledger, ledger)
    }

    func testHistoryImportsSearchResultsAcrossCheckpoints() throws {
        let home = FileManager.default.temporaryDirectory, now = searchBase.addingTimeInterval(40)
        let key = HistoryKey(secret: Data(repeating: 7, count: 32))
        var file = HistoryImportFile(provider: .deepseek, home: home, url: home.appendingPathComponent(DeepSeekSessionReader.logName),
            info: .init(identity: "log", size: 1, modified: now, created: peak, isRegularFile: true), id: "log", thread: session,
            parent: nil, checkpoint: .init(identity: "log", size: 1, modified: now))
        var parts = [HistoryDay]()
        for _ in 0..<2 {
            file.checkpoint.cursor = nil
            for row in searchLog {
                let parser = HistoryImportParser(file: file, key: key, floor: peak.historyMS, until: now.historyMS)
                parser.consume(row)
                let saved = try JSONEncoder().encode(parser.resume)
                XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("PRIVATE"))
                XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("unfinished"))
                file.checkpoint.cursor = try JSONDecoder().decode(HistoryImportCursor.self, from: saved)
                for (day, part) in parser.days {
                    let data = try HistoryShard.encode(part, base: day)
                    parts.append(try HistoryShard.decode(data, base: day))
                }
            }
        }
        let tools = try XCTUnwrap(HistoryDay.joinedSegments(parts).first?.tools.values)
        XCTAssertEqual(tools.count, 12)
        XCTAssertEqual(tools.filter { $0.end == nil }.map(\.name), ["web_search"])
        let billed = tools.filter { $0.costNanoCNY != nil }.sorted { ($0.end ?? 0) < ($1.end ?? 0) }
        XCTAssertEqual(billed.map(\.costNanoCNY), [10_000_000, 15_000_000, 5_000_000, 5_000_000])
        XCTAssertEqual(billed.map(\.start), [2, 18, 17, 27].map { searchBase.historyMS + $0 * 1000 })
        XCTAssertEqual(billed.map(\.end), [5, 19, 20, 28].map { searchBase.historyMS + $0 * 1000 })
    }

    func testTurnRunsThroughToolsAndSettlesSpeedLatencyAndCost() throws {
        var state = DeepSeekActivityState()
        feed(&state, [header, line("model/selection", seq: 1, at: 0, ["provider": "deepseek-account", "model": "deepseek-flash", "reasoningEffort": "low"]),
                      line("turn/start", seq: 2, at: 0.1, ["turn": 1]), line("step/start", seq: 3, at: 0.2, ["turn": 1, "step": 1])])
        var value = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(value.phase, .running); XCTAssertEqual(value.stage, .thinking)
        XCTAssertEqual(value.project, "demo-app"); XCTAssertEqual(value.modelName, "deepseek-flash"); XCTAssertEqual(value.reasoningEffort, "low")
        feed(&state, [response(step: 1, at: 2, output: 200, tool: true),
                      line("tool/call", seq: 5, at: 2.1, ["turn": 1, "step": 1, "callId": "call_1", "name": "bash", "arguments": "{}"])])
        value = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(value.stage, .tool)
        let first = try XCTUnwrap(state.performanceUpdates.first)
        XCTAssertEqual(first.response?.outputTokens, 200)
        XCTAssertEqual(first.firstTokenLatency ?? 0, 0.55, accuracy: 0.001) // First chunk at 0.75 s, request at 0.2 s.
        XCTAssertEqual(first.response?.duration ?? 0, 1.7, accuracy: 0.001) // Request at 0.2 s to the last chunk at 1.9 s.
        feed(&state, [line("tool/result", seq: 6, at: 3, ["turn": 1, "step": 1, "message": ["toolCallId": "call_1"] as KeyValuePairs<String, Any>]),
                      line("step/start", seq: 7, at: 3.1, ["turn": 1, "step": 2]),
                      response(step: 2, at: 5, output: 100),
                      line("turn/end", seq: 9, at: 5.1, ["turn": 1, "reason": ["kind": "completed"] as KeyValuePairs<String, Any>])])
        value = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(value.phase, .completed)
        XCTAssertFalse(value.isHistoricalCompletion)
        // 1000 uncached + 4000 cached input and 300 output, at twice the off-peak price.
        let expected = (2000 * 1.0 + 8000 * 0.02 + 300 * 4.0) * 2 / 1_000_000
        XCTAssertEqual(value.turnCost ?? 0, expected, accuracy: 1e-9)
        XCTAssertEqual(state.ledger.total(in: DateInterval(start: peak, duration: 3600)).peak, expected, accuracy: 1e-9)
        let usd = state.ledger.priced(in: .usd)
        let interval = DateInterval(start: peak, duration: 3600)
        XCTAssertEqual(usd.total(in: interval).peak, 0.001008, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(usd.tasks(in: interval).first?.total), 0.001008, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(value.turnCostUSD), 0.001008, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(value.turnPeakCostUSD), 0.001008, accuracy: 1e-9)
        XCTAssertEqual(state.ledger.total(in: interval).total, expected, accuracy: 1e-9)
        XCTAssertEqual(state.latestProvider?.name, "deepseek-account")
        XCTAssertNil(state.performanceUpdates.first?.firstTokenLatency, "Only a turn's first response reports latency")
    }

    func testApprovalAndQuestionWaitUntilAnswered() throws {
        var state = DeepSeekActivityState()
        feed(&state, [header, line("turn/start", seq: 1, at: 0, ["turn": 1]),
                      line("tool/call", seq: 2, at: 1, ["turn": 1, "step": 1, "callId": "call_a", "name": "bash"]),
                      line("approval/asked", seq: 3, at: 1.1, ["id": "approval-1", "toolName": "bash", "callId": "call_a", "reason": "PRIVATE_REASON"])])
        XCTAssertEqual(state.activities.first?.phase, .waitingForInput)
        XCTAssertEqual(state.attention.map(\.kind), [.approval])
        XCTAssertTrue(state.activities.first?.waitingForApproval == true)
        feed(&state, [line("approval/decided", seq: 4, at: 2, ["id": "approval-1", "outcome": "approved"])])
        XCTAssertEqual(state.activities.first?.phase, .running); XCTAssertTrue(state.attention.isEmpty)
        feed(&state, [line("tool/call", seq: 5, at: 3, ["turn": 1, "step": 2, "callId": "call_q", "name": "ask_user_question"])])
        XCTAssertEqual(state.attention.map(\.kind), [.input]); XCTAssertEqual(state.activities.first?.phase, .waitingForInput)
        feed(&state, [line("tool/result", seq: 6, at: 9, ["turn": 1, "step": 2, "message": ["toolCallId": "call_q"] as KeyValuePairs<String, Any>])])
        XCTAssertTrue(state.attention.isEmpty); XCTAssertEqual(state.activities.first?.phase, .running)
        feed(&state, [line("turn/end", seq: 7, at: 10, ["turn": 1, "reason": ["kind": "error"] as KeyValuePairs<String, Any>])])
        XCTAssertEqual(state.activities.first?.phase, .interrupted); XCTAssertTrue(state.activities.first?.turnFailed == true)
    }

    func testBaselineOpenTurnStaysOnlyWhileHarnessHoldsTheLock() throws {
        let open = [header, line("turn/start", seq: 1, at: 0, ["turn": 1]), line("step/start", seq: 2, at: 1, ["turn": 1, "step": 1])]
        var held = DeepSeekActivityState(), released = DeepSeekActivityState()
        feed(&held, open, attaching: true); feed(&released, open, attaching: true)
        held.finalizeHistoricalBaseline(live: [session]); released.finalizeHistoricalBaseline(live: [])
        XCTAssertEqual(held.activities.first?.phase, .running)
        XCTAssertEqual(released.activities.first?.phase, .unknown)
        // A live turn quiet for a minute ends the same way once its lock is gone.
        held.expire(candidates: held.openSessions(quietFor: 60, now: peak.addingTimeInterval(120)), live: [])
        XCTAssertEqual(held.activities.first?.phase, .unknown)
        var done = DeepSeekActivityState()
        feed(&done, open + [line("turn/end", seq: 3, at: 2, ["turn": 1, "reason": ["kind": "completed"] as KeyValuePairs<String, Any>])], attaching: true)
        XCTAssertTrue(done.activities.first?.isHistoricalCompletion == true)
    }

    private func reportCall(_ percent: Int, seq: Int, call: String = "report") -> Data {
        line("tool/call", seq: seq, at: Double(seq), ["turn": 1, "step": 1, "callId": call,
            "name": CodexProgressEvidence.qualified, "arguments": "{\"percent\":\(percent)}"])
    }

    private func reportResult(_ seq: Int, turn: Int = 1, step: Int = 1, call: String = "report", error: Bool = false) -> Data {
        let row = line("tool/result", seq: seq, at: Double(seq), ["turn": turn, "step": step,
            "message": ["role": "tool", "toolCallId": call, "content": [["type": "text", "text": CodexProgressEvidence.acknowledgment]],
                        "isError": error] as KeyValuePairs<String, Any>])
        return Data(row.dropLast()) + Data(#", "surfaceOp":"append"}"#.utf8)
    }

    func testDeepSeekProgressUsesAcknowledgedCurrentTurnCallsAndCanGoBackward() throws {
        var state = DeepSeekActivityState()
        feed(&state, [header, line("turn/start", seq: 1, at: 1, ["turn": 1]), reportCall(62, seq: 2)])
        XCTAssertNil(state.activities.first?.currentProgress)
        feed(&state, [reportResult(3)])
        let activity = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(activity.currentProgress?.percent, 62)
        XCTAssertEqual(activity.lastObserved, peak.addingTimeInterval(1))
        feed(&state, [reportCall(80, seq: 4), reportResult(5, error: true), reportCall(101, seq: 6), reportResult(7),
                      reportCall(99, seq: 8), reportResult(9, turn: 2)])
        XCTAssertEqual(state.activities.first?.currentProgress?.percent, 62)
        let nested = line("tool/ptc-dispatch", seq: 11, at: 11, ["rootCallId": "program", "subCallId": "program:ptc:0",
            "name": CodexProgressEvidence.qualified, "arguments": ["percent": 41], "isError": false,
            "content": [["type": "text", "text": CodexProgressEvidence.acknowledgment]]])
        feed(&state, [nested])
        XCTAssertEqual(state.activities.first?.currentProgress?.percent, 62)
        feed(&state, [line("tool/call", seq: 10, at: 10, ["turn": 1, "step": 1, "callId": "program", "name": "run_code"]), nested])
        XCTAssertEqual(state.activities.first?.currentProgress?.percent, 41)
        feed(&state, [line("tool/ptc-dispatch-start", seq: 12, at: 12,
            ["rootCallId": "program", "subCallId": "program:ptc:1", "name": "ask_user_question", "arguments": ["question": "PRIVATE"]])])
        let attention = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(TaskProgressRing.make(attention, phase: attention.phase, enabled: true, at: peak.addingTimeInterval(12))?.mode, .attention)
        feed(&state, [line("tool/result", seq: 13, at: 13, ["turn": 1, "step": 1, "message": ["toolCallId": "program"] as KeyValuePairs<String, Any>])])
        XCTAssertTrue(state.attention.isEmpty, "The enclosing tool must also clear an abandoned question")
        feed(&state, [line("turn/end", seq: 14, at: 14, ["turn": 1, "reason": ["kind": "aborted"]])])
        let interrupted = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(TaskProgressRing.make(interrupted, phase: interrupted.phase, enabled: true, at: peak.addingTimeInterval(14))?.mode, .interrupted)
        XCTAssertEqual(interrupted.currentProgress?.percent, 41)
        feed(&state, [line("turn/start", seq: 15, at: 15, ["turn": 2]), reportResult(16)])
        XCTAssertNil(state.activities.first?.currentProgress)
    }

    func testDeepSeekProgressResultSettlesItsCallEvenWhenItsStepDiffers() {
        var state = DeepSeekActivityState()
        feed(&state, [header, line("turn/start", seq: 1, at: 1, ["turn": 1]), reportCall(70, seq: 2), reportResult(3, step: 2), reportResult(4)])
        XCTAssertNil(state.activities.first?.currentProgress, "The first result settles the call, so a later copy cannot report it")
    }

    func testDeepSeekNestedQuestionFindsItsNameAfterLargeFieldsAndClearsOnItsOwnResult() throws {
        var state = DeepSeekActivityState()
        let large = String(repeating: "PRIVATE ", count: 400), time = Int((peak.timeIntervalSince1970 + 3) * 1000)
        let opening = Data(#"{"type":"tool/ptc-dispatch-start","seq":3,"time":\#(time),"data":{"rootCallId": "program", "subCallId": "program:ptc:0", "arguments": {"question": "\#(large)"}, "name": "ask_user_question"}}"#.utf8)
        let answered = Data(#"{"type":"tool/ptc-dispatch","seq":4,"time":\#(time + 1000),"data":{"rootCallId": "program", "subCallId": "program:ptc:0", "content": [{"type": "text", "text": "\#(large)"}], "isError": false, "name": "ask_user_question"}}"#.utf8)
        feed(&state, [header, line("turn/start", seq: 1, at: 1, ["turn": 1]),
                      line("tool/call", seq: 2, at: 2, ["turn": 1, "step": 1, "callId": "program", "name": "run_code"]), opening])
        XCTAssertEqual(state.attention.map(\.kind), [.input])
        XCTAssertEqual(state.activities.first?.phase, .waitingForInput)
        feed(&state, [answered])
        XCTAssertTrue(state.attention.isEmpty, "The answered sub-call clears its question while run_code continues")
        XCTAssertEqual(state.activities.first?.phase, .running)
    }

    func testDeepSeekProgressWaitsForOwnedBackgroundWorkAndContinuesTheRequest() throws {
        var state = DeepSeekActivityState()
        let owner = "session-" + session, job = "bash-fixture"
        feed(&state, [header, line("turn/start", seq: 1, at: 1, ["turn": 1]), reportCall(44, seq: 2), reportResult(3),
                      line("tool/call", seq: 4, at: 4, ["turn": 1, "step": 1, "callId": "background", "name": "bash"]),
                      line("job/registered", seq: 5, at: 5, ["owner": owner, "jobId": job,
                          "toolCall": ["rootCallId": "background", "arguments": ["command": "PRIVATE_COMMAND"]]]),
                      line("tool/result", seq: 6, at: 6, ["turn": 1, "step": 1, "message": ["toolCallId": "background"] as KeyValuePairs<String, Any>]),
                      line("turn/end", seq: 7, at: 7, ["turn": 1, "reason": ["kind": "completed"]])])
        let waiting = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(waiting.phase, .running)
        XCTAssertEqual(TaskProgressRing.make(waiting, phase: waiting.phase, enabled: true, at: peak.addingTimeInterval(8))?.mode, .waiting)
        XCTAssertEqual(waiting.lastObserved, peak.addingTimeInterval(6))
        let settled = line("job/settled", seq: 8, at: 8, ["owner": owner, "jobId": job])
        var late = state
        feed(&state, [settled], now: peak.addingTimeInterval(8))
        XCTAssertEqual(state.nextWakeDeadline, peak.addingTimeInterval(8 + DeepSeekActivityState.wakeGrace))
        var quiet = state
        XCTAssertFalse(quiet.finishSettledWaits(now: peak.addingTimeInterval(17.9))); XCTAssertEqual(quiet.activities.first?.phase, .running)
        XCTAssertTrue(quiet.finishSettledWaits(now: peak.addingTimeInterval(18))); XCTAssertEqual(quiet.activities.first?.phase, .completed)
        XCTAssertNil(quiet.nextWakeDeadline)
        // Read 30 s after Harness wrote it, the settlement still leaves time for its wake.
        feed(&late, [settled], now: peak.addingTimeInterval(38))
        XCTAssertFalse(late.finishSettledWaits(now: peak.addingTimeInterval(38)))
        feed(&late, [line("turn/start", seq: 9, at: 9, ["turn": 2])], now: peak.addingTimeInterval(39))
        XCTAssertEqual(late.activities.first?.currentProgress?.percent, 44)
        XCTAssertNil(late.nextWakeDeadline)
        feed(&state, [line("turn/start", seq: 9, at: 9, ["turn": 2])])
        XCTAssertEqual(state.activities.first?.currentProgress?.percent, 44)
        XCTAssertNil(state.activities.first?.currentBackgroundWait)
        feed(&state, [line("turn/end", seq: 10, at: 10, ["turn": 2, "reason": ["kind": "completed"]])])
        let done = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(TaskProgressRing.make(done, phase: done.phase, enabled: true, at: peak.addingTimeInterval(10))?.percent, 100)
        feed(&state, [line("turn/start", seq: 11, at: 11, ["turn": 3])])
        XCTAssertNil(state.activities.first?.currentProgress)
    }

    func testDeepSeekProgressSetupRestoresOwnedPatchAndRevokesEditedRegistration() throws {
        #if os(Windows)
        let storage = WindowsLocalProfileStorage()
        #else
        let storage = MacClaudeHookStorage()
        #endif
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-dsh-progress-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("profiles"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let patch = home.appendingPathComponent("cordis.patch.yml")
        let flag = home.appendingPathComponent("pacer/deepseek-progress/enabled")
        let script = home.appendingPathComponent("pacer/deepseek-progress/report-progress.mjs")
        func apply(_ enabled: Bool, checkOnly: Bool = false) -> DeepSeekProgressSetupStatus? {
            DeepSeekProgressSetup.apply(home: home, enabled: enabled, storage: storage, checkOnly: checkOnly)
        }
        func text() throws -> String { String(decoding: try storage.read(patch), as: UTF8.self) }
        for original in [Data("[]\r\n".utf8), Data(), Data("# local overrides\n- id: other\n  config: {}".utf8)] {
            try storage.replace(patch, with: original, permissions: 0o600)
            XCTAssertEqual(apply(true), .ready)
            let installed = try storage.read(patch)
            XCTAssertTrue(try text().contains("serverName: pacer_progress"))
            XCTAssertEqual(apply(true), .ready)
            XCTAssertEqual(try storage.read(patch), installed)
            XCTAssertNil(apply(false, checkOnly: true))
            XCTAssertEqual(try storage.read(patch), installed, "A check never writes"); XCTAssertTrue(storage.exists(flag))
            XCTAssertNil(apply(false))
            XCTAssertTrue(storage.exists(patch), "A file that existed stays, even an empty one")
            XCTAssertEqual(try storage.read(patch), original); XCTAssertFalse(storage.exists(flag)); XCTAssertFalse(storage.exists(script))
        }
        try storage.remove(patch)
        XCTAssertEqual(apply(true), .ready); XCTAssertNil(apply(false))
        XCTAssertFalse(storage.exists(patch), "Disabling removes the file Pacer created")

        // An item added after Pacer's entry keeps its own line.
        try storage.replace(patch, with: Data("- id: other".utf8), permissions: 0o600)
        XCTAssertEqual(apply(true), .ready)
        try storage.replace(patch, with: try storage.read(patch) + Data("- id: mine\n".utf8), permissions: 0o600)
        XCTAssertNil(apply(false))
        XCTAssertEqual(try text(), "- id: other\n- id: mine\n")

        // An earlier Pacer's entry and reporter are replaced in place, then removed.
        let older = "- insert: []\n", olderReporter = DeepSeekProgressSetup.reporterOwner + Data(" Older build.\n".utf8)
        try storage.replace(patch, with: Data(("- id: other\n\n# BEGIN Codex Pacer DeepSeek progress " + DeepSeekProgressSetup.checksum(older.utf8) +
            "\n" + older + "# END Codex Pacer DeepSeek progress\n").utf8), permissions: 0o600)
        try storage.replace(script, with: olderReporter, permissions: 0o600)
        XCTAssertEqual(apply(true), .ready)
        XCTAssertTrue(try text().hasPrefix("- id: other\n\n# BEGIN Codex Pacer DeepSeek progress "))
        XCTAssertTrue(try text().contains("serverName: pacer_progress")); XCTAssertFalse(try text().contains("insert: []"))
        let reporter = try storage.read(script)
        XCTAssertTrue(DeepSeekProgressSetup.ownsReporter(reporter)); XCTAssertNotEqual(reporter, olderReporter)
        XCTAssertNil(apply(false))
        XCTAssertEqual(try text(), "- id: other\n"); XCTAssertFalse(storage.exists(script))

        // Someone else's reporter is neither replaced nor removed.
        let foreign = Data("console.log('mine')\n".utf8)
        try storage.replace(script, with: foreign, permissions: 0o600)
        XCTAssertEqual(apply(true), .conflict)
        XCTAssertEqual(try text(), "- id: other\n"); XCTAssertFalse(storage.exists(flag))
        XCTAssertNil(apply(false)); XCTAssertEqual(try storage.read(script), foreign)
        try storage.remove(script)

        // An edited entry is left in place; its reporter stays for whatever still launches it.
        XCTAssertEqual(apply(true), .ready)
        let edited = Data(try text().replacingOccurrences(of: "process.execPath", with: "'user-node'").utf8)
        try storage.replace(patch, with: edited, permissions: 0o600)
        XCTAssertEqual(apply(false, checkOnly: true), .conflict); XCTAssertTrue(storage.exists(flag))
        XCTAssertEqual(apply(false), .conflict)
        XCTAssertEqual(try storage.read(patch), edited); XCTAssertFalse(storage.exists(flag)); XCTAssertTrue(storage.exists(script))
        XCTAssertEqual(apply(true), .conflict)
    }

    func testPeakScheduleAndPrices() throws {
        XCTAssertTrue(DeepSeekPricing.isPeak(at: peak))
        XCTAssertFalse(DeepSeekPricing.isPeak(at: peak.addingTimeInterval(2.5 * 3600))) // 12:30
        XCTAssertTrue(DeepSeekPricing.isPeak(at: peak.addingTimeInterval(4 * 3600)))    // 14:00
        XCTAssertFalse(DeepSeekPricing.isPeak(at: peak.addingTimeInterval(-3 * 86_400))) // Saturday
        XCTAssertEqual(DeepSeekPricing.nextChange(after: peak), peak.addingTimeInterval(2 * 3600))
        let usage = try XCTUnwrap(DeepSeekUsage(input: 1_000_000, cacheRead: 0, output: 0))
        XCTAssertEqual(DeepSeekPricing.cost(model: "deepseek-v4-pro", usage: usage, at: peak.addingTimeInterval(-3 * 86_400)) ?? 0, 4.5, accuracy: 1e-9)
        XCTAssertEqual(DeepSeekPricing.cost(model: "deepseek-v4-pro", usage: usage, at: peak) ?? 0, 9, accuracy: 1e-9)
        XCTAssertNil(DeepSeekPricing.cost(model: "unknown-model", usage: usage, at: peak))
        let day = try XCTUnwrap(Calendar.current.dateInterval(of: .day, for: peak))
        XCTAssertEqual(DeepSeekPricing.peakIntervals(overlapping: day).reduce(0) { $0 + $1.duration }, 7 * 3600)
        XCTAssertFalse(DeepSeekPricing.isPeak(at: peak.addingTimeInterval(-26 * 86_400)), "National Day (Thursday 1 October) is off-peak")
        XCTAssertTrue(DeepSeekPricing.isPeak(at: peak.addingTimeInterval(-18 * 86_400)), "The Friday after the holiday is a working day")
        XCTAssertFalse(DeepSeekPricing.isPeak(at: peak.addingTimeInterval(-17 * 86_400)), "A make-up Saturday is treated as a weekend")
        let searchStart = Date(timeIntervalSince1970: 1_793_462_400) // 2026-11-01 00:00 in Beijing.
        for server in [false, true] {
            XCTAssertNil(DeepSeekPricing.searchCost(1, serverSide: server, at: searchStart.addingTimeInterval(-1)), "Search is free until November")
            let cost = try XCTUnwrap(DeepSeekPricing.searchCost(3, serverSide: server, at: searchStart))
            XCTAssertEqual(cost.cny, 0.015, accuracy: 1e-12); XCTAssertEqual(cost.usd, 0.00225, accuracy: 1e-12)
        }
        XCTAssertEqual(DeepSeekPricing.searchTools, ["web_search", "search"], "Page fetches are not charged")
        let mixed = try XCTUnwrap(DeepSeekUsage(input: 900_000, cacheRead: 1_000_000, cacheWrite: 100_000, output: 1_000_000))
        for (model, price) in [("deepseek-flash", 0.753), ("deepseek-v4-pro", 2.662)] {
            for (date, factor) in [(peak, 2.0), (peak.addingTimeInterval(9000), 1.0)] {
                let cost = DeepSeekPricing.cost(model: model, usage: mixed, at: date, currency: .usd)
                XCTAssertEqual(try XCTUnwrap(cost), price * factor, accuracy: 1e-9)
            }
        }
        XCTAssertTrue(DeepSeekPricing.isOfficial(provider: "deepseek-account"))
        XCTAssertTrue(DeepSeekPricing.isOfficial(provider: nil), "A log without a provider is Harness's own default")
        XCTAssertFalse(DeepSeekPricing.isOfficial(provider: "openrouter"))
    }

    func test2027HolidayPricing() throws {
        let holiday = try XCTUnwrap(SessionActivity.parseDate("2027-02-12T10:00:00+08:00"))
        let makeUpSunday = try XCTUnwrap(SessionActivity.parseDate("2027-02-14T10:00:00+08:00"))
        let monday = try XCTUnwrap(SessionActivity.parseDate("2027-02-15T10:00:00+08:00"))
        XCTAssertFalse(DeepSeekPricing.isPeak(at: holiday))
        XCTAssertFalse(DeepSeekPricing.isPeak(at: makeUpSunday))
        XCTAssertTrue(DeepSeekPricing.isPeak(at: monday))
        XCTAssertEqual(DeepSeekPricing.holidays.filter { $0.hasPrefix("2027-") }.count, 18)
    }

    func testHolidayCalendarCoversTheCurrentBeijingYear() {
        XCTAssertTrue(DeepSeekPricing.holidays.allSatisfy { Int($0.prefix(4)).map { $0 <= DeepSeekPricing.calendarYear } == true },
            "Listed holidays cannot extend past calendarYear")
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = DeepSeekPricing.beijing
        XCTAssertLessThanOrEqual(calendar.component(.year, from: Date()), DeepSeekPricing.calendarYear,
            "Add the new year's State Council holiday schedule to DeepSeekPricing.holidays and raise calendarYear")
    }

    func testSubagentSpendCountsTowardItsRootTaskAndThirdPartyChannelsAreNotPriced() throws {
        var state = DeepSeekActivityState()
        feed(&state, [header, line("model/selection", seq: 1, at: 0, ["provider": "deepseek-account", "model": "deepseek-flash"]),
                      line("turn/start", seq: 2, at: 0.1, ["turn": 1]), line("step/start", seq: 3, at: 0.2, ["turn": 1, "step": 1])])
        func consume(_ session: String, _ lines: [Data]) {
            for raw in lines {
                guard let record = DeepSeekSessionLog.parse(raw) else { continue }
                state.consume(record, session: session, attaching: false, now: peak.addingTimeInterval(120))
            }
        }
        func childHeader(_ id: String, parent: String) -> Data {
            Data(json(["type": "session", "version": 4, "id": id, "createdAt": Int(peak.timeIntervalSince1970 * 1000),
                "cwd": "/Users/fixture/Projects/demo-app", "parentSession": parent] as KeyValuePairs<String, Any>).utf8)
        }
        let child = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", grandchild = "aaaaaaaa-bbbb-4ccc-8ddd-ffffffffffff"
        consume(child, [childHeader(child, parent: "session-" + session),
            line("model/selection", seq: 1, at: 0.5, ["provider": "deepseek-account", "model": "deepseek-flash"]),
            line("turn/start", seq: 2, at: 1, ["turn": 1]), line("step/start", seq: 3, at: 1.2, ["turn": 1, "step": 1]),
            response(step: 1, at: 3, output: 100)])
        consume(grandchild, [childHeader(grandchild, parent: child),
            line("model/selection", seq: 1, at: 0.5, ["provider": "deepseek-account", "model": "deepseek-flash"]),
            line("turn/start", seq: 2, at: 1, ["turn": 1]), line("step/start", seq: 3, at: 1.2, ["turn": 1, "step": 1]),
            response(step: 1, at: 3, output: 100)])
        let each = (1000 * 1.0 + 4000 * 0.02 + 100 * 4.0) * 2 / 1_000_000
        let root = try XCTUnwrap(state.activities.first { $0.id == key })
        XCTAssertEqual(root.turnCost ?? 0, 2 * each, accuracy: 1e-9, "Delegated spend adds to the parent's open turn")
        XCTAssertEqual(root.turnPeakCost ?? 0, 2 * each, accuracy: 1e-9)
        let day = DateInterval(start: peak.addingTimeInterval(-3600), duration: 7200)
        XCTAssertEqual(state.ledger.tasks(in: day).map(\.task), [session], "Both levels count toward the root task")
        XCTAssertEqual(state.ledger.tasks(in: day).first?.total ?? 0, 2 * each, accuracy: 1e-9)
        let usage = DeepSeekLocalUsage(ledger: state.ledger, parents: state.parents)
        XCTAssertEqual(usage.task(of: grandchild), session)
        XCTAssertEqual(usage.subagents(of: session), 2)
        feed(&state, [line("session/title", seq: 4, at: 0.3, ["title": "Fixture task"])])
        state.pruneLedger(now: peak.addingTimeInterval(120))
        XCTAssertEqual(state.titles[session], "Fixture task", "A task with spend keeps its title for where the money went")

        let other = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"
        consume(other, [childHeader("session-" + other, parent: "none"),
            line("model/selection", seq: 1, at: 0.5, ["provider": "openrouter", "model": "deepseek-flash"]),
            line("turn/start", seq: 2, at: 1, ["turn": 1]), line("step/start", seq: 3, at: 1.2, ["turn": 1, "step": 1]),
            response(step: 1, at: 3, output: 100)])
        XCTAssertNil(state.activities.first { $0.threadID == other }?.turnCost, "A third-party channel bills differently")
        XCTAssertEqual(state.ledger.total(in: day).total, 2 * each, accuracy: 1e-9)
        state.pruneLedger(now: peak.addingTimeInterval(9 * 86_400))
        XCTAssertEqual(state.titles[session], "Fixture task", "A session still known keeps its title after its spend ages out")
    }

    func testSubagentReplayResolvesLateAncestorsAndKeepsChargesWithinTheParentTurn() throws {
        let child = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", grandchild = "aaaaaaaa-bbbb-4ccc-8ddd-ffffffffffff"
        func consume(_ state: inout DeepSeekActivityState, session id: String, event: DeepSeekLogEvent, seq: Int, offset: Double) {
            state.consume(.init(seq: seq, at: peak.addingTimeInterval(offset), event: event), session: id,
                attaching: true, now: peak.addingTimeInterval(120))
        }
        func replay(_ state: inout DeepSeekActivityState, session id: String, parent: String?, output: Int) {
            let events: [DeepSeekLogEvent] = [
                .header(.init(session: id, createdAt: peak, project: "Fixture", parent: parent)),
                .model("deepseek-flash", effort: nil, reported: false, provider: "deepseek-account"), .turnStart(1),
                .response(.init(turn: 1, step: 1, model: "deepseek-flash", usage: .init(input: 0, cacheRead: 0, output: output),
                    firstChunkAt: nil, lastChunkAt: nil, hasText: true, hasReasoning: false, toolCalls: 0))
            ]
            for (seq, event) in events.enumerated() { consume(&state, session: id, event: event, seq: seq, offset: Double(seq)) }
        }
        for order in [[session, child, grandchild], [grandchild, child, session], [child, session, grandchild]] {
            var state = DeepSeekActivityState()
            for id in order { replay(&state, session: id, parent: id == session ? nil : id == child ? session : child, output: 100) }
            let parent = try XCTUnwrap(state.activities.first { $0.threadID == session })
            XCTAssertEqual(parent.turnCost ?? 0, 0.0024, accuracy: 1e-9, "Replay order must not change the parent's sum")
            XCTAssertEqual(parent.turnPeakCost ?? 0, 0.0024, accuracy: 1e-9)
            let interval = DateInterval(start: peak, duration: 120)
            XCTAssertEqual(state.ledger.tasks(in: interval).map(\.task), [session])
            XCTAssertEqual(state.ledger.total(in: interval).total, 0.0024, accuracy: 1e-9)
            replay(&state, session: session, parent: nil, output: 100)
            XCTAssertEqual(state.activities.first { $0.threadID == session }?.turnCost ?? 0, 0.0024, accuracy: 1e-9,
                "Replaying the same turn keeps its costs without adding its responses twice")
            consume(&state, session: session, event: .turnEnd(turn: 1, outcome: .completed), seq: 4, offset: 5)
            // An older child's later reply cannot enrich this already-ended parent turn.
            consume(&state, session: grandchild, event: .response(.init(turn: 1, step: 2, model: "deepseek-flash",
                usage: .init(input: 0, cacheRead: 0, output: 100), firstChunkAt: nil, lastChunkAt: nil,
                hasText: true, hasReasoning: false, toolCalls: 0)), seq: 5, offset: 7)
            XCTAssertEqual(state.activities.first { $0.threadID == session }?.turnCost ?? 0, 0.0024, accuracy: 1e-9)
            consume(&state, session: session, event: .turnStart(2), seq: 6, offset: 10)
            XCTAssertNil(state.activities.first { $0.threadID == session }?.turnCost, "The next turn starts without old delegated charges")
        }
    }

    func testLiveLogSurvivesNewerMetadataPastTheStateLimit() {
        var state = DeepSeekActivityState()
        feed(&state, [header, line("turn/start", seq: 1, at: 0, ["turn": 1])])
        for n in 0..<515 {
            let date = peak.addingTimeInterval(1 + Double(n) / 100)
            state.consume(.init(seq: n, at: date, event: .title("Fixture")), session: "synthetic-\(n)", attaching: true, now: date)
        }
        XCTAssertEqual(state.activities.count, 512)
        XCTAssertEqual(state.openSessions(now: peak.addingTimeInterval(120)), [session])
    }

    func testDiscoveryRanksLogsAcrossWorkspacesAndKeepsAQuietTrackedLog() throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let manager = FileManager.default, now = Date()
        defer { try? manager.removeItem(at: home) }
        func makeLog(_ path: String, data: Data, modified: Date) throws -> URL {
            let log = home.appendingPathComponent("sessions/" + path + "/" + DeepSeekSessionReader.logName)
            try manager.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: log)
            try manager.setAttributes([.modificationDate: modified], ofItemAtPath: log.path)
            return log
        }
        let target = try makeLog("old-workspace/target", data: opening, modified: now)
        try manager.setAttributes([.modificationDate: now.addingTimeInterval(-3600)],
                                  ofItemAtPath: target.deletingLastPathComponent().deletingLastPathComponent().path)
        for i in 0..<65 {
            _ = try makeLog("workspace-\(i)/unrelated", data: Data([0xff]), modified: now.addingTimeInterval(-20))
        }
        var reader = DeepSeekSessionReader(files: TestFileSystem())
        let initial = reader.read(home: home, discover: true, now: now)
        XCTAssertTrue(initial.lines.contains { $0.session == session })
        for i in 0..<256 {
            _ = try makeLog("workspace-0/extra-\(i)", data: Data([0xff]), modified: now.addingTimeInterval(1))
        }
        _ = reader.read(home: home, discover: true, retaining: [session], now: now.addingTimeInterval(2))
        XCTAssertEqual(reader.lockURLs(sessions: [session])[session]?.deletingLastPathComponent().resolvingSymlinksInPath().path,
                       target.deletingLastPathComponent().resolvingSymlinksInPath().path)
        let writer = try FileHandle(forWritingTo: target)
        try writer.seekToEnd(); try writer.write(contentsOf: closing); try writer.close()
        let ending = reader.read(home: home, discover: false, now: now.addingTimeInterval(3))
        XCTAssertEqual(ending.lines.count, 2)
        XCTAssertFalse(ending.lines.contains(where: \.attaching))
    }

    func testHistoryImportUsesTimestampedHarnessFrames() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent("sessions/work/session-" + session)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(DeepSeekSessionReader.logName)
        try (opening + closing).write(to: file)
        let now = peak.addingTimeInterval(86400)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { now })
        let input = HistoryImportSources(homes: [.deepseek: [home]], files: HistoryImportTestFiles())
        let result = try await recorder.startImport(input)
        XCTAssertEqual(result.requests, 1)
        let days = await recorder.records(in: .init(start: peak.addingTimeInterval(-86400), end: now))
        let task = try XCTUnwrap(HistoryDay.joinedSegments(days).first)
        XCTAssertEqual(task.marks.last?.state, .completed)
        XCTAssertEqual(task.project, "fixture-project")
        XCTAssertEqual(task.requests.values.first?.timing, .unavailable)
    }

    func testMonitorRebindsHistoryWithoutReplayingTheOpenSession() async throws {
        struct NoEvents: ActivityFileEvents {
            func watch(_ url: URL, isDirectory: Bool, changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
        }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent("sessions/work/session-" + session)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(DeepSeekSessionReader.logName)
        try opening.write(to: file)
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [peak] in peak })
        let monitor = DeepSeekActivityMonitor(files: TestFileSystem(), fileEvents: NoEvents(),
            liveSessions: { Set($0.keys) }, clock: { [peak] in peak.addingTimeInterval(3) })
        await monitor.start(home: home, history: recorder.bind(.deepseek, home: home)) { rows, _, _, _, _ in
            XCTAssertEqual(rows.first?.phase, .running)
        }
        recorder.invalidate(.deepseek)
        let writer = try FileHandle(forWritingTo: file)
        try writer.seekToEnd(); try writer.write(contentsOf: closing); try writer.close()
        await monitor.start(home: home, history: recorder.bind(.deepseek, home: home)) { [key] rows, _, _, _, _ in
            XCTAssertEqual(rows.map(\.id), [key])
            XCTAssertEqual(rows.first?.isHistoricalCompletion, false)
        }
        await monitor.refresh()
        await monitor.refresh()
        await monitor.shutdown()
        let days = await recorder.records(in: .init(start: peak, duration: 60))
        let segments = HistoryDay.joinedSegments(days)
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.requests.count, 1)
        XCTAssertEqual(segments.first?.marks.last?.state, .completed)
    }

    func testReaderAttachesExistingLogAndReadsLaterFramesLive() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-dsh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent("sessions/--tmp-fixture--/session-" + session, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent(DeepSeekSessionReader.logName)
        try opening.write(to: log)
        var reader = DeepSeekSessionReader(files: TestFileSystem())
        let now = peak.addingTimeInterval(60)
        let cache = home.appendingPathComponent("storages/session_projcache/sessions/session-" + session + ".json")
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        let reading = #"{"record":{"rows":{"contextPressure":{"val":{"pressureTokens":256,"contextWindow":1024}}}}}"#
        try Data(reading.utf8).write(to: cache)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: cache.path)
        let first = reader.read(home: home, discover: true, now: now)
        XCTAssertEqual(first.levels[session]?.fraction, 0.25)
        let stamp = try XCTUnwrap(first.levels[session]?.measuredAt)
        try Data(reading.replacingOccurrences(of: "256", with: "512").utf8).write(to: cache)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: cache.path)
        XCTAssertEqual(reader.read(home: home, discover: false, now: now).levels[session]?.fraction, 0.25, "An unchanged stamp reuses the cached reading")
        try FileManager.default.setAttributes([.modificationDate: stamp.addingTimeInterval(2)], ofItemAtPath: cache.path)
        XCTAssertEqual(reader.read(home: home, discover: false, now: now).levels[session]?.fraction, 0.5)
        XCTAssertTrue(first.available); XCTAssertTrue(first.caughtUp)
        XCTAssertEqual(first.lines.count, 3); XCTAssertTrue(first.lines.allSatisfy(\.attaching))
        XCTAssertTrue(first.watchURLs.map { $0.resolvingSymlinksInPath() }.contains(log.resolvingSymlinksInPath()))
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd(); try handle.write(contentsOf: closing.prefix(40)); try handle.close()
        XCTAssertTrue(reader.read(home: home, discover: false, now: now).lines.isEmpty, "A torn frame waits for its writer")
        let rest = try FileHandle(forWritingTo: log)
        try rest.seekToEnd(); try rest.write(contentsOf: closing.dropFirst(40)); try rest.close()
        let second = reader.read(home: home, discover: false, now: now)
        XCTAssertEqual(second.lines.count, 2); XCTAssertFalse(second.lines.contains(where: \.attaching))
        var state = DeepSeekActivityState()
        for line in first.lines + second.lines { state.consume(line.record, session: line.session, attaching: line.attaching, now: now) }
        XCTAssertEqual(state.activities.first?.phase, .completed)
        XCTAssertEqual(state.activities.first?.project, "fixture-project")
        XCTAssertNotNil(state.performanceUpdates.first?.response)
        let lock = try XCTUnwrap(reader.lockURLs(sessions: [session])[session])
        XCTAssertEqual(lock.lastPathComponent, "session.lock")
        XCTAssertEqual(lock.deletingLastPathComponent().resolvingSymlinksInPath(), directory.resolvingSymlinksInPath())
    }

    func testStartupCatchupKeepsTurnsAppendedAfterItsBaselineLive() throws {
        let headers = [
            "KLUv/SCKVQMAEsYVG2Br28NiP9tnLp7uPwAAwWswFrv7O3iAQUjiHIDHmSmaoQxnHfpwK41i6yyWH9okQUoQIOldYLgVZsvvAdzdAarqYmYmIsio3ybGze+IhGqN29N5NfqOBgBSCBKEFpiFy9jnFm1LEw==",
            "KLUv/SCKXQMAIgYWG2Br28NiP9tnLp7uPwAAwWswFrv7O3iAQUjiHIDHmSmaoQxnHfpwK41i6yyWH9okQUoQIOldYLgVZsvvAdzdAarqYmYmIomM+m1i3PyOSKjWuD2dV6PvCAYAUggShBaYhRvD5xZtSxM="
        ].map { Data(base64Encoded: $0)! }
        let live = Data(base64Encoded: "KLUv/SD0zQMAksYVGYC5OX3qZRe3t0+p/AMzAoDsPlkqmDmosejF7jpdb1iJQnA6KaSglIbOfOck9TOMdW3FrkkvaaQo+RDRYOA48AwEJv0EUZ9JH958Voa0ARRDqNNfCfUSDAAnEzCgGUxBsTcWEyAKDV61B2gGZgGSIEGL1lZBAQ==")!
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-dsh-catchup-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let logs = ["a", "b"].map { home.appendingPathComponent("sessions/workspace/\($0)/\(DeepSeekSessionReader.logName)") }
        let now = peak.addingTimeInterval(10)
        for (index, log) in logs.enumerated() {
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try headers[index].write(to: log)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(Double(2 - index))], ofItemAtPath: log.path)
        }
        var reader = DeepSeekSessionReader(files: TestFileSystem())
        reader.perPassBytes = 1 // Exhaust a pass before the second captured baseline can be read.
        let first = reader.read(home: home, discover: true, now: now)
        XCTAssertFalse(first.caughtUp)
        XCTAssertEqual(first.lines.count, 1)
        let writer = try FileHandle(forWritingTo: logs[1])
        try writer.seekToEnd(); try writer.write(contentsOf: live); try writer.close()
        var lines = first.lines, caughtUp = false
        for _ in 0..<5 {
            let next = reader.read(home: home, discover: false, now: now)
            lines += next.lines
            if next.caughtUp { caughtUp = true; break }
        }
        XCTAssertTrue(caughtUp)
        let starts = lines.filter { if case .turnStart = $0.record.event { return true }; return false }
        XCTAssertEqual(starts.count, 1)
        XCTAssertFalse(try XCTUnwrap(starts.first).attaching)
        var state = DeepSeekActivityState()
        for line in lines { state.consume(line.record, session: line.session, attaching: line.attaching, now: now) }
        let completion = try XCTUnwrap(state.activities.first { $0.phase == .completed })
        XCTAssertFalse(completion.isHistoricalCompletion, "A post-startup ending must retain its unread reminder")
    }

    func testStartupTornFrameKeepsItsBaselineButLaterWholeFramesAreLive() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-dsh-torn-baseline-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let log = home.appendingPathComponent("sessions/workspace/session/\(DeepSeekSessionReader.logName)")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try opening.prefix(40).write(to: log)
        var reader = DeepSeekSessionReader(files: TestFileSystem())
        XCTAssertTrue(reader.read(home: home, discover: true).lines.isEmpty)
        let writer = try FileHandle(forWritingTo: log)
        try writer.seekToEnd(); try writer.write(contentsOf: opening.dropFirst(40) + closing); try writer.close()
        let next = reader.read(home: home, discover: false)
        XCTAssertTrue(next.caughtUp)
        XCTAssertEqual(next.lines.count, 5)
        XCTAssertTrue(next.lines.prefix(3).allSatisfy(\.attaching))
        XCTAssertFalse(next.lines.suffix(2).contains(where: \.attaching))
        let response = next.lines.first { if case .response = $0.record.event { return true }; return false }
        guard case .response(let sample) = try XCTUnwrap(response).record.event else { return XCTFail("Missing response") }
        XCTAssertNotNil(sample.lastChunkAt, "A live response must keep its performance timing")
    }
}
