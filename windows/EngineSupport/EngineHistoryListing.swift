import CryptoKit
import Foundation
import PacerCore

struct EngineHistoryListing: Encodable {
    struct Step: Encodable {
        let text: String
        let command: String?
        let others: Int
        let since: Int?

        init(_ step: OverviewTask.Step) {
            text = step.text
            command = step.command
            others = step.others
            since = step.since.map(historyMilliseconds)
        }
    }

    struct Page: Encodable {
        let id: String
        let day, last: Int

        init(_ page: HistoryTaskPage, now: Date) {
            let calendar = Calendar.current
            id = page.task.id
            day = historyMilliseconds(calendar.startOfDay(for: historyDate(page.task.start)))
            // Only the day of the upper bound matters. A ticking clock must not change the tag.
            last = max(page.task.last, historyMilliseconds(calendar.startOfDay(for: now)))
        }

        init(_ page: OverviewEnding.Page) {
            id = page.id
            day = page.day
            last = page.last
        }
    }

    struct Icon: Encodable {
        struct Context: Encodable {
            let usedTokens, capacityTokens: Int
            let fraction: Double
            let measuredAt: Int
        }
        let provider, symbol, tone: String
        let unread: Bool
        var attention, progressState, progressMode, progressText: String?
        var progressFraction: Double?
        var progressStale: Bool?
        var contextLevel: Context?
        var compactingSince: Int?

        init(_ row: ActivityTaskRowPresentation) {
            provider = row.activity.provider.rawValue
            symbol = EngineTaskRow.symbol(row.symbol)
            unread = row.unread
            if row.attention != nil || row.phase == .waitingForInput { tone = "attention" }
            else if row.activity.turnFailed { tone = "danger" }
            else if row.dimmed { tone = "secondary" }
            else if row.phase == .interrupted || row.symbol == .interrupted { tone = "paused" }
            else { tone = row.phase == .running || row.phase == .completed ? "provider" : "secondary" }
            attention = row.attention?.rawValue
            progressState = row.progressRing?.state.rawValue
            progressMode = row.progressRing?.mode.rawValue
            progressFraction = row.progressRing?.fraction
            progressStale = row.progressRing?.stale
            progressText = row.progressRing?.accessibilityText
            contextLevel = row.contextLevel.map {
                Context(usedTokens: $0.usedTokens, capacityTokens: $0.capacityTokens,
                        fraction: $0.fraction, measuredAt: historyMilliseconds($0.measuredAt))
            }
            compactingSince = row.compactingSince.map(historyMilliseconds)
        }

        init(_ item: OverviewEnding) {
            provider = item.provider.rawValue
            symbol = EngineTaskRow.symbol(item.symbol)
            unread = item.unread
            if !item.unread { tone = "secondary" }
            else {
                tone = switch item.symbol {
                case .completed: "provider"
                case .failed: "danger"
                case .interrupted: "paused"
                default: "secondary"
                }
            }
        }
    }

    struct Line: Encodable {
        let id, title: String
        let step: Step?
        let model, effort: String?
        let rate: Double?
        let usage: HistoryUsage?
        let since: Int?
        let needsUser: Bool
        let page: Page?
        let icon: Icon?
    }

    struct Branch: Encodable {
        let kind, name: String
        let lines: [Line]
        let rest: String?
        let restUsage: HistoryUsage?
    }

    struct Card: Encodable {
        let id, provider, title, state: String
        let step: Step
        let lastCommand: String?
        let turnStart: Int?
        let model: String
        let effort: String?
        let places: [EngineHistoryPlace]
        let rate: Double?
        let rateIsFresh: Bool
        let usage: HistoryUsage?
        let cost: String?
        let jobs: [Step]
        let branches: [Branch]
        let page: Page?
        let icon: Icon
        let canOpen: Bool
    }

    struct Ending: Encodable {
        let id: String
        let activity: String?
        let page: Page?
        let provider, title: String
        let places: [EngineHistoryPlace]
        let model: String
        let effort: String?
        let icon: Icon
        let unread: Bool
        let runningMS: Int?
        let usage: HistoryUsage?
        let ended: Int
        let canOpen: Bool
    }

    struct Today: Encodable {
        struct Reading: Encodable {
            let provider: AgentProvider
            let group: String?
            let name: String
            let percent: Double
        }
        let usage: HistoryUsage
        let quota: [Reading]

        init(_ day: HistoryToday) {
            usage = day.usage
            quota = day.quota.sorted { HistoryQuotaMeter.orderedBefore($0.key, $1.key) }.map {
                Reading(provider: $0.key.provider, group: $0.key.group, name: $0.key.name, percent: $0.value)
            }
        }
    }

    let connected: Bool
    let active: Int
    let cards: [Card]
    let endings: [Ending]
    let today: Today?

    init(_ island: EngineHistoryIsland?, overview: EngineHistoryOverview, connected: Bool, hidden: Bool, now: Date) {
        self.connected = connected
        today = overview.today.map(Today.init)
        let rows = island?.presentation.rows ?? []
        let links = Dictionary((island?.links ?? []).map { ($0.activityID, $0.context) }, uniquingKeysWith: { first, _ in first })
        var remote = Set((island?.activities ?? []).filter { $0.sourceHostID != nil }.map(\.id))
        for row in rows where row.activity.sourceHostID != nil { remote.insert(row.activity.id) }
        for group in island?.presentation.groups ?? [] {
            for member in group.members where member.sourceHostID != nil { remote.insert(member.id) }
        }
        func identifier(_ id: String) -> String {
            guard hidden, remote.contains(id) else { return id }
            return links[id] ?? Self.digest(Data(id.utf8))
        }
        func shown<T>(_ values: [String: T]) -> [String: T] {
            var result: [String: T] = [:]
            for id in values.keys.sorted() {
                if let activity = overview.ids[id], result[activity] == nil { result[activity] = values[id] }
            }
            return result
        }
        let pages = shown(overview.live.pages), runs = shown(overview.live.runs), details = shown(overview.details)
        let placeholder = L10n.text("activity.hidden_name")
        var items: [Card] = []
        for row in rows where !OverviewEnding.covers(row) {
            let id = row.activity.id, page = pages[id]
            let group = island?.presentation.groups.first { $0.primary.id == id }
            let members = Dictionary((group?.members ?? [row.activity]).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let icons = Dictionary(row.delegations.map { ($0.activity.id, Icon($0)) }, uniquingKeysWith: { first, _ in first })
            var detail = details[id] ?? .init()
            for run in icons.keys { detail.commands.merge(details[run]?.commands ?? [:]) { first, _ in first } }
            let requested = island?.presentation.requests.first { members[$0.activity.id] != nil }?.detectedAt
            let task = OverviewTask(row, requestedAt: requested, hidesProject: hidden, page: page, detail: hidden ? .init() : detail,
                                    children: !hidden && page?.agents.isEmpty == false ? overview.ids.compactMapValues { members[$0] } : [:],
                                    pages: pages, runs: runs, ended: group?.endedRuns ?? [])
            let branches = task.branches.map { branch in
                let lines = branch.lines.enumerated().map { index, line in
                    let icon = icons[line.id]
                    let link = icon == nil ? nil : pages[line.id].map { Page($0, now: now) }
                    let fallback = branch.kind == .subagents ? L10n.text("history.agentFallback", String(index + 1)) : branch.kind.name
                    return Line(id: identifier(line.id), title: hidden ? fallback : line.title, step: line.step.map(Step.init),
                                model: line.model, effort: line.effort, rate: line.rate, usage: line.usage,
                                since: line.since.map(historyMilliseconds), needsUser: line.needsUser, page: link, icon: icon)
                }
                return Branch(kind: branch.kind == .codex ? "codex" : "subagents", name: branch.kind.name,
                              lines: lines, rest: branch.rest, restUsage: branch.restUsage)
            }
            let state = switch task.state {
            case .running: "running"
            case .waiting: "waiting"
            case .unconfirmed: "unconfirmed"
            }
            items.append(Card(id: identifier(id), provider: task.provider.rawValue, title: hidden ? placeholder : task.title,
                state: state, step: Step(task.step), lastCommand: task.lastCommand, turnStart: task.turnStart.map(historyMilliseconds),
                model: task.model, effort: task.effort, places: hidden ? [] : task.places.map(EngineHistoryPlace.init),
                rate: task.rate, rateIsFresh: task.rateIsFresh, usage: task.usage, cost: task.cost, jobs: task.jobs.map(Step.init),
                branches: branches, page: page.map { Page($0, now: now) }, icon: Icon(row), canOpen: links[id] != nil))
        }
        let running = items.filter { $0.state != "unconfirmed" }
        active = running.count
        cards = running + items.filter { $0.state == "unconfirmed" }
        let records = overview.today?.ended ?? []
        var preferred: [String: String] = [:]
        for id in overview.ids.keys.sorted() {
            if let activity = overview.ids[id], preferred[activity] == nil { preferred[activity] = id }
        }
        for row in records.reversed() {
            if let activity = overview.ids[row.id] { preferred[activity] = row.id }
        }
        let endingIDs = overview.ids.filter { preferred[$0.value] == $0.key }
        endings = OverviewEnding.list(rows, history: records, ids: endingIDs, titles: overview.titles,
                                      names: overview.names, hidesProject: hidden).map { item in
            Ending(id: identifier(item.id), activity: item.activity.map(identifier), page: item.page.map(Page.init),
                   provider: item.provider.rawValue, title: hidden ? placeholder : item.title,
                   places: hidden ? [] : item.places.map(EngineHistoryPlace.init), model: item.model, effort: item.effort,
                   icon: Icon(item), unread: item.unread, runningMS: item.runningMS, usage: item.usage,
                   ended: historyMilliseconds(item.ended), canOpen: item.activity.flatMap { links[$0] } != nil)
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func encoded(now: Date, matching previous: String?) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var bytes = try encoder.encode(self)
        let tag = Self.digest(bytes)
        if tag == previous { return Data(#"{"tag":"\#(tag)","unchanged":true}"#.utf8) }
        bytes.removeLast()
        bytes.append(contentsOf: #","tag":"\#(tag)","now":\#(historyMilliseconds(now))}"#.utf8)
        return bytes
    }
}
