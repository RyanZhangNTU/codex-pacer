import Foundation
import XCTest
@testable import PacerCore
@testable import PacerEngineSupport

private typealias Object = [String: Any]

private final class HistoryReplies: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []

    func append(_ data: Data) {
        lock.withLock { frames.append(data) }
    }

    func take(id: String? = nil, state: String? = nil) -> Object? {
        lock.withLock {
            for (index, bytes) in frames.enumerated() {
                guard bytes.last == 10, !bytes.dropLast().contains(10),
                      let frame = try? JSONSerialization.jsonObject(with: bytes) as? Object else { continue }
                if let state {
                    guard frame["type"] as? String == "historyImport", (frame["import"] as? Object)?["state"] as? String == state else { continue }
                } else if frame["id"] as? String != id { continue }
                frames.remove(at: index)
                return frame
            }
            return nil
        }
    }
}

private final class CheckpointGate: HistoryStorage, @unchecked Sendable {
    private let files: WindowsHistoryStorage
    private let lock = NSLock()
    private var first = true
    let resume = DispatchSemaphore(value: 0)

    init(_ fixture: EngineHistoryFixture) { files = WindowsHistoryStorage(fixture: fixture) }
    func prepare() throws { try files.prepare() }
    func names() throws -> Set<String> { try files.names() }
    func read(_ name: String) throws -> Data { try files.read(name) }
    func remove(_ name: String) throws { try files.remove(name) }
    func replace(_ name: String, with bytes: Data) throws {
        try files.replace(name, with: bytes)
        if name.hasSuffix(".checkpoints"), lock.withLock({ defer { first = false }; return first }) {
            _ = resume.wait(timeout: .now() + TestWait.limit)
        }
    }
}

private final class MissingTranscripts: HistoryOriginalFiles, @unchecked Sendable {
    private let lock = NSLock()
    private let cancelFirst: Bool
    private var searches = 0
    var count: Int { lock.withLock { searches } }

    init(cancelFirst: Bool = false) { self.cancelFirst = cancelFirst }
    func entries(in directory: URL) -> [URL] {
        let first = lock.withLock { searches += 1; return searches == 1 }
        if first && cancelFirst { withUnsafeCurrentTask { $0?.cancel() } }
        return []
    }
    func metadata(_ url: URL, followingSymbolicLinks: Bool) -> PlatformFileMetadata? { nil }
    func read(_ url: URL, offset: UInt64, maximumBytes: Int) throws -> Data { throw CocoaError(.fileReadNoSuchFile) }
    func original(_ file: URL, under home: URL, identity: String, offset: UInt64, limit: Int) throws -> Data { throw CocoaError(.fileReadNoSuchFile) }
    func replace(_ url: URL, with data: Data) -> Bool { false }
}

private extension EngineRuntime {
    func showHistoryIsland(_ island: EngineHistoryIsland) { historyQueries.island = island }
    var observingHistory: Bool { historyQueries.observer != nil }
    var detailRoots: Set<String> { Set(historyQueries.cache.detail?.analytics.work.map(\.root) ?? []) }
    var holdsHistory: Bool {
        !historyQueries.active.isEmpty || historyQueries.cache.detail != nil || !historyQueries.cache.list.titles.isEmpty
            || historyQueries.cache.overview.today != nil
    }
}

final class EngineHistoryQueryTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-pipe-" + UUID().uuidString, isDirectory: true)
    private let replies = HistoryReplies()
    private let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(36 * 3600 + 120)
    private let thread = "00000000-0000-4000-8000-000000000001"
    private let child = "00000000-0000-4000-8000-000000000002"
    private let runThread = "00000000-0000-4000-8000-000000000003"
    private let ended = "00000000-0000-4000-8000-000000000004"
    private let reviewer = "00000000-0000-4000-8000-000000000006"
    private let ssh = ConnectionSource.sshPrefix + "east", wsl = ConnectionSource.wslPrefix + "west"
    private let missing = String(repeating: "A", count: 22)
    private var list: Object { ["range": ["kind": "sevenDays"], "sort": "newest", "offset": 0] }
    private var stats: Object { ["period": "week", "metric": "tokens", "grouping": "model", "axis": "date"] }
    private var claude: URL { root.appendingPathComponent("claude", isDirectory: true) }

    private func fixture() throws -> EngineHistoryFixture {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try EngineHistoryFixture(root: root, profile: root.appendingPathComponent("profile"), data: [root.appendingPathComponent("data")])
    }

    private func engine(recording: Bool = true, storage: (any HistoryStorage)? = nil) async throws -> EngineRuntime {
        let folder: EngineHistoryFixture?
        if recording { folder = try fixture() } else { folder = nil }
        let runtime = EngineRuntime(demo: true, now: { [now] in now }, dismissalStore: nil, historyStorage: storage,
            historyFixture: folder, output: { [replies] in replies.append($0) })
        addTeardownBlock { [root] in
            await runtime.stop()
            try? FileManager.default.removeItem(at: root)
        }
        _ = await runtime.receive(try frame("initialize", id: "init", params: ["enabledProviders": ["codex", "claude", "deepseek"]]))
        XCTAssertTrue(replies.take(id: "init")?["ok"] as? Bool == true)
        return runtime
    }

    private func frame(_ method: String, id: String, params: Object) throws -> Data {
        var bytes = try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "id": id, "method": method, "params": params])
        bytes.append(contentsOf: [13, 10])
        var framer = EngineFramer()
        let prefix = try framer.append(Data(bytes.prefix(7)))
        XCTAssertTrue(prefix.isEmpty)
        let frames = try framer.append(Data(bytes.dropFirst(7)))
        return try XCTUnwrap(frames.first)
    }

    @discardableResult
    private func ask(_ runtime: EngineRuntime, _ method: String, _ fields: Object = [:], error: String? = nil) async throws -> Object {
        let id = UUID().uuidString
        _ = await runtime.receive(try frame(method, id: id, params: ["history": fields]))
        let response = try XCTUnwrap(replies.take(id: id))
        XCTAssertEqual(response["protocolVersion"] as? Int, 1)
        if let error {
            XCTAssertEqual(response["type"] as? String, "error")
            XCTAssertEqual(response["code"] as? String, error)
            XCTAssertEqual(response.count, 4)
            return [:]
        }
        XCTAssertEqual(response["type"] as? String, "result")
        XCTAssertTrue(response["ok"] as? Bool == true)
        return try XCTUnwrap(response["value"] as? Object)
    }

    private func recorder(_ runtime: EngineRuntime) async throws -> HistoryRecorder {
        let history = await runtime.history
        return try XCTUnwrap(history?.recorder)
    }

    private func transcript() throws {
        let file = claude.appendingPathComponent("projects/sample/\(thread).jsonl")
        let meta = file.deletingPathExtension().appendingPathComponent("subagents/agent-\(child).meta.json")
        try FileManager.default.createDirectory(at: meta.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter()
        let lines = [
            #"{"type":"user","sessionId":"\#(thread)","timestamp":"\#(stamp.string(from: now.addingTimeInterval(-60)))","promptId":"turn","cwd":"C:/sample/PrivateFolder","message":{"role":"user","content":"sample"}}"#,
            #"{"type":"assistant","sessionId":"\#(thread)","timestamp":"\#(stamp.string(from: now.addingTimeInterval(-40)))","requestId":"one","message":{"id":"m1","model":"claude-opus-5-5","content":[{"type":"tool_use","id":"call","name":"Bash","input":{"command":"echo PrivateCommand"}}],"usage":{"input_tokens":10,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":40}}}"#,
            #"{"type":"custom-title","sessionId":"\#(thread)","customTitle":"LookupOnlyName"}"#
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        try Data(#"{"agentType":"Explore","description":"PrivateAgent"}"#.utf8).write(to: meta)
    }

    @discardableResult
    private func seed(_ runtime: EngineRuntime, agents: Bool = false, delegation: ClaudeCodexDelegation.Mode? = nil, count: Int = 1,
                      remote: (host: String, transport: HistoryTransport)? = nil) async throws -> [String: String] {
        let recorder = try await recorder(runtime)
        let secret = await recorder.lookupKey()
        let key = try XCTUnwrap(secret)
        let at = now.historyMS
        var ids: [String: String] = [:]
        func add(_ session: String, _ provider: AgentProvider, parent: String? = nil, finished: Bool = false, requests: Int = 1) {
            let home = root.appendingPathComponent(provider.rawValue, isDirectory: true)
            let id = remote.map { key.digest("history-remote-session", provider.rawValue, $0.host, key.digest("history-root", "fixture"), session) }
                ?? key.session(provider, home: home, thread: session)
            ids[session] = id
            let segment = key.digest("segment", id, "turn")
            let model = provider == .codex ? "gpt-6.3-astra" : "claude-opus-5-5"
            var value = HistorySegment(id: segment, session: id, provider: provider, parent: parent, host: remote?.host, project: "PrivateFolder",
                                       model: model, start: at - 60_000, last: at - 500, partial: false,
                                       marks: [.init(at: at - 60_000, state: .running)], transport: remote?.transport ?? .local)
            let speed: HistorySpeed = provider == .codex ? .ultrafast : finished ? .standard : .fast
            for index in 0..<requests {
                let name = key.digest("request", segment, String(index))
                value.requests[name] = .init(id: name, at: at - 40_000 + index, model: model,
                    tokens: .init(input: 10, read: 0, write: 0, output: 40), speed: speed)
            }
            if session == thread {
                let call = key.digest("tool", segment, "call")
                value.tools[call] = .init(id: call, name: "Bash", start: at - 20_000, mode: .foreground)
            }
            if provider == .codex { value.markDelegated() }
            if finished { value.marks.append(.init(at: at - 500, state: .completed)) }
            recorder.queue.sync { recorder.store.edit(HistoryStore.day(at)) { $0.segments[segment] = value } }
        }
        add(thread, .claude, requests: count)
        if agents { add(child, .claude, parent: ids[thread]) }
        if let delegation {
            add(runThread, .codex, requests: delegation == .review ? 0 : 1)
            if delegation == .review { add(reviewer, .codex, parent: ids[runThread]) }
            add(ended, .claude, finished: true)
        }
        return ids
    }

    func testNoRecorderAndFormats() async throws {
        let runtime = try await engine(recording: false)
        let unavailable: [(String, Object)] = [("historyStats", stats), ("historyTasks", list), ("historyQuota", [:]),
                                              ("historyRecords", [:]), ("historyEstimate", [:]), ("historyLeave", ["slot": "overview"])]
        for (method, request) in unavailable {
            try await ask(runtime, method, request, error: "historyUnavailable")
        }
        let formats = try await ask(runtime, "historyFormats")
        XCTAssertEqual(formats["language"] as? String, L10n.language.rawValue)
        XCTAssertEqual((formats["patterns"] as? Object)?.count, 8)
        let overview = try await ask(runtime, "historyOverview")
        XCTAssertTrue(overview["connected"] as? Bool == false)
        XCTAssertNil(overview["today"])
        XCTAssertFalse((overview["cards"] as? [Object] ?? []).isEmpty)
    }

    func testPatternsMatchHistoryStyles() throws {
        let styles: [String: Date.FormatStyle] = [
            "Md": .dateTime.month(.defaultDigits).day(), "MMMd": .dateTime.month(.abbreviated).day(),
            "MMMdE": .dateTime.month().day().weekday(), "yMMMM": .dateTime.year().month(.wide),
            "MMMM": .dateTime.month(.wide), "MMM": .dateTime.month(.abbreviated),
            "E": .dateTime.weekday(.abbreviated), "y": .dateTime.year()
        ]
        for locale in [Locale(identifier: "en_US"), Locale(identifier: "zh-Hans_CN")] {
            let formats = EngineHistoryFormats(locale: locale)
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            for (template, style) in styles {
                formatter.dateFormat = try XCTUnwrap(formats.patterns[template])
                var localized = style.locale(locale)
                localized.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
                for seconds in [1_700_000_000, 1_709_208_000, 1_800_000_000] {
                    let date = Date(timeIntervalSince1970: Double(seconds))
                    XCTAssertEqual(formatter.string(from: date), localized.format(date), template)
                }
            }
        }
    }

    func testValidationAndSizeLimit() async throws {
        let runtime = try await engine()
        let cases: [Object] = [
            ["range": ["kind": "span", "start": 12, "end": 1]], ["range": ["kind": "day"]], ["sort": "latest"],
            ["provider": "unknown"], ["result": "pending"], ["speedMode": 4], ["slot": 168], ["slot": -1], ["offset": -1],
            ["source": ["kind": "machine"]], ["source": ["kind": "remote"]], ["host": missing + "A"],
            ["text": "one\ntwo"], ["text": String(repeating: "é", count: 513)], ["since": "18446744073709551616"]
        ]
        for fields in cases {
            try await ask(runtime, "historyTasks", list.merging(fields) { _, b in b }, error: "invalidCommand")
        }
        try await ask(runtime, "historyStats", stats.merging(["anchor": Int.max]) { _, b in b }, error: "invalidCommand")
        try await ask(runtime, "historyTask", ["id": "bad", "day": 1, "offset": 0, "reuse": true], error: "invalidCommand")
        try await ask(runtime, "historyRetention", ["days": 29], error: "invalidCommand")
        try await ask(runtime, "historyImport", ["action": "resume"], error: "invalidCommand")
        try await ask(runtime, "historyLeave", ["slot": "other"], error: "invalidCommand")
        for path in ["export.csv", root.appendingPathComponent("missing/export.csv").path, "C:/" + String(repeating: "a", count: 32768)] {
            try await ask(runtime, "historyExport", ["path": path, "interval": ["start": 0, "end": 1]], error: "invalidCommand")
        }
        let limit = EngineProtocol.maximumHistoryBytes
        XCTAssertEqual(limit, 8 << 20)
        XCTAssertEqual(EngineProtocol.maximumSnapshotBytes, 1 << 20)
        let data = Data(repeating: 32, count: limit + 1)
        XCTAssertThrowsError(try EngineHistoryQueries.result(data, id: "big")) {
            XCTAssertEqual($0 as? EngineHistoryFailure, .historyTooLarge)
        }
        let recorder = try await recorder(runtime)
        let ids = try await seed(runtime)
        let id = try XCTUnwrap(ids[thread]), at = now.historyMS
        recorder.queue.sync {
            recorder.store.edit(HistoryStore.day(at)) { day in
                for key in day.segments.keys { day.segments[key]?.project = String(repeating: "x", count: limit) }
            }
        }
        try await ask(runtime, "historyTask", ["id": id, "day": at, "offset": 0, "reuse": false], error: "historyTooLarge")
        try await ask(runtime, "historyClear")
    }

    func testTasksFilterTheSameModelBySpeed() async throws {
        let runtime = try await engine()
        let ids = try await seed(runtime, delegation: .task)
        var filter = list
        filter["model"] = "claude-opus-5-5"
        let both = try await ask(runtime, "historyTasks", filter)
        XCTAssertEqual(both["total"] as? Int, 2)
        for (mode, session) in [(1, ended), (2, thread)] {
            filter["speedMode"] = mode
            let reply = try await ask(runtime, "historyTasks", filter)
            XCTAssertEqual(reply["total"] as? Int, 1)
            let task = try XCTUnwrap((reply["rows"] as? [Object])?.first?["task"] as? Object)
            XCTAssertEqual(task["id"] as? String, ids[session])
            XCTAssertEqual(task["speedMode"] as? Int, mode)
        }
    }

    func testWindowClipsListAndDetailEvenWhenReusingTheSameTask() async throws {
        let runtime = try await engine()
        let ids = try await seed(runtime, count: 3)
        let id = try XCTUnwrap(ids[thread]), at = now.historyMS - 40_000
        var read: Object = ["id": id, "day": at, "offset": 0, "reuse": false]
        for count in [1, 2] {
            let range: Object = ["kind": "span", "start": at, "end": at + count]
            let tasks = try await ask(runtime, "historyTasks", list.merging(["range": range]) { _, b in b })
            XCTAssertEqual((tasks["interval"] as? Object)?["start"] as? Int, at)
            XCTAssertEqual((tasks["usage"] as? Object)?["requests"] as? Int, count)
            read["range"] = range
            let detail = try await ask(runtime, "historyTask", read)
            XCTAssertEqual((detail["page"] as? Object)?["count"] as? Int, count)
            read["reuse"] = true
        }
    }

    func testListTitlesRevisionDetailReuseAndLeave() async throws {
        let runtime = try await engine()
        try transcript()
        let ids = try await seed(runtime, agents: true, count: 257)
        let id = try XCTUnwrap(ids[thread]), agent = try XCTUnwrap(ids[child])
        let first = try await ask(runtime, "historyTasks", list)
        let revision = try XCTUnwrap(first["revision"] as? String)
        XCTAssertNotNil(UInt64(revision))
        XCTAssertEqual(first["total"] as? Int, 1)
        XCTAssertEqual((first["models"] as? Object)?["claude/claude-opus-5-5"] as? String, ModelDisplay.name("claude-opus-5-5", provider: .claude))
        let poll = list.merging(["since": revision]) { _, b in b }
        let unchanged = try await ask(runtime, "historyTasks", poll)
        XCTAssertTrue(unchanged["unchanged"] as? Bool == true)
        let titles = try await ask(runtime, "historyTitles")
        XCTAssertTrue((titles["titles"] as? Object)?[id] as? String == "LookupOnlyName")
        let search = list.merging(["text": "lookuponly"]) { _, b in b }
        let matched = try await ask(runtime, "historyTasks", search)
        XCTAssertEqual(matched["total"] as? Int, 1)
        XCTAssertTrue((matched["rows"] as? [Object])?.first?["title"] as? String == "LookupOnlyName")
        let machine = list.merging(["source": ["kind": "machine", "host": missing]]) { _, b in b }
        let dropped = try await ask(runtime, "historyTasks", machine)
        XCTAssertTrue(dropped["sourceDropped"] as? Bool == true)
        XCTAssertEqual(dropped["count"] as? Int, 1)
        let task: Object = ["id": id, "day": now.historyMS - 60_000, "offset": 0, "reuse": false]
        let detail = try await ask(runtime, "historyTask", task)
        XCTAssertTrue(detail["running"] as? Bool == true)
        XCTAssertEqual((detail["page"] as? Object)?["count"] as? Int, 257)
        let taskRevision = try XCTUnwrap(detail["revision"] as? String)
        let taskPoll = task.merging(["since": taskRevision]) { _, b in b }
        let same = try await ask(runtime, "historyTask", taskPoll)
        XCTAssertTrue(same["unchanged"] as? Bool == true)
        let text = try await ask(runtime, "historyTaskText", ["refreshNames": true])
        XCTAssertTrue((text["commands"] as? [String: String])?.values.contains("echo PrivateCommand") == true)
        XCTAssertTrue((text["agents"] as? [String: Object])?[agent]?["title"] as? String == "PrivateAgent")
        try await seed(runtime, agents: true, delegation: .task, count: 258)
        let focused = try await ask(runtime, "historyTask", task.merging(["agent": agent, "reuse": true]) { _, b in b })
        XCTAssertTrue((focused["page"] as? Object)?["focus"] as? String == agent)
        let paged = try await ask(runtime, "historyTask", task.merging(["offset": 256, "reuse": true]) { _, b in b })
        XCTAssertEqual(((paged["page"] as? Object)?["requests"] as? [Object])?.count, 1)
        XCTAssertEqual(paged["revision"] as? String, taskRevision)
        let changed = try await ask(runtime, "historyTask", taskPoll)
        XCTAssertEqual((changed["page"] as? Object)?["count"] as? Int, 258)
        let roots = await runtime.detailRoots
        XCTAssertEqual(roots, [id])
        XCTAssertNotEqual(changed["revision"] as? String, taskRevision)
        let later = try await ask(runtime, "historyTasks", poll)
        XCTAssertNotEqual(later["revision"] as? String, revision)
        try await ask(runtime, "historyLeave", ["slot": "task"])
        try await ask(runtime, "historyLeave", ["slot": "tasks"])
        let retained = await runtime.holdsHistory
        XCTAssertFalse(retained)
        let empty = try await ask(runtime, "historyTasks", search)
        XCTAssertEqual(empty["total"] as? Int, 0)
        let absent = try await ask(runtime, "historyTask", task.merging(["id": missing]) { _, b in b })
        XCTAssertNil(absent["page"])
    }

    private func island(hidden: Bool, mode: ClaudeCodexDelegation.Mode = .task, source: String? = nil, omitting: String? = nil) -> EngineHistoryIsland {
        func activity(_ thread: String, _ provider: AgentProvider, host: String? = nil, finished: Bool = false) -> SessionActivity {
            let id = provider.activityID(sessionID: thread, sourceHostID: host)
            var value = SessionActivity(id: id, sourceHost: host.map { _ in "PrivateMachine" }, sourceHostID: host, provider: provider, sessionID: thread)
            value.applyObservedTitle("PrivateTitle", project: "PrivateFolder")
            value.applyObservedTurn(finished ? .finished : .working(.tool), id: "turn", started: now.addingTimeInterval(-80),
                                    at: now.addingTimeInterval(-1), live: true, model: nil)
            return value
        }
        let parent = activity(thread, .claude, host: source)
        var helper = activity(child, .claude, host: source)
        helper.updateParent(thread)
        helper.subagentDisplay = SubagentDisplay(claudeType: nil, description: "IslandAgent")
        var delegated = activity(runThread, .codex, host: source)
        let reference: ClaudeCodexDelegation.RunReference = source.map { .ssh(sourceID: $0, session: thread, run: runThread) } ?? .local(root)
        var link = CodexDelegationLink(parentID: parent.id, label: "PrivateRun", mode: mode, write: false, worktree: false,
                                       status: .running, started: now.addingTimeInterval(-65), reference: reference)
        link.rootThread = runThread
        delegated.codexDelegation = link
        let remote = activity("00000000-0000-4000-8000-000000000005", .claude, host: ConnectionSource.sshPrefix + "PrivateMachine")
        var activities = [parent, helper, delegated, remote, activity(ended, .claude, host: source, finished: true)]
        if mode != .task {
            var review = activity(reviewer, .codex, host: source, finished: mode == .resume)
            review.consumeLive(["method": "metadata", "threadId": reviewer, "parentThreadId": runThread, "source": "subAgentReview",
                                "originator": ClaudeCodexDelegation.originator, "at": now.timeIntervalSince1970])
            if mode == .resume {
                // The previous review can still name the same root when the follow-up starts.
                link = CodexDelegationLink(parentID: parent.id, label: nil, mode: .review, write: false, worktree: false,
                                           status: .ok, started: now.addingTimeInterval(-75), directory: root.appendingPathComponent("previous"))
                link.rootThread = runThread
                link.ended = now.addingTimeInterval(-70)
            }
            review.codexDelegation = link
            activities.append(review)
        }
        if let omitting { activities.removeAll { $0.threadID == omitting } }
        let presentation = ActivityTaskPresentation(activities: activities, requests: [], inbox: CompletionInbox(),
            options: .init(hideProjects: hidden, showsDelegationRows: true), at: now)
        return .init(presentation: presentation, activities: activities, links: [
            .init(activityID: parent.id, provider: "claude", context: "sample"),
            .init(activityID: remote.id, provider: "claude", context: "remote")
        ])
    }

    func testOverviewMatchingBranchesEndingsAndStableTag() async throws {
        let runtime = try await engine()
        try transcript()
        let ids = try await seed(runtime, agents: true, delegation: .task)
        let shown = island(hidden: false)
        await runtime.showHistoryIsland(shown)
        let overview = try await ask(runtime, "historyOverview")
        XCTAssertTrue(overview["connected"] as? Bool == true)
        let cards = try XCTUnwrap(overview["cards"] as? [Object])
        let parent = try XCTUnwrap(cards.first { ($0["page"] as? Object)?["id"] as? String == ids[thread] })
        XCTAssertTrue(parent["canOpen"] as? Bool == true)
        XCTAssertEqual(parent["speedMode"] as? Int, 2)
        XCTAssertTrue((parent["step"] as? Object)?["command"] as? String == "echo PrivateCommand")
        for (session, card) in [(thread, parent["id"] as? String), (runThread, AgentProvider.codex.activityID(sessionID: runThread))] {
            let task = try await ask(runtime, "historyTask", ["id": try XCTUnwrap(ids[session]), "day": now.historyMS - 60_000, "offset": 0, "reuse": false])
            XCTAssertEqual(task["activity"] as? String, card)
        }
        let masked = EngineHistoryIdentifier(island(hidden: true), hidden: true), plain = EngineHistoryIdentifier(shown, hidden: false)
        for activity in shown.activities {
            XCTAssertEqual(plain(activity.id), activity.id)
            XCTAssertEqual(masked(activity.id), activity.sourceHostID == nil ? activity.id : "remote")
        }
        let branches = try XCTUnwrap(parent["branches"] as? [Object])
        let runs = branches.first { $0["kind"] as? String == "codex" }
        let line = try XCTUnwrap((runs?["lines"] as? [Object])?.first)
        XCTAssertTrue((line["page"] as? Object)?["id"] as? String == ids[runThread])
        XCTAssertEqual((line["icon"] as? Object)?["provider"] as? String, "codex")
        XCTAssertEqual(line["speedMode"] as? Int, 3)
        XCTAssertEqual((line["usage"] as? Object)?["requests"] as? Int, 1)
        let agents = branches.first { $0["kind"] as? String == "subagents" }
        XCTAssertTrue((agents?["lines"] as? [Object])?.first?["title"] as? String == "IslandAgent")
        XCTAssertEqual((agents?["lines"] as? [Object])?.first?["speedMode"] as? Int, 2)
        let endings = try XCTUnwrap(overview["endings"] as? [Object])
        let ending = try XCTUnwrap(endings.first { ($0["page"] as? Object)?["id"] as? String == ids[ended] })
        XCTAssertEqual(ending["speedMode"] as? Int, 1)
        XCTAssertNotNil(overview["today"])
        let tag = try XCTUnwrap(overview["tag"] as? String)
        let previous = try await ask(runtime, "historyOverview", ["tag": tag])
        XCTAssertTrue(previous["unchanged"] as? Bool == true)
        let history = await runtime.history
        var state = EngineHistoryOverview()
        try await state.read(try XCTUnwrap(history), island: shown, hidden: false, now: now)
        let later = now.addingTimeInterval(2)
        let reply = EngineHistoryListing(shown, overview: state, connected: true, hidden: false, now: later)
        let bytes = try reply.encoded(now: later, matching: tag)
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? Object)
        XCTAssertTrue(value["unchanged"] as? Bool == true)
    }

    func testOverviewCancelledLookupAndCachedAnswer() async throws {
        let runtime = try await engine()
        try transcript()
        let ids = try await seed(runtime, agents: true)
        let id = try XCTUnwrap(ids[thread]), agent = try XCTUnwrap(ids[child])
        let current = await runtime.history
        let history = try XCTUnwrap(current), shown = island(hidden: false, omitting: child)
        var state = EngineHistoryOverview()
        try await state.read(history, island: shown, hidden: true, now: now)
        let files = MissingTranscripts(cancelFirst: true)
        let lookup = HistoryDetailLookup(recorder: history.recorder, homes: [.claude: claude], files: files)
        let cancelled = Task { [state, now] in
            var result = state
            do { try await result.nameTasks(lookup, alreadyNamed: [], now: now); XCTFail("The lookup must cancel") }
            catch is CancellationError { }
            return result
        }
        state = try await cancelled.value
        XCTAssertEqual(files.count, 1)
        XCTAssertNil(state.details[id])
        try await state.read(history, island: shown, hidden: false, now: now)
        XCTAssertTrue(state.details[id]?.commands.values.contains("echo PrivateCommand") == true)
        XCTAssertEqual(state.details[id]?.agents[agent]?.title, "PrivateAgent")
        try await state.nameTasks(lookup, alreadyNamed: [], now: now.addingTimeInterval(10))
        XCTAssertEqual(files.count, 1)

        let day = HistoryStore.day(now.historyMS)
        history.recorder.queue.sync {
            history.recorder.store.edit(day) { records in
                for key in records.segments.keys { records.segments[key]?.tools.removeAll() }
            }
        }
        try await state.read(history, island: shown, hidden: false, now: now.addingTimeInterval(11))
        XCTAssertTrue(state.details[id]?.commands.isEmpty == true)
        XCTAssertEqual(state.details[id]?.agents[agent]?.title, "PrivateAgent")
    }

    func testOverviewRetriesMissingCommandsEveryTenSecondsAtMostThreeTimes() async throws {
        let runtime = try await engine()
        try await seed(runtime)
        let current = await runtime.history
        let history = try XCTUnwrap(current), files = MissingTranscripts()
        let lookup = HistoryDetailLookup(recorder: history.recorder, homes: [.claude: claude], files: files)
        var state = EngineHistoryOverview()
        try await state.read(history, island: island(hidden: false), hidden: true, now: now)
        for (seconds, attempts) in [(0.0, 1), (9.999, 1), (10.0, 2), (19.999, 2), (20.0, 3), (30.0, 3)] {
            try await state.nameTasks(lookup, alreadyNamed: [], now: now.addingTimeInterval(seconds))
            XCTAssertEqual(files.count, attempts)
        }
    }

    private func attach(_ source: String, to remote: RemoteHistoryFactory) async throws -> (host: String, transport: HistoryTransport) {
        let connection = remote.connect(.init(id: source, name: "Sample", alias: "sample", home: ""), id: UUID())
        let ticket = await connection.attach(.claude, root: "fixture", version: 1)
        // WSL has no delegation ledger, but its threads use the same remote lookup.
        let codex = await connection.attach(source == ssh ? .delegation : .codex, root: "fixture", version: 1)
        XCTAssertNotNil(codex)
        return (try XCTUnwrap(ticket?.host), source == ssh ? .ssh : .wsl)
    }

    func testReviewAndResumeUseTheRootPageAndTheVisibleRun() async throws {
        let runtime = try await engine(), recorder = try await recorder(runtime)
        let remote = RemoteHistoryFactory(recorder: recorder, providers: [.codex, .claude])
        defer { remote.stop() }
        let cases: [(ClaudeCodexDelegation.Mode, String?)] = [(.resume, nil), (.review, nil), (.review, ssh), (.review, wsl)]
        for (mode, source) in cases {
            var place: (host: String, transport: HistoryTransport)?
            if let source {
                try await ask(runtime, "historyClear")
                place = try await attach(source, to: remote)
            }
            let ids = try await seed(runtime, delegation: mode, remote: place)
            let rootID = try XCTUnwrap(ids[runThread])
            let omissions: [String?] = mode == .review ? [nil, runThread, reviewer] : [nil]
            for hidden in [false, true] {
                _ = await runtime.receive(try frame("configure", id: "privacy", params: ["hideProjects": hidden]))
                for omitted in omissions {
                    let shown = island(hidden: hidden, mode: mode, source: source, omitting: omitted)
                    await runtime.showHistoryIsland(shown)
                    let session = mode == .review && omitted != reviewer ? reviewer : runThread
                    let activity = AgentProvider.codex.activityID(sessionID: session, sourceHostID: source)
                    let expected = hidden && source != nil ? EngineHistoryListing.digest(Data(activity.utf8)) : activity
                    let overview = try await ask(runtime, "historyOverview")
                    let cards = try XCTUnwrap(overview["cards"] as? [Object])
                    let runs = cards.flatMap { $0["branches"] as? [Object] ?? [] }.first { $0["kind"] as? String == "codex" }
                    let line = try XCTUnwrap((runs?["lines"] as? [Object])?.first)
                    XCTAssertEqual(line["id"] as? String, expected)
                    XCTAssertEqual((line["page"] as? Object)?["id"] as? String, rootID)
                    XCTAssertEqual(((line["usage"] as? Object)?["tokens"] as? Object)?["output"] as? Int, 40)
                    let task = try await ask(runtime, "historyTask", ["id": rootID, "day": now.historyMS, "offset": 0, "reuse": false])
                    XCTAssertEqual(task["activity"] as? String, expected)
                }
            }
        }
    }

    func testRemoteEndingUsesTheHostWithRecords() async throws {
        let runtime = try await engine(), recorder = try await recorder(runtime)
        let remote = RemoteHistoryFactory(recorder: recorder, providers: [.codex, .claude])
        defer { remote.stop() }
        for source in [ssh, wsl] {
            let place = try await attach(source, to: remote)
            _ = try await attach(source == ssh ? wsl : ssh, to: remote)
            let ids = try await seed(runtime, delegation: .task, remote: place)
            await runtime.showHistoryIsland(island(hidden: false, source: source))
            let overview = try await ask(runtime, "historyOverview")
            let endings = try XCTUnwrap(overview["endings"] as? [Object])
            XCTAssertEqual(endings.count, 1)
            let ending = try XCTUnwrap(endings.first)
            XCTAssertEqual(ending["activity"] as? String, AgentProvider.claude.activityID(sessionID: ended, sourceHostID: source))
            XCTAssertEqual((ending["page"] as? Object)?["id"] as? String, ids[ended])
            XCTAssertEqual((ending["usage"] as? Object)?["requests"] as? Int, 1)
            try await ask(runtime, "historyClear")
        }
    }

    func testServicesWithSeveralQuotasNameEachOnTheWire() async throws {
        let home = root.appendingPathComponent("antigravity", isDirectory: true), reset = now.addingTimeInterval(3 * 86_400)
        let used = ["3p": 2.0, "gemini": 4.0]
        let reading = QuotaSnapshot(buckets: used.map { group, used in
            .init(id: group, name: nil, plan: nil, windows: [.init(id: group, usedPercent: 10 + used, durationMinutes: 10080, resetsAt: reset)], credits: nil)
        }, capturedAt: now, accountScope: "sample", resetCredits: nil)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try JSONEncoder().encode(reading).write(to: home.appendingPathComponent("quota.json"))
        let runtime = try await engine(), recorder = try await recorder(runtime)
        let secret = await recorder.lookupKey()
        let key = try XCTUnwrap(secret), at = now.historyMS
        let id = key.session(.antigravity, home: home, thread: thread)
        let scope = key.digest("quota", "antigravity", home.standardizedFileURL.path, "sample")
        recorder.queue.sync {
            recorder.store.edit(HistoryStore.day(at)) { day in
                let segment = key.digest("segment", id, "turn"), request = key.digest("request", segment, "0")
                var value = HistorySegment(id: segment, session: id, provider: .antigravity, parent: nil, project: nil,
                                           model: "gemini-3.5-pro", start: at - 60_000, last: at - 500, partial: false,
                                           marks: [.init(at: at - 60_000, state: .running), .init(at: at - 500, state: .completed)])
                value.requests[request] = .init(id: request, at: at - 40_000, model: "gemini-3.5-pro", tokens: .init(input: 10, read: 0, write: 0, output: 40))
                day.segments[segment] = value
                // The first live reading can't tell what was used before it.
                for (group, used) in used {
                    for (before, level) in [(50_000, 10), (30_000, 10 + used)] {
                        day.quota.append(HistoryQuota(provider: .antigravity, scope: scope, window: key.digest("window", group), minutes: 10080,
                                                      reset: reset.historyMS, at: at - before, used: level, group: group))
                    }
                }
            }
        }
        let quota = try await ask(runtime, "historyQuota")
        XCTAssertEqual((quota["allowances"] as? [Object])?.compactMap { $0["group"] as? String }, ["gemini", "3p"])
        XCTAssertEqual((quota["quotaGroups"] as? [String: [Object]])?["antigravity"]?.compactMap { $0["id"] as? String }, ["gemini", "3p"])
        XCTAssertEqual(quota["mixedVendors"] as? [String], ["antigravity"])
        let usage = try await ask(runtime, "historyStats", stats.merging(["metric": "quota", "grouping": "service"]) { _, b in b })
        XCTAssertEqual(((usage["overview"] as? Object)?["quota"] as? [Object])?.compactMap { $0["group"] as? String }, ["gemini", "3p"])
        let overview = try await ask(runtime, "historyOverview")
        let today = try XCTUnwrap(overview["today"] as? Object)
        let readings = try XCTUnwrap(today["quota"] as? [Object])
        XCTAssertEqual(readings.compactMap { $0["name"] as? String }, ["gemini", "3p"].map { HistoryQuotaMeter(.antigravity, group: $0).name })
        XCTAssertEqual(readings.compactMap { $0["percent"] as? Double }, [4, 2])
        let found = try await ask(runtime, "historyTasks", list.merging(["text": L10n.text("windows.history.onDevice")]) { _, b in b })
        XCTAssertEqual(found["total"] as? Int, 1)
    }

    func testPrivacyAcrossCommandsAndClear() async throws {
        let runtime = try await engine()
        try transcript()
        let ids = try await seed(runtime, agents: true, delegation: .task)
        let id = try XCTUnwrap(ids[thread])
        let recorder = try await recorder(runtime)
        let remote = RemoteHistoryFactory(recorder: recorder, providers: [.claude])
        let target = RemoteActivityTarget(id: ConnectionSource.sshPrefix + "PrivateMachine",
                                          name: "PrivateMachine", alias: "PrivateMachine", home: "")
        let connection = remote.connect(target, id: UUID())
        let ticket = await connection.attach(.claude, root: "fixture", version: 1)
        XCTAssertNotNil(ticket)
        let names = await recorder.remoteDisplayNames()
        let host = try XCTUnwrap(names.keys.first)
        let at = now.historyMS
        recorder.queue.sync {
            recorder.store.edit(HistoryStore.day(at)) { day in
                for key in day.segments.keys where day.segments[key]?.session == ids[ended] {
                    day.segments[key]?.host = host
                    day.segments[key]?.transport = .ssh
                }
            }
        }
        let shown = try await ask(runtime, "historyTasks", list)
        XCTAssertFalse((shown["folders"] as? [Object] ?? []).isEmpty)
        XCTAssertTrue((shown["machines"] as? [String: Object])?[host]?["name"] as? String == "PrivateMachine")
        try await ask(runtime, "historyTitles")
        let detail: Object = ["id": id, "day": now.historyMS - 60_000, "offset": 0, "reuse": true]
        try await ask(runtime, "historyTask", detail)
        try await ask(runtime, "historyTaskText")
        _ = await runtime.receive(try frame("configure", id: "hide", params: ["hideProjects": true]))
        await runtime.showHistoryIsland(island(hidden: true))
        let filters: Object = ["project": "Unrelated", "host": host]
        let reads: [(String, Object)] = [
            ("historyStats", stats.merging(filters) { _, b in b }), ("historyQuota", [:]),
            ("historyTasks", list.merging(filters) { _, b in b }), ("historyTitles", [:]),
            ("historyTask", detail.merging(filters) { _, b in b }), ("historyTaskText", ["refreshNames": true]),
            ("historyOverview", [:])
        ]
        for (method, fields) in reads {
            let value = try await ask(runtime, method, fields)
            let bytes = try JSONSerialization.data(withJSONObject: value)
            for secret in ["PrivateFolder", "PrivateTitle", "PrivateRun", "LookupOnlyName", "PrivateCommand", "PrivateAgent", "IslandAgent", "PrivateMachine"] {
                XCTAssertTrue(bytes.range(of: Data(secret.utf8)) == nil, method)
            }
            if method == "historyTasks" {
                XCTAssertTrue((value["machines"] as? Object)?.isEmpty == true)
                XCTAssertTrue((value["folders"] as? [Object])?.isEmpty == true)
                XCTAssertEqual(value["total"] as? Int, 3)
            }
            if method == "historyTask" { XCTAssertNotNil(value["page"]) }
            if method == "historyStats" { XCTAssertTrue(((value["overview"] as? Object)?["folders"] as? [Object])?.isEmpty == true) }
        }
        connection.close()
        remote.stop()
        let cleared = try await ask(runtime, "historyClear")
        XCTAssertTrue(cleared.isEmpty)
        let retained = await runtime.holdsHistory
        XCTAssertFalse(retained)
        let empty = try await ask(runtime, "historyTasks", list)
        XCTAssertEqual(empty["count"] as? Int, 0)
    }

    func testExportUsesTitleFilterAndAtomicallyReplacesFile() async throws {
        let runtime = try await engine()
        let recorder = try await recorder(runtime)
        try transcript()
        let ids = try await seed(runtime)
        try await ask(runtime, "historyTasks", list)
        try await ask(runtime, "historyTitles")
        let folder = root.appendingPathComponent("save", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("export.csv")
        try Data("old".utf8).write(to: url)
        let interval = DateInterval(start: now.addingTimeInterval(-55), duration: 10)
        let fields: Object = ["path": url.path, "text": "LookupOnly", "sort": "newest", "range": ["kind": "sevenDays"],
                              "interval": ["start": interval.start.historyMS, "end": interval.end.historyMS]]
        var query = HistoryTaskQuery()
        query.text = "LookupOnly"
        query.titleMatches = [try XCTUnwrap(ids[thread])]
        let expected = try await recorder.taskCSV(query, interval: interval)
        XCTAssertTrue(expected.range(of: Data("PrivateFolder".utf8)) != nil)
        let reply = try await ask(runtime, "historyExport", fields)
        XCTAssertTrue(reply.isEmpty)
        XCTAssertTrue(try Data(contentsOf: url) == expected)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["export.csv"])
        try await ask(runtime, "historyExport", fields.merging(["path": folder.path]) { _, b in b }, error: "historyExportFailed")
        XCTAssertTrue(try Data(contentsOf: url) == expected)
        try await ask(runtime, "historyExport", fields.merging(["speedMode": 4]) { _, b in b }, error: "invalidCommand")
        try await ask(runtime, "historyExport", fields.merging(["speedMode": 3]) { _, b in b })
        XCTAssertNil(try Data(contentsOf: url).range(of: Data("PrivateFolder".utf8)))
    }

    func testCancellationIsPerSlotFollowUpsWaitAndWakeReadsAgain() async throws {
        let runtime = try await engine()
        let recorder = try await recorder(runtime)
        try transcript()
        try await seed(runtime)
        let initial = try await ask(runtime, "historyTasks", list)
        let revision = try XCTUnwrap(initial["revision"] as? String)
        func send(_ method: String, _ id: String, _ fields: Object) async throws {
            _ = await runtime.enqueue(try frame(method, id: id, params: ["history": fields]))
        }
        func response(_ id: String) async throws -> Object {
            var next: Object?
            try await TestWait.until { next = self.replies.take(id: id); return next != nil }
            return try XCTUnwrap(next)
        }
        recorder.queue.suspend()
        do {
            try await send("historyTasks", "first", list)
            try await send("historyQuota", "quota", [:])
            try await send("historyTasks", "second", list)
            try await send("historyTitles", "titles", [:])
            let cancelled = try await response("first")
            XCTAssertEqual(cancelled["code"] as? String, "historyCancelled")
            XCTAssertNil(replies.take(id: "quota"))
            XCTAssertNil(replies.take(id: "second"))
        } catch { recorder.queue.resume(); throw error }
        recorder.queue.resume()
        for id in ["second", "quota", "titles"] {
            let reply = try await response(id)
            XCTAssertTrue(reply["ok"] as? Bool == true)
            if id == "titles" { XCTAssertEqual(((reply["value"] as? Object)?["titles"] as? Object)?.count, 1) }
        }
        try await ask(runtime, "historyEstimate")
        let sleep = try frame("prepareForSleep", id: "sleep", params: [:])
        recorder.queue.suspend()
        do {
            try await send("historyTasks", "late", list)
            let job = Task { await runtime.receive(sleep) }
            let cancelled = try await response("late")
            XCTAssertEqual(cancelled["code"] as? String, "historyCancelled")
            recorder.queue.resume()
            _ = await job.value
        } catch { recorder.queue.resume(); throw error }
        let observing = await runtime.observingHistory
        XCTAssertFalse(observing)
        _ = await runtime.receive(try frame("resumeAfterSleep", id: "wake", params: [:]))
        let fresh = try await ask(runtime, "historyTasks", list.merging(["since": revision]) { _, b in b })
        XCTAssertNotNil(fresh["rows"])
        XCTAssertNil(replies.take(id: "late"))
    }

    func testRecordsReportOnlyTheCurrentIssue() async throws {
        let runtime = try await engine()
        let recorder = try await recorder(runtime)
        let day = HistoryStore.day(now.historyMS)
        for (issue, bytes) in [("damaged", Data("{".utf8)), ("newer", Data(#"{"version":42}"#.utf8))] {
            try recorder.queue.sync {
                let store = recorder.store
                try store.publishImport(bytes, day: day, name: "import.\(store.generation).\(day).\(issue)")
                _ = store.snapshots(from: day, until: day + 1)
            }
            let records = try await ask(runtime, "historyRecords")
            XCTAssertEqual(records["issue"] as? String, issue)
        }
        let changed = try await ask(runtime, "historyRetention", ["days": 90])
        XCTAssertEqual(changed["issue"] as? String, "newer")
        try await ask(runtime, "historyClear")
        let cleared = try await ask(runtime, "historyRecords")
        XCTAssertNil(cleared["issue"])
    }

    func testFixtureIsolationRetentionImportProgressStopAndResume() async throws {
        let folder = try fixture()
        let gate = CheckpointGate(folder)
        defer { gate.resume.signal() }
        let runtime = try await engine(storage: gate)
        XCTAssertThrowsError(try EngineHistoryFixture.parse(["engine", "--history-fixture", root.path], reference: false))
        for name in [".codex", ".claude", "CodexPacerIsland", "CodexPacer"] {
            let nested = root.appendingPathComponent(name + "/sample")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            XCTAssertThrowsError(try EngineHistoryFixture(root: nested, profile: root, data: [root]))
        }
        let history = await runtime.history
        XCTAssertNil(history?.source(.claude))
        XCTAssertEqual(history?.importSources().homes[.claude]?.first?.path, claude.path)
        let records = try await ask(runtime, "historyRecords")
        XCTAssertEqual(records["retentionChoices"] as? [Int], [30, 90, 180, 365, 730])
        let changed = try await ask(runtime, "historyRetention", ["days": 90])
        XCTAssertEqual(changed["retention"] as? Int, 90)
        let empty = try await ask(runtime, "historyEstimate")
        XCTAssertNil(empty["import"])
        try transcript()
        let estimate = try await ask(runtime, "historyEstimate")
        let row = try XCTUnwrap(estimate["import"] as? Object)
        XCTAssertEqual(row["state"] as? String, "idle")
        XCTAssertEqual((row["providers"] as? [Object])?.first?["name"] as? String, "Claude Code")
        func event(_ state: String) async throws -> Object {
            var next: Object?
            try await TestWait.until { next = self.replies.take(state: state); return next != nil }
            XCTAssertEqual(next?["protocolVersion"] as? Int, 1)
            return try XCTUnwrap(next?["import"] as? Object)
        }
        try await ask(runtime, "historyImport", ["action": "start"])
        let running = try await event("running")
        XCTAssertNotNil(running["totalText"])
        let during = try await ask(runtime, "historyEstimate")
        XCTAssertEqual((during["import"] as? Object)?["state"] as? String, "running")
        try await ask(runtime, "historyImport", ["action": "stop"])
        gate.resume.signal()
        _ = try await event("stopped")
        let remaining = try await ask(runtime, "historyEstimate")
        XCTAssertEqual((remaining["import"] as? Object)?["state"] as? String, "stopped")
        try await ask(runtime, "historyImport", ["action": "start"])
        let result = try await event("done")
        XCTAssertNotNil(result["first"])
        XCTAssertNotNil(result["last"])
        XCTAssertEqual(result["failures"] as? Int, 0)
        let complete = try await ask(runtime, "historyEstimate")
        XCTAssertEqual((complete["import"] as? Object)?["state"] as? String, "done")
        let page = try await ask(runtime, "historyTasks", list)
        XCTAssertEqual(page["count"] as? Int, 1)
        try await ask(runtime, "historyLeave", ["slot": "records"])
        let observing = await runtime.observingHistory
        XCTAssertFalse(observing)
    }
}
