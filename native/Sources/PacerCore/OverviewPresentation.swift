import Foundation

/// A running or waiting task on Overview, as values to draw. Its state and
/// readings come from its row on the island, so both always agree; History
/// adds the command that runs, the turn's usage and the work beside it.
package struct OverviewTask: Equatable, Identifiable, Sendable {
    /// Only `running` and `waiting` tasks have readings below their name.
    package enum State: Sendable { case waiting, running, unconfirmed }

    /// What the task does now and since when.
    package struct Step: Equatable, Sendable {
        package let text: String
        /// The command its call runs.
        package var command: String?
        /// More calls that run at the same time.
        package var others = 0
        package var since: Date?
    }
    /// A subagent or a run given to Codex.
    package struct Line: Equatable, Identifiable, Sendable {
        package let id: String
        package let title: String
        package var step: Step?
        /// Its model, where not all of them run the same one.
        package var model: String?
        package var rate: Double?
        package var usage: HistoryUsage?
        package var since: Date?
        package var needsUser = false
    }
    /// The agents of one kind beside the main conversation: a line for each
    /// that runs, and a count of the rest.
    package struct Branch: Equatable, Identifiable, Sendable {
        package enum Kind: Sendable {
            case subagents, codex
            package var name: String { self == .codex ? L10n.text("overview.codex") : L10n.text("history.subagents") }
        }
        package let kind: Kind
        /// The model all of them run, unless it is the task's own.
        package var model: String?
        package var lines: [Line] = []
        package var rest: String?
        /// What the rest used, if the task's own numbers leave it out.
        package var restUsage: HistoryUsage?
        package var id: Kind { kind }
    }
    package static let agentLimit = 4, jobLimit = 3

    /// The island's id for it.
    package let id: String
    package let provider: AgentProvider
    package let title: String
    package let state: State
    package let step: Step
    package let turnStart: Date?
    package let model: String
    package let effort: String?
    /// Left out where the title already says it.
    package let project, source: String?
    package let rate: Double?
    package let rateIsFresh: Bool
    /// What the turn has used so far, its subagents included.
    package let usage: HistoryUsage?
    /// The island's figure for the turn's cost, for a task without a turn here.
    package let cost: String?
    /// What it keeps running in the background.
    package let jobs: [Step]
    package let branches: [Branch]

    /// `children` are the task's subagents on the island by History id, which
    /// know their names without reading a file. `pages` has those of its Codex
    /// runs and `runs` what was done in their threads, both by island id;
    /// `ended` are the ones that ended in the turn.
    package init(_ row: ActivityTaskRowPresentation, requestedAt: Date? = nil, hidesProject: Bool = false, page: HistoryTaskPage? = nil,
                 detail: HistoryLiveDetail = .init(), children: [String: SessionActivity] = [:], pages: [String: HistoryTaskPage] = [:],
                 runs: [String: HistoryRuns] = [:], ended: [SessionActivity] = []) {
        let activity = row.activity, live = page?.live
        id = activity.id; provider = activity.provider; title = row.title
        state = row.attention != nil || row.phase == .waitingForInput ? .waiting : row.phase == .running ? .running : .unconfirmed
        step = Self.step(row, status: row.status, live: live, commands: detail.commands, requestedAt: requestedAt)
        turnStart = activity.turnStartedAt ?? live?.turnStart.historyDate
        let model = Self.model(row, page)
        self.model = model ?? row.model
        effort = row.effort
        project = hidesProject || activity.folderName == row.title ? nil : activity.folderName
        source = row.source == project ? nil : row.source
        rate = row.rate?.value ?? live?.rate
        rateIsFresh = row.rate?.isFresh == true
        usage = Self.some(live?.turn)
        cost = row.cost
        jobs = Self.jobs(live, commands: detail.commands)
        branches = [Self.subagents(row, model: model, page: page, detail: detail, children: children),
                    Self.codex(row, pages: pages, runs: runs, commands: detail.commands, ended: ended)].compactMap { $0 }
    }

    /// Without a model the island names the service, which the icon color shows already.
    private static func model(_ row: ActivityTaskRowPresentation, _ page: HistoryTaskPage?) -> String? {
        row.activity.modelName != nil ? row.model : page?.task.model.map { ModelDisplay.name($0, provider: row.activity.provider) }
    }
    private static func some(_ usage: HistoryUsage?) -> HistoryUsage? { usage.flatMap { $0.tokens.total > 0 ? $0 : nil } }

    // MARK: What it does now

    private static func step(_ row: ActivityTaskRowPresentation, status: String, live: HistoryLiveTask?, commands: [String: String],
                             requestedAt: Date? = nil) -> Step {
        let activity = row.activity
        let open = (live?.open ?? []).filter { !$0.background }
        let calls = open.filter { !HistoryAnalytics.agentCalls.contains($0.tool ?? "") }
        if row.attention != nil || row.phase == .waitingForInput {
            // With several calls open it isn't known which one asks.
            return Step(text: status, command: calls.count == 1 ? commands[calls[0].id].map(command) : nil,
                        since: requestedAt ?? activity.phaseChangedAt)
        }
        if let since = row.compactingSince { return Step(text: status, since: since) }
        switch row.symbol {
        case .background:
            return Step(text: status, since: activity.currentBackgroundWait?.since)
        case .tool:
            // The call that has run longest holds the task up.
            if let call = calls.first { return Step(call, commands: commands, others: calls.count - 1, unnamed: status) }
            if let wait = open.first { return Step(text: L10n.text("subagent.waiting_parent"), since: wait.start.historyDate) }
            return Step(text: status, since: activity.toolWaitStartedAt)
        default:
            guard activity.phase == .running else { return Step(text: status, since: activity.phaseChangedAt) }
            // A reply began when the last call or message of the conversation ended.
            guard let live else { return Step(text: status) }
            let ended = live.lanes.filter { $0.open != true && $0.kind != .background }.map(\.end).max() ?? 0
            let since = max(live.turnStart, ended).historyDate
            return Step(text: status, since: max(since, activity.turnStartedAt ?? since))
        }
    }

    /// A command on one line, without the folder it changes to first.
    package static func command(_ raw: String) -> String {
        var line = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while let match = line.range(of: #"^cd ("[^"]*"|'[^']*'|(\\.|[^\s;&|\\])+) ?(&&|;) ?(?=\S)"#, options: .regularExpression) {
            line.removeSubrange(match)
        }
        return line
    }

    /// An MCP tool goes by its own name, without its server's.
    package static func tool(_ name: String) -> String {
        guard name.hasPrefix("mcp__"), let last = name.components(separatedBy: "__").last, !last.isEmpty else { return name }
        return last
    }

    /// A call by what it does: a command, whose text isn't known, or a tool by its name.
    package static func runs(_ name: String) -> String {
        HistoryAnalytics.commandTools.contains(name.lowercased()) ? L10n.text("overview.runs_command") : L10n.text("history.liveTool", tool(name))
    }

    private static func jobs(_ live: HistoryLiveTask?, commands: [String: String]) -> [Step] {
        let open = (live?.open ?? []).filter(\.background), name = L10n.text("history.background")
        return open.suffix(jobLimit).map { job in
            let typed = commands[job.id].map(command)
            return Step(text: typed != nil ? name : [name, job.tool.map(runs)].compactMap { $0 }.joined(separator: " · "), command: typed,
                        others: job.id == open.last?.id ? max(0, open.count - jobLimit) : 0, since: job.start.historyDate)
        }
    }

    // MARK: Beside the conversation

    /// One model for all of them stands beside their kind's name, unless it is
    /// the task's `own`.
    private static func branch(_ kind: Branch.Kind, _ lines: [Line], own: String? = nil, rest: [String?], used: HistoryUsage? = nil) -> Branch? {
        let rest = rest.compactMap { $0 }
        guard !lines.isEmpty || !rest.isEmpty else { return nil }
        let one = Set(lines.map(\.model)).count == 1 ? lines[0].model : nil
        var lines = lines
        if one != nil { for i in lines.indices { lines[i].model = nil } }
        return Branch(kind: kind, model: one == own ? nil : one, lines: lines, rest: rest.isEmpty ? nil : rest.joined(separator: " · "), restUsage: used)
    }

    private static func subagents(_ row: ActivityTaskRowPresentation, model own: String?, page: HistoryTaskPage?, detail: HistoryLiveDetail,
                                  children: [String: SessionActivity]) -> Branch? {
        let provider = row.activity.provider
        let agents = page?.agents.filter { !$0.main } ?? []
        let running = agents.filter { $0.result == .running }
        var lines: [Line] = [], hidden = 0, finished = 0
        if !running.isEmpty {
            // Numbered as on the task's page, which leaves out yesterday's.
            let today = page?.live.map { Calendar.current.startOfDay(for: $0.at.historyDate).historyMS } ?? 0
            let numbered = agents.filter { $0.result == .running || $0.last >= today }.map(\.id)
            // The newest ones, in the order they started.
            for agent in running.suffix(agentLimit) {
                let child = children[agent.id]
                let name = child?.subagentDisplay.map { HistoryAgentName($0, provider: provider) } ?? detail.agents[agent.id]
                let asks = child?.phase == .waitingForInput
                let status = asks ? (child?.waitingForApproval == true ? PendingAttentionRequest.Kind.approval : .input).label
                    : agent.running.map(runs) ?? child?.stage.label
                lines.append(Line(id: agent.id, title: name?.title ?? L10n.text("history.agentFallback", String((numbered.firstIndex(of: agent.id) ?? 0) + 1)),
                                  step: status.map { Step(text: $0) }, model: agent.model.map { ModelDisplay.name($0, provider: provider) },
                                  rate: agent.latestRate, usage: some(agent.usage), since: agent.start.historyDate, needsUser: asks))
            }
            hidden = running.count - lines.count
            let turn = page?.live?.turnStart ?? 0
            finished = agents.filter { $0.result != .running && $0.last >= turn }.count
        } else {
            // A subagent History does not follow, or has not read yet.
            for line in row.subagentLines where line.isActive {
                let activity = line.row.activity
                lines.append(Line(id: activity.id, title: line.title.isEmpty ? line.nameTag ?? line.row.title : line.title,
                                  step: Step(text: line.statusText ?? line.row.status),
                                  model: activity.modelName == nil ? nil : line.row.model, rate: line.row.rate?.value,
                                  since: activity.turnStartedAt, needsUser: line.dot == .attention))
            }
            hidden = row.foldedSubagents?.active ?? 0
            finished = lines.isEmpty ? 0 : row.subagentDotStates.filter { $0 == .completed || $0 == .failed }.count
        }
        return branch(.subagents, lines, own: own, rest: [hidden > 0 ? L10n.text("overview.more_running", hidden) : nil,
                                                          finished > 0 ? L10n.text("overview.finished", finished) : nil])
    }

    /// The runs a Claude task gave to Codex. They count toward Codex's quota,
    /// so what the ended ones used stands on its own.
    private static func codex(_ row: ActivityTaskRowPresentation, pages: [String: HistoryTaskPage], runs: [String: HistoryRuns],
                              commands: [String: String], ended: [SessionActivity]) -> Branch? {
        let lines = row.delegations.filter { ActivityTaskRowPresentation.isRunningDelegation($0.activity) }.map { run in
            // A follow-up without a reply yet has nothing of its own to show.
            let page = pages[run.activity.id], usage = some(runs[run.activity.id]?.current), live = usage == nil ? nil : page?.live
            return Line(id: run.activity.id, title: run.title, step: step(run, status: run.detail, live: live, commands: commands),
                        model: model(run, page).map { [$0, run.effort].compactMap { $0 }.joined(separator: " ") },
                        rate: run.rate?.value ?? live?.rate, usage: usage, since: run.delegation?.started)
        }
        let states = ended.compactMap(\.codexDelegation?.status), failed = states.filter { $0 == .failed || $0 == .timedOut }.count
        let count = lines.reduce(0) { $0 + (runs[$1.id]?.finished ?? 0) } + ended.reduce(0) { $0 + max(1, runs[$1.id]?.finished ?? 0) }
        let used = (lines.map(\.id) + ended.map(\.id)).compactMap { runs[$0]?.earlier }.reduce(into: HistoryUsage()) { $0.add($1) }
        return branch(.codex, lines, rest: [
            count == 0 ? nil : L10n.text(states.allSatisfy { $0 == .ok } ? "overview.finished" : "overview.ended_count", count),
            failed > 0 ? L10n.text("overview.failed_count", failed) : nil], used: some(used))
    }
}

extension ActivityTaskGroup {
    /// When the finished runs of a thread given to Codex count toward the
    /// current turn: from its start until the run under way began, or without an
    /// end if none is. Nil if the last one ended before the turn, as a thread
    /// stays for a follow-up.
    package func turnSpan(of run: SessionActivity) -> Range<Int>? {
        guard let link = run.codexDelegation else { return nil }
        let start = (primary.continuedRequestStart ?? primary.turnStartedAt ?? .distantPast).historyMS
        if ActivityTaskRowPresentation.isRunningDelegation(run) { return start..<max(start, link.started.historyMS) }
        return (link.ended ?? run.phaseChangedAt ?? link.started).historyMS >= start ? start..<Int.max : nil
    }
    /// Runs given to Codex that ended in the current turn, without a follow-up that runs.
    package var endedRuns: [SessionActivity] {
        delegations.filter { !ActivityTaskRowPresentation.isRunningDelegation($0) && turnSpan(of: $0) != nil }
    }
}

extension OverviewTask.Step {
    /// A call that runs now: its command, or the tool while that isn't known.
    init(_ call: HistoryOpenWork, commands: [String: String], others: Int, unnamed: String) {
        let typed = commands[call.id]
        self.init(text: typed != nil ? L10n.text("overview.runs") : call.tool.map(OverviewTask.runs) ?? unnamed,
                  command: typed.map(OverviewTask.command), others: others, since: call.start.historyDate)
    }

    /// What a task without a row on the island does, from its records alone.
    package init(_ page: HistoryTaskPage, live: HistoryLiveTask, commands: [String: String]) {
        let running = page.agents.filter { !$0.main && $0.result == .running }.count
        let calls = live.open.filter { !$0.background && !HistoryAnalytics.agentCalls.contains($0.tool ?? "") }
        if running > 0 {
            self.init(text: L10n.text(running == 1 ? "activity.subagent_running" : "activity.subagents_running", running))
        } else if live.state == .background {
            self.init(text: L10n.text("activity.background_wait"))
        } else if let call = calls.first {
            self.init(call, commands: commands, others: calls.count - 1, unnamed: L10n.text("history.liveWorking"))
        } else {
            self.init(text: L10n.text("history.liveWorking"))
        }
    }
}

/// A task that ended lately: the island's row while it keeps one, with
/// History's numbers for the same task, else History alone.
package struct OverviewEnding: Equatable, Identifiable, Sendable {
    /// Where its page is in History.
    package struct Page: Equatable, Sendable {
        package let id: String
        package let day, last: Int
    }
    package let id: String
    /// Its row on the island, which opens the conversation.
    package let activity: String?
    package let page: Page?
    package let provider: AgentProvider
    package let title: String
    /// Its project and where it ran, without what the title says.
    package let place: String
    package let symbol: TaskSymbol
    package let unread: Bool
    package let runningMS: Int?
    /// What it used, if History has it.
    package let usage: HistoryUsage?
    package let ended: Date

    package static let limit = 5

    /// Rows the island shows for a task that ended. A paused goal goes on later.
    package static func covers(_ row: ActivityTaskRowPresentation) -> Bool {
        row.attention == nil && [.completed, .interrupted].contains(row.phase) && row.activity.codexGoalPause == nil && row.activity.phaseChangedAt != nil
    }

    /// Newest first. Unread endings always show. `ids` maps History ids to the
    /// island's; a task the island still lists as active is left out.
    package static func list(_ rows: [ActivityTaskRowPresentation], history: [HistoryTaskRow], ids: [String: String], titles: [String: String] = [:],
                             names: HistoryMachineNames = .init(), hidesProject: Bool = false) -> [Self] {
        let pages = Dictionary(ids.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let records = Dictionary(history.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func place(_ project: String?, _ source: String?, title: String) -> String {
            var parts: [String] = []
            for part in [hidesProject ? nil : project, source] {
                if let part, !part.isEmpty, part != title, !parts.contains(part) { parts.append(part) }
            }
            return parts.joined(separator: " · ")
        }
        var items: [Self] = [], active: Set<String> = []
        for row in rows {
            let activity = row.activity, record = pages[activity.id].flatMap { records[$0] }
            guard covers(row), let ended = activity.phaseChangedAt else {
                if let id = pages[activity.id] { active.insert(id) }
                continue
            }
            items.append(.init(id: pages[activity.id] ?? activity.id, activity: activity.id,
                page: record.map { .init(id: $0.id, day: $0.day, last: $0.last) }, provider: activity.provider, title: row.title,
                place: place(activity.folderName, row.source, title: row.title), symbol: row.symbol, unread: row.unread,
                runningMS: record?.usage.runningMS ?? activity.turnStartedAt.map { max(0, Int(ended.timeIntervalSince($0) * 1000)) },
                usage: record.flatMap { $0.usage.tokens.total > 0 ? $0.usage : nil }, ended: ended))
        }
        let listed = active.union(items.map(\.id))
        for row in history where !listed.contains(row.id) {
            let title = titles[row.id] ?? row.project ?? L10n.text("activity.hidden_name")
            let symbol: TaskSymbol = switch row.result {
            case .completed: .completed
            case .interrupted: .interrupted
            case .failed: .failed
            default: .unknown
            }
            items.append(.init(id: row.id, activity: nil, page: .init(id: row.id, day: row.day, last: row.last), provider: row.provider,
                title: title, place: place(row.project, row.sourceTag(names), title: title), symbol: symbol, unread: false,
                runningMS: row.usage.runningMS, usage: row.usage.tokens.total > 0 ? row.usage : nil, ended: row.last.historyDate))
        }
        items.sort { ($0.ended, $0.id) > ($1.ended, $1.id) }
        let unread = items.filter(\.unread).count
        var room = max(0, limit - unread)
        return items.filter { item in
            if item.unread { return true }
            defer { room -= 1 }
            return room > 0
        }
    }
}
