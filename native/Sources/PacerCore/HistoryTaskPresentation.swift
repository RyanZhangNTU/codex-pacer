import Foundation

package enum HistoryResult: String, Codable, Sendable, CaseIterable {
    case completed, interrupted, failed, unconfirmed, running, waiting
}
package struct HistoryTaskRow: Codable, Sendable {
    package let day: Int
    package let id: String
    package let provider: AgentProvider
    package let project, host, model: String?
    /// How fast the latest reply was asked for, which `rate` covers alone.
    package let speedMode: HistorySpeed
    package let origin: HistoryOrigin
    package let transport: HistoryTransport
    package let start, last: Int
    package let result: HistoryResult
    package let usage: HistoryUsage
    /// The main conversation's speed when it has requests, else all of them.
    package let rate: HistoryRate
    /// Subagents the task started, counted once each.
    package var agents = 0
}
package struct HistoryDayPage: Codable, Sendable {
    package let summary: HistorySummary
    package let tasks: [HistoryTaskRow]
    package let count, offset: Int
}
package struct HistoryMessage: Codable, Sendable {
    package let id: String
    package let at, end: Int
    package let label: String
}
package struct HistoryLane: Codable, Sendable {
    package enum Kind: String, Codable, Sendable { case user, model, tool, background, backgroundWait }
    package let kind: Kind
    package let id: String
    package let start, end: Int
    package var requestNumber: Int?
    package var firstOutput: Int?
    package var tool: String?
    /// A call still running, drawn to the moment the page was read.
    package var open: Bool?
}
package struct HistoryRequestDetail: Codable, Sendable {
    package let id, segment: String
    package var number: Int
    package let at: Int
    package let model: String?
    package let speedMode: HistorySpeed
    package let sent, end, ttftMS: Int?
    /// From sending the request to the end of its reply.
    package let durationMS: Int?
    /// Output tokens per second over that time.
    package let rate: Double?
    package let tokens: HistoryTokenBreakdown
    package let context, capacity: Int?
    package let contextPercent: Double?
    package let compaction, afterCompaction: Bool
    package let compactionAt: Int?
    package let nextTool: String?
    package let estimated, partial: Bool
}
/// A task-wide plot point, independent of the page of request cards.
/// Its number refers to accounting order even when windows overlap.
package struct HistoryTimelineSample: Codable, Sendable, Equatable {
    package let number: Int
    package let segment: String
    package let start, end: Int
    package let read, write, input, output: Int
    /// How full the context was, by the same rule as the request card.
    package let contextPercent: Double?
    package let compactionAt: Int?
    package let rate: Double?
    package private(set) var trend: Double?
    package var midpoint: Int { start + (end - start) / 2 }

    package func follows(_ prior: Self) -> Bool {
        segment == prior.segment && start - prior.end <= 60_000 && midpoint > prior.midpoint
    }

    static func series(_ requests: [HistoryRequestDetail]) -> [Self] {
        var points = requests.enumerated().map { index, r in
            Self(number: index + 1, segment: r.segment, start: r.sent ?? r.at, end: r.end ?? r.at,
                 read: r.tokens.read, write: r.tokens.write, input: r.tokens.input,
                 output: r.tokens.output, contextPercent: r.contextPercent, compactionAt: r.compactionAt,
                 rate: r.rate)
        }
        points.sort { ($0.start, $0.number) < ($1.start, $1.number) }
        // An even window keeps alternating fast and slow requests from
        // flipping the median at every point. Never cross a gap or turn.
        var first = 0, sorted: [Double] = []
        while first < points.count {
            guard points[first].rate != nil else { first += 1; continue }
            var end = first + 1
            while end < points.count, points[end].rate != nil, points[end].follows(points[end - 1]) { end += 1 }
            let width = min(8, end - first)
            for i in first..<end {
                let lo = min(end - width, max(first, i - width / 2))
                sorted.removeAll(keepingCapacity: true)
                for j in lo..<(lo + width) {
                    guard let rate = points[j].rate else { continue }
                    sorted.insert(rate, at: sorted.firstIndex { $0 > rate } ?? sorted.count)
                }
                points[i].trend = (sorted[(width - 1) / 2] + sorted[width / 2]) / 2
            }
            first = end
        }
        return points
    }
}

package struct HistoryToolSummary: Codable, Sendable {
    package enum Mode: String, Codable, Sendable { case foreground, background, unknown }
    package let name: String?
    package let mode: Mode
    package var count = 0, measured = 0
    package var totalMS, longestMS: Int?
}
package struct HistoryTimeSplit: Codable, Sendable {
    package var generation = 0, firstOutput = 0, tools = 0, backgroundWait = 0, other = 0
    /// Time the main conversation waited on its subagents, or only they ran.
    package var subagents = 0
    /// Replies whose first token was not timed, as in an imported transcript.
    package var model: Int?
    /// Reply time to show: generating and waiting for the first token apart
    /// when nearly all of it could be told apart, else in one piece.
    package var reply: (model: Int, generation: Int, firstOutput: Int) {
        let known = generation + firstOutput, whole = model ?? 0
        return whole * 10 > known + whole ? (known + whole, 0, 0) : (0, generation + whole, firstOutput)
    }
    package var total: Int { generation + firstOutput + (model ?? 0) + tools + subagents + backgroundWait + other }
}
package struct HistorySpan: Codable, Sendable, Equatable {
    package let start, end: Int
}
/// One conversation of a task: the main one, or a subagent it started.
package struct HistoryAgent: Codable, Sendable, Equatable {
    /// The conversation's History id; the main one has the task's id.
    package let id: String
    package let main: Bool
    package let model: String?
    package let speedMode: HistorySpeed
    /// When it started and last worked in the range. A mark can follow hours
    /// later, once a lost connection is noticed.
    package let start, last: Int
    /// When it worked. The main conversation leaves out its waits for subagents.
    package let spans: [HistorySpan]
    package let runningMS: Int
    package let requests, tools, tokens: Int
    /// Median speed of its requests in that mode.
    package let rate: Double?
    package let result: HistoryResult
    /// Only on a live page: the newest request's speed and the call that runs now.
    package var latestRate: Double?
    package var running: String?
    /// What it used. A quick look at a running task has it only for the
    /// subagents still at work.
    package var usage: HistoryUsage?
}
/// A tool call or background job that has started and not ended.
package struct HistoryOpenWork: Codable, Sendable, Equatable {
    package let id: String
    package let tool: String?
    package let background: Bool
    package let start: Int
    /// It runs a shell command, which its transcript has in full.
    package var isCommand: Bool { HistoryAnalytics.commandTools.contains(tool?.lowercased() ?? "") }
}

/// Readings for a task that is still running: its latest turn, the last
/// quarter hour and what runs now. Only a page read while the task runs has them.
package struct HistoryLiveTask: Codable, Sendable {
    package enum State: String, Codable, Sendable { case working, background }
    package static let window = 15 * 60_000
    package let state: State
    /// The user's latest message, or the start of the latest turn. A message
    /// sent while the task waited for background work goes on with its request,
    /// as on the panel.
    package let turnStart: Int
    /// The newest record of any kind, to tell how long the task has been quiet.
    package let lastEvent: Int
    package let turn: HistoryUsage
    /// Usage in the last `window`, for the current pace.
    package let recent: HistoryUsage
    package let rate: Double?
    package let context, capacity: Int?
    package let contextPercent: Double?
    package let compactions: Int
    package let open: [HistoryOpenWork]
    /// When the page was read; the live chart ends here until the next read.
    package let at: Int
    /// Tokens of the turn that subagents used.
    package let agentTokens: Int
    /// The main conversation's recent work, whichever conversation the page shows.
    package let lanes: [HistoryLane]
    package let timeline: [HistoryTimelineSample]
    /// The turn's newest command: one that runs, or else the one that ended last.
    package var lastCommand: HistoryLane? {
        lanes.filter { $0.kind == .tool && $0.start >= turnStart && HistoryAnalytics.commandTools.contains($0.tool?.lowercased() ?? "") }
            .max { $0.end < $1.end }
    }
}

package struct HistoryTaskPage: Codable, Sendable {
    package let task: HistoryTaskRow
    package let messages: [HistoryMessage]
    /// The task's user messages, also while a subagent is shown.
    package let userMessages: Int
    package let lanes: [HistoryLane]
    package let split: HistoryTimeSplit
    package let timeline: [HistoryTimelineSample]
    package let requests: [HistoryRequestDetail]
    package let offset, count: Int
    package let tools: [HistoryToolSummary]
    package let toolCount, commandCount, automatic: Int
    package let peakContextPercent: Double?
    package let truncated: Bool
    package var live: HistoryLiveTask?
    /// The main conversation first, then each subagent; empty without subagents.
    package let agents: [HistoryAgent]
    /// The subagent that lanes, requests and tools describe; nil for the main conversation.
    package let focus: String?
}

extension HistoryAnalytics {
    private func taskWork(_ root: String) -> [HistoryWork] {
        work.filter { $0.root == root && !$0.accounting && $0.intersects(current) }
    }
    /// For the local, cancellable title/command lookup only. Never serialize
    /// these collector records in a page DTO.
    package func taskSegments(_ id: String) -> [HistorySegment] {
        guard !query.hideProjectNames else { return [] }
        return taskWork(id).map(\.segment).filter(\.isLocal)
    }
    /// The runs of a thread given to Codex that reached into `span` and began
    /// before its end, and what the one that began there has used. Nil without
    /// a record of the thread.
    func runs(_ root: String, in span: HistoryRange) -> HistoryRuns? {
        let items = taskWork(root), main = items.filter { !$0.child }
        guard !items.isEmpty else { return nil }
        var turns: [HistoryRange] = []
        for s in (main.isEmpty ? items : main).map(\.segment).sorted(by: { ($0.start, $0.id) < ($1.start, $1.id) }) where s.start < span.upperBound {
            let end = max(s.start, s.last) + 1
            if s.continuation || main.isEmpty, let last = turns.last { turns[turns.count - 1] = last.lowerBound..<max(last.upperBound, end) }
            else { turns.append(s.start..<end) }
        }
        turns.removeAll { $0.upperBound <= span.lowerBound }
        var runs = HistoryRuns(finished: turns.count)
        if let start = turns.first?.lowerBound { runs.earlier = usage(items, in: start..<min(span.upperBound, max(start, clock) + 1)) }
        if span.upperBound != .max { runs.current = usage(items, in: span.upperBound..<max(span.upperBound, clock) + 1) }
        return runs
    }
    /// A conversation's latest known state, also for the part of a day it ran
    /// before midnight.
    private func result(_ segment: HistorySegment) -> HistoryResult {
        switch segment.outcome?.state {
        case .completed: return .completed
        case .failed: return .failed
        case .interrupted: return .interrupted
        case .waitingForUser, .paused: return .waiting
        case .running, .waitingForBackground:
            // Recording broke after the task was last seen, or a past day
            // has no later sighting: the ending was not observed.
            let seen = segment.lastSeen
            let lost = segment.host == nil && breaks[segment.provider]?.contains { $0 > seen && $0 <= clock } == true
            return lost || bounds.periodEnd <= clock && seen < bounds.periodEnd ? .unconfirmed : .running
        default: return .unconfirmed
        }
    }
    private func row(_ items: [HistoryWork], replies: (HistoryTaskRow, Bool, [HistoryRequest]) -> Void = { _, _, _ in }) -> HistoryTaskRow? {
        guard let first = items.first, let latest = items.last(where: { !$0.child }) ?? items.last else { return nil }
        let segment = latest.segment
        let requests = items.flatMap { $0.segment.requests.values }.filter { current.contains($0.at) }
        // Subagents often run another model, so the task's model and speed are the main conversation's.
        let main = requests.isEmpty ? [] : items.filter { $0.segment.session == first.root }
            .flatMap { $0.segment.requests.values }.filter { current.contains($0.at) }
        let own = main.isEmpty ? requests : main
        let newest = own.max { $0.at < $1.at }, mode = newest?.speed.known ?? .standard
        let last = items.map(\.segment.last).max() ?? segment.last
        let origin = items.last(where: { !$0.child })?.segment.origin ??
            (items.contains { $0.segment.origin == .delegated } ? .delegated : .direct)
        var row = HistoryTaskRow(day: calendar.startOfDay(for: max(current.lowerBound, first.segment.start).historyDate).historyMS,
                                 id: first.root, provider: segment.provider, project: query.hideProjectNames ? nil : first.project,
                                 host: first.segment.host, model: newest?.model ?? segment.model, speedMode: mode,
                                 origin: origin, transport: segment.transport,
                                 start: max(current.lowerBound, first.segment.start), last: min(current.upperBound, last),
                                 result: result(segment), usage: usage(items, in: current),
                                 rate: HistoryRate(requests: own.filter { $0.speed.known == mode }))
        row.agents = Set(items.lazy.filter { $0.segment.session != first.root }.map(\.segment.session)).count
        if !own.isEmpty { replies(row, !main.isEmpty, own) }
        return row
    }

    func taskRows(replies: (HistoryTaskRow, Bool, [HistoryRequest]) -> Void = { _, _, _ in }) -> [HistoryTaskRow] {
        let tasks = Dictionary(grouping: work.filter { !$0.accounting && $0.intersects(current) }, by: \.root)
        return tasks.values.compactMap { row($0, replies: replies) }.sorted { ($0.start, $0.id) > ($1.start, $1.id) }
    }
}

extension HistorySegment {
    /// The latest mark, except that a recording gap after a known ending,
    /// with no work started after it, leaves that ending in place.
    var outcome: HistoryMark? {
        guard let last = marks.last else { return nil }
        guard last.state == .gap, let ending = marks.last(where: \.state.terminal) else { return last }
        let worked = marks.contains { $0.at > ending.at && $0.state != .gap } ||
            requests.values.contains { $0.at > ending.at } ||
            tools.values.contains { ($0.start ?? .min) > ending.at }
        return worked ? last : ending
    }

    /// When the task was last observed: a mark, a request or a tool event.
    var lastSeen: Int {
        max(marks.last?.at ?? start, requests.values.lazy.map(\.at).max() ?? start,
            tools.values.lazy.map { max($0.start ?? start, $0.end ?? start) }.max() ?? start)
    }
}

extension HistoryAnalytics {
    package func dayPage(offset: Int = 0) -> HistoryDayPage {
        let rows = taskRows()
        let start = max(0, min(offset, rows.count))
        return .init(summary: summary(), tasks: Array(rows.dropFirst(start).prefix(60)), count: rows.count, offset: start)
    }

    /// Calls with which a main conversation waits for its subagents.
    static let agentCalls: Set<String> = ["Agent", "Task", "wait_agent"]
    static let commandTools: Set<String> = ["bash", "exec_command", "shell_command", "run_command"]
    /// Whether giving its result back was a subagent's last work. An imported
    /// transcript has no other ending, and over SSH the recorded one can be missed.
    private static func handedBack(_ list: [HistoryWork]) -> Bool {
        let tools = list.flatMap { $0.segment.tools.values }
        guard let end = tools.compactMap({ ClaudeActivityRecord.handbackTools.contains($0.name ?? "") ? $0.end : nil }).max() else { return false }
        return !tools.contains { ($0.start ?? $0.end ?? 0) > end }
            && !list.contains { $0.segment.requests.values.contains { ($0.start ?? $0.at) > end } }
    }

    /// The lanes, requests and tools of one conversation.
    private struct Projection {
        var lanes: [HistoryLane] = []
        var details: [HistoryRequestDetail] = []
        var stats: [String: HistoryToolSummary] = [:]
        var automatic = 0, total = 0, commands = 0
    }

    private func project(_ items: [HistoryWork]) -> Projection {
        var p = Projection()
        for item in items {
            let s = item.segment
            for wait in item.background.compactMap({ $0.overlap(current) }) {
                p.lanes.append(.init(kind: .backgroundWait, id: s.id + "-" + String(wait.lowerBound), start: wait.lowerBound, end: wait.upperBound))
            }
            let tools = s.tools.values.sorted { ($0.start ?? 0, $0.id) < ($1.start ?? 0, $1.id) }
            for tool in tools {
                guard let start = tool.start, start < current.upperBound, (tool.end ?? start) >= current.lowerBound else { continue }
                // A DeepSeek job is the continuation of an existing call.
                // Keep its lane but do not count the same invocation twice.
                if let parent = tool.parent, let owner = s.tools[parent] {
                    if let end = tool.end, end > start, let span = (start..<end).overlap(current) {
                        p.lanes.append(.init(kind: .background, id: tool.id, start: span.lowerBound, end: span.upperBound, tool: owner.name))
                    }
                    continue
                }
                let mode: HistoryToolSummary.Mode = tool.mode == .background ? .background : tool.mode == .foreground ? .foreground : .unknown
                let key = mode.rawValue + "/" + (tool.name ?? "")
                var stat = p.stats[key] ?? HistoryToolSummary(name: tool.name, mode: mode)
                if current.contains(start) {
                    p.total += 1; stat.count += 1
                    if Self.commandTools.contains(tool.name?.lowercased() ?? "") { p.commands += 1 }
                }
                if let end = tool.end, end >= start, let span = (start..<end).overlap(current) {
                    p.lanes.append(.init(kind: mode == .background ? .background : .tool, id: tool.id,
                                         start: span.lowerBound, end: span.upperBound, tool: tool.name))
                    stat.measured += 1; stat.totalMS = (stat.totalMS ?? 0) + span.count
                    stat.longestMS = max(stat.longestMS ?? 0, span.count)
                }
                p.stats[key] = stat
            }
            let requests = s.requests.values.filter { current.contains($0.at) }.sorted { ($0.at, $0.id) < ($1.at, $1.id) }
            let compactions = s.compactions.filter { $0.trigger == .automatic && current.contains($0.at) }
            p.automatic += compactions.count
            var before: [Int: Int] = [:]
            for c in compactions {
                if let i = requests.lastIndex(where: { ($0.start ?? $0.at) <= c.at }) {
                    before[i] = min(c.at, before[i] ?? c.at)
                }
            }
            var nextTool = 0
            for (i, r) in requests.enumerated() {
                let time = r.end ?? r.at
                while nextTool < tools.count && (tools[nextTool].start ?? 0) < time { nextTool += 1 }
                let next = i + 1 < requests.count ? (requests[i+1].start ?? requests[i+1].at) : current.upperBound
                let following = nextTool < tools.count && (tools[nextTool].start ?? 0) <= next ? tools[nextTool].id : nil
                if let start = r.start, let end = r.end, end > start, let span = (start..<end).overlap(current) {
                    let first = r.ttft.flatMap { (0...end - start).contains($0) ? min(span.upperBound, max(span.lowerBound, start + $0)) : nil }
                    p.lanes.append(.init(kind: .model, id: r.id, start: span.lowerBound, end: span.upperBound, firstOutput: first))
                }
                var tokens = HistoryTokenBreakdown()
                tokens.add(r.tokens)
                var fraction: Double?
                if let context = r.context, let capacity = r.capacity, capacity > 0 {
                    fraction = TaskContextLevel(used: context, capacity: capacity, at: r.at.historyDate, codex: s.provider == .codex).map { $0.fraction * 100 }
                }
                p.details.append(.init(id: r.id, segment: s.id, number: 0, at: r.at, model: r.model, speedMode: r.speed,
                    sent: r.start, end: r.end, ttftMS: r.ttft, durationMS: r.duration, rate: r.tokensPerSecond,
                    tokens: tokens, context: r.context, capacity: r.capacity, contextPercent: fraction,
                    compaction: before[i] != nil, afterCompaction: before[i - 1] != nil, compactionAt: before[i],
                    nextTool: following, estimated: r.timing == .observed || r.firstOutput == .observed, partial: r.partial))
            }
        }
        p.details.sort { ($0.at, $0.id) < ($1.at, $1.id) }
        return p
    }

    /// Calls that started since a moment and have not ended. A later request
    /// means a foreground call has returned.
    private func openWork(_ items: [HistoryWork], since: Int) -> [HistoryOpenWork] {
        var open: [HistoryOpenWork] = []
        for item in items where item.segment.last >= since {
            let s = item.segment
            let sent = s.requests.values.map { $0.start ?? $0.at }
            for tool in s.tools.values where tool.end == nil && tool.parent == nil {
                guard let start = tool.start, start >= since, start <= clock else { continue }
                let background = tool.mode == .background
                if !background, sent.contains(where: { $0 > start }) { continue }
                open.append(.init(id: tool.id, tool: tool.name, background: background, start: start))
            }
        }
        return open.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    /// `agent` picks a subagent for the lanes, requests and tools. The summary,
    /// time split and live readings always cover the task and its main conversation.
    /// `live`: the caller knows that the task runs, or waits for the user.
    package func taskPage(_ id: String, agent: String? = nil, requestOffset: Int = 0, live wanted: Bool = false) -> HistoryTaskPage? {
        let items = taskWork(id)
        guard let task = row(items) else { return nil }
        var order: [String] = [], groups: [String: [HistoryWork]] = [:]
        for item in items {
            if groups[item.segment.session] == nil { order.append(item.segment.session) }
            groups[item.segment.session, default: []].append(item)
        }
        let mainItems = groups[id] ?? []
        let projections = groups.mapValues { project($0) }
        func first(_ key: String) -> Int { groups[key]?.map(\.segment.start).min() ?? .max }
        let children = order.filter { $0 != id }.sorted { (first($0), $0) < (first($1), $1) }
        // Siblings whose parent rollout is gone have no main conversation.
        let focus = agent.flatMap { $0 != id && groups[$0] != nil ? $0 : nil } ?? (mainItems.isEmpty ? children.first : nil)
        let main = projections[id] ?? Projection()
        let shown = focus.flatMap { projections[$0] } ?? main
        let focusItems = focus.flatMap { groups[$0] } ?? mainItems

        var lanes = shown.lanes, messages: [HistoryMessage] = []
        // The log and the live reader time the same prompt some milliseconds apart.
        let users = mainItems.filter {
            guard !$0.child, !$0.segment.continuation, current.contains($0.segment.start),
                  let first = $0.segment.marks.first, first.state == .running else { return false }
            return abs(first.at - $0.segment.start) < 1_000
        }
        if focus == nil {
            for (i, user) in users.enumerated() {
                let at = user.segment.start, end = i + 1 < users.count ? users[i + 1].segment.start : task.last
                messages.append(.init(id: user.segment.id, at: at, end: end, label: L10n.date(at.historyDate, date: .omitted, calendar: calendar)))
                lanes.append(.init(kind: .user, id: user.segment.id, start: at, end: at))
            }
        }
        // Time with only subagents at work, or the main conversation waiting on them.
        var active: [HistoryRange] = []
        for key in children {
            for item in groups[key] ?? [] {
                let spans = item.running.compactMap { $0.overlap(current) }
                if !spans.isEmpty { active += spans }
                else if let span = (item.segment.start..<item.segment.last).overlap(current) { active.append(span) }
            }
        }
        let waits = Set(main.lanes.filter { $0.kind == .tool && Self.agentCalls.contains($0.tool ?? "") }.map(\.id))
        let running = HistoryRange.union(items.flatMap(\.running).compactMap { $0.overlap(current) })
        let (split, waited) = Self.split(running, main.lanes, agents: HistoryRange.union(active), waits: waits)

        // Without a main conversation, the live readings are the shown subagent's.
        let timeline = HistoryTimelineSample.series(shown.details), own = mainItems.isEmpty ? shown : main
        let live = (wanted || task.result == .running) && bounds.end > clock
            ? liveReadings(items, main: mainItems.isEmpty ? focusItems : mainItems, task: task, users: users.map(\.segment.start),
                           projection: own, samples: focus == nil || mainItems.isEmpty ? timeline : HistoryTimelineSample.series(own.details)) : nil
        if let live {
            let open = focus == nil ? live.open : openWork(focusItems, since: focusItems.map(\.segment.start).min() ?? task.start)
            for work in open {
                lanes.append(.init(kind: work.background ? .background : .tool, id: work.id, start: work.start,
                                   end: max(work.start + 1, clock), tool: work.tool, open: true))
            }
        }
        lanes.sort { ($0.start, $0.id) < ($1.start, $1.id) }
        let details = shown.details
        let numbers = Dictionary(details.enumerated().map { ($1.id, $0 + 1) }, uniquingKeysWith: min)
        for i in lanes.indices where lanes[i].kind == .model { lanes[i].requestNumber = numbers[lanes[i].id] }
        let offset = max(0, min(requestOffset, details.count))
        var visible = Array(details.dropFirst(offset).prefix(256))
        for i in visible.indices { visible[i].number = offset + i + 1 }
        let summary = shown.stats.values.sorted {
            if $0.totalMS != $1.totalMS { return ($0.totalMS ?? -1) > ($1.totalMS ?? -1) }
            return ($0.name ?? "", $0.mode.rawValue) < ($1.name ?? "", $1.mode.rawValue)
        }

        var agents: [HistoryAgent] = []
        if !children.isEmpty {
            func conversation(_ key: String) -> HistoryAgent? {
                guard let list = groups[key], !list.isEmpty, let p = projections[key] else { return nil }
                let isMain = key == id
                let requests = list.flatMap { $0.segment.requests.values }.filter { current.contains($0.at) }
                var tokens = HistoryTokenBreakdown()
                for r in requests { tokens.add(r.tokens) }
                let start = max(current.lowerBound, list.map(\.segment.start).min() ?? task.start)
                var spans = HistoryRange.union(list.flatMap(\.running).compactMap { $0.overlap(current) })
                let calls = list.flatMap { $0.segment.tools.values.compactMap(\.end) }.filter(current.contains)
                let worked = (requests.map(\.at) + calls + spans.suffix(1).map(\.upperBound)).max()
                let last = max(start, min(current.upperBound, worked ?? list.map(\.segment.last).max() ?? start))
                if isMain { spans = HistoryRange.subtract(spans, waited) }
                else if spans.isEmpty, last > start { spans = [start..<last] }
                let latest = list.max { ($0.segment.last, $0.segment.id) < ($1.segment.last, $1.segment.id) }?.segment
                var ending = isMain ? task.result : latest.map(result) ?? .unconfirmed
                if !isMain, ending == .unconfirmed || ending == .running, Self.handedBack(list) { ending = .completed }
                let newest = requests.max { $0.at < $1.at }, mode = newest?.speed.known ?? .standard
                var agent = HistoryAgent(id: key, main: isMain, model: newest?.model ?? latest?.model, speedMode: mode,
                                         start: start, last: last, spans: HistoryRange.capped(spans),
                                         runningMS: spans.reduce(0) { $0 + $1.count }, requests: requests.count,
                                         tools: p.total, tokens: tokens.total, rate: HistoryRate(requests: requests.filter { $0.speed.known == mode }).median,
                                         result: ending)
                if live != nil, !isMain {
                    agent.latestRate = p.details.last { $0.rate != nil }?.rate
                    agent.running = openWork(list, since: start).last { !$0.background }?.tool
                }
                if !wanted || !isMain && ending == .running { agent.usage = usage(list, in: current) }
                return agent
            }
            agents = ([id] + children).prefix(256).compactMap(conversation)
        }
        return .init(task: task, messages: Array(messages.prefix(256)), userMessages: users.count, lanes: Array(lanes.prefix(4096)),
                     split: split, timeline: timeline,
                     requests: visible, offset: offset, count: details.count,
                     tools: Array(summary.prefix(256)), toolCount: projections.values.reduce(0) { $0 + $1.total },
                     commandCount: projections.values.reduce(0) { $0 + $1.commands }, automatic: own.automatic,
                     peakContextPercent: own.details.compactMap(\.contextPercent).max(),
                     truncated: messages.count > 256 || lanes.count > 4096 || summary.count > 256, live: live,
                     agents: agents, focus: focus)
    }

    private func liveReadings(_ items: [HistoryWork], main: [HistoryWork], task: HistoryTaskRow, users: [Int],
                              projection: Projection, samples: [HistoryTimelineSample]) -> HistoryLiveTask {
        let latest = main.max { ($0.segment.start, $0.segment.id) < ($1.segment.start, $1.segment.id) }?.segment
        let turnStart = users.last ?? latest?.start ?? task.start
        // Subagents have their own list; the open calls are the main conversation's.
        let open = openWork(main, since: turnStart)
        let details = projection.details
        let rate = details.last { $0.rate != nil }?.rate
        var context = details.last { $0.contextPercent != nil }.map { ($0.at, $0.context, $0.capacity, $0.contextPercent) }
        if let s = latest, let at = s.contextAt, at >= (context?.0 ?? 0),
           let level = TaskContextLevel(used: s.context, capacity: s.capacity, at: at.historyDate, codex: s.provider == .codex) {
            context = (at, s.context, s.capacity, level.fraction * 100)
        }
        let state = latest?.marks.last?.state == .waitingForBackground ? HistoryLiveTask.State.background : .working
        let compactions = main.reduce(0) { sum, item in
            sum + item.segment.compactions.filter { $0.trigger == .automatic && $0.at >= turnStart }.count
        }
        let turn = turnStart..<max(turnStart, clock) + 1
        let window = clock - HistoryLiveTask.window
        let recent = samples.filter { $0.end >= window }
        var lanes = projection.lanes.filter { $0.kind != .user && $0.end >= window }
        for work in open {
            lanes.append(.init(kind: work.background ? .background : .tool, id: work.id, start: work.start,
                               end: max(work.start + 1, clock), tool: work.tool, open: true))
        }
        lanes.sort { ($0.start, $0.id) < ($1.start, $1.id) }
        return .init(state: state, turnStart: turnStart, lastEvent: items.map(\.segment.last).max() ?? task.last,
                     turn: usage(items, in: turn), recent: usage(items, in: window..<clock + 1),
                     rate: rate, context: context?.1, capacity: context?.2, contextPercent: context?.3,
                     compactions: compactions, open: Array(open.prefix(16)), at: clock,
                     agentTokens: usage(items.filter { $0.segment.session != task.id }, in: turn).tokens.total,
                     lanes: Array(lanes.suffix(1024)), timeline: recent.count >= 24 ? recent : Array(samples.suffix(24)))
    }

    /// Sweep simultaneous activities once. Foreground generation outranks TTFT,
    /// then a call that waits for subagents, other tool work, a reply without TTFT,
    /// subagents working while the main conversation is idle, then a verified
    /// wait. Background jobs do not consume a second copy of wall time. A reply
    /// without TTFT fills only otherwise unclassified time, so an overlapping
    /// tool keeps its measured duration. Also returns the time counted as subagents'.
    private static func split(_ running: [HistoryRange], _ lanes: [HistoryLane],
                              agents: [HistoryRange], waits: Set<String>) -> (HistoryTimeSplit, [HistoryRange]) {
        // 0 running, 1 generation, 2 first output, 3 tool, 4 background wait,
        // 5 reply without TTFT, 6 call waiting for subagents, 7 subagents at work, 8 any reply.
        var edges: [(Int, Int, Int)] = []
        func add(_ type: Int, _ start: Int, _ end: Int) {
            guard end > start else { return }
            edges += [(start, type, 1), (end, type, -1)]
        }
        for r in running { add(0, r.lowerBound, r.upperBound) }
        for r in agents { add(7, r.lowerBound, r.upperBound) }
        for lane in lanes {
            switch lane.kind {
            case .model:
                add(8, lane.start, lane.end)
                if let first = lane.firstOutput { add(2, lane.start, first); add(1, first, lane.end) }
                else { add(5, lane.start, lane.end) }
            case .tool: add(waits.contains(lane.id) ? 6 : 3, lane.start, lane.end)
            case .backgroundWait: add(4, lane.start, lane.end)
            default: break
            }
        }
        let untimed = lanes.contains { $0.kind == .model && $0.firstOutput == nil }
        var result = HistoryTimeSplit(model: untimed ? 0 : nil), counts = [Int](repeating: 0, count: 9), last = 0
        var waited: [HistoryRange] = []
        for (at, kind, delta) in edges.sorted(by: { $0.0 < $1.0 }) {
            let ms = at - last
            if counts[0] > 0, ms > 0 {
                if counts[1] > 0 { result.generation += ms }
                else if counts[2] > 0 { result.firstOutput += ms }
                else if counts[6] > 0 { result.subagents += ms; waited.append(last..<at) }
                else if counts[3] > 0 { result.tools += ms }
                else if counts[5] > 0 { result.model? += ms }
                else if counts[7] > 0 && counts[8] == 0 { result.subagents += ms; waited.append(last..<at) }
                else if counts[4] > 0 { result.backgroundWait += ms }
                else { result.other += ms }
            }
            counts[kind] += delta; last = at
        }
        return (result, HistoryRange.union(waited))
    }
}

extension Range where Bound == Int {
    /// Sorted, disjoint spans without the parts that sorted, disjoint cuts cover.
    static func subtract(_ spans: [Self], _ cuts: [Self]) -> [Self] {
        var result: [Self] = [], j = 0
        for span in spans {
            var from = span.lowerBound
            while j < cuts.count, cuts[j].upperBound <= from { j += 1 }
            var k = j
            while k < cuts.count, cuts[k].lowerBound < span.upperBound {
                if cuts[k].lowerBound > from { result.append(from..<cuts[k].lowerBound) }
                from = Swift.max(from, cuts[k].upperBound)
                k += 1
            }
            if from < span.upperBound { result.append(from..<span.upperBound) }
        }
        return result
    }

    /// At most `limit` spans for drawing: the shortest gaps close first.
    static func capped(_ spans: [Self], limit: Int = 64) -> [HistorySpan] {
        var list = spans, gap = 1000
        while list.count > limit {
            var merged: [Self] = []
            for span in list {
                if let last = merged.last, span.lowerBound - last.upperBound < gap {
                    merged[merged.count - 1] = last.lowerBound..<span.upperBound
                } else { merged.append(span) }
            }
            list = merged
            gap *= 2
        }
        return list.map { HistorySpan(start: $0.lowerBound, end: $0.upperBound) }
    }
}
