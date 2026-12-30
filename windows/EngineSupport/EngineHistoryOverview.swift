import Foundation
import PacerCore

struct EngineHistoryIsland: Sendable {
    let presentation: ActivityTaskPresentation
    let activities: [SessionActivity]
    let links: [ActivityNavigationLink]
}

/// The id the desktop knows a task by. While names are hidden, one on another machine goes by its link.
struct EngineHistoryIdentifier {
    /// The tasks that have something to open.
    let links: [String: String]
    private var remote = Set<String>()

    init(_ island: EngineHistoryIsland?, hidden: Bool) {
        links = Dictionary((island?.links ?? []).map { ($0.activityID, $0.context) }, uniquingKeysWith: { first, _ in first })
        guard hidden, let island else { return }
        let presented = island.presentation.rows.map(\.activity) + island.presentation.groups.flatMap(\.members)
        for activity in island.activities + presented where activity.sourceHostID != nil { remote.insert(activity.id) }
    }

    func callAsFunction(_ id: String) -> String {
        guard remote.contains(id) else { return id }
        return links[id] ?? EngineHistoryListing.digest(Data(id.utf8))
    }
}

struct EngineHistoryOverview: Sendable {
    private struct Following {
        var candidates: [HistoryLiveCandidate] = []
        var active = Set<String>()
        var runs: [String: Range<Int>] = [:]
        var named = Set<String>()

        init(_ island: EngineHistoryIsland?, hidden: Bool) {
            guard let island else { return }
            let tasks = island.presentation
            for row in tasks.rows where row.attention != nil || [.running, .waitingForInput].contains(row.phase) {
                active.insert(row.activity.id)
                if let own = HistoryLiveCandidate(row.activity) { candidates.append(own) }
                guard let group = tasks.groups.first(where: { $0.primary.id == row.activity.id }) else { continue }
                for child in group.members where child.id != row.activity.id && !child.isCodexDelegation {
                    guard let thread = child.threadID else { continue }
                    candidates.append(.init(provider: child.provider, thread: thread, id: child.id, remote: child.sourceHostID != nil))
                    if !hidden, child.subagentDisplay?.title != nil { named.insert(child.id) }
                }
                for run in group.delegations {
                    guard let span = group.turnSpan(of: run), let thread = run.codexDelegation?.rootThread ?? run.threadID else { continue }
                    candidates.append(.init(provider: run.provider, thread: thread, id: run.id, remote: run.sourceHostID != nil))
                    runs[run.id] = span
                    if ActivityTaskRowPresentation.isRunningDelegation(run) { active.insert(run.id) }
                }
            }
            // Adding a run's root again would replace the reviewer chosen above.
            let first = Set(candidates.map(\.id))
            candidates += island.activities.filter { !$0.isCodexDelegation && !first.contains($0.id) }.compactMap(HistoryLiveCandidate.init)
        }
    }

    private struct Wanted: Equatable, Sendable {
        var tasks = Set<String>()
        var runs: [String: Range<Int>] = [:]
    }

    private var matched: [HistoryLiveCandidate] = []
    private var active = Set<String>()
    private var read = Wanted()
    private var lookup: HistoryDetailLookup?
    private var liveRevision, dayRevision: UInt64?
    private var dayRead = Date.distantPast
    private var dayDue: Date?
    private var points: [HistoryQuotaMeter: HistoryQuotaPoint] = [:]
    private var asked: [String: (count: Int, at: Date)] = [:]
    private(set) var ids: [String: String] = [:]
    private(set) var live = HistoryLiveTasks()
    private(set) var details: [String: HistoryLiveDetail] = [:]
    private(set) var today: HistoryToday?
    private(set) var titles: [String: String] = [:]
    private(set) var names = HistoryMachineNames()

    mutating func read(_ history: EngineHistory, island: EngineHistoryIsland?, hidden: Bool, now: Date) async throws {
        let following = Following(island, hidden: hidden)
        if following.active != active {
            active = following.active
            dayDue = now.addingTimeInterval(3)
        }
        if following.candidates != matched || lookup == nil {
            let next = history.lookup()
            ids = await next.liveTaskIDs(following.candidates)
            try Task.checkCancellation()
            lookup = next
            matched = following.candidates
        }
        let recorder = history.recorder
        let calendar = Calendar.current, midnight = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -1, to: midnight) ?? midnight
        let revision = await recorder.revision(in: DateInterval(start: start, end: now.addingTimeInterval(1)))
        try Task.checkCancellation()
        let changed = revision != dayRevision && now.timeIntervalSince(dayRead) >= 60
        if changed || dayRead < midnight || dayDue.map({ now >= $0 }) == true {
            today = try await recorder.today(now: now, hideProjectNames: hidden)
            dayRead = now
            dayDue = nil
            dayRevision = revision
            try Task.checkCancellation()
            if !hidden { names = await HistoryMachineNames(recorder.remoteDisplayNames()) }
        }
        let wanted = Wanted(tasks: Set(ids.filter { active.contains($0.value) }.keys),
                            runs: ids.compactMapValues { following.runs[$0] })
        let prices = today?.points ?? [:]
        if liveRevision != revision || wanted != read || points != prices {
            live = try await recorder.liveTasks(wanted.tasks, runs: wanted.runs, points: prices, now: now)
            try Task.checkCancellation()
            details = details.filter { live.pages[$0.key] != nil }
            liveRevision = revision
            read = wanted
            points = prices
        }
        guard !hidden, let lookup else { return }
        if asked.count > 1024 { asked = asked.filter { now.timeIntervalSince($0.value.at) < 600 } }
        try await nameTasks(lookup, alreadyNamed: following.named, now: now)
        guard let today else { return }
        let missing = today.ended.filter { titles[$0.id] == nil && canAsk($0.id, now: now) }
        let wantedTitles = Set(missing.map(\.id))
        titles = titles.filter { id, _ in today.ended.contains { $0.id == id } }
        guard !missing.isEmpty else { return }
        let remote = try await EngineHistoryProjection.remoteOriginals(missing.filter { !$0.isLocal }, recorder: recorder)
        let originals = today.originals.filter { wantedTitles.contains($0.session) } + remote
        let found = await lookup.titles(for: originals, hideProjectNames: false)
        try Task.checkCancellation()
        for id in wantedTitles { note(id, now: now) }
        titles.merge(found) { _, new in new }
    }

    private func canAsk(_ id: String, now: Date) -> Bool {
        guard let last = asked[id] else { return true }
        return last.count < 3 && now.timeIntervalSince(last.at) >= 10
    }

    private mutating func note(_ id: String, now: Date) {
        asked[id] = ((asked[id]?.count ?? 0) + 1, now)
    }

    private struct NameRequest {
        let records: [HistorySegment]
        let detail: HistoryLiveDetail
        let recent, calls, agents: Set<String>
    }

    @inline(never)
    private mutating func prepareNames(_ id: String, alreadyNamed: Set<String>, now: Date) -> NameRequest? {
        guard let records = live.originals[id], !records.isEmpty, let page = live.pages[id] else { return nil }
        var detail = details[id] ?? .init()
        let open = page.live?.open ?? []
        let recent = Set(open.map(\.id) + (page.live?.lanes ?? []).map(\.id))
        detail.commands = detail.commands.filter { recent.contains($0.key) }
        let last = page.live?.lastCommand.map { [$0.id] } ?? []
        let calls = Set(open.filter(\.isCommand).map(\.id) + last).filter {
            detail.commands[$0] == nil && canAsk($0, now: now)
        }
        let agents = Set(page.agents.filter {
            !$0.main && $0.result == .running && detail.agents[$0.id] == nil && canAsk($0.id, now: now)
                && ids[$0.id].map(alreadyNamed.contains) != true
        }.map(\.id))
        guard !calls.isEmpty || !agents.isEmpty else {
            details[id] = detail
            return nil
        }
        return NameRequest(records: records, detail: detail, recent: recent, calls: calls, agents: agents)
    }

    @inline(never)
    private mutating func storeNames(_ found: HistoryLiveDetail, for id: String, request: NameRequest, now: Date) {
        for item in request.calls.union(request.agents) { note(item, now: now) }
        var detail = request.detail
        detail.commands.merge(found.commands.filter { request.recent.contains($0.key) }) { _, new in new }
        detail.agents.merge(found.agents) { _, new in new }
        details[id] = detail
    }

    // Swift 6.4.2 misplaces stack arguments of async calls on Windows x64 when the caller needs a frame pointer.
    mutating func nameTasks(_ lookup: HistoryDetailLookup, alreadyNamed: Set<String>, now: Date) async throws {
        for id in live.pages.keys {
            try Task.checkCancellation()
            guard let request = prepareNames(id, alreadyNamed: alreadyNamed, now: now) else { continue }
            let found = await lookup.running(id, segments: request.records, calls: request.calls, agents: request.agents, hideProjectNames: false)
            try Task.checkCancellation()
            storeNames(found, for: id, request: request, now: now)
        }
    }
}
