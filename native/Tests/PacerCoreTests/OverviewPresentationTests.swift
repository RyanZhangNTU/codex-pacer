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
                          title: String? = "Fix the parser", project: String = "notes-app", since: Int = 0, host: String? = nil) -> SessionActivity {
        let session = String(format: "00000000-0000-4000-8000-%012d", number)
        var value = SessionActivity(id: provider.activityID(sessionID: session, sourceHostID: host), sourceHostID: host, provider: provider, sessionID: session)
        value.applyObservedTitle(title, project: project)
        value.applyObservedTurn(state, id: "turn-\(number)", started: now.addingTimeInterval(-600), at: now.addingTimeInterval(-Double(since)),
                                live: true, model: provider == .codex ? "gpt-6.3-astra" : "claude-opus-5-6")
        return value
    }
    /// A run that `claude` gave to Codex.
    private func run(_ number: Int, of claude: SessionActivity, _ status: ClaudeCodexDelegation.Status = .running, ended: Double = 20) -> SessionActivity {
        var value = activity(number, .codex, status == .running ? .working(.tool) : .finished, title: "Pacer brief")
        var link = CodexDelegationLink(parentID: claude.id, label: "Run \(number)", mode: .task, write: false, worktree: false, status: status,
                                       started: now.addingTimeInterval(status == .running ? -90 : -ended - 60), directory: URL(fileURLWithPath: "/tmp/run\(number)"))
        if status != .running { link.ended = now.addingTimeInterval(-ended) }
        value.codexDelegation = link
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
    private func page(_ segments: [HistorySegment], of id: String = "task") throws -> HistoryTaskPage {
        var day = HistoryDay()
        for s in segments { day.segments[s.id] = s }
        let data = try HistoryAnalytics(days: [day], query: .init(.day, anchor: now), now: now, calendar: calendar, pricing: .bundled())
        return try XCTUnwrap(data.taskPage(id, live: true))
    }
    private func call(_ id: String, _ name: String = "Bash", ago: Int, end: Int? = nil, _ mode: HistoryToolMode = .foreground) -> HistoryTool {
        .init(id: id, name: name, start: at - ago, end: end.map { at - $0 }, mode: mode)
    }
    private func runs(_ command: String, others: Int = 0, ago: Double) -> OverviewTask.Step {
        .init(text: L10n.text("overview.runs_command"), command: command, others: others, since: now.addingTimeInterval(-ago))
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
        let named = try step([look, server, build], commands: ["build": "cd app && make test"])
        XCTAssertEqual(named, runs("make test", others: 1, ago: 50))
        // Before its command is found, and on a host, the call is just a command.
        XCTAssertEqual(try step([build]), .init(text: L10n.text("overview.runs_command"), since: now.addingTimeInterval(-50)))
        XCTAssertEqual(try step([call("shell", "exec_command", ago: 50_000)]).text, L10n.text("overview.runs_command"))
        XCTAssertEqual(try step([look]).text, L10n.text("history.liveTool", "screenshot"))
        XCTAssertEqual(try step([call("script", "exec", ago: 4_000)]).text, L10n.text("activity.tool"), "A script that calls other tools has no name of its own")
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
        XCTAssertEqual(try step([build, read]), runs("make test", others: 1, ago: 50))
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

    /// Commands start and end every few seconds; the rows below stay in place.
    func testTheLastCommandOfTheTurnKeepsItsLine() throws {
        func task(_ tools: [HistoryTool], _ state: SessionActivity.ObservedTurnState = .working(.thinking), attention: PendingAttentionRequest.Kind? = nil) throws -> OverviewTask {
            var s = segment("task", minutes: 10), detail = HistoryLiveDetail()
            for tool in tools { s.tools[tool.id] = tool }
            detail.commands = ["build": "cd app && make", "test": "make test", "server": "npm run dev"]
            return OverviewTask(row(activity(1, .claude, state), attention: attention), page: try page([s]), detail: detail)
        }
        let build = call("build", ago: 90_000, end: 60_000), test = call("test", ago: 50_000, end: 20_000), read = call("read", "Read", ago: 9_000, end: 8_000)
        let thinks = try task([test, build, read, call("server", ago: 70_000, end: 5_000, .background)])
        XCTAssertNil(thinks.step.command)
        XCTAssertEqual(thinks.lastCommand, "make test")
        XCTAssertEqual(try task([build, call("test", ago: 50_000)]).lastCommand, "make test", "The island can be ahead of the records")
        XCTAssertNil(try task([build, call("test", ago: 50_000)], .working(.tool)).lastCommand, "One that runs stands there itself")
        XCTAssertNil(try task([build, call("new", ago: 1_000)], .working(.tool)).lastCommand, "An older one would read as the one that runs")
        XCTAssertNil(try task([read]).lastCommand)
        XCTAssertNil(try task([test], attention: .approval).lastCommand, "It would read as the one to approve")
    }

    func testStatesAndPlaces() {
        XCTAssertEqual(OverviewTask(row(activity())).state, .running)
        XCTAssertEqual(OverviewTask(row(activity(), attention: .input)).state, .waiting)
        XCTAssertEqual(OverviewTask(row(activity(1, .claude, .waiting(.approval)))).state, .waiting)
        var lost = activity()
        lost.markUnconfirmed()
        XCTAssertEqual(OverviewTask(row(lost)).state, .unconfirmed)
        XCTAssertEqual(OverviewTask(row(activity())).places, [.init(.project, "notes-app")])
        XCTAssertEqual(OverviewTask(row(activity()), hidesProject: true).places, [])
        // The title says it already, or nothing is known yet.
        XCTAssertEqual(OverviewTask(row(activity(title: nil))).places, [])
        XCTAssertEqual(OverviewTask(row(activity(project: L10n.text("activity.local_task")))).places, [])

        // A host stands before the project. An app is named as on the island.
        let host = AgentProvider.claude.activityID(sessionID: "far", sourceHostID: "host")
        var far = SessionActivity(id: host, sourceHost: "build-server", sourceHostID: "host", provider: .claude, sessionID: "far")
        far.applyObservedTitle("Fix the parser", project: "notes-app")
        far.applyObservedTurn(.working(.tool), id: "turn", started: now, at: now, live: true, model: "claude-opus-5-6", effort: "high")
        let task = OverviewTask(row(far))
        XCTAssertEqual(task.places, [.init(.server, "build-server"), .init(.project, "notes-app")])
        XCTAssertEqual([task.model, task.effort], ["Opus 5.6", ModelDisplay.effortLabel("high")])
        let local = activity()
        let app = ActivityTaskRowPresentation(activity: local, unread: false,
                                              options: .init(hostApplications: [local.id: .init(name: "Zed", isClaudeDesktop: false)]), at: now)
        XCTAssertEqual(app.places(hidesProject: false), [.init(.application, "Zed"), .init(.project, "notes-app")])
        XCTAssertEqual(TaskPlace.list([.init(.cloud, "notes-app"), nil, .init(.project, "notes-app"), .init(.server, "")], title: "x"), [.init(.cloud, "notes-app")])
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
        XCTAssertEqual(task.branches.map(\.kind), [.subagents])
        let agents = task.branches[0].lines
        XCTAssertEqual(agents.map(\.id), ["child3", "child4", "child5", "child6"])
        XCTAssertEqual(agents.map(\.title), [L10n.text("history.agentFallback", "5"), "Check the docs", "List the call sites", L10n.text("history.agentFallback", "8")])
        XCTAssertEqual(agents.map(\.needsUser), [false, false, true, false])
        XCTAssertEqual(agents[2].step?.text, PendingAttentionRequest.Kind.approval.label)
        XCTAssertEqual(agents[3].step?.text, L10n.text("history.liveTool", "screenshot"))
        XCTAssertEqual(task.branches[0].rest, L10n.text("overview.more_running", 2) + " · " + L10n.text("overview.finished", 1), "Only this turn's subagents count")
        XCTAssertNil(task.branches[0].restUsage, "The task's own numbers include them")
        XCTAssertEqual(agents.map(\.model), Array(repeating: "Opus 5.6", count: 4))
        // A job is its command, or just a command while that isn't known.
        let background = L10n.text("history.background"), unnamed = background + " · " + L10n.text("overview.runs_command")
        XCTAssertEqual(task.jobs, [.init(text: unnamed, since: now.addingTimeInterval(-180)), .init(text: unnamed, since: now.addingTimeInterval(-120)),
                                   .init(text: background, command: "npm run dev", others: 1, since: now.addingTimeInterval(-60))])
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
        let agents = try XCTUnwrap(task.branches.first)
        XCTAssertEqual(agents.lines.map(\.id), ["long", "new"])
        XCTAssertEqual(agents.lines.map(\.title), ["1", "2"].map { L10n.text("history.agentFallback", $0) })
        XCTAssertEqual(agents.rest, L10n.text("overview.finished", 1))
    }

    func testSubagentsAndCodexRunsOfTheIslandShowWithoutRecords() throws {
        let tasks = DemoScenario.subagentTasks(stage: .thinking, at: now)
        let task = OverviewTask(row(tasks[0], members: Array(tasks.dropFirst())))
        XCTAssertEqual(task.branches.map(\.kind), [.subagents])
        XCTAssertEqual(task.branches.first?.lines.count, 3)
        XCTAssertNil(task.branches.first?.rest)

        let claude = activity()
        let runs = OverviewTask(row(claude, members: [run(5, of: claude)])).branches
        XCTAssertEqual(runs.map(\.kind), [.codex])
        XCTAssertEqual(runs.first?.lines, [.init(id: AgentProvider.codex.activityID(sessionID: "00000000-0000-4000-8000-000000000005"), title: "Run 5",
                                                 step: .init(text: ActivityStage.tool.label), model: "Astra 6.3", since: now.addingTimeInterval(-90))])
    }

    /// Runs given to Codex are tasks of their own, so their numbers come from
    /// their own records.
    func testCodexRunsHaveTheirOwnNumbers() throws {
        func record(_ id: String, minutes: Int, output: Int) -> HistorySegment {
            var s = segment(id, minutes: minutes)
            s.provider = .codex; s.model = "gpt-6.3-astra"
            s.requests = [id: .init(id: id, at: at - 30_000, model: s.model, tokens: .init(input: 100, read: 900, write: 0, output: output))]
            return s
        }
        let claude = activity()
        var asks = run(5, of: claude), other = run(6, of: claude)
        asks.applyObservedTurn(.working(.tool), id: "turn-5", started: now.addingTimeInterval(-90), at: now, live: true, model: "gpt-6.3-astra", effort: "high")
        other.applyObservedTurn(.working(.thinking), id: "turn-6", started: now.addingTimeInterval(-80), at: now, live: true, model: "gpt-6.3-luna", effort: "high")
        var records = record("run", minutes: 2, output: 500)
        records.tools["build"] = call("build", "exec_command", ago: 12_000)
        let page = try page([records], of: "run")
        let done = [run(7, of: claude, .ok), run(8, of: claude, .ok)], used = try XCTUnwrap(try self.page([record("done", minutes: 5, output: 4_000)], of: "done").live?.turn)
        // One is a follow-up in a thread that has finished two runs before.
        var threads = [asks.id: HistoryRuns(finished: 2, earlier: used, current: page.live?.turn), other.id: HistoryRuns(current: HistoryUsage())]
        for run in done { threads[run.id] = HistoryRuns(finished: 1, earlier: used) }
        var detail = HistoryLiveDetail()
        detail.commands = ["build": "cd app && make test"]
        func task(_ running: [SessionActivity], ended: [SessionActivity] = []) -> OverviewTask.Branch? {
            OverviewTask(row(claude, members: running + ended), detail: detail, pages: [asks.id: page, other.id: page], runs: threads, ended: ended).branches.first
        }
        let branch = try XCTUnwrap(task([asks, other], ended: done))
        XCTAssertEqual(branch.lines.map(\.title), ["Run 5", "Run 6"])
        XCTAssertEqual(branch.lines[0].usage?.tokens.total, 1_500)
        XCTAssertEqual(branch.lines[0].step, runs("make test", ago: 12))
        XCTAssertNil(branch.lines[1].usage, "Its thread has records, but none of this run yet")
        XCTAssertNil(branch.lines[1].step?.command)
        XCTAssertEqual(branch.lines[1].step?.text, ActivityStage.thinking.label, "Without the mode and access the island's text starts with")
        XCTAssertEqual(branch.lines.map(\.model), ["Astra 6.3", "Luna 6.3"])
        XCTAssertEqual(branch.lines.map(\.effort), Array(repeating: ModelDisplay.effortLabel("high"), count: 2))
        var lost = other
        lost.markUnconfirmed()
        XCTAssertEqual(task([lost])?.lines.first?.step?.text, ActivityPhase.unknown.label)
        // The ended ones count together, and go on doing so when none runs.
        XCTAssertEqual(branch.rest, L10n.text("overview.finished", 4))
        XCTAssertEqual(branch.restUsage?.tokens.total, 15_000)
        let quiet = try XCTUnwrap(task([], ended: done + [run(9, of: claude, .timedOut)]))
        XCTAssertTrue(quiet.lines.isEmpty)
        XCTAssertEqual(quiet.rest, L10n.text("overview.ended_count", 3) + " · " + L10n.text("overview.failed_count", 1))
        XCTAssertNil(task([]))
    }

    func testTheSpeedModeFollowsTheTurnAndThenTheRecords() throws {
        func records(_ speeds: [HistorySpeed]) throws -> HistoryTaskPage {
            var s = segment("task", minutes: 10)
            for (i, speed) in speeds.enumerated() {
                s.requests["r\(i)"] = .init(id: "r\(i)", at: at - 60_000 + i, model: "claude-opus-5-6", tokens: .init(input: 10, read: 0, write: 0, output: 10), speed: speed)
            }
            return try page([s])
        }
        var claude = activity()
        XCTAssertEqual(OverviewTask(row(claude), page: try records([.standard, .fast])).speedMode, .fast, "The latest reply's")
        claude.speedMode = .standard
        XCTAssertEqual(OverviewTask(row(claude), page: try records([.standard, .fast])).speedMode, .standard)
        var codex = run(1, of: claude)
        codex.speedMode = .ultrafast
        let group = try XCTUnwrap(ActivityTaskGroup.make([claude, codex]).first)
        let task = OverviewTask(.init(activity: claude, group: group, attention: nil, unread: false, at: now))
        XCTAssertEqual(task.branches.flatMap(\.lines).map(\.speedMode), [.ultrafast])
    }

    /// The ledger keeps runs of earlier turns for a follow-up.
    func testOnlyRunsThatEndedInTheTurnCount() throws {
        let claude = activity()
        let group = try XCTUnwrap(ActivityTaskGroup.make([claude, run(5, of: claude), run(6, of: claude, .ok), run(7, of: claude, .stopped, ended: 700)]).first)
        XCTAssertEqual(group.endedRuns.map(\.codexDelegation?.label), ["Run 6"])
        // The runs before a follow-up count until it began.
        let turn = at - 600_000
        XCTAssertEqual(group.delegations.map(group.turnSpan), [nil, turn..<(at - 90_000), turn..<Int.max])
    }

    // MARK: Endings

    private func record(_ id: String, minutes: Int, result: HistoryState = .completed, project: String? = "notes-app", host: String? = nil,
                        speed: HistorySpeed = .unspecified) throws -> HistoryTaskRow {
        var s = HistorySegment(id: id, session: id, provider: .claude, host: host, project: project, model: "claude-opus-5-6", start: at - (minutes + 10) * minute,
                               last: at - minutes * minute, partial: false,
                               marks: [.init(at: at - (minutes + 10) * minute, state: .running), .init(at: at - minutes * minute, state: result)],
                               transport: host == nil ? .local : .ssh)
        s.requests = [id: .init(id: id, at: at - (minutes + 5) * minute, model: s.model, tokens: .init(input: 10, read: 80, write: 0, output: 10), speed: speed)]
        var day = HistoryDay()
        day.segments[id] = s
        return try XCTUnwrap(try HistoryAnalytics(days: [day], query: .init(.day, anchor: now), now: now, calendar: calendar, pricing: .bundled()).taskRows().first)
    }

    func testEndingsJoinTheIslandWithHistoryNewestFirst() throws {
        let ended = activity(1, .claude, .finished, since: 120), running = activity(2)
        let history = try [record("a", minutes: 2), record("b", minutes: 30, result: .failed, project: nil, speed: .fast), record("c", minutes: 60, result: .interrupted), record("d", minutes: 1)]
        let ids = ["a": ended.id, "d": running.id]
        let list = OverviewEnding.list([row(ended, unread: true), row(running)], history: history, ids: ids, titles: ["c": "Clean up"])
        XCTAssertEqual(list.map(\.id), ["a", "b", "c"], "A task that runs again has not ended")
        XCTAssertEqual(list.map(\.title), ["Fix the parser", L10n.text("activity.hidden_name"), "Clean up"])
        XCTAssertEqual(list.map(\.places), [[.init(.project, "notes-app")], [], [.init(.project, "notes-app")]])
        XCTAssertEqual(list.map(\.model), Array(repeating: "Opus 5.6", count: 3))
        XCTAssertEqual(list.map(\.speedMode.bolts), [0, 1, 0])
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
        XCTAssertEqual(OverviewEnding.list([row(ended)], history: [], ids: [:], hidesProject: true).first?.places, [])
    }

    func testEndingUsesTheHostWithRecords() throws {
        let host = "remote-ssh-discovered:build"
        let ended = activity(1, .claude, .finished, since: 120, host: host), running = activity(1, host: host)
        let ids = ["east": ended.id, "west": ended.id]
        // Keep the same dictionary order and give each possible host the record in turn.
        let records = try ["east", "west"].map { try record($0, minutes: 2, host: $0) }
        let endings = records.map { OverviewEnding.list([row(ended)], history: [$0], ids: ids) }
        XCTAssertEqual(endings.map(\.count), [1, 1])
        XCTAssertEqual(endings.map { $0.first { $0.activity == ended.id }?.page?.id }, ["east", "west"])
        XCTAssertEqual(endings.map { $0.first { $0.activity == ended.id }?.usage?.tokens.total }, [100, 100])
        XCTAssertTrue(records.allSatisfy { OverviewEnding.list([row(running)], history: [$0], ids: ids).isEmpty })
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
