import Foundation
import XCTest
@testable import PacerCore

final class KimiHarnessTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let session = "synthetic-session"
    private func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
    private func record(_ wire: inout KimiWire, _ type: String, _ seconds: Int, _ fields: [String: Any]) throws {
        var row = fields
        row["type"] = type; row["time"] = (start.timeIntervalSince1970 + Double(seconds)) * 1000
        wire.consume(try json(row))
    }
    private func loop(_ wire: inout KimiWire, _ seconds: Int, _ fields: [String: Any]) throws {
        try record(&wire, "context.append_loop_event", seconds, ["event": fields])
    }
    private func project(_ wire: KimiWire, permissions: [KimiPermission] = []) throws -> (SessionActivity, [PendingAttentionRequest]) {
        try XCTUnwrap(wire.project(session: session, agent: "main", permissions: permissions, baseline: start.addingTimeInterval(-1)))
    }

    func testTurnRateUsesEachMeasuredStepOnceAndExcludesToolWait() throws {
        var wire = KimiWire()
        try record(&wire, "turn.prompt", 0, ["turnId": 0])
        let step: [String: Any] = ["type": "step.end", "turnId": "0", "uuid": "s1", "usage": ["output": 40],
                                   "llmFirstTokenLatencyMs": 500, "llmStreamDurationMs": 2000]
        try loop(&wire, 3, step)
        try loop(&wire, 3, step)
        try loop(&wire, 103, ["type": "step.end", "turnId": "0", "uuid": "s2", "usage": ["output": 80], "llmStreamDurationMs": 1000])
        try record(&wire, "turn.ended", 104, ["turnId": 0, "durationMs": 104000, "reason": "completed"])
        let task = try project(wire).0
        XCTAssertEqual(task.phase, .completed)
        XCTAssertEqual(task.responsePerformance?.tokensPerSecond, 40)
        XCTAssertEqual(task.turnStartedAt, start)
        try record(&wire, "turn.prompt", 105, ["turnId": 1])
        try loop(&wire, 107, ["type": "step.end", "uuid": "s3", "usage": ["output": 99]])
        try loop(&wire, 109, ["type": "step.end", "uuid": "s4", "usage": ["output": 50], "llmStreamDurationMs": 500])
        XCTAssertNil(try project(wire).0.responsePerformance)
    }

    func testOnlyCompletedProgressCallsSetTheRingAndQuestionsClearOnResult() throws {
        var wire = KimiWire()
        try record(&wire, "turn.prompt", 0, ["turnId": 3])
        try loop(&wire, 1, ["type": "tool.call", "name": "AskUserQuestion", "toolCallId": "q", "args": ["private": "redacted"]])
        XCTAssertTrue(try project(wire).1.isEmpty)
        try record(&wire, "interaction.request", 1, ["kind": "question", "id": "input-q", "toolCallId": "q", "request": ["questions": []]])
        let question = try project(wire)
        XCTAssertEqual(question.0.phase, .waitingForInput); XCTAssertEqual(question.1.map(\.kind), [.input])
        try record(&wire, "interaction.resolved", 2, ["id": "input-q", "response": ["answers": []]])
        try loop(&wire, 2, ["type": "tool.result", "toolCallId": "q", "result": ["output": []]])
        XCTAssertEqual(try project(wire).0.phase, .running)
        func progress(_ call: String, _ percent: Int, failed: Bool) throws {
            try loop(&wire, 3, ["type": "tool.call", "name": KimiWire.progressTool, "toolCallId": call, "args": ["percent": percent]])
            try loop(&wire, 4, ["type": "tool.result", "toolCallId": call, "result": ["isError": failed, "output": [["type": "text", "text": CodexProgressEvidence.acknowledgment]]]])
        }
        try progress("denied", 38, failed: true)
        XCTAssertNil(try project(wire).0.currentProgress)
        try progress("accepted", 45, failed: false)
        XCTAssertEqual(try project(wire).0.currentProgress?.percent, 45)
        try record(&wire, "turn.ended", 5, ["turnId": 3, "reason": "cancelled"])
        XCTAssertEqual(try project(wire).0.phase, .interrupted)
        XCTAssertFalse(try project(wire).0.turnFailed)
        try record(&wire, "turn.prompt", 6, ["turnId": 4])
        XCTAssertNil(try project(wire).0.currentProgress)
        try record(&wire, "turn.ended", 7, ["turnId": 4, "reason": "failed"])
        XCTAssertTrue(try project(wire).0.turnFailed)
    }

    func testEveryHookTypeIsEitherPassivePermissionEvidenceOrIgnored() throws {
        var payload: [String: Any] = ["agent_id": "main", "session_id": session, "turn_id": 1, "tool_call_id": "c",
                                      "tool_name": KimiWire.progressTool, "tool_input": ["private": "redacted"]]
        var wire = KimiWire()
        try record(&wire, "turn.prompt", 0, ["turnId": 1])
        for event in ["PreToolUse", "PostToolUse", "PostToolUseFailure", "UserPromptSubmit", "UserPromptQueued", "TurnStarted",
                      "Stop", "StopFailure", "Interrupt", "SessionStart", "SessionEnd", "SessionHeartbeat", "SubagentStart",
                      "SubagentStop", "TaskStarted", "PreCompact", "PostCompact", "Notification"] {
            payload["hook_event_name"] = event
            XCTAssertNil(KimiPermission.parse(try json(payload), at: start), event)
        }
        payload["hook_event_name"] = "PermissionRequest"
        let (pending, resolved) = try XCTUnwrap(KimiPermission.parse(try json(payload), at: start))
        XCTAssertFalse(resolved)
        try record(&wire, "interaction.request", 1, ["kind": "approval", "id": "a", "toolCallId": "c", "request":
            ["turnId": 1, "toolName": KimiWire.progressTool, "display": ["detail": "redacted"]]])
        let task = try project(wire, permissions: [pending])
        XCTAssertEqual(task.1.count, 1)
        XCTAssertEqual(try project(wire).1, task.1)
        XCTAssertEqual(task.0.phase, .waitingForInput); XCTAssertTrue(task.1.first?.requestsProgressApproval == true)
        payload["hook_event_name"] = "PermissionResult"; payload["decision"] = "rejected"
        XCTAssertTrue(try XCTUnwrap(KimiPermission.parse(try json(payload), at: start)).resolved)
        // The durable resolution wins over a background request hook delivered late.
        try record(&wire, "permission.record_approval_result", 1, ["turnId": 1, "toolCallId": "c", "result": ["decision": "rejected"]])
        XCTAssertEqual(try project(wire, permissions: [pending]).0.phase, .running)
        XCTAssertTrue(try project(wire, permissions: [pending]).1.isEmpty)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(pending), as: UTF8.self).contains("redacted"))
    }

    func testIndexRejectsEscapingPathsAndHonorsTombstones() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("kimi-index")
        func row(_ id: String, _ path: String) throws -> Data {
            try json(["sessionId": id, "sessionDir": home.appendingPathComponent(path).path, "workDir": "/sample/project"])
        }
        let records = [try row("a", "sessions/w/a"), try row("b", "sessions/w/b"), try row("b", "sessions/w/b"),
                       try row("c", "c"), try row("d", "sessions/d"), try row("e", "sessions/w/w2/e"),
                       try json(["sessionId": "a", "deleted": true])]
        let entries = KimiHarness.index(Data(records.joined(separator: [10])), home: home)
        XCTAssertEqual(entries.map(\.id), ["b"])
        XCTAssertEqual(entries.first?.project, "project")
        XCTAssertEqual(KimiHarness.destination(session: "s_A-7")?.absoluteString, "kimi-code://sessions/s_A-7")
        for invalid in ["../x", "a?prompt=x", "s%2F2", "a#x", ""] { XCTAssertNil(KimiHarness.destination(session: invalid)) }
        let definition = KimiHarness.definition
        XCTAssertEqual(definition.homeEnvironmentKey, "KIMI_CODE_HOME")
        XCTAssertEqual(definition.defaultHome(userHome: home).lastPathComponent, ".kimi-code")
        XCTAssertEqual(ProviderModules().mode(for: .kimiCode), .automatic)
    }

    private struct NoEvents: ActivityFileEvents {
        func watch(_ url: URL, isDirectory: Bool, changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
    }
    private actor Output {
        var snapshots = [HarnessActivity]()
        func add(_ value: HarnessActivity) { snapshots.append(value) }
    }
    func testStartupBaselineThenNewTurnsChildGroupingPartialLinesAndDuplicateIndex() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent("sessions/w/\(session)")
        func agent(_ name: String) throws -> URL {
            let folder = directory.appendingPathComponent("agents/\(name)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder.appendingPathComponent("wire.jsonl")
        }
        let main = try agent("main"), child = try agent("agent-3")
        let now = Date(), epoch = Int(now.timeIntervalSince1970 * 1000)
        func row(_ type: String, _ turn: Int, _ ms: Int, _ extra: [String: Any] = [:]) throws -> Data {
            var fields = extra; fields["type"] = type; fields["turnId"] = turn; fields["time"] = epoch + ms
            return try json(fields) + Data([10])
        }
        let index = try json(["sessionId": session, "sessionDir": directory.path, "workDir": "/demo/work"]) + Data([10])
        try (index + index).write(to: home.appendingPathComponent("session_index.jsonl"))
        try json(["title": "Synthetic", "titleKind": "custom", "agents": ["agent-3": ["type": "sub", "labels": ["parentAgentId": "main", "profileName": "reviewer"]]]])
            .write(to: directory.appendingPathComponent("state.json"))
        let historical = try row("turn.prompt", 0, -3000) + row("turn.ended", 0, -1000, ["reason": "completed"])
        try historical.write(to: main)
        let monitor = KimiMonitor(io: .init(files: TestFileSystem(), events: NoEvents(), now: { now }))
        let out = Output()
        await monitor.start(home: home, policy: .expanded) { await out.add($0) }
        let initial = await out.snapshots.last
        XCTAssertEqual(initial?.activities.count, 1)
        XCTAssertEqual(initial?.activities.first?.isHistoricalCompletion, true)
        let handle = try FileHandle(forWritingTo: main)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let newTurn = try row("turn.prompt", 1, 1000)
        try handle.write(contentsOf: newTurn.dropLast(1))
        await monitor.refresh()
        let partial = await out.snapshots.last
        XCTAssertEqual(partial?.activities.first?.turnID, "0")
        try handle.write(contentsOf: Data([10]))
        try row("turn.prompt", 0, 1400).write(to: child)
        await monitor.refresh()
        let live = await out.snapshots.last
        XCTAssertEqual(live?.activities.count, 2)
        XCTAssertEqual(live?.activities.first(where: { $0.parentThreadID != nil })?.parentThreadID, session)
        XCTAssertEqual(live?.activities.first(where: { $0.parentThreadID != nil })?.subagentDisplay?.title, "reviewer")
        XCTAssertEqual(Set(live?.conversationURLs.values.map(\.absoluteString) ?? []), ["kimi-code://sessions/\(session)"])
        XCTAssertTrue(live?.activities.allSatisfy { $0.phase == .running && $0.hasLiveEvidence } == true)
        try handle.write(contentsOf: row("turn.ended", 1, 2000, ["reason": "completed"]))
        await monitor.refresh()
        let finished = await out.snapshots.last?.activities.first { $0.threadID == session }
        XCTAssertEqual(finished?.phase, .completed); XCTAssertEqual(finished?.isHistoricalCompletion, false)
        await monitor.stop()
    }
}
