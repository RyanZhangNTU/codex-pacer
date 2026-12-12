import Foundation
@testable import PacerCore

// The complete pre-incremental pipeline (849fa500). Keep its independent
// traversal, visibility passes, observation and family construction intact.
extension ActivityApplicationState {
    @discardableResult mutating func reconcileFull(at now: Date, retention: TimeInterval, visibility: ActivityVisibilityOptions) -> ActivityApplicationUpdate {
        let knownCodex = knownActivities(for: .codex), ignored = ignoredCodexActivityIDs(in: knownCodex)
        // Removing a retained Codex row can also change its descendants' inherited origin.
        let removesKnownCodex = !ignored.isEmpty && inbox.activities.contains { $0.provider == .codex && ignored.contains($0.id) }
        if !ignored.isEmpty { inbox.remove(activityIDs: ignored) }
        let codexSnapshot = codex.snapshot(inbox: inbox)
        var sourceRows = codexSnapshot.activities, sourceRequests = codexSnapshot.requests
        for provider in harnesses.keys.sorted(by: HarnessRegistry.orderedBefore) {
            guard let source = harnesses[provider] else { continue }
            sourceRows.append(contentsOf: source.activities)
            sourceRequests.append(contentsOf: source.requests)
        }
        let previous = Dictionary(activities.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let merged = sourceRows.compactMap { row -> SessionActivity? in
            guard !ignored.contains(row.id), !row.codexGoalExpired(at: now) else { return nil }
            var row = row
            if let old = previous[row.id] { row.mergeDisplayMetadata(from: old) }
            if row.provider == .codex { row.codexDelegation = codexDelegation(for: row) }
            return row
        }
        let nodes = ActivityTaskGroup.nodes(in: merged)
        var rows = Array(nodes.values)
        if sourceRequests.contains(where: { $0.provider == .codex }) || rows.contains(where: { $0.provider == .codex && $0.phase == .waitingForInput }) {
            var delegatedIDs = Set(codexDelegations.keys)
            delegatedIDs.formUnion(rows.filter(\.isCodexDelegation).map(\.id))
            // A ledger link can precede origin metadata. Follow spawn headers and status reports
            // even when a parent is hidden or the child has no rollout yet.
            var count: Int
            repeat {
                count = delegatedIDs.count
                for row in knownCodex {
                    if !row.isCodexDelegation && !delegatedIDs.contains(row.id) {
                        guard let parent = row.parentThreadID,
                              delegatedIDs.contains(AgentProvider.codex.activityID(sessionID: parent, sourceHostID: row.sourceHostID)) else { continue }
                    }
                    delegatedIDs.insert(row.id)
                    for child in row.subagentStates.keys {
                        delegatedIDs.insert(AgentProvider.codex.activityID(sessionID: child, sourceHostID: row.sourceHostID))
                    }
                }
            } while delegatedIDs.count > count
            sourceRequests.removeAll { request in
                let id = request.activity.id
                return delegatedIDs.contains(id) || (nodes[id] == nil && previous[id]?.isCodexDelegation == true)
            }
            for index in rows.indices where delegatedIDs.contains(rows[index].id) { rows[index].suppressDelegatedInputWait() }
        }
        let hiddenRequests = sourceRequests.isEmpty ? [] : hiddenActivityIDs(visibility,
            knownCodex: removesKnownCodex ? knownActivities(for: .codex) : knownCodex, ignoring: ignored)
        let notices = observeAttentionRequests(sourceRequests, hiding: hiddenRequests)
        let observed = inbox.observe(rows, at: now, retention: retention)
        pendingCodexEndings.removeAll()
        for ending in inbox.activities where ending.claudeCloud?.readInClaude == true { inbox.dismiss(ending) }
        let hidden = hiddenActivityIDs(visibility, knownCodex: knownActivities(for: .codex), ignoring: ignored)
        let shown = hidden.isEmpty ? observed : observed.filter { !hidden.contains($0.id) }
        observeFirstOutputs(shown, at: now)
        let activeRoots = Set(ActivityTaskGroup.make(shown).filter(\.isRunning).map { $0.primary.id })
        let retained = Set(inbox.activities.map(\.id))
        let combined = shown.filter {
            guard !$0.isInternalReview else { return false }
            // /compact can run on a task whose ending was read or aged out; it is listed while it compacts.
            if !retained.contains($0.id), $0.compactingSince(at: now) != nil { return true }
            return (activeRoots.contains($0.id) || ![.completed, .interrupted].contains($0.phase)) &&
                (activeRoots.contains($0.id) || [.running, .waitingForInput].contains($0.phase) || now < ($0.unconfirmedDisplayDeadline ?? .distantPast))
        } + inbox.activities.filter { !activeRoots.contains($0.id) && !hidden.contains($0.id) }.map { ending in
            // A retained ending carries the run's current ledger status.
            guard let link = codexDelegation(for: ending) else { return ending }
            var value = ending; value.codexDelegation = link; return value
        }
        replaceActivities(combined, at: now)
        return finishNotices(notices, at: now)
    }
}
