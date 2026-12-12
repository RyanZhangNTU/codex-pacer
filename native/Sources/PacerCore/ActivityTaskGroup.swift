import Foundation

/// One user conversation and its observed descendants, scoped to one host.
/// A Claude task also holds the Codex threads its Codex for Claude runs started.
public struct ActivityTaskGroup: Sendable {
    public let primary: SessionActivity
    public var contextLevel: TaskContextLevel? { primary.contextLevel }
    public let members: [SessionActivity]
    public var runningSubagentCount: Int {
        members.filter { $0.id != primary.id && $0.phase == .running && !$0.isCodexDelegation }.count
    }
    var waitingForSubagents: Bool {
        (primary.phase != .running || primary.currentBackgroundWait != nil) && runningSubagentCount > 0
    }
    /// One thread per Codex for Claude run this task started, oldest first.
    /// A run's sub-threads count with it, not on their own. A review run works
    /// in a sub-thread; that sub-thread is the run.
    public var delegations: [SessionActivity] {
        let linked = members.filter { $0.id != primary.id && $0.codexDelegation != nil }
        let ids = Set(linked.map(\.id))
        // The review sub-thread first, then the run's own thread, then any other sub-thread.
        func rank(_ value: SessionActivity) -> Int {
            if value.isCodexReviewRun { return 0 }
            return value.parentThreadID.map { ids.contains(value.provider.activityID(sessionID: $0, sourceHostID: value.sourceHostID)) } == true ? 2 : 1
        }
        var runs: [ClaudeCodexDelegation.RunReference: SessionActivity] = [:]
        for value in linked.sorted(by: { $0.id < $1.id }) {
            let link = value.codexDelegation!, reference = link.reference
            if case .ssh = reference, value.threadID != link.rootThread,
               !(link.mode == .review && value.isCodexReviewRun) { continue }
            if let kept = runs[reference], rank(kept) <= rank(value) { continue }
            runs[reference] = value
        }
        return runs.values.sorted {
            let left = $0.codexDelegation!.started, right = $1.codexDelegation!.started
            return left == right ? $0.id < $1.id : left < right
        }
    }
    public var isRunning: Bool { members.contains { $0.phase == .running && $0.codexGoalPause == nil } }
    public var isWaiting: Bool { !isRunning && members.contains { $0.phase == .waitingForInput } }
    func canClearUnconfirmed(requests: [PendingAttentionRequest]) -> Bool {
        !isRunning && !isWaiting && !requests.contains { request in members.contains { $0.id == request.activity.id } }
    }
    /// The threads whose speed the task's row adds up: its own and its subagents'.
    /// A Codex for Claude run shows its speed on its own line.
    private var ratedMembers: [SessionActivity] { members.filter { $0.id == primary.id || !$0.isCodexDelegation } }
    /// The members whose speeds add up now: the running ones, a subagent only
    /// while it is writing; once nothing runs, the task's own last speed.
    private func rateSources(at now: Date) -> [(SessionActivity, OutputEstimate)] {
        let active = ratedMembers.filter { $0.phase == .running }
        guard !active.isEmpty else { return primary.displayedOutputEstimate(at: now).map { [(primary, $0)] } ?? [] }
        return active.compactMap { member in
            guard let estimate = member.displayedOutputEstimate(at: now) else { return nil }
            return member.id == primary.id || member.contributesLiveRate(estimate) ? (member, estimate) : nil
        }
    }
    public func displayedRate(at now: Date) -> OutputEstimate? {
        let measured = rateSources(at: now).map(\.1)
        guard !measured.isEmpty else { return nil }
        return OutputEstimate(value: measured.reduce(0) { $0 + $1.value },
            reportedAt: measured.map(\.reportedAt).max()!,
            isFresh: measured.contains(where: \.isFresh))
    }
    /// Partial while any working member has no exact speed of its own yet.
    public func rateIsEstimated(at now: Date) -> Bool {
        let active = ratedMembers.filter { $0.phase == .running }
        return displayedRate(at: now)?.isFresh != true || (active.isEmpty ? [primary] : active).contains { $0.displayedRateIsEstimated(at: now) }
    }
    static func nodes(in activities: [SessionActivity]) -> [String: SessionActivity] {
        let energy = Energy.live?.span(.nodes, nil, .init(rows: activities.count))
        defer { energy?() }
        var input = NodeInput(capacity: activities.count)
        for activity in activities { input.append(activity.canonicalized()) }
        return input.resolve()
    }

    /// Canonical node inputs for a single non-Codex publication. The
    /// previous display is keyed by *raw* ID, even for noncanonical rows.
    /// Keep the simple one-to-one case here and run the ordinary row
    /// transform for collisions, reviews and time-dependent sources.
    struct Contribution: Sendable {
        fileprivate var pairs: [(String, SessionActivity)] = []
        fileprivate var indices: [String: Int] = [:]
        fileprivate var hasEvidence = false

        init?(_ rows: [SessionActivity]) {
            pairs.reserveCapacity(rows.count)
            indices.reserveCapacity(rows.count)
            for row in rows {
                guard row.provider != .codex, !row.isInternalReview, row.codexGoalDeadline == nil,
                      indices.updateValue(pairs.count, forKey: row.id) == nil else { return nil }
                let value = row.canonicalized()
                pairs.append((value.id, value))
                if !value.subagentStates.isEmpty { hasEvidence = true }
            }
        }
    }

    /// Preserve the original insertion sequence and dictionary sizing, including
    /// duplicate IDs. Review rows suppress synthesized children even when the
    /// review arrives after its parent.
    struct NodeInput {
        private var pairs: [(String, SessionActivity)] = []
        private var reviews = Set<String>()
        private var hasEvidence = false

        init(capacity: Int) { pairs.reserveCapacity(capacity) }

        mutating func append(_ canonical: SessionActivity) {
            if canonical.isInternalReview { reviews.insert(canonical.id); return }
            if !canonical.subagentStates.isEmpty { hasEvidence = true }
            pairs.append((canonical.id, canonical))
        }

        mutating func append(_ source: Contribution, previous: [String: SessionActivity], ignoring ignored: Set<String>) -> Bool {
            guard !ignored.contains(where: { source.indices[$0] != nil }) else { return false }
            let offset = pairs.count
            pairs.append(contentsOf: source.pairs)
            if source.hasEvidence { hasEvidence = true }
            for (id, old) in previous {
                guard let index = source.indices[id] else { continue }
                let position = offset + index
                pairs[position].1.mergeDisplayMetadata(from: old)
                if pairs[position].1.isInternalReview {
                    pairs.removeSubrange(offset...)
                    return false
                }
                if !pairs[position].1.subagentStates.isEmpty { hasEvidence = true }
            }
            return true
        }

        func resolve() -> [String: SessionActivity] {
            var nodes = Dictionary(pairs, uniquingKeysWith: { old, new in
                (new.lastObserved ?? .distantPast) >= (old.lastObserved ?? .distantPast) ? new : old
            })
            guard hasEvidence else { return nodes }
            for parent in Array(nodes.values) {
                for (child, evidence) in parent.subagentStates {
                    let id = parent.provider.activityID(sessionID: child, sourceHostID: parent.sourceHostID)
                    guard !reviews.contains(id) else { continue }
                    var value = nodes[id] ?? SessionActivity(id: id, sourceHost: parent.sourceHost, sourceHostID: parent.sourceHostID, phaseAwareRate: true, provider: parent.provider, sessionID: child)
                    value.applySubagentEvidence(evidence)
                    if let link = value.codexDelegation ?? parent.codexDelegation { value.codexDelegation = link }
                    nodes[id] = value
                }
            }
            return nodes
        }
    }

    /// The inbox has already selected one row per ID. With no child reports
    /// to apply, resolving just running members gives the same set of roots
    /// without building and sorting inactive families.
    static func runningRoots(in observed: [SessionActivity]) -> Set<String> {
        var indices: [String: Int] = [:]
        indices.reserveCapacity(observed.count)
        for index in observed.indices {
            let row = observed[index]
            guard !row.isInternalReview, row.subagentStates.isEmpty, row.canonicalID == row.id,
                  indices.updateValue(index, forKey: row.id) == nil else {
                return Set(make(observed).filter(\.isRunning).map { $0.primary.id })
            }
        }
        var roots = Set<String>()
        for row in observed where row.phase == .running && row.codexGoalPause == nil {
            let id = root(row) { id in indices[id].map { observed[$0] } }
            if indices[id] != nil { roots.insert(id) }
        }
        return roots
    }

    public static func make(_ activities: [SessionActivity]) -> [ActivityTaskGroup] {
        let energy = Energy.live?.span(.groups, nil, .init(rows: activities.count))
        defer { energy?() }
        let nodes = nodes(in: activities)
        let grouped = Dictionary(grouping: nodes.values) { root($0) { nodes[$0] } }
        return grouped.keys.sorted().compactMap { id in
            guard let primary = nodes[id], let members = grouped[id] else { return nil }
            return ActivityTaskGroup(primary: primary, members: members.sorted { $0.id < $1.id })
        }
    }

    private static func root(_ activity: SessionActivity, lookup: (String) -> SessionActivity?) -> String {
        var current = activity, seen = Set<String>()
        for _ in 0..<64 {
            guard seen.insert(current.id).inserted else { return seen.min()! }
            // A Codex for Claude thread belongs to the Claude task that started it.
            if let owner = current.codexDelegation?.parentID {
                guard let next = lookup(owner) else { return owner }
                current = next; continue
            }
            guard let parent = current.parentThreadID,
                  let next = lookup(current.provider.activityID(sessionID: parent, sourceHostID: current.sourceHostID)) else { return current.id }
            current = next
        }
        return seen.min()!
    }
}
