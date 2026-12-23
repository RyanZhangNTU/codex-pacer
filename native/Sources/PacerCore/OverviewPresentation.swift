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
    /// Work beside the main conversation.
    package struct Line: Equatable, Identifiable, Sendable {
        package enum Kind: Sendable { case subagent, codex, job }
        package let id: String
        package let kind: Kind
        package let title: String
        package var status: String?
        package var rate: Double?
        package var usage: HistoryUsage?
        package var since: Date?
        package var needsUser = false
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
    package let lines: [Line]
    /// Subagents of the turn without a line: still running, and finished.
    package let hiddenRunning, finished: Int

    /// `children` are the task's subagents on the island by History id, which
    /// know their names without reading a file.
    package init(_ row: ActivityTaskRowPresentation, requestedAt: Date? = nil, hidesProject: Bool = false, page: HistoryTaskPage? = nil,
                 detail: HistoryLiveDetail = .init(), children: [String: SessionActivity] = [:]) {
        let activity = row.activity, live = page?.live
        let named = row.model == activity.provider.displayName
        id = activity.id; provider = activity.provider; title = row.title
        state = row.attention != nil || row.phase == .waitingForInput ? .waiting : row.phase == .running ? .running : .unconfirmed
        step = Self.step(row, live: live, commands: detail.commands, requestedAt: requestedAt)
        turnStart = activity.turnStartedAt ?? live?.turnStart.historyDate
        // Without a model the island names the service, which the icon color shows already.
        model = named && activity.modelName == nil ? page?.task.model.map { ModelDisplay.name($0, provider: activity.provider) } ?? row.model : row.model
        effort = row.effort
        project = hidesProject || activity.folderName == row.title ? nil : activity.folderName
        source = row.source == project ? nil : row.source
        rate = row.rate?.value ?? live?.rate
        rateIsFresh = row.rate?.isFresh == true
        usage = live.flatMap { $0.turn.tokens.total > 0 ? $0.turn : nil }
        cost = row.cost
        (lines, hiddenRunning, finished) = Self.lines(row, page: page, detail: detail, children: children)
    }

    // MARK: What it does now

    private static func step(_ row: ActivityTaskRowPresentation, live: HistoryLiveTask?, commands: [String: String], requestedAt: Date?) -> Step {
        let activity = row.activity
        let open = (live?.open ?? []).filter { !$0.background }
        let calls = open.filter { !HistoryAnalytics.agentCalls.contains($0.tool ?? "") }
        if row.attention != nil || row.phase == .waitingForInput {
            // With several calls open it isn't known which one asks.
            return Step(text: row.status, command: calls.count == 1 ? commands[calls[0].id].map(command) : nil,
                        since: requestedAt ?? activity.phaseChangedAt)
        }
        if let since = row.compactingSince { return Step(text: row.status, since: since) }
        switch row.symbol {
        case .background:
            return Step(text: row.status, since: activity.currentBackgroundWait?.since)
        case .tool:
            // The call that has run longest holds the task up.
            if let call = calls.first {
                let since = call.start.historyDate
                if let typed = commands[call.id] { return Step(text: L10n.text("overview.runs"), command: command(typed), others: calls.count - 1, since: since) }
                return Step(text: call.tool.map { L10n.text("history.liveTool", tool($0)) } ?? row.status, others: calls.count - 1, since: since)
            }
            if let wait = open.first { return Step(text: L10n.text("subagent.waiting_parent"), since: wait.start.historyDate) }
            return Step(text: row.status, since: activity.toolWaitStartedAt)
        default:
            guard activity.phase == .running else { return Step(text: row.status, since: activity.phaseChangedAt) }
            // A reply began when the last call or message of the conversation ended.
            guard let live else { return Step(text: row.status) }
            let ended = live.lanes.filter { $0.open != true && $0.kind != .background }.map(\.end).max() ?? 0
            let since = max(live.turnStart, ended).historyDate
            return Step(text: row.status, since: max(since, activity.turnStartedAt ?? since))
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

    // MARK: Beside the conversation

    private static func lines(_ row: ActivityTaskRowPresentation, page: HistoryTaskPage?, detail: HistoryLiveDetail,
                              children: [String: SessionActivity]) -> ([Line], Int, Int) {
        var lines: [Line] = [], hidden = 0, finished = 0
        let provider = row.activity.provider
        let agents = page?.agents.filter { !$0.main } ?? []
        let running = agents.filter { $0.result == .running }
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
                    : agent.running.map { L10n.text("history.liveTool", tool($0)) }
                lines.append(Line(id: agent.id, kind: .subagent, title: name?.title ?? L10n.text("history.agentFallback", String((numbered.firstIndex(of: agent.id) ?? 0) + 1)),
                                  status: status, rate: agent.latestRate, usage: agent.usage.flatMap { $0.tokens.total > 0 ? $0 : nil },
                                  since: agent.start.historyDate, needsUser: asks))
            }
            hidden = running.count - min(running.count, agentLimit)
            let turn = page?.live?.turnStart ?? 0
            finished = agents.filter { $0.result != .running && $0.last >= turn }.count
        } else {
            // A subagent History does not follow, or has not read yet.
            for line in row.subagentLines where line.isActive {
                let activity = line.row.activity
                lines.append(Line(id: activity.id, kind: .subagent, title: line.title.isEmpty ? line.nameTag ?? line.row.title : line.title,
                                  status: line.statusText ?? (line.rateText == nil ? line.row.status : nil), rate: line.row.rate?.value,
                                  since: activity.turnStartedAt, needsUser: line.dot == .attention))
            }
            hidden = row.foldedSubagents?.active ?? 0
            finished = lines.isEmpty ? 0 : row.subagentDotStates.filter { $0 == .completed || $0 == .failed }.count
        }
        for run in row.delegations where ActivityTaskRowPresentation.isRunningDelegation(run.activity) {
            lines.append(Line(id: run.activity.id, kind: .codex, title: run.title, status: run.rate?.isFresh == true ? nil : run.activity.stage.label,
                              rate: run.rate?.value, since: run.delegation?.started))
        }
        for job in (page?.live?.open ?? []).filter(\.background).suffix(jobLimit) {
            lines.append(Line(id: job.id, kind: .job, title: detail.commands[job.id].map(command) ?? job.tool.map(tool) ?? L10n.text("history.background"),
                              status: L10n.text("history.background"), since: job.start.historyDate))
        }
        return (lines, hidden, finished)
    }
}

extension OverviewTask.Step {
    /// What a task without a row on the island does, from its records alone.
    package init(_ page: HistoryTaskPage, live: HistoryLiveTask, commands: [String: String]) {
        let running = page.agents.filter { !$0.main && $0.result == .running }.count
        let calls = live.open.filter { !$0.background && !HistoryAnalytics.agentCalls.contains($0.tool ?? "") }
        if running > 0 {
            self.init(text: L10n.text(running == 1 ? "activity.subagent_running" : "activity.subagents_running", running))
        } else if live.state == .background {
            self.init(text: L10n.text("activity.background_wait"))
        } else if let call = calls.first {
            let typed = commands[call.id]
            self.init(text: typed == nil ? call.tool.map { L10n.text("history.liveTool", OverviewTask.tool($0)) } ?? L10n.text("history.liveWorking")
                          : L10n.text("overview.runs"),
                      command: typed.map(OverviewTask.command), others: calls.count - 1, since: call.start.historyDate)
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
