import XCTest
@testable import PacerCore

/// Overview's running tasks and endings, as values before they are drawn.
final class OverviewPresentationTests: XCTestCase {
    private let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Singapore")!
        return value
    }()
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 12))! }
    private var at: Int { now.historyMS }
    private let minute = 60_000

    // MARK: Fixtures

    private func activity(_ number: Int = 1, _ provider: AgentProvider = .claude, _ state: SessionActivity.ObservedTurnState = .working(.tool),
                          title: String? = "Fix the parser", project: String = "notes-app", since: Int = 0) -> SessionActivity {
        let session = String(format: "00000000-0000-4000-8000-%012d", number)
        var value = SessionActivity(id: provider.activityID(sessionID: session, sourceHostID: nil), provider: provider, sessionID: session)
        value.applyObservedTitle(title, project: project)
        value.applyObservedTurn(state, id: "turn-\(number)", started: now.addingTimeInterval(-600), at: now.addingTimeInterval(-Double(since)),
                                live: true, model: provider == .codex ? "gpt-6.3-astra" : "claude-opus-5-6")
        return value
    }
    private func row(_ activity: SessionActivity, members: [SessionActivity] = [], attention: PendingAttentionRequest.Kind? = nil,
                     unread: Bool = false) -> ActivityTaskRowPresentation {
        let group = ActivityTaskGroup.make([activity] + members).first { $0.primary.id == activity.id }
        return .init(activity: activity, group: group, attention: attention, unread: unread, at: now)
    }
    private func segment(_ id: String, parent: String? = nil, minutes: Int, last: Int = 5_000, ends: Bool = false) -> HistorySegment {
        var s = HistorySegment(id: id, session: id, provider: .claude, project: "notes-app", model: "claude-opus-5-6",
                               start: at - minutes * minute, last: at - last, partial: false, marks: [.init(at: at - minutes * minute, state: .running)])
        s.parent = parent
        if ends { s.marks.append(.init(at: at - last, state: .completed)) }
        return s
    }
    private func page(_ segments: [HistorySegment]) throws -> HistoryTaskPage {
        var day = HistoryDay()
        for s in segments { day.segments[s.id] = s }
        let data = try HistoryAnalytics(days: [day], query: .init(.day, anchor: now), now: now, calendar: calendar, pricing: .bundled())
        return try XCTUnwrap(data.taskPage("task", live: true))
    }
    private func call(_ id: String, _ name: String = "Bash", ago: Int, end: Int? = nil, _ mode: HistoryToolMode = .foreground) -> HistoryTool {
        .init(id: id, name: name, start: at - ago, end: end.map { at - $0 }, mode: mode)
    }

    // MARK: What a task does now

    func testCommandsReadOnOneLineWithoutTheirFolder() {
        for (raw, shown) in [
            ("cd ~/code/app && npm test", "npm test"), ("cd \"/Users/me/My App\" && make", "make"), ("cd '/tmp/a b'; ls -la", "ls -la"),
            ("cd My\\ App && cd native && swift build", "swift build"), ("swift build \\\n   --target Core", "swift build \\ --target Core"),
            ("cd /tmp", "cd /tmp"), ("cdk deploy && echo done", "cdk deploy && echo done")
        ] { XCTAssertEqual(OverviewTask.command(raw), shown) }
        XCTAssertEqual(OverviewTask.tool("mcp__browser__take_screenshot"), "take_screenshot")
        XCTAssertEqual(OverviewTask.tool("Bash"), "Bash")
    }

    func testTheStepIsTheCallThatHoldsTheTaskUp() throws {
        func step(_ tools: [HistoryTool], commands: [String: String] = [:], attention: PendingAttentionRequest.Kind? = nil) throws -> OverviewTask.Step {
            var s = segment("task", minutes: 10)
            for tool in tools { s.tools[tool.id] = tool }
            var detail = HistoryLiveDetail()
            detail.commands = commands
            return OverviewTask(row(activity(), attention: attention), requestedAt: now.addingTimeInterval(-9), page: try page([s]), detail: detail).step
        }
        let build = call("build", ago: 50_000), look = call("look", "mcp__browser__screenshot", ago: 4_000), server = call("server", ago: 300_000, .background)
        XCTAssertEqual(try step([look, server, build], commands: ["build": "cd app && make test"]),
                       .init(text: L10n.text("overview.runs"), command: "make test", others: 1, since: now.addingTimeInterval(-50)))
        // Before its command is found, and on a host, the call goes by its tool.
        XCTAssertEqual(try step([build]), .init(text: L10n.text("history.liveTool", "Bash"), since: now.addingTimeInterval(-50)))
        XCTAssertEqual(try step([look]).text, L10n.text("history.liveTool", "screenshot"))
        XCTAssertEqual(try step([call("agents", "Agent", ago: 70_000)]),
                       .init(text: L10n.text("subagent.waiting_parent"), since: now.addingTimeInterval(-70)))
        // A request says which command it is about, unless several could be.
        let asks = try step([build], commands: ["build": "make test"], attention: .approval)
        XCTAssertEqual(asks.command, "make test")
        XCTAssertEqual(asks.since, now.addingTimeInterval(-9))
        XCTAssertNil(try step([build, look], commands: ["build": "make test"], attention: .approval).command)
    }

    /// A running task without a row on the island goes by its records.
    func testRecordsAloneSayWhatATaskDoes() throws {
        func step(_ tools: [HistoryTool] = [], state: HistoryState = .running, agents: Int = 0) throws -> OverviewTask.Step {
            var s = segment("task", minutes: 10)
            s.marks.append(.init(at: at - 6_000, state: state))
            for tool in tools { s.tools[tool.id] = tool }
            let page = try page([s] + (0..<agents).map { segment("child\($0)", parent: "task", minutes: 5) })
            return .init(page, live: try XCTUnwrap(page.live), commands: ["build": "cd app && make test"])
        }
        let build = call("build", ago: 50_000), read = call("read", "Read", ago: 9_000)
        XCTAssertEqual(try step(), .init(text: L10n.text("history.liveWorking")))
        XCTAssertEqual(try step([build, read]),
                       .init(text: L10n.text("overview.runs"), command: "make test", others: 1, since: now.addingTimeInterval(-50)))
        XCTAssertEqual(try step([read]), .init(text: L10n.text("history.liveTool", "Read"), since: now.addingTimeInterval(-9)))
        XCTAssertEqual(try step([call("server", ago: 9_000, .background)], state: .waitingForBackground).text, L10n.text("activity.background_wait"))
        XCTAssertEqual(try step([build], agents: 1).text, L10n.text("activity.subagent_running", 1))
        XCTAssertEqual(try step(agents: 2).text, L10n.text("activity.subagents_running", 2))
    }

    func testThinkingCountsFromTheLastCall() throws {
        var s = segment("task", minutes: 10)
        s.tools["read"] = call("read", "Read", ago: 40_000, end: 31_000)
        let thinking = activity(1, .claude, .working(.thinking))
        XCTAssertEqual(OverviewTask(row(thinking), page: try page([s])).step.since, now.addingTimeInterval(-31))
        // Without records only the turn's own time is known.
        let plain = OverviewTask(row(thinking))
        XCTAssertNil(plain.step.since)
        XCTAssertEqual(plain.turnStart, now.addingTimeInterval(-600))
        XCTAssertNil(plain.usage)
    }

    func testStatesAndPlaces() {
        XCTAssertEqual(OverviewTask(row(activity())).state, .running)
        XCTAssertEqual(OverviewTask(row(activity(), attention: .input)).state, .waiting)
        XCTAssertEqual(OverviewTask(row(activity(1, .claude, .waiting(.approval)))).state, .waiting)
        var lost = activity()
        lost.markUnconfirmed()
        XCTAssertEqual(OverviewTask(row(lost)).state, .unconfirmed)
        XCTAssertEqual(OverviewTask(row(activity())).project, "notes-app")
        XCTAssertNil(OverviewTask(row(activity()), hidesProject: true).project)
        // The title says it already, or nothing is known yet.
        XCTAssertNil(OverviewTask(row(activity(title: nil))).project)
        XCTAssertNil(OverviewTask(row(activity(project: L10n.text("activity.local_task")))).project)
    }

    // MARK: Beside the conversation

    func testLinesShowTheNewestSubagentsAndJobs() throws {
        var main = segment("task", minutes: 11), earlier = segment("earlier", minutes: 20, last: 14 * minute, ends: true)
        earlier.session = "task"
        for i in 1...4 { main.tools["job\(i)"] = call("job\(i)", ago: (5 - i) * minute, .background) }
        var segments = [main, segment("before", parent: "task", minutes: 19, last: 15 * minute, ends: true)]
        for i in 1...6 { segments.append(segment("child\(i)", parent: "task", minutes: 10 - i)) }
        segments.append(segment("done", parent: "task", minutes: 9, last: 2 * minute, ends: true))
        segments[7].tools["look"] = call("look", "mcp__browser__screenshot", ago: 2_000)
        segments.append(earlier)
        var asks = activity(9, .claude, .waiting(.approval))
        asks.subagentDisplay = SubagentDisplay(claudeType: "Explore", description: "List the call sites")
        var detail = HistoryLiveDetail()
        detail.agents = ["child4": .init(title: "Check the docs", type: nil)]
        detail.commands = ["job4": "npm run dev"]
        let task = OverviewTask(row(activity()), page: try page(segments), detail: detail, children: ["child5": asks])
        let agents = task.lines.filter { $0.kind == .subagent }, jobs = task.lines.filter { $0.kind == .job }
        XCTAssertEqual(agents.map(\.id), ["child3", "child4", "child5", "child6"])
        XCTAssertEqual(agents.map(\.title), [L10n.text("history.agentFallback", "5"), "Check the docs", "List the call sites", L10n.text("history.agentFallback", "8")])
        XCTAssertEqual(agents.map(\.needsUser), [false, false, true, false])
        XCTAssertEqual(agents[2].status, PendingAttentionRequest.Kind.approval.label)
        XCTAssertEqual(agents[3].status, L10n.text("history.liveTool", "screenshot"))
        XCTAssertEqual(task.hiddenRunning, 2)
        XCTAssertEqual(task.finished, 1, "Only this turn's subagents count")
        XCTAssertEqual(jobs.map(\.title), ["Bash", "Bash", "npm run dev"])
        XCTAssertEqual(jobs.map(\.since), [3, 2, 1].map { now.addingTimeInterval(-Double($0) * 60) })
    }

    /// The task's page shows today, so one that ended yesterday has no number.
    func testSubagentsKeepTheNumberTheyHaveOnTheirTasksPage() throws {
        var midnight = Calendar.current
        midnight.timeZone = .current
        let today = (at - midnight.startOfDay(for: now).historyMS) / minute
        let segments = [segment("task", minutes: today + 60), segment("long", parent: "task", minutes: today + 50),
                        segment("yesterday", parent: "task", minutes: today + 40, last: (today + 20) * minute, ends: true),
                        segment("new", parent: "task", minutes: 5)]
        var day = HistoryDay()
        for s in segments { day.segments[s.id] = s }
        var query = HistoryQuery(.day, anchor: now.addingTimeInterval(-86_400))
        query.days = 2
        let data = try HistoryAnalytics(days: [day], query: query, now: now, calendar: midnight, pricing: .bundled())
        let task = OverviewTask(row(activity()), page: data.taskPage("task", live: true))
        XCTAssertEqual(task.lines.map(\.id), ["long", "new"])
        XCTAssertEqual(task.lines.map(\.title), ["1", "2"].map { L10n.text("history.agentFallback", $0) })
        XCTAssertEqual(task.finished, 1)
    }

    func testSubagentsAndCodexRunsOfTheIslandShowWithoutRecords() throws {
        let tasks = DemoScenario.subagentTasks(stage: .thinking, at: now)
        let task = OverviewTask(row(tasks[0], members: Array(tasks.dropFirst())))
        XCTAssertEqual(task.lines.map(\.kind), [.subagent, .subagent, .subagent])
        XCTAssertEqual(task.finished, 0)

        let claude = activity()
        var run = activity(5, .codex, title: "Pacer brief")
        run.codexDelegation = .init(parentID: claude.id, label: "Review the parser", mode: .task, write: false, worktree: false, status: .running,
                                    started: now.addingTimeInterval(-90), directory: URL(fileURLWithPath: "/tmp/run"))
        let runs = OverviewTask(row(claude, members: [run])).lines
        XCTAssertEqual(runs.map(\.kind), [.codex])
        XCTAssertEqual(runs.first?.title, "Review the parser")
        XCTAssertEqual(runs.first?.since, now.addingTimeInterval(-90))
    }

    // MARK: Endings

    private func record(_ id: String, minutes: Int, result: HistoryState = .completed, project: String? = "notes-app") throws -> HistoryTaskRow {
        var s = HistorySegment(id: id, session: id, provider: .claude, project: project, model: "claude-opus-5-6", start: at - (minutes + 10) * minute,
                               last: at - minutes * minute, partial: false,
                               marks: [.init(at: at - (minutes + 10) * minute, state: .running), .init(at: at - minutes * minute, state: result)])
        s.requests = [id: .init(id: id, at: at - (minutes + 5) * minute, model: s.model, tokens: .init(input: 10, read: 80, write: 0, output: 10))]
        var day = HistoryDay()
        day.segments[id] = s
        return try XCTUnwrap(try HistoryAnalytics(days: [day], query: .init(.day, anchor: now), now: now, calendar: calendar, pricing: .bundled()).taskRows().first)
    }

    func testEndingsJoinTheIslandWithHistoryNewestFirst() throws {
        let ended = activity(1, .claude, .finished, since: 120), running = activity(2)
        let history = try [record("a", minutes: 2), record("b", minutes: 30, result: .failed, project: nil), record("c", minutes: 60, result: .interrupted), record("d", minutes: 1)]
        let ids = ["a": ended.id, "d": running.id]
        let list = OverviewEnding.list([row(ended, unread: true), row(running)], history: history, ids: ids, titles: ["c": "Clean up"])
        XCTAssertEqual(list.map(\.id), ["a", "b", "c"], "A task that runs again has not ended")
        XCTAssertEqual(list.map(\.title), ["Fix the parser", L10n.text("activity.hidden_name"), "Clean up"])
        XCTAssertEqual(list.map(\.place), ["notes-app", "", "notes-app"])
        XCTAssertEqual(list.map(\.symbol), [.completed, .failed, .interrupted])
        XCTAssertEqual(list.map(\.activity), [ended.id, nil, nil])
        XCTAssertEqual(list.map(\.unread), [true, false, false])
        XCTAssertEqual(list.map { $0.usage?.tokens.total }, [100, 100, 100])
        XCTAssertEqual(list.map(\.runningMS), [10, 10, 10].map { $0 * minute })
        XCTAssertEqual(list.first?.page, .init(id: "a", day: history[0].day, last: history[0].last))

        // A service without records still shows its ending, with the turn's time.
        let alone = OverviewEnding.list([row(ended)], history: [], ids: [:])
        XCTAssertEqual(alone.map(\.id), [ended.id])
        XCTAssertNil(alone.first?.page)
        XCTAssertEqual(alone.first?.runningMS, 480_000)
        XCTAssertNil(alone.first?.usage)
        XCTAssertEqual(OverviewEnding.list([row(ended)], history: [], ids: [:], hidesProject: true).first?.place, "")
    }

    func testUnreadEndingsAlwaysShow() throws {
        let rows = (1...8).map { row(activity($0, .claude, .finished, since: 3_600 + $0), unread: $0 > 1) }
        let history = try (0..<4).map { try record("h\($0)", minutes: $0 + 1) }
        let list = OverviewEnding.list(rows, history: history, ids: [:])
        XCTAssertEqual(list.filter(\.unread).count, 7)
        XCTAssertEqual(list.count, 7, "Nothing else fits beside them")
        let calm = OverviewEnding.list(Array(rows.prefix(3)), history: history, ids: [:])
        XCTAssertEqual(calm.count, OverviewEnding.limit)
        XCTAssertEqual(calm.filter { $0.activity == nil }.count, 3)
    }
}
