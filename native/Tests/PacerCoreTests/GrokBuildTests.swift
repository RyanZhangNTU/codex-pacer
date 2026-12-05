import Foundation
import XCTest
@testable import PacerCore

final class GrokBuildTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_800_000_000)
    private var home: URL!
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }

    private func hook(_ name: String, _ extra: [String: Any] = [:], seconds: Double = 0) throws -> GrokBuildEvent? {
        let base: [String: Any] = ["hook_event_name": name, "conversation_id": "conversation", "generation_id": "turn",
                                   "prompt": "synthetic-secret", "user_email": "synthetic-secret", "text": "synthetic-secret"]
        let data = try JSONSerialization.data(withJSONObject: base.merging(extra) { _, value in value })
        return GrokBuildEvent.decode(data, at: at.addingTimeInterval(seconds), home: home, files: TestFileSystem())
    }

    func testEveryInstalledHookProjectsOnlyItsRoutingAndOutcome() throws {
        let progress: [String: Any] = ["tool_name": "report_progress", "mcp_server_name": "pacer_progress",
            "tool_input": "{\"percent\":41}", "result_json": "{\"content\":[{\"type\":\"text\",\"text\":\"pacer-progress:accepted\"}],\"isError\":false}"]
        let child: [String: Any] = ["parent_conversation_id": "conversation", "subagent_id": "child"]
        let fixtures: [String: [String: Any]] = [
            "beforeSubmitPrompt": [:], "afterMCPExecution": progress, "subagentStart": child,
            "stop": ["status": "aborted"], "subagentStop": child.merging(["status":"error","duration_ms":4500]) { _, value in value }
        ]
        XCTAssertEqual(Set(fixtures.keys), Set(GrokBuildSetup.events))
        for (name, fields) in fixtures {
            let event = try XCTUnwrap(hook(name, fields))
            XCTAssertEqual(event.generation, "turn")
            XCTAssertEqual(event.session, name.hasPrefix("subagent") ? "child" : "conversation")
            XCTAssertEqual(event.parent, name.hasPrefix("subagent") ? "conversation" : nil)
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(event), as: UTF8.self).contains("synthetic-secret"))
            switch name {
            case "afterMCPExecution": XCTAssertEqual(event.percent, 41)
            case "stop": XCTAssertEqual(event.outcome, .aborted)
            case "subagentStop": XCTAssertEqual(event.outcome, .error); XCTAssertEqual(event.duration, 4.5)
            default: XCTAssertEqual(event.kind, .start)
            }
        }
        for change: [String: Any] in [["mcp_server_name": "other"], ["tool_name": "lookalike"],
            ["tool_input": "{\"percent\":true}"], ["result_json": "{}"], ["result_json": "{\"isError\":true}"]] {
            XCTAssertNil(try hook("afterMCPExecution", progress.merging(change) { _, value in value }))
        }
        XCTAssertNil(try hook("sessionEnd"))
        XCTAssertNil(try hook("stop", ["status":"unknown"]))
        XCTAssertNil(try hook("beforeSubmitPrompt", ["generation_id":"../escape"]))
    }

    func testIdentityDurationAndLateDuplicateEventsAcrossClients() throws {
        let first = try XCTUnwrap(hook("beforeSubmitPrompt"))
        let duplicate = try XCTUnwrap(hook("beforeSubmitPrompt", seconds: 2))
        let child = try XCTUnwrap(hook("subagentStart", ["subagent_id": "child"], seconds: 3))
        let end = try XCTUnwrap(hook("stop", ["status":"completed"], seconds: 10))
        let childEnd = try XCTUnwrap(hook("subagentStop", ["subagent_id":"child","status":"error","duration_ms":4000], seconds: 7))
        let events = [end, duplicate, childEnd, child, first, end]
        let turns = GrokBuildHarness.latestTurns(events)
        XCTAssertEqual(turns.count, 2)
        let tasks = turns.map { $0.task(transcript: nil, modified: nil, baseline: .distantPast) }
        XCTAssertEqual(tasks.first?.parentThreadID, "conversation")
        XCTAssertEqual(tasks.first?.turnFailed, true)
        XCTAssertEqual(tasks.last?.phase, .completed)
        XCTAssertEqual(tasks.last?.turnStartedAt, at)
        XCTAssertEqual(tasks.last?.phaseChangedAt, at.addingTimeInterval(10))
        let next = try XCTUnwrap(hook("beforeSubmitPrompt", ["generation_id":"next"], seconds: 9))
        let resumed = try XCTUnwrap(GrokBuildHarness.latestTurns(events + [next]).last)
        XCTAssertEqual(resumed.generation, "next")
        XCTAssertEqual(resumed.task(transcript: nil, modified: nil, baseline: .distantPast).phase, .running)
    }

    func testCompactHeaderAndStripOmitRatesForUnmeasuredModules() throws {
        let grok = SessionActivity.observedSession(provider: .grokBuild, session: "one", stage: .thinking, at: at)
        let context = CompactBarContext(activities: [grok], requests: [], completions: [], sources: [], now: at)
        for strip in [true, false] {
            let request = CompactBarPresentation.Request(language: "en", providers: [.grokBuild, .codex], context: context,
                                                         attached: false, strip: strip)
            let output = try XCTUnwrap(CompactBarPresentation.project(request))
            XCTAssertFalse(output.component(.tps).visible)
            XCTAssertFalse(try XCTUnwrap(output.stripLanes).leading.contains("tps"))
        }
        let idle = CompactBarContext(activities: [], requests: [], completions: [], sources: [], now: at)
        XCTAssertFalse(CompactBarPresentation.rateIsVisible(context: idle, attached: false, strip: false,
                                                             showsStatus: false, language: .english, providers: [.grokBuild]))
    }

    func testTranscriptShapesAnchorsAndTerminalMarkers() throws {
        let root = home.appendingPathComponent("projects/project/agent-transcripts/conversation")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("conversation.jsonl")
        let old = Data("{\"type\":\"turn_ended\",\"status\":\"success\"}\n".utf8)
        try old.write(to: file)
        let anchor = try XCTUnwrap(hook("beforeSubmitPrompt", ["transcript_path": file.path])?.transcript)
        XCTAssertEqual(anchor.offset, UInt64(old.count))
        XCTAssertEqual(anchor.url(in: home, files: TestFileSystem())?.standardizedFileURL.path, file.standardizedFileURL.path)
        let child = try XCTUnwrap(hook("subagentStart", ["subagent_id":"child", "transcript_path":file.path])?.transcript)
        XCTAssertEqual(child.components.suffix(2), ["subagents","child.jsonl"])
        let user = "{\"role\":\"user\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}}\n"
        let tool = "{\"role\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"Shell\",\"input\":{}}]}}\n"
        let output = "{\"role\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}}\n"
        func observation(_ text: String) -> GrokBuildTranscript.Observation? { GrokBuildTranscript.observation(Data(text.utf8)) }
        XCTAssertEqual(observation(user + tool), .tool)
        XCTAssertEqual(observation(user + tool + output), .responding)
        for (status, outcome): (String, GrokBuildEvent.Outcome) in [("success",.completed),("error",.error),("aborted",.aborted)] {
            let terminal = "{\"type\":\"turn_ended\",\"status\":\"\(status)\"}"
            XCTAssertEqual(observation(user + tool + output + terminal), .responding)
            XCTAssertEqual(observation(user + tool + output + terminal + "\n"), .ended(outcome))
            XCTAssertNil(observation(terminal + "\n"))
            XCTAssertNil(observation(user + user + terminal + "\n"))
        }
    }

    func testTranscriptFallbackNeedsOneExistingMatchAcrossBothLayouts() throws {
        let transcripts = home.appendingPathComponent("projects/项目/agent-transcripts")
        let flat = transcripts.appendingPathComponent("conversation.jsonl")
        let nested = transcripts.appendingPathComponent("conversation/conversation.jsonl")
        try FileManager.default.createDirectory(at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        let garbled = home.appendingPathComponent("projects/??/agent-transcripts/conversation.jsonl").path
        func fallback() throws -> GrokBuildTranscript? {
            try hook("beforeSubmitPrompt", ["transcript_path": garbled])?.transcript
        }
        try Data().write(to: transcripts.appendingPathComponent("other.jsonl"))
        XCTAssertNil(try fallback())
        let bytes = Data("prior turn\n".utf8)
        try bytes.write(to: flat)
        let first = try XCTUnwrap(fallback())
        XCTAssertEqual(first.components, ["项目", "agent-transcripts", "conversation.jsonl"])
        XCTAssertEqual(first.offset, UInt64(bytes.count))
        XCTAssertEqual(first.identity, TestFileSystem().metadata(flat)?.identity)
        XCTAssertEqual(try hook("beforeSubmitPrompt")?.transcript, first)
        let child = try XCTUnwrap(hook("subagentStart", ["transcript_path": garbled, "subagent_id": "child"])?.transcript)
        XCTAssertEqual(child.components, ["项目", "agent-transcripts", "conversation", "subagents", "child.jsonl"])

        try Data().write(to: nested)
        XCTAssertNil(try fallback())
        XCTAssertEqual(try hook("beforeSubmitPrompt", ["transcript_path": flat.path])?.transcript, first)
        try FileManager.default.removeItem(at: flat)
        let other = home.appendingPathComponent("projects/second/agent-transcripts/conversation.jsonl")
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: other)
        XCTAssertNil(try fallback())
        try FileManager.default.removeItem(at: other)
        let unique = try XCTUnwrap(fallback())
        XCTAssertEqual(unique.components, ["项目", "agent-transcripts", "conversation", "conversation.jsonl"])
        for path in [home.appendingPathComponent("other.jsonl").path, transcripts.appendingPathComponent("other.jsonl").path] {
            XCTAssertEqual(try hook("beforeSubmitPrompt", ["transcript_path": path])?.transcript, unique)
        }
    }

    func testTranscriptFallbackDeclinesAnIncompleteProjectListing() throws {
        let projects = home.appendingPathComponent("projects")
        let file = projects.appendingPathComponent("match/agent-transcripts/conversation.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: file)
        for i in 1..<256 {
            try FileManager.default.createDirectory(at: projects.appendingPathComponent("project-\(i)"), withIntermediateDirectories: false)
        }
        XCTAssertNotNil(try hook("beforeSubmitPrompt")?.transcript)
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("one-more"), withIntermediateDirectories: false)
        XCTAssertNil(try hook("beforeSubmitPrompt")?.transcript)
        XCTAssertNotNil(try hook("beforeSubmitPrompt", ["transcript_path": file.path])?.transcript)
    }

    func testLossyWorkspacePathsAreNeverReconstructed() throws {
        let actual = home.appendingPathComponent("项目")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: false)
        func workspace(_ url: URL) throws -> String? {
            try hook("beforeSubmitPrompt", ["workspace_roots": [url.path]])?.workspace
        }
        XCTAssertEqual(try workspace(actual), actual.path)
        let question = home.appendingPathComponent("??")
        XCTAssertNil(try workspace(question))
        XCTAssertNil(try workspace(home.appendingPathComponent("\u{FFFD}")))
        #if !os(Windows)
        try FileManager.default.createDirectory(at: question, withIntermediateDirectories: false)
        XCTAssertEqual(try workspace(question), question.path)
        #endif
    }

    private struct NoEvents: ActivityFileEvents {
        func watch(_ url: URL, isDirectory: Bool, changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
    }
    private actor Sink {
        var latest: HarnessActivity?
        func add(_ value: HarnessActivity) { latest = value }
    }
    func testMonitorBaselinesHistoryAndPublishesNewGenerationOnce() async throws {
        let folder = GrokBuildSetup.directory(home)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        func save(_ event: GrokBuildEvent?) throws {
            let event = try XCTUnwrap(event)
            let name = "event-1800000000000000-\(UUID().uuidString).json"
            XCTAssertTrue(GrokBuildEvent.isReceiptName(name))
            try JSONEncoder().encode(event).write(to: folder.appendingPathComponent(name))
        }
        try save(hook("beforeSubmitPrompt"))
        try save(hook("stop", ["status":"completed"], seconds: 1))
        let sink = Sink(), monitor = GrokBuildMonitor(io: .init(files: TestFileSystem(), events: NoEvents(), now: { [at] in at }))
        await monitor.start(home: home, policy: .expanded) { await sink.add($0) }
        let first = await sink.latest
        XCTAssertEqual(first?.activities.first?.isHistoricalCompletion, true)
        try save(hook("beforeSubmitPrompt", ["generation_id":"live"], seconds: 3))
        try save(hook("stop", ["generation_id":"live","status":"aborted"], seconds: 5))
        await monitor.refresh()
        let next = await sink.latest
        XCTAssertEqual(next?.activities.count, 1)
        XCTAssertEqual(next?.activities.first?.phase, .interrupted)
        XCTAssertEqual(next?.activities.first?.turnFailed, false)
        XCTAssertEqual(next?.activities.first?.isHistoricalCompletion, false)
        XCTAssertTrue(next?.requests.isEmpty == true)

        // The child's separate JSONL advances just that row while its
        // parent's reused transcript and generation remain untouched.
        let root = home.appendingPathComponent("projects/project/agent-transcripts/conversation")
        let children = root.appendingPathComponent("subagents")
        try FileManager.default.createDirectory(at: children, withIntermediateDirectories: true)
        let parentFile = root.appendingPathComponent("conversation.jsonl")
        let childFile = children.appendingPathComponent("child.jsonl")
        try Data().write(to: parentFile)
        try save(hook("subagentStart", ["subagent_id": "child", "transcript_path": parentFile.path], seconds: 6))
        let transcript = """
        {"role":"user","message":{"content":[{"type":"text","text":"synthetic child input"}]}}
        {"role":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{}}]}}
        """ + "\n"
        try Data(transcript.utf8).write(to: childFile)
        try FileManager.default.setAttributes([.modificationDate: at.addingTimeInterval(7)], ofItemAtPath: childFile.path)
        await monitor.refresh()
        let childUpdate = await sink.latest
        let child = try XCTUnwrap(childUpdate?.activities.first { $0.threadID == "child" })
        XCTAssertEqual(child.stage, .tool)
        XCTAssertEqual(child.parentThreadID, "conversation")
        XCTAssertEqual(childUpdate?.activities.first { $0.threadID == "conversation" }?.phase, .interrupted)
        await monitor.stop()
    }
}
