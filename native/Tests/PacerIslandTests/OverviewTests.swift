import AppKit
import SwiftUI
import XCTest
import PacerMacSupport
import PacerTestSupport
@testable import PacerCore
@testable import PacerIsland

/// A Friday at 16:42:30 with a task in every state: one waits for approval, one
/// runs a command beside another call and a background server, one waits for its
/// subagents, one on a host has given four runs to Codex, one thinks, one has no
/// History, one is unconfirmed, and some have ended.
struct OverviewExample {
    let now: Date
    private(set) var day = HistoryDay()
    private(set) var activities: [SessionActivity] = []
    /// History ids to the island's.
    private(set) var ids: [String: String] = [:]
    private var sessions: [AgentProvider: [String: String]] = [:]
    var commands: [String: String] = [:]
    private(set) var agents: [String: HistoryAgentName] = [:]
    /// What History finds of the tasks that ended.
    let titles: [String: String]
    private var steps = 0

    private var at: Int { now.historyMS }
    private static let minute = 60_000

    init() {
        now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 16, minute: 42, second: 30))!
        let minute = Self.minute, zh = L10n.language == .simplifiedChinese
        titles = zh ? ["ended": "审阅发布说明", "morning": "重跑周报数据", "fix": "修复登录页跳转", "noon": "清洗缺失字段", "tests": "补齐历史记录测试", "night": "首屏文案第二稿"]
            : ["ended": "Review the release notes", "morning": "Run the weekly report again", "fix": "Fix the sign-in redirect", "noon": "Clean up missing fields",
               "tests": "Add the missing history tests", "night": "Second draft of the headline"]

        // Asks to run a command.
        var release = work("release", .claude, "claude-opus-5-6", "notes-app", from: at - 6 * minute, to: at - 40_000, context: 128_000, capacity: 1_000_000)
        release.tools["publish"] = .init(id: "publish", name: "Bash", start: at - 14_000, mode: .foreground)
        add(release)
        commands["publish"] = "cd ~/code/notes-app && npm publish --access public --tag latest"
        island("release", release, title: zh ? "发布前检查" : "Check the release", .waiting(.approval), started: at - 6 * minute, since: at - 12_000, percent: 82, effort: "high")

        // Runs its tests and another call, with a server in the background.
        var app = work("app", .codex, "gpt-6.3-astra", "codex-pacer", from: at - 22 * minute, to: at - 60_000, context: 96_000, capacity: 272_000)
        app.tools["test"] = .init(id: "test", name: "Bash", start: at - 47_000, mode: .foreground)
        app.tools["search"] = .init(id: "search", name: "Bash", start: at - 3_000, mode: .foreground)
        app.tools["server"] = .init(id: "server", name: "Bash", start: at - 12 * minute, mode: .background)
        add(app)
        commands["test"] = "swift test --filter HistoryStoreTests --filter HistoryOverviewTests"
        commands["server"] = "npm run dev -- --port 4173"
        island("app", app, title: L10n.text("demo.optimize"), .working(.tool), started: at - 22 * minute, since: at - 47_000, percent: 64, effort: "xhigh")

        // Waits for three subagents; two have finished.
        var page = work("page", .claude, "claude-opus-5-6", "landing-page", from: at - 9 * minute, to: at - 4 * minute, context: 61_000, capacity: 1_000_000)
        page.tools["agents"] = .init(id: "agents", name: "Agent", start: at - 4 * minute, mode: .foreground)
        add(page)
        let helpers: [(String, String, Int, Int?)] = [("helper-1", zh ? "对照三种首屏排版" : "Compare three hero layouts", 8, 5), ("helper-2", zh ? "收集旧页面的截图" : "Collect screenshots of the old page", 7, 6),
            ("helper-3", zh ? "检查手机上的换行" : "Check line breaks on phones", 4, nil), ("helper-4", zh ? "核对颜色对比度" : "Measure color contrast", 4, nil), ("helper-5", zh ? "整理图片尺寸" : "List image sizes", 3, nil)]
        island("page", page, title: zh ? "落地页首屏改版" : "Redesign the landing page", .working(.tool), started: at - 9 * minute, since: at - 4 * minute, percent: 45, effort: "high")
        for (id, name, from, until) in helpers {
            var helper = work(id, .claude, id == "helper-4" ? "claude-haiku-5-5" : "claude-sonnet-5-6", "landing-page", from: at - from * minute,
                              to: until.map { at - $0 * minute } ?? at - 9_000, context: 30_000, capacity: 200_000, ends: until == nil ? nil : .completed)
            helper.parent = "page"
            if id == "helper-3" { helper.tools["look"] = .init(id: "look", name: "mcp__browser__screenshot", start: at - 6_000, mode: .foreground) }
            add(helper)
            agents[id] = .init(title: name, type: id == "helper-5" ? "Explore" : nil)
            if until == nil {
                island(id, helper, title: name, .working(id == "helper-3" ? .tool : id == "helper-4" ? .thinking : .responding), started: at - from * minute, since: at - 6_000,
                       effort: "high", parent: ids["page"])
            }
        }

        // Runs a command on a host, whose text stays there.
        var remote = work("remote", .claude, "claude-sonnet-5-6", "research-scripts", from: at - 14 * minute, to: at - 80_000, context: 210_000, capacity: 1_000_000, host: "build")
        remote.tools["train"] = .init(id: "train", name: "Bash", start: at - 72_000, mode: .foreground)
        add(remote)
        island("remote", remote, title: zh ? "跑通评测脚本，再对照两种打分方式的结果" : "Get the evaluation script to run and compare two ways to score",
               .working(.tool), started: at - 14 * minute, since: at - 72_000, percent: 38, effort: "medium")
        // It gave two of these to Codex a while ago, and two still run.
        for (id, name, from, until) in [("run-1", zh ? "补齐参数检查" : "Check the arguments", 12, 9), ("run-2", zh ? "整理评测数据" : "Sort the evaluation data", 11, 7),
            ("run-3", zh ? "核对打分公式与边界情况" : "Verify the scoring and its edge cases", 8, nil), ("run-4", zh ? "对照两种打分方式" : "Compare two ways to score", 5, nil)] as [(String, String, Int, Int?)] {
            var run = work(id, .codex, "gpt-6.3-astra", "research-scripts", from: at - from * minute, to: until.map { at - $0 * minute } ?? at - 16_000,
                           context: 58_000, capacity: 272_000, host: "build", ends: until == nil ? nil : .completed)
            run.markDelegated()
            if id == "run-3" { run.tools["score"] = .init(id: "score", name: "exec_command", start: at - 11_000, mode: .foreground) }
            add(run)
            island(id, run, title: "Brief", until == nil ? .working(id == "run-3" ? .tool : .thinking) : .finished, started: at - from * minute,
                   since: at - (until.map { $0 * minute } ?? 11_000), percent: id == "run-3" ? 70 : id == "run-4" ? 25 : nil, effort: "high",
                   delegation: (name, until == nil ? .running : .ok))
        }

        // Thinks, and pays by the token.
        let data = work("data", .deepseek, "deepseek-v4-pro", "data-pipeline", from: at - 3 * minute, to: at - 21_000, context: 118_000, capacity: 1_048_576, cost: 45_000_000)
        add(data)
        island("data", data, title: zh ? "汇总实验结果" : "Summarize the results", .working(.thinking), started: at - 3 * minute, since: at - 21_000, effort: "high")

        // A service without History.
        var sync = SessionActivity.observedSession(provider: .antigravity, session: "00000000-0000-4000-8000-000000000901", stage: .thinking, at: now)
        sync.applyObservedTurn(.working(.thinking), id: "turn", started: now.addingTimeInterval(-130), at: now.addingTimeInterval(-20), live: true, model: "Gemini 3.5 Pro", effort: "high")
        sync.applyObservedTitle(zh ? "同步冲突处理" : "Resolve sync conflicts", project: "notes-app")
        sync.context.measure(TaskContextLevel(used: 122_000, capacity: 512_000, at: now))
        activities.append(sync)

        // Nothing is known of this one any more.
        var lost = SessionActivity(id: AgentProvider.codex.activityID(sessionID: "00000000-0000-4000-8000-000000000902", sourceHostID: nil), provider: .codex,
                                   sessionID: "00000000-0000-4000-8000-000000000902")
        lost.applyObservedTitle(zh ? "整理依赖版本" : "Tidy up the dependencies", project: "notes-app")
        lost.applyObservedTurn(.working(.thinking), id: "lost", started: now.addingTimeInterval(-1_500), at: now.addingTimeInterval(-400), live: true, model: "gpt-6.3-astra", effort: "high")
        lost.markUnconfirmed()
        activities.append(lost)

        // What ended: one the user hasn't seen, and History's.
        let ended = work("ended", .claude, "claude-opus-5-6", "codex-pacer", from: at - 31 * minute, to: at - 11 * minute, context: 90_000, capacity: 1_000_000, ends: .completed)
        add(ended)
        island("ended", ended, title: L10n.text("demo.review_notes"), .finished, started: at - 31 * minute, since: at - 11 * minute, effort: "high")
        for (id, provider, model, project, from, length, ends) in [
            ("morning", AgentProvider.codex, "gpt-6.3-astra", "research-scripts", 7 * 60 + 20, 55, HistoryState.completed), ("fix", .claude, "claude-opus-5-6", "notes-app", 6 * 60, 38, .interrupted),
            ("noon", .deepseek, "deepseek-v4-pro", "data-pipeline", 4 * 60 + 10, 26, .completed), ("tests", .codex, "gpt-6.3-astra", "codex-pacer", 2 * 60 + 30, 71, .failed),
            ("night", .claude, "claude-opus-5-6", "landing-page", 19 * 60, 64, .completed)] as [(String, AgentProvider, String, String, Int, Int, HistoryState)] {
            add(work(id, provider, model, project, from: at - from * minute, to: at - (from - length) * minute, context: 60_000, capacity: 272_000,
                     cost: provider == .deepseek ? 14_000_000 : nil, ends: ends))
        }
        // The third run on the host is a follow-up in a thread that has finished one before.
        var first = work("run-3-first", .codex, "gpt-6.3-astra", "research-scripts", from: at - 13 * minute, to: at - 10 * minute, context: 40_000, capacity: 272_000,
                         host: "build", ends: .completed)
        first.session = "run-3"
        first.markDelegated()
        add(first)
        // The weekly meters count what these tasks use, in whole points.
        let pricing = try! HistoryPricing.bundled(), midnight = Calendar.current.startOfDay(for: now).historyMS
        for (provider, before, point) in [(AgentProvider.codex, 52.0, Self.points.codex), (.claude, 24, Self.points.claude)] {
            let charges = day.segments.values.filter { $0.provider == provider }.flatMap(\.requests.values).filter { $0.at >= midnight }
                .map { ($0.at, pricing.weight($0, provider: provider).quota) }.sorted { $0.0 < $1.0 }
            var used = before, next = 0
            for when in stride(from: midnight, through: at, by: 2 * minute) {
                while next < charges.count, charges[next].0 <= when { used += charges[next].1 / point; next += 1 }
                day.quota.append(.init(provider: provider, scope: "demo", window: "w", minutes: 10_080, reset: at + 2 * 86_400_000, at: when, used: used.rounded(.down)))
            }
        }
    }
    /// What a point of each weekly quota is worth here, in API dollars.
    static let points = (codex: 7.0, claude: 1.8)

    private mutating func add(_ segment: HistorySegment) { day.segments[segment.id] = segment }

    /// Replies with a call after each, up to `to`.
    private mutating func work(_ id: String, _ provider: AgentProvider, _ model: String, _ project: String, from: Int, to: Int, context: Int, capacity: Int,
                               host: String? = nil, cost: Int? = nil, ends: HistoryState? = nil) -> HistorySegment {
        var s = HistorySegment(id: id, session: id, provider: provider, project: project, model: model, start: from, last: ends == nil ? at - 5_000 : to,
                               partial: false, marks: [.init(at: from, state: .running)])
        s.host = host
        if host != nil { s.transport = .ssh }
        if let ends { s.marks.append(.init(at: to, state: ends)) }
        var t = from + 1_200, level = context
        while true {
            let n = steps, length = 6_000 + n * 1_733 % 14_000
            guard t + length <= to else { break }
            let rate = (provider == .codex ? 118.0 : provider == .deepseek ? 41 : 86) * (0.78 + Double(n * 37 % 45) / 100)
            let key = "\(id)-r\(n)"
            s.requests[key] = .init(id: key, at: t + length, model: model,
                tokens: .init(input: 320, read: level - 2_400, write: provider == .claude ? 2_000 : 0, write1h: provider == .claude ? 2_000 : nil, output: Int(rate * Double(length) / 1000)),
                start: t, end: t + length, ttft: 1_100 + n % 5 * 160, timing: .reported, firstOutput: .reported, context: level, capacity: capacity, costNanoCNY: cost, scope: "demo")
            let pause = 1_500 + n * 2_311 % 9_000
            let tool = "\(id)-t\(n)"
            s.tools[tool] = .init(id: tool, name: ["Read", "Edit", "Bash", "Grep"][n % 4], start: t + length + 200, end: min(to, t + length + pause), mode: .foreground)
            t += length + pause + 300
            level += 900 + n * 71 % 700
            steps += 1
        }
        s.context = level; s.capacity = capacity; s.contextAt = min(t, to)
        return s
    }

    private mutating func island(_ id: String, _ segment: HistorySegment, title: String, _ state: SessionActivity.ObservedTurnState, started: Int, since: Int,
                                 percent: Int? = nil, effort: String, delegation: (label: String, status: ClaudeCodexDelegation.Status)? = nil, parent: String? = nil) {
        let host = segment.host == nil ? nil : "remote-ssh-discovered:build"
        let thread = String(format: "00000000-0000-4000-8000-%012d", 800 + activities.count)
        var value = SessionActivity(id: segment.provider.activityID(sessionID: thread, sourceHostID: host), sourceHost: host.map { _ in "build-server" },
                                    sourceHostID: host, provider: segment.provider, sessionID: thread)
        value.applyObservedTitle(title, project: segment.project)
        value.applyObservedTurn(state, id: id, started: started.historyDate, at: since.historyDate, live: true, model: segment.model, effort: effort)
        value.context.measure(TaskContextLevel(used: segment.context ?? 0, capacity: segment.capacity, at: now))
        if let percent { value.reportProgress(percent, at: now.addingTimeInterval(-40), turnID: id) }
        if let last = segment.requests.values.max(by: { $0.at < $1.at }), let from = last.start, let end = last.end {
            let response = ResponsePerformance(responseID: last.id, turnID: id, outputTokens: last.tokens.output ?? 0, startedAt: from.historyDate, completedAt: end.historyDate, source: .requestUsage)
            SessionPerformanceUpdate(id: value.id, turnID: id, response: response, firstTokenLatency: nil, firstTokenReportedAt: nil)?.apply(to: &value)
        }
        if let parent = activities.first(where: { $0.id == parent }) {
            value.updateParent(parent.threadID)
            value.subagentDisplay = SubagentDisplay(claudeType: nil, description: title)
        }
        if let delegation, let host {
            // Its Claude task is the one on the same host.
            var link = CodexDelegationLink(parentID: ids["remote"] ?? "", label: delegation.label, mode: id == "run-3" ? .resume : .task, write: true, worktree: false,
                                           status: delegation.status, started: started.historyDate, reference: .ssh(sourceID: host, session: "remote", run: id))
            link.rootThread = thread
            link.ended = delegation.status == .running ? nil : since.historyDate
            value.codexDelegation = link
        }
        activities.append(value)
        ids[id] = value.id
        sessions[segment.provider, default: [:]][thread] = segment.session
    }

    /// The root only starts. The reviewer does all the work and reports progress.
    mutating func addReview(_ id: String, to owner: String, ended: Bool = false) {
        let start = at - (ended ? 300_000 : 120_000), last = at - (ended ? 150_000 : 5_000)
        let host = day.segments[owner]?.host
        let root = HistorySegment(id: id, session: id, provider: .codex, host: host, start: start, last: start, partial: false,
                                  marks: [.init(at: start, state: .running)], origin: .delegated, transport: host == nil ? .local : .ssh)
        var child = work(id + "-reviewer", .codex, "gpt-6.3-astra", "notes-app", from: start + 100, to: last,
                         context: 32_000, capacity: 272_000, host: host, ends: ended ? .completed : nil)
        child.parent = id
        child.markDelegated()
        add(root); add(child)
        island(id, root, title: "Review", .working(.thinking), started: start, since: start, effort: "high")
        let run = activities.count - 1
        let reference: ClaudeCodexDelegation.RunReference = activities[run].sourceHostID.map { .ssh(sourceID: $0, session: owner, run: id) }
            ?? .local(URL(fileURLWithPath: "/sample/" + id))
        var link = CodexDelegationLink(parentID: ids[owner]!, label: id, mode: .review, write: false, worktree: false,
                                       status: ended ? .ok : .running, started: start.historyDate, reference: reference)
        link.rootThread = activities[run].threadID
        link.ended = ended ? last.historyDate : nil
        activities[run].codexDelegation = link
        island(child.id, child, title: "Reviewer", ended ? .finished : .working(.tool), started: child.start, since: last,
               percent: 47, effort: "high", parent: ids[id])
        let reviewer = activities.count - 1
        activities[reviewer].consumeLive(["method": "metadata", "threadId": activities[reviewer].threadID!, "source": "subAgentReview",
                                          "originator": ClaudeCodexDelegation.originator, "at": now.timeIntervalSince1970])
        activities[reviewer].codexDelegation = link
    }

    /// A store with these records, kept since ten days ago.
    func recorder(in root: URL) -> HistoryRecorder {
        let clock = SettableClock(now.addingTimeInterval(-10 * 86_400))
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { clock.now })
        for provider in [AgentProvider.codex, .claude] {
            recorder.bind(provider, home: URL(fileURLWithPath: "/sample"))
                .quota(.init(buckets: [], capturedAt: clock.now, accountScope: "demo", resetCredits: nil))
        }
        recorder.queue.sync {
            for var s in day.segments.values {
                for id in s.requests.keys { s.requests[id]?.scope = recorder.verifiedAccount(s.provider)?.scope }
                recorder.store.edit(HistoryStore.day(s.start)) { $0.segments[s.id] = s }
            }
            for var q in day.quota {
                q.scope = recorder.verifiedAccount(q.provider)?.scope ?? q.scope
                recorder.store.edit(HistoryStore.day(q.at)) { $0.quota.append(q) }
            }
        }
        clock.now = now
        return recorder
    }

    /// Reads that store; the island's ids, commands and names are the sample's.
    func actions(_ recorder: HistoryRecorder) -> HistorySourceActions {
        let clock = now, sessions = sessions, commands = commands, agents = agents, titles = titles
        var actions = HistorySourceActions.local(recorder, lookup: nil, now: { clock })
        // A thread on a host has an id for each host it may be on; one of them has the records.
        actions.liveIDs = { candidates in
            candidates.reduce(into: [:]) { found, candidate in
                guard let id = sessions[candidate.provider]?[candidate.thread] else { return }
                for name in candidate.remote ? [id, id + "-elsewhere", id + "-nowhere"] : [id] { found[name] = candidate.id }
            }
        }
        actions.lookup = { records, _ in
            var detail = HistoryText()
            detail.titles = titles.filter { title in records.contains { $0.session == title.key } }
            return detail
        }
        actions.running = { _, _, calls, names in
            var detail = HistoryLiveDetail()
            detail.commands = commands.filter { calls.contains($0.key) }
            detail.agents = agents.filter { names.contains($0.key) }
            return detail
        }
        return actions
    }
}

final class SettableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: Date
    init(_ time: Date) { self.time = time }
    var now: Date {
        get { lock.withLock { time } }
        set { lock.withLock { time = newValue } }
    }
}

@MainActor
final class OverviewTests: XCTestCase {
    private func example() throws -> (OverviewExample, OverviewState, HistorySourceActions, ActivityTaskPresentation) {
        let name = testDefaultsName("overview")
        addTeardownBlock { removeTestDefaults(name) }
        let example = OverviewExample()
        let actions = example.actions(example.recorder(in: URL(fileURLWithPath: name).deletingLastPathComponent()))
        let tasks = ActivityTaskPresentation(activities: example.activities, requests: [], inbox: CompletionInbox(),
                                             options: .init(progressRingProviders: Set(AgentProvider.allCases)), at: example.now)
        let state = OverviewState()
        // The tests read by themselves, not in the loop.
        state.setVisible(false)
        return (example, state, actions, tasks)
    }

    func testCardsJoinTheIslandWithHistory() async throws {
        let (example, state, actions, tasks) = try example()
        state.connect(actions, hidden: false)
        let release = try XCTUnwrap(example.activities.first), sync = try XCTUnwrap(example.activities.first { $0.provider == .antigravity })
        state.follow(.init(example.activities, in: tasks))
        await state.read(actions)

        let listing = OverviewScreen.Listing(tasks, state, hidesProjects: false)
        XCTAssertEqual(listing.active, 6)
        XCTAssertEqual(listing.cards.count, 7)
        XCTAssertEqual(listing.cards.first?.task.id, release.id, "A task that waits for the user comes first")
        func card(_ id: String) throws -> OverviewScreen.Listing.Card { try XCTUnwrap(listing.cards.first { $0.task.id == example.ids[id] }) }
        let asks = try card("release").task
        XCTAssertEqual(asks.state, .waiting)
        XCTAssertEqual(asks.step.command, "npm publish --access public --tag latest")
        let app = try card("app").task
        XCTAssertEqual(app.step, .init(text: L10n.text("overview.runs_command"), command: example.commands["test"],
                                       others: 1, since: example.now.addingTimeInterval(-47)))
        XCTAssertEqual(app.jobs, [.init(text: historyLabel("background"), command: example.commands["server"], since: example.now.addingTimeInterval(-720))])
        XCTAssertTrue(app.branches.isEmpty)
        let page = try card("page").task
        XCTAssertEqual(page.step.text, L10n.text("subagent.waiting_parent"))
        let helpers = try XCTUnwrap(page.branches.first)
        XCTAssertEqual(helpers.lines.map(\.title), ["helper-3", "helper-4", "helper-5"].map { example.agents[$0]?.title })
        XCTAssertEqual(helpers.lines.map { $0.step?.text }, [historyLabel("liveTool", "screenshot"), ActivityStage.thinking.label, ActivityStage.responding.label])
        XCTAssertEqual(helpers.lines.map(\.model), ["Sonnet 5.6", "Haiku 5.5", "Sonnet 5.6"])
        XCTAssertEqual(helpers.rest, L10n.text("overview.finished", 2))
        let remote = try card("remote").task
        XCTAssertEqual(remote.step.text, L10n.text("overview.runs_command"))
        XCTAssertNil(remote.step.command)
        XCTAssertEqual(remote.places, [.init(.server, "build-server"), .init(.project, "research-scripts")])
        XCTAssertNotNil(try card("data").task.usage?.cny)
        let plain = try XCTUnwrap(listing.cards.first { $0.task.id == sync.id })
        XCTAssertNil(plain.page)
        XCTAssertNil(plain.task.usage, "History records nothing of this service")
        XCTAssertEqual(listing.cards.last?.task.state, .unconfirmed)

        // Each ending shows once, with its numbers; the running tasks are not among them.
        XCTAssertEqual(listing.endings.map(\.id), ["ended", "tests", "noon", "fix", "morning"])
        XCTAssertEqual(listing.endings.first?.activity, example.ids["ended"])
        XCTAssertNotNil(listing.endings.first?.usage)
        // What the turn and its subagents took of the week's quota.
        let share = try XCTUnwrap(try card("page").task.usage?.estimatedPoints)
        XCTAssertEqual(share, try XCTUnwrap(try card("page").task.usage?.apiDollars) / OverviewExample.points.claude, accuracy: share * 0.15)
        XCTAssertGreaterThan(share, helpers.lines.compactMap(\.usage?.estimatedPoints).reduce(0, +))
        // The runs it gave to Codex have all their numbers, as a share of Codex's
        // quota: a point is worth what it is for a task of Codex's own.
        let runs = try XCTUnwrap(remote.branches.first)
        func worth(_ usage: HistoryUsage?) throws -> Double { try XCTUnwrap(usage?.apiDollars) / XCTUnwrap(usage?.estimatedPoints) }
        XCTAssertEqual(runs.kind, .codex)
        XCTAssertEqual(runs.lines.map(\.model), ["Astra 6.3", "Astra 6.3"])
        XCTAssertEqual(runs.lines.map(\.effort), Array(repeating: ModelDisplay.effortLabel("high"), count: 2))
        XCTAssertEqual(runs.lines.map(\.id), ["run-3", "run-4"].map { example.ids[$0] })
        for line in runs.lines {
            XCTAssertNotNil(line.rate)
            XCTAssertEqual(try worth(line.usage), try worth(app.usage), accuracy: 0.01)
        }
        XCTAssertEqual(runs.lines.map { $0.step?.text }, [L10n.text("overview.runs_command"), ActivityStage.thinking.label])
        // The first run of the third one's thread counts with the finished ones.
        XCTAssertEqual(runs.rest, L10n.text("overview.finished", 3))
        XCTAssertEqual(try worth(runs.restUsage), try worth(app.usage), accuracy: 0.01)
        let given = try card("remote")
        let thread = try XCTUnwrap(given.runs[runs.lines[0].id])
        XCTAssertEqual(runs.lines[0].usage?.tokens, thread.live?.turn.tokens)
        XCTAssertGreaterThan(thread.task.usage.tokens.total, try XCTUnwrap(runs.lines[0].usage).tokens.total)
        XCTAssertTrue(runs.lines.allSatisfy { given.icons[$0.id] != nil })
        XCTAssertEqual(runs.lines.map { given.runs[$0.id]?.task.id }, ["run-3", "run-4"], "Each opens its own page")
        XCTAssertEqual(state.day.today?.quota[.codex], 3)
        XCTAssertEqual(state.day.today?.quota[.claude], 8)
    }

    func testReviewsUseTheirRootForUsageAndOpening() async throws {
        for owner in ["page", "remote"] {
            var sample = OverviewExample()
            for id in ["both", "child", "root", "done"] { sample.addReview(id, to: owner, ended: id == "done") }
            // A hook may have shown only one of the two threads so far.
            let shown = [owner, "both", "both-reviewer", "child-reviewer", "root", "done", "done-reviewer"].compactMap { sample.ids[$0] }
            let activities = sample.activities.filter { shown.contains($0.id) }
            let tasks = ActivityTaskPresentation(activities: activities, requests: [], inbox: CompletionInbox(), at: sample.now)
            let name = testDefaultsName("overview-reviews")
            defer { removeTestDefaults(name) }
            let actions = sample.actions(sample.recorder(in: URL(fileURLWithPath: name).deletingLastPathComponent()))
            let state = OverviewState()
            state.setVisible(false)
            state.connect(actions, hidden: false)
            state.follow(.init(activities, in: tasks))
            await state.read(actions)
            let card = try XCTUnwrap(OverviewScreen.Listing(tasks, state, hidesProjects: false).cards.first)
            let runs = try XCTUnwrap(card.task.branches.first { $0.kind == .codex })
            func tokens(_ id: String) -> Int {
                sample.day.segments[id + "-reviewer"]!.requests.values.compactMap(\.tokens.total).reduce(0, +)
            }
            let lines = ["both-reviewer", "child-reviewer", "root"].map { sample.ids[$0]! }
            XCTAssertEqual(lines.map { card.runs[$0]?.task.id }, ["both", "child", "root"], owner)
            XCTAssertEqual(lines.map { id in runs.lines.first { $0.id == id }?.usage?.tokens.total },
                           [tokens("both"), tokens("child"), tokens("root")], owner)
            XCTAssertEqual(runs.restUsage?.tokens.total, tokens("done"), owner)
        }
    }

    /// Today stands on top and keeps its place while it is read.
    func testThePartsOfThePageKeepTheirOrder() async throws {
        let (example, state, actions, tasks) = try example()
        let name = testDefaultsName("overview-order"), suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { removeTestDefaults(name) }
        _ = NSApplication.shared
        let model = IslandModel(demo: true, demoClock: { example.now }, demoArguments: [], defaults: suite,
                                historyDirectory: URL(fileURLWithPath: name).deletingLastPathComponent().appendingPathComponent("cycles"))
        model.now = example.now
        model.activities = example.activities
        let today = historyLabel("today"), rest = [L10n.text("main.overview.running"), SettingsPane.quota.title, L10n.text("overview.ended")]
        func parts() -> [String] {
            let screen = OverviewScreen(model: model, updater: AppUpdater(), state: state, tasks: tasks, attention: [],
                                        openTask: { _ in }, open: { _ in }, openQuota: { _ in })
            // Offscreen a scroll view has no children, so its contents stand alone.
            let host = NSHostingView(rootView: VStack { screen.content }.frame(width: 700).environment(\.accessibilityEnabled, true))
            host.frame.size = host.fittingSize
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.layoutSubtreeIfNeeded()
            var found: [String] = []
            func visit(_ node: AnyObject) {
                let label: String? = node.accessibilityLabel?(), value: String? = node.accessibilityValue?()
                if let part = [label, value].compactMap({ $0 }).first(where: ([today] + rest).contains), found.last != part { found.append(part) }
                (node.accessibilityChildren?() ?? []).forEach { visit($0 as AnyObject) }
            }
            visit(host)
            return found
        }
        XCTAssertEqual(parts(), rest, "Without History there is no today")
        state.connect(actions, hidden: false)
        XCTAssertEqual(parts(), [today] + rest)
        state.follow(.init(example.activities, in: tasks))
        await state.read(actions)
        XCTAssertEqual(parts(), [today] + rest)
        await model.shutdown()
    }

    /// Names stay out of the page, and nothing asks for them.
    func testHiddenProjectNames() async throws {
        let (example, state, source, tasks) = try example()
        var actions = source
        actions.running = { _, _, _, _ in XCTFail("Commands and names are hidden"); return .init() }
        actions.lookup = { _, _ in XCTFail("Titles are hidden"); return .init() }
        state.connect(actions, hidden: true)
        state.follow(.init(example.activities, in: tasks))
        await state.read(actions)
        let listing = OverviewScreen.Listing(tasks, state, hidesProjects: true)
        XCTAssertTrue(listing.cards.allSatisfy { card in !card.task.places.contains { $0.kind == .project } && card.task.step.command == nil })
        XCTAssertTrue(listing.endings.allSatisfy { ending in !ending.places.contains { $0.kind == .project } })
        XCTAssertEqual(Set(listing.endings.dropFirst().map(\.title)), [L10n.text("activity.hidden_name")])
    }

    /// A command that can't be found is asked for three times, ten seconds apart.
    func testQuestionsWithoutAnAnswerStop() async throws {
        let (example, state, source, tasks) = try example()
        let clock = SettableClock(example.now), app = example.ids["app"], asked = expectation(description: "asked")
        asked.expectedFulfillmentCount = 3
        asked.assertForOverFulfill = true
        var actions = source
        actions.now = { clock.now }
        actions.liveIDs = { _ in ["app": app ?? ""] }
        actions.running = { _, _, _, _ in asked.fulfill(); return .init() }
        state.connect(actions, hidden: false)
        state.follow(.init(example.activities, in: tasks))
        for wait in [0, 1, 11, 11, 11, 11] as [Double] { clock.now += wait; await state.read(actions) }
        await fulfillment(of: [asked], timeout: 1)
    }

    /// The last command stays known after it has ended, also one that was over before the next look.
    func testTheLastCommandIsKnown() async throws {
        let name = testDefaultsName("overview")
        addTeardownBlock { removeTestDefaults(name) }
        var example = OverviewExample()
        example.commands.merge(["watch": "npm run watch", "quick": "git status"]) { $1 }
        let recorder = example.recorder(in: URL(fileURLWithPath: name).deletingLastPathComponent()), actions = example.actions(recorder)
        let tasks = ActivityTaskPresentation(activities: example.activities, requests: [], inbox: CompletionInbox(), options: .init(), at: example.now)
        let state = OverviewState(), at = example.now.historyMS
        state.setVisible(false)
        state.connect(actions, hidden: false)
        state.follow(.init(example.activities, in: tasks))
        // Each read shows a command together with its text, so no row changes its height twice.
        let published = state.$live.sink { live in
            for work in live.tasks.pages["app"]?.live?.open ?? [] where example.commands[work.id] != nil {
                XCTAssertNotNil(live.details["app"]?.commands[work.id])
            }
        }
        defer { published.cancel() }
        func app(_ tools: [HistoryTool] = []) async throws -> OverviewTask {
            recorder.queue.sync {
                recorder.store.edit(HistoryStore.day(at)) { day in for tool in tools { day.segments["app"]?.tools[tool.id] = tool } }
            }
            await state.read(actions)
            return try XCTUnwrap(OverviewScreen.Listing(tasks, state, hidesProjects: false).cards.first { $0.task.id == example.ids["app"] }).task
        }
        let command = try XCTUnwrap(example.commands["test"]), running = try await app()
        XCTAssertEqual(running.step.command, command)
        XCTAssertNil(running.lastCommand)
        let calls = example.day.segments["app"]?.tools.values.filter { $0.end == nil && $0.mode == .foreground } ?? []
        let ended = try await app(calls.map { var call = $0; call.end = at - 4_000; return call } + [HistoryTool(id: "watch", name: "Bash", start: at - 3_000, end: nil, mode: .background)])
        XCTAssertEqual(ended.jobs.last?.command, "npm run watch")
        XCTAssertNil(ended.step.command)
        XCTAssertEqual(ended.lastCommand, command)
        let next = try await app([HistoryTool(id: "quick", name: "Bash", start: at - 2_000, end: at - 1_000, mode: .foreground)])
        XCTAssertEqual(next.lastCommand, "git status")
    }

    /// A host can name a task after today was read.
    func testTitlesAreAskedForAgain() async throws {
        let (example, state, source, tasks) = try example()
        let clock = SettableClock(example.now), later = example.now.addingTimeInterval(8), asked = expectation(description: "asked")
        asked.expectedFulfillmentCount = 3
        asked.assertForOverFulfill = true
        var actions = source
        actions.now = { clock.now }
        actions.lookup = { _, _ in
            asked.fulfill()
            var text = HistoryText()
            if clock.now >= later { text.titles = ["night": "Second draft"] }
            return text
        }
        state.connect(actions, hidden: false)
        // Today is read again after each change of the running tasks.
        for step in 0..<6 {
            state.follow(step.isMultiple(of: 2) ? .init(example.activities, in: tasks) : .init())
            clock.now += 4
            await state.read(actions)
            XCTAssertEqual(state.day.titles["night"], step == 0 ? nil : "Second draft")
        }
        await fulfillment(of: [asked], timeout: 1)
    }

    /// A task that Overview opened is found by its own days, and Back returns there.
    func testATaskPageLeadsBackToOverview() async throws {
        let (example, _, actions, _) = try example()
        let live = try await actions.liveTasks(["app"], [:], [:]), read = try await actions.today(false)
        let running = try XCTUnwrap(live.pages["app"]?.task), night = try XCTUnwrap(read?.ended.first { $0.id == "night" })
        for link in [HistoryTaskLink(running, now: example.now), HistoryTaskLink(.init(id: night.id, day: night.day, last: night.last))] {
            let page = HistoryPageState(pane: .tasks, task: link)
            var returned = 0
            page.returns = { returned += 1 }
            page.connect(actions, hidden: false)
            for _ in 0..<40 { if page.page?.task == nil { try await Task.sleep(for: .milliseconds(25)) } }
            XCTAssertEqual(page.page?.task?.task.id, link.id)
            XCTAssertNil(page.list, "The list isn't read for a page that returns elsewhere")
            page.back()
            XCTAssertEqual(returned, 1)
            page.leave()
        }
    }

    func testReadsOnlyWhileThePageIsOnScreen() throws {
        let state = OverviewState()
        XCTAssertTrue(state.reads)
        state.setCovered(true)
        XCTAssertFalse(state.reads, "A task page is open on top")
        state.setVisible(false); state.setCovered(false)
        XCTAssertFalse(state.reads)
        state.setVisible(true)
        XCTAssertTrue(state.reads)
    }

    /// The clocks stand still while the page is away, and go on when it returns.
    func testClocksGoOnWhenThePageReturns() async throws {
        final class Count { var ticks = 0 }
        struct Clock: View {
            let runs: Bool
            let count: Count
            var body: some View {
                TimelineView(OverviewTicks(step: 0.05, runs: runs)) { context in
                    let _ = (count.ticks += 1)
                    Text(String(context.date.timeIntervalSinceReferenceDate))
                }
            }
        }
        _ = NSApplication.shared
        let count = Count(), host = NSHostingView(rootView: Clock(runs: false, count: count).frame(width: 200, height: 40))
        let window = NSWindow(contentRect: CGRect(x: -16000, y: 0, width: 200, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func ticks() async throws -> Int {
            host.layoutSubtreeIfNeeded()
            let before = count.ticks
            try await Task.sleep(for: .milliseconds(300))
            return count.ticks - before
        }
        let still = try await ticks()
        XCTAssertLessThanOrEqual(still, 1)
        host.rootView = Clock(runs: true, count: count).frame(width: 200, height: 40)
        let running = try await ticks()
        XCTAssertGreaterThanOrEqual(running, 3)
        host.rootView = Clock(runs: false, count: count).frame(width: 200, height: 40)
        _ = try await ticks()
        let stopped = try await ticks()
        XCTAssertLessThanOrEqual(stopped, 1)
    }

    func testClocksCountWholeStepsAndStopWithThePage() {
        let start = Date(timeIntervalSinceReferenceDate: 100.4)
        let ticks = Array(OverviewTicks(runs: true).entries(from: start, mode: .normal).prefix(3)).map(\.timeIntervalSinceReferenceDate)
        XCTAssertEqual(ticks, [100, 101, 102])
        XCTAssertEqual(Array(OverviewTicks(step: 4, runs: true).entries(from: start, mode: .normal).prefix(2)).map(\.timeIntervalSinceReferenceDate), [100, 104])
        XCTAssertEqual(Array(OverviewTicks(runs: false).entries(from: start, mode: .normal)), [start])
    }
}
