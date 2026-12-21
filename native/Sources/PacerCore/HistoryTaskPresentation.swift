import Foundation

package enum HistoryResult: String, Codable, Sendable, CaseIterable {
    case completed, interrupted, failed, unconfirmed, running, waiting
}
package struct HistoryTaskRow: Codable, Sendable {
    package let day: Int
    package let id: String
    package let provider: AgentProvider
    package let project, host, model: String?
    package let origin: HistoryOrigin
    package let transport: HistoryTransport
    package let start, last: Int
    package let result: HistoryResult
    package let usage: HistoryUsage
    package let rate: HistoryRate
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
    package let read, write, input, output, capacity: Int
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
                 output: r.tokens.output, capacity: r.capacity ?? 0, compactionAt: r.compactionAt,
                 rate: r.rate)
        }
        points.sort { ($0.start, $0.number) < ($1.start, $1.number) }
        // An even window keeps alternating fast and slow requests from
        // flipping the median at every point. Never cross a gap or turn.
        var first = 0
        while first < points.count {
            guard points[first].rate != nil else { first += 1; continue }
            var end = first + 1
            while end < points.count, points[end].rate != nil, points[end].follows(points[end - 1]) { end += 1 }
            let width = min(8, end - first)
            for i in first..<end {
                let lo = min(end - width, max(first, i - width / 2))
                points[i].trend = historyMedian(points[lo..<(lo + width)].compactMap(\.rate))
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
    package var model: Int?
    package var total: Int { generation + firstOutput + (model ?? 0) + tools + backgroundWait + other }
}
/// A tool call or background job that has started and not ended.
package struct HistoryOpenWork: Codable, Sendable, Equatable {
    package let id: String
    package let tool: String?
    package let background: Bool
    package let start: Int
}

/// Readings for a task that is still running: its latest turn, the last
/// quarter hour and what runs now. Only a page read while the task runs has them.
package struct HistoryLiveTask: Codable, Sendable {
    package enum State: String, Codable, Sendable { case working, background }
    package static let window = 15 * 60_000
    package let state: State
    /// The user's latest message, or the start of the latest turn.
    package let turnStart: Int
    /// The newest record of any kind, to tell how long the task has been quiet.
    package let lastEvent: Int
    package let turn: HistoryUsage
    /// Usage in the last `window`, for the current pace.
    package let recent: HistoryUsage
    package let rate: Double?
    package let context: Int?
    package let contextPercent: Double?
    package let compactions: Int
    package let open: [HistoryOpenWork]
    /// When the page was read; the live chart ends here until the next read.
    package let at: Int
}

package struct HistoryTaskPage: Codable, Sendable {
    package let task: HistoryTaskRow
    package let messages: [HistoryMessage]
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
    private func row(_ items: [HistoryWork]) -> HistoryTaskRow? {
        guard let first = items.first, let latest = items.last(where: { !$0.child }) ?? items.last else { return nil }
        let segment = latest.segment
        let requests = items.flatMap { $0.segment.requests.values }.filter { current.contains($0.at) }
        // The task's latest known state, also for the part of a day it ran
        // before midnight.
        let result: HistoryResult
        switch segment.outcome?.state {
        case .completed: result = .completed
        case .failed: result = .failed
        case .interrupted: result = .interrupted
        case .waitingForUser, .paused: result = .waiting
        case .running, .waitingForBackground:
            // Recording broke after the task was last seen, or a past range
            // has no later sighting: the ending was not observed.
            let seen = segment.lastSeen
            let lost = segment.host == nil && breaks[segment.provider]?.contains { $0 > seen && $0 <= clock } == true
            result = lost || bounds.end <= clock && seen < bounds.end ? .unconfirmed : .running
        default: result = .unconfirmed
        }
        let last = items.map(\.segment.last).max() ?? segment.last
        let origin = items.last(where: { !$0.child })?.segment.origin ??
            (items.contains { $0.segment.origin == .delegated } ? .delegated : .direct)
        return .init(day: calendar.startOfDay(for: max(current.lowerBound, first.segment.start).historyDate).historyMS,
                     id: first.root, provider: segment.provider, project: query.hideProjectNames ? nil : first.project,
                     host: first.segment.host, model: requests.max(by: { $0.at < $1.at })?.model ?? segment.model,
                     origin: origin, transport: segment.transport,
                     start: max(current.lowerBound, first.segment.start), last: min(current.upperBound, last),
                     result: result, usage: usage(items, in: current), rate: HistoryRate(requests: requests))
    }

    func taskRows() -> [HistoryTaskRow] {
        let tasks = Dictionary(grouping: work.filter { !$0.accounting && $0.intersects(current) }, by: \.root)
        return tasks.values.compactMap(row).sorted { ($0.start, $0.id) > ($1.start, $1.id) }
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

    package func taskPage(_ id: String, requestOffset: Int = 0) -> HistoryTaskPage? {
        let items = taskWork(id)
        guard let task = row(items) else { return nil }
        var lanes: [HistoryLane] = [], messages: [HistoryMessage] = []
        var details: [HistoryRequestDetail] = [], automatic = 0, total = 0, commands = 0
        var stats: [String: HistoryToolSummary] = [:]
        var unsplit = Set<String>()
        let users = items.filter {
            !$0.child && !$0.segment.continuation && current.contains($0.segment.start) &&
                $0.segment.marks.first?.state == .running && $0.segment.marks.first?.at == $0.segment.start
        }
        for (i, user) in users.enumerated() {
            let at = user.segment.start, end = i + 1 < users.count ? users[i + 1].segment.start : task.last
            messages.append(.init(id: user.segment.id, at: at, end: end, label: L10n.date(at.historyDate, date: .omitted, calendar: calendar)))
            lanes.append(.init(kind: .user, id: user.segment.id, start: at, end: at))
        }
        let running = HistoryRange.union(items.flatMap(\.running).compactMap { $0.overlap(current) })
        for item in items {
            let s = item.segment
            for wait in item.background.compactMap({ $0.overlap(current) }) {
                lanes.append(.init(kind: .backgroundWait, id: s.id + "-" + String(wait.lowerBound), start: wait.lowerBound, end: wait.upperBound))
            }
            let tools = s.tools.values.sorted { ($0.start ?? 0, $0.id) < ($1.start ?? 0, $1.id) }
            for tool in tools {
                guard let start = tool.start, start < current.upperBound, (tool.end ?? start) >= current.lowerBound else { continue }
                // A DeepSeek job is the continuation of an existing call.
                // Keep its lane but do not count the same invocation twice.
                if let parent = tool.parent, let owner = s.tools[parent] {
                    if let end = tool.end, end > start, let span = (start..<end).overlap(current) {
                        lanes.append(.init(kind: .background, id: tool.id, start: span.lowerBound, end: span.upperBound, tool: owner.name))
                    }
                    continue
                }
                let mode: HistoryToolSummary.Mode = tool.mode == .background ? .background : tool.mode == .foreground ? .foreground : .unknown
                let key = mode.rawValue + "/" + (tool.name ?? "")
                var stat = stats[key] ?? HistoryToolSummary(name: tool.name, mode: mode)
                if current.contains(start) {
                    total += 1; stat.count += 1
                    if ["bash", "exec_command", "shell_command"].contains(tool.name?.lowercased() ?? "") { commands += 1 }
                }
                if let end = tool.end, end >= start, let span = (start..<end).overlap(current) {
                    lanes.append(.init(kind: mode == .background ? .background : .tool, id: tool.id,
                                       start: span.lowerBound, end: span.upperBound, tool: tool.name))
                    stat.measured += 1; stat.totalMS = (stat.totalMS ?? 0) + span.count
                    stat.longestMS = max(stat.longestMS ?? 0, span.count)
                }
                stats[key] = stat
            }
            let requests = s.requests.values.filter { current.contains($0.at) }.sorted { ($0.at, $0.id) < ($1.at, $1.id) }
            let compactions = s.compactions.filter { $0.trigger == .automatic && current.contains($0.at) }
            automatic += compactions.count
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
                    if r.imported && first == nil { unsplit.insert(r.id) }
                    lanes.append(.init(kind: .model, id: r.id, start: span.lowerBound, end: span.upperBound, firstOutput: first))
                }
                var tokens = HistoryTokenBreakdown()
                tokens.add(r.tokens)
                var fraction: Double?
                if let context = r.context, let capacity = r.capacity, capacity > 0 {
                    fraction = TaskContextLevel(used: context, capacity: capacity, at: r.at.historyDate, codex: s.provider == .codex).map { $0.fraction * 100 }
                }
                details.append(.init(id: r.id, segment: s.id, number: 0, at: r.at, model: r.model,
                    sent: r.start, end: r.end, ttftMS: r.ttft, durationMS: r.duration, rate: r.tokensPerSecond,
                    tokens: tokens, context: r.context, capacity: r.capacity, contextPercent: fraction,
                    compaction: before[i] != nil, afterCompaction: before[i - 1] != nil, compactionAt: before[i],
                    nextTool: following, estimated: r.timing == .observed || r.firstOutput == .observed, partial: r.partial))
            }
        }
        details.sort { ($0.at, $0.id) < ($1.at, $1.id) }
        let live = task.result == .running && bounds.end > clock
            ? liveReadings(items, task: task, users: users.map(\.segment.start), details: details) : nil
        for work in live?.open ?? [] {
            lanes.append(.init(kind: work.background ? .background : .tool, id: work.id, start: work.start,
                               end: max(work.start + 1, clock), tool: work.tool, open: true))
        }
        lanes.sort { ($0.start, $0.id) < ($1.start, $1.id) }
        let numbers = Dictionary(details.enumerated().map { ($1.id, $0 + 1) }, uniquingKeysWith: min)
        for i in lanes.indices where lanes[i].kind == .model { lanes[i].requestNumber = numbers[lanes[i].id] }
        let offset = max(0, min(requestOffset, details.count))
        var visible = Array(details.dropFirst(offset).prefix(256))
        for i in visible.indices { visible[i].number = offset + i + 1 }
        let summary = stats.values.sorted {
            if $0.totalMS != $1.totalMS { return ($0.totalMS ?? -1) > ($1.totalMS ?? -1) }
            return ($0.name ?? "", $0.mode.rawValue) < ($1.name ?? "", $1.mode.rawValue)
        }
        return .init(task: task, messages: Array(messages.prefix(256)), lanes: Array(lanes.prefix(4096)),
                     split: Self.split(running, lanes, unsplit: unsplit),
                     timeline: HistoryTimelineSample.series(details),
                     requests: visible, offset: offset, count: details.count,
                     tools: Array(summary.prefix(256)), toolCount: total, commandCount: commands, automatic: automatic,
                     peakContextPercent: details.compactMap(\.contextPercent).max(),
                     truncated: messages.count > 256 || lanes.count > 4096 || summary.count > 256, live: live)
    }

    private func liveReadings(_ items: [HistoryWork], task: HistoryTaskRow, users: [Int],
                              details: [HistoryRequestDetail]) -> HistoryLiveTask {
        let roots = items.filter { !$0.child }
        let latest = roots.max { ($0.segment.start, $0.segment.id) < ($1.segment.start, $1.segment.id) }?.segment
        let turnStart = users.last ?? latest?.start ?? task.start
        var open: [HistoryOpenWork] = []
        for item in items where item.segment.last >= turnStart {
            let s = item.segment
            let sent = s.requests.values.map { $0.start ?? $0.at }
            for tool in s.tools.values where tool.end == nil && tool.parent == nil {
                guard let start = tool.start, start >= turnStart, start <= clock else { continue }
                let background = tool.mode == .background
                // A later request means a foreground call has returned.
                if !background, sent.contains(where: { $0 > start }) { continue }
                open.append(.init(id: tool.id, tool: tool.name, background: background, start: start))
            }
        }
        open.sort { ($0.start, $0.id) < ($1.start, $1.id) }
        let rate = details.last { $0.rate != nil }?.rate
        var context = details.last { $0.contextPercent != nil }.map { ($0.at, $0.context, $0.contextPercent) }
        if let s = latest, let at = s.contextAt, at >= (context?.0 ?? 0),
           let level = TaskContextLevel(used: s.context, capacity: s.capacity, at: at.historyDate, codex: s.provider == .codex) {
            context = (at, s.context, level.fraction * 100)
        }
        let state = latest?.marks.last?.state == .waitingForBackground ? HistoryLiveTask.State.background : .working
        let compactions = items.reduce(0) { sum, item in
            sum + item.segment.compactions.filter { $0.trigger == .automatic && $0.at >= turnStart }.count
        }
        return .init(state: state, turnStart: turnStart, lastEvent: items.map(\.segment.last).max() ?? task.last,
                     turn: usage(items, in: turnStart..<max(turnStart, clock) + 1),
                     recent: usage(items, in: (clock - HistoryLiveTask.window)..<clock + 1),
                     rate: rate, context: context?.1, contextPercent: context?.2,
                     compactions: compactions, open: Array(open.prefix(16)), at: clock)
    }

    /// Sweep simultaneous activities once. Foreground generation outranks TTFT,
    /// then tool work, then a verified wait. Background jobs do not consume a
    /// second copy of wall time. Imported envelopes fill only otherwise
    /// unclassified time, so an overlapping tool keeps its measured duration.
    private static func split(_ running: [HistoryRange], _ lanes: [HistoryLane], unsplit: Set<String>) -> HistoryTimeSplit {
        var edges: [(Int, Int, Int)] = []
        func add(_ type: Int, _ start: Int, _ end: Int) {
            guard end > start else { return }
            edges += [(start, type, 1), (end, type, -1)]
        }
        for r in running { add(0, r.lowerBound, r.upperBound) }
        for lane in lanes {
            switch lane.kind {
            case .model:
                if let first = lane.firstOutput { add(2, lane.start, first); add(1, first, lane.end) }
                else if unsplit.contains(lane.id) { add(5, lane.start, lane.end) }
            case .tool: add(3, lane.start, lane.end)
            case .backgroundWait: add(4, lane.start, lane.end)
            default: break
            }
        }
        var result = HistoryTimeSplit(model: unsplit.isEmpty ? nil : 0), counts = [Int](repeating: 0, count: 6), last = 0
        for (at, kind, delta) in edges.sorted(by: { $0.0 < $1.0 }) {
            let ms = at - last
            if counts[0] > 0 {
                if counts[1] > 0 { result.generation += ms }
                else if counts[2] > 0 { result.firstOutput += ms }
                else if counts[3] > 0 { result.tools += ms }
                else if counts[4] > 0 { result.backgroundWait += ms }
                else if counts[5] > 0 { result.model? += ms }
                else { result.other += ms }
            }
            counts[kind] += delta; last = at
        }
        return result
    }
}
