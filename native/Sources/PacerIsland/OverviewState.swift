import PacerCore
import SwiftUI

/// What History adds to Overview: the turns of running tasks, of the runs they
/// gave to Codex, and today's numbers. It reads after a write, and not at all
/// while the window is hidden.
@MainActor
final class OverviewState: ObservableObject {
    /// The tasks on the island.
    struct Following: Equatable {
        /// Every task, and the subagents and Codex runs of running ones.
        var candidates: [HistoryLiveCandidate] = []
        /// The island's ids of the tasks and Codex runs shown with their readings.
        var active: Set<String> = []
        /// The Codex runs of the turn by the island's id, with the time in
        /// which the finished runs of their threads count.
        var runs: [String: Range<Int>] = [:]
        /// The island's ids of subagents it has a name for.
        var named: Set<String> = []

        init() {}
        init(_ activities: [SessionActivity], in tasks: ActivityTaskPresentation) {
            for row in tasks.rows where row.attention != nil || [.running, .waitingForInput].contains(row.phase) {
                active.insert(row.activity.id)
                if let own = HistoryLiveCandidate(row.activity) { candidates.append(own) }
                guard let group = tasks.groups.first(where: { $0.primary.id == row.activity.id }) else { continue }
                func add(_ child: SessionActivity, _ thread: String?) -> Bool {
                    guard let thread else { return false }
                    candidates.append(.init(provider: child.provider, thread: thread, id: child.id, remote: child.sourceHostID != nil))
                    return true
                }
                for child in group.members where child.id != row.activity.id && !child.isCodexDelegation {
                    if add(child, child.threadID), child.subagentDisplay?.title != nil { named.insert(child.id) }
                }
                // A review works in a thread below the run's own, which has the records of both.
                for run in group.delegations {
                    guard let span = group.turnSpan(of: run), add(run, run.codexDelegation?.rootThread ?? run.threadID) else { continue }
                    runs[run.id] = span
                    if ActivityTaskRowPresentation.isRunningDelegation(run) { active.insert(run.id) }
                }
            }
            // Only so many are looked up, so what runs goes first. A run's root
            // here would replace the reviewer chosen above.
            let first = Set(candidates.map(\.id))
            candidates += activities.filter { !$0.isCodexDelegation && !first.contains($0.id) }.compactMap(HistoryLiveCandidate.init)
        }
    }
    struct Live {
        /// History ids to the island's.
        var ids: [String: String] = [:]
        var tasks = HistoryLiveTasks()
        var details: [String: HistoryLiveDetail] = [:]
        /// The tasks read, by History id.
        var read = Wanted()
        /// What a point of each weekly quota was worth in this read.
        var points: [HistoryQuotaMeter: HistoryQuotaPoint] = [:]
    }
    /// What to read, by History id: tasks with a page, and threads given to Codex.
    struct Wanted: Equatable {
        var tasks: Set<String> = [], runs: [String: Range<Int>] = [:]
    }
    struct Day {
        var today: HistoryToday?
        var titles: [String: String] = [:]
        var names = HistoryMachineNames()
    }
    @Published private(set) var live = Live()
    @Published private(set) var day = Day()
    /// History is there to read from.
    @Published private(set) var connected = false
    /// The page is on screen, so it reads and its clocks run.
    @Published private(set) var reads = true
    private var visible = true, covered = false

    static var period: Duration = .seconds(2)
    /// Today's numbers move slowly, so they are read once a minute at most.
    static let dayPeriod: TimeInterval = 60, settling: TimeInterval = 3
    private var actions: HistorySourceActions?
    private var hidden = false
    private var following = Following()
    private var matched: [HistoryLiveCandidate] = []
    private var loop: Task<Void, Never>?
    /// The store's revision at the last read of each part.
    private var liveRevision: UInt64?, dayRevision: UInt64?
    private var dayRead = Date.distantPast
    /// Read today again then, as a task has just started or ended.
    private var dayDue: Date?
    private var asked: [String: (count: Int, at: Date)] = [:]

    /// The clock running times count from.
    func now() -> Date { actions?.now() ?? Date() }

    func connect(_ source: HistorySourceActions?, hidden: Bool) {
        stop()
        actions = source
        self.hidden = hidden
        live = Live(); day = Day()
        connected = source != nil
        matched = []; asked = [:]
        liveRevision = nil; dayRevision = nil; dayDue = nil
        dayRead = .distantPast
        watch()
    }
    func leave() {
        stop()
        actions?.releaseCache?()
        actions = nil
    }
    /// The window went on or off screen.
    func setVisible(_ value: Bool) { visible = value; show() }
    /// A task page opened on top, or closed.
    func setCovered(_ value: Bool) { covered = value; show() }
    private func show() {
        let value = visible && !covered
        guard reads != value else { return }
        reads = value
        if value { watch() } else { stop() }
    }
    func follow(_ value: Following) {
        guard value != following else { return }
        // The task that ended is written a moment later.
        if value.active != following.active { dayDue = now().addingTimeInterval(Self.settling) }
        following = value
        stop()
        watch()
    }

    private func stop() { loop?.cancel(); loop = nil }
    private func watch() {
        guard loop == nil, reads, let actions else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.read(actions)
                guard self != nil, !Task.isCancelled else { return }
                try? await Task.sleep(for: Self.period)
            }
        }
    }

    /// One look at the store. Tests call it without the loop.
    func read(_ actions: HistorySourceActions) async {
        let following = following
        if matched != following.candidates {
            let ids = await actions.liveIDs(following.candidates)
            guard !Task.isCancelled else { return }
            matched = following.candidates
            if ids != live.ids { live.ids = ids }
        }
        let now = actions.now(), calendar = Calendar.current, midnight = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -1, to: midnight) ?? midnight
        // Taken before the reads, so a write meanwhile counts for the next look.
        let revision = await actions.revision(DateInterval(start: start, end: now.addingTimeInterval(1)))
        guard !Task.isCancelled else { return }
        let wanted = Wanted(tasks: Set(live.ids.filter { following.active.contains($0.value) }.keys),
                            runs: live.ids.compactMapValues { following.runs[$0] })
        if revision != liveRevision || wanted != live.read || points != live.points {
            await readTasks(actions, wanted, revision: revision, now: now)
        } else if let next = await named(live, actions, now: now) {
            live = next
        }
        guard !Task.isCancelled else { return }
        await readDay(actions, now: now, midnight: midnight, revision: revision)
        // The first look learns only now what a point of each quota is worth.
        guard !Task.isCancelled, points != live.points, wanted != .init() else { return }
        await readTasks(actions, wanted, revision: revision, now: now)
    }
    private var points: [HistoryQuotaMeter: HistoryQuotaPoint] { day.today?.points ?? [:] }

    private func readTasks(_ actions: HistorySourceActions, _ wanted: Wanted, revision: UInt64, now: Date) async {
        let points = points
        let tasks = try? await Self.detached { try await actions.liveTasks(wanted.tasks, wanted.runs, points) }
        var next = live
        next.read = wanted
        next.points = points
        if let tasks {
            next.tasks = tasks
            next.details = next.details.filter { tasks.pages[$0.key] != nil }
            // Shown with its commands at once, or a row would lose a line and get it back.
            next = await named(next, actions, now: now) ?? next
        }
        guard !Task.isCancelled else { return }
        liveRevision = revision
        live = next
    }

    private func readDay(_ actions: HistorySourceActions, now: Date, midnight: Date, revision: UInt64) async {
        let changed = revision != dayRevision && now.timeIntervalSince(dayRead) >= Self.dayPeriod
        guard changed || dayRead < midnight || dayDue.map({ now >= $0 }) == true else { return }
        let hidden = hidden
        let today = try? await Self.detached { try await actions.today(hidden) }
        guard !Task.isCancelled else { return }
        dayRevision = revision; dayRead = now; dayDue = nil
        guard let today else { return }
        var next = day
        next.today = today
        if !hidden { next.names = await actions.names() }
        guard !Task.isCancelled else { return }
        day = next
        // Titles are looked up also for tasks the island still names, as they may leave there any time.
        // A host can name its tasks later, so they are asked for three times.
        let missing = today.originals.filter { day.titles[$0.session] == nil && (asked[$0.session]?.count ?? 0) < 3 }
        guard !hidden, !missing.isEmpty else { return }
        let found = await actions.lookup(missing, nil)
        guard !Task.isCancelled else { return }
        for record in missing { asked[record.session] = ((asked[record.session]?.count ?? 0) + 1, now) }
        day.titles.merge(found.titles) { _, new in new }
    }

    /// `live` with the commands that run or ran last, and names of subagents the
    /// island has none for; nil when nothing new is known. A question without an
    /// answer is asked three times.
    private func named(_ live: Live, _ actions: HistorySourceActions, now: Date) async -> Live? {
        guard !hidden else { return nil }
        var next = live, news = false
        func open(_ id: String) -> Bool {
            guard let last = asked[id] else { return true }
            return last.count < 3 && now.timeIntervalSince(last.at) >= 10
        }
        if asked.count > 1024 { asked = asked.filter { now.timeIntervalSince($0.value.at) < 600 } }
        for (id, page) in live.tasks.pages {
            guard let records = live.tasks.originals[id], !records.isEmpty else { continue }
            let known = live.details[id] ?? .init(), last = page.live?.lastCommand.map { [$0.id] } ?? []
            let calls = Set((page.live?.open ?? []).filter(\.isCommand).map(\.id) + last).filter { known.commands[$0] == nil && open($0) }
            let agents = Set(page.agents.filter { agent in
                !agent.main && agent.result == .running && known.agents[agent.id] == nil && open(agent.id)
                    && live.ids[agent.id].map(following.named.contains) != true
            }.map(\.id))
            guard !calls.isEmpty || !agents.isEmpty else { continue }
            let found = await actions.running(id, records, calls, agents)
            guard !Task.isCancelled else { return nil }
            for item in calls.union(agents) { asked[item] = ((asked[item]?.count ?? 0) + 1, now) }
            guard !found.commands.isEmpty || !found.agents.isEmpty else { continue }
            // Keep what runs and what ran lately, so a long task doesn't collect every command.
            let recent = Set((page.live?.open ?? []).map(\.id) + (page.live?.lanes ?? []).map(\.id))
            var detail = known
            detail.commands = detail.commands.merging(found.commands) { _, new in new }.filter { recent.contains($0.key) }
            detail.agents.merge(found.agents) { _, new in new }
            next.details[id] = detail
            news = true
        }
        return news ? next : nil
    }

    private static func detached<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let job = Task.detached(priority: .utility) { try await work() }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }
}
