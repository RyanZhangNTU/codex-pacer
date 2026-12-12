import Foundation

/// Keeps ended turns independently of the source reader's discovery slots.
public struct CompletionInbox: Sendable {
    fileprivate struct Identity: Equatable, Sendable {
        let provider: AgentProvider
        let sourceHostID: String?
        let turnID: String?
        let phase: ActivityPhase
        let failed: Bool
        let changedAt: Date?
        let startedAt: Date?
        init(_ activity: SessionActivity) {
            provider = activity.provider
            sourceHostID = activity.sourceHostID
            turnID = activity.turnID; phase = activity.phase; changedAt = activity.phaseChangedAt
            failed = activity.turnFailed
            startedAt = activity.turnStartedAt
        }
    }
    private struct Entry: Sendable {
        var activity: SessionActivity
        var unread: Bool
        var nameUpdate: SessionNameUpdate?
    }
    /// Captures an ending and its bound reader scope across asynchronous navigation.
    public struct AcknowledgmentToken: Equatable, Sendable {
        fileprivate let activityID: String
        fileprivate let identity: Identity
        fileprivate let namespace: String?
    }
    /// The selected reader scope, including opens that do not originate from an ending.
    public struct SourceToken: Equatable, Sendable {
        fileprivate let provider: AgentProvider
        fileprivate let sourceHostID: String?
        fileprivate let namespace: String?
    }
    private var entries: [String: Entry] = [:]
    // Identity also distinguishes independently mutated copies of an inbox.
    // Replacing one entry only changes its provider. A structural change can
    // reorder even unrelated entries (including aliases of one canonical ID).
    final class RetainedRevision: Sendable {}
    private var revision = RetainedRevision()
    private var replacements: [AgentProvider: RetainedRevision] = [:]

    func retainedRevision(for provider: AgentProvider) -> RetainedRevision {
        replacements[provider] ?? revision
    }
    private mutating func invalidateRetainedRows() {
        revision = RetainedRevision()
        replacements.removeAll(keepingCapacity: true)
    }
    private mutating func store(_ entry: Entry, for id: String) {
        let provider = entry.activity.provider
        if entries[id]?.activity.provider == provider { replacements[provider] = RetainedRevision() }
        else { invalidateRetainedRows() }
        entries[id] = entry
    }
    private mutating func removeEntry(_ id: String) {
        if entries.removeValue(forKey: id) != nil { invalidateRetainedRows() }
    }
    var energyRetainedCount: Int { entries.count }
    private var dismissed: [String: Identity] = [:]
    /// Unconfirmed tasks the user cleared. Each stays hidden while it keeps the
    /// same unconfirmed state, and shows again once it starts or ends a turn.
    private var clearedUnconfirmed: [String: (identity: Identity, expires: Date)] = [:]
    private var previous: [String: SessionActivity] = [:]
    private let dismissalStore: CompletionDismissalStore?
    private var persistedDigests: [String]
    private var persistedDigestSet: Set<String>
    private var persistedCloudEndings: [CompletionDismissalStore.CloudEnding]
    private var sourceNamespaces: [AgentProvider: [String: String]] = [:]
    /// Retained endings are observed again on every pass; hash each identity once.
    private var digestCache: [[String]: String] = [:]
    public init(dismissalStore: CompletionDismissalStore? = nil) {
        self.dismissalStore = dismissalStore
        let saved = dismissalStore?.load()
        persistedDigests = saved?.digests ?? []
        persistedDigestSet = Set(persistedDigests)
        persistedCloudEndings = saved?.cloudEndings ?? []
    }

    /// Rebinding only changes lookup scope; it never deletes another profile's acknowledgments.
    public mutating func bindSourceHomes(provider: AgentProvider, localHome: URL, remoteHomes: [String: String] = [:],
                                         durableAccountScope: String? = nil, localAccountScope: String? = nil) {
        let local = localHome.standardizedFileURL.resolvingSymlinksInPath().path
        let localHash = CompletionDismissalStore.digest(["source-home-v1", provider.rawValue, local] + (localAccountScope.map { [$0] } ?? []))
        var namespaces = ["local": localHash]
        for (host, remoteHome) in remoteHomes where !host.isEmpty && !remoteHome.isEmpty {
            namespaces[host] = CompletionDismissalStore.digest(["source-home-v1", provider.rawValue, localHash, host, remoteHome])
        }
        if provider == .codex {
            if let durableAccountScope {
                namespaces[DurableActivityCatalog.hostID] = CompletionDismissalStore.digest(
                    ["source-home-v1", provider.rawValue, localHash, DurableActivityCatalog.hostID, durableAccountScope])
            }
        }
        if let old = sourceNamespaces[provider], old != namespaces {
            let changed = Set(old.keys).union(namespaces.keys).filter { old[$0] != namespaces[$0] }
            invalidateRetainedRows()
            entries = entries.filter { $0.value.activity.provider != provider || !changed.contains($0.value.activity.sourceHostID ?? "local") }
            dismissed = dismissed.filter { $0.value.provider != provider || !changed.contains($0.value.sourceHostID ?? "local") }
            clearedUnconfirmed = clearedUnconfirmed.filter { $0.value.identity.provider != provider || !changed.contains($0.value.identity.sourceHostID ?? "local") }
            previous = previous.filter { $0.value.provider != provider || !changed.contains($0.value.sourceHostID ?? "local") }
        }
        sourceNamespaces[provider] = namespaces
    }

    private mutating func cachedDigest(_ fields: [String]) -> String {
        if let value = digestCache[fields] { return value }
        if digestCache.count >= 2048 { digestCache.removeAll(keepingCapacity: true) }
        let value = CompletionDismissalStore.digest(fields)
        digestCache[fields] = value
        return value
    }

    private mutating func persistentDigest(_ activity: SessionActivity) -> String? {
        persistentDigestFields(activity).map { cachedDigest($0) }
    }
    private func persistentDigestFields(_ activity: SessionActivity) -> [String]? {
        guard dismissalStore != nil,
              let namespace = sourceNamespaces[activity.provider]?[activity.sourceHostID ?? "local"] else { return nil }
        var fields = ["completion-v1", activity.provider.rawValue, namespace, activity.sourceHostID ?? "local",
                      activity.canonicalID, activity.phase.rawValue, activity.turnFailed ? "failed" : "ok"]
        if let turn = activity.turnID {
            // Runtime and historical logs can timestamp the same explicit turn differently.
            let settled: String?
            if activity.claudeCloud?.role == .thread, let mark = activity.claudeCloud?.completionMark,
               turn.split(separator: "-").count == 2 {
                let value = mark.timeIntervalSince1970 * 1000
                guard value.isFinite, value >= Double(Int64.min), value < Double(Int64.max) else { return nil }
                settled = "cloud-" + String(Int64(value))
            } else { settled = nil }
            fields += ["identified", settled ?? turn]
        } else {
            func milliseconds(_ date: Date?) -> String? {
                guard let date else { return "absent" }
                let value = date.timeIntervalSince1970 * 1000
                guard value.isFinite, value >= Double(Int64.min), value < Double(Int64.max) else { return nil }
                return String(Int64(value.rounded()))
            }
            guard let started = milliseconds(activity.turnStartedAt), let ended = milliseconds(activity.phaseChangedAt) else { return nil }
            fields += ["legacy", started, ended]
        }
        return fields
    }

    private mutating func persistDismissal(_ activity: SessionActivity) {
        guard let dismissalStore, let digest = persistentDigest(activity) else { return }
        var changed = false
        if !persistedDigestSet.contains(digest) {
            persistedDigests = CompletionDismissalStore.bounded(persistedDigests + [digest])
            persistedDigestSet = Set(persistedDigests); changed = true
        }
        if let source = cloudSourceDigest(activity) {
            let desired: CompletionDismissalStore.CloudEnding?
            if activity.claudeCloud?.status == .idle, let mark = activity.claudeCloud?.completionMark {
                desired = .init(source: source, mark: mark)
            } else { desired = nil }
            if persistedCloudEndings.first(where: { $0.source == source }) != desired {
                persistedCloudEndings.removeAll { $0.source == source }
                if let desired { persistedCloudEndings.append(desired) }
                persistedCloudEndings = CompletionDismissalStore.boundedCloudEndings(persistedCloudEndings)
                changed = true
            }
        }
        guard changed else { return }
        // A failed save still preserves the current process's normal in-memory acknowledgment.
        dismissalStore.saveDigests(persistedDigests, cloudEndings: persistedCloudEndings)
    }

    private mutating func cloudSourceDigest(_ activity: SessionActivity) -> String? {
        guard activity.claudeCloud?.role == .thread,
              let namespace = sourceNamespaces[activity.provider]?[activity.sourceHostID ?? "local"] else { return nil }
        return cachedDigest(["cloud-ending-v1", namespace, activity.canonicalID])
    }

    private mutating func isAcknowledgedCloudSettlement(_ activity: SessionActivity) -> Bool {
        guard activity.claudeCloud?.status == .resolved, let mark = activity.claudeCloud?.completionMark,
              let source = cloudSourceDigest(activity), let old = persistedCloudEndings.first(where: { $0.source == source }) else { return false }
        let elapsed = mark.timeIntervalSince(old.mark)
        return elapsed >= 0 && elapsed < ClaudeCloudProjectState.settlingTime
    }

    private mutating func forgetCloudSettlement(_ activity: SessionActivity) {
        guard let source = cloudSourceDigest(activity), persistedCloudEndings.contains(where: { $0.source == source }) else { return }
        persistedCloudEndings.removeAll { $0.source == source }
        dismissalStore?.saveDigests(persistedDigests, cloudEndings: persistedCloudEndings)
    }

    /// Re-enabling cloud monitoring replays a baseline. The same retained
    /// ending keeps its original unread state, duration, metrics and expiry.
    private func retainingCloudEnding(_ activity: SessionActivity) -> SessionActivity {
        guard activity.isHistoricalCompletion, let cloud = activity.claudeCloud, cloud.role == .thread,
              let old = entries[activity.id]?.activity, let previousCloud = old.claudeCloud,
              old.phase == activity.phase, old.turnFailed == activity.turnFailed else { return activity }
        let sameTurn = old.turnID != nil && old.turnID == activity.turnID
        let sameMark = previousCloud.completionMark != nil && previousCloud.completionMark == cloud.completionMark
        let settlement: Bool
        if previousCloud.status == .idle, cloud.status == .resolved,
           let previous = previousCloud.completionMark, let current = cloud.completionMark {
            let elapsed = current.timeIntervalSince(previous)
            settlement = elapsed >= 0 && elapsed < ClaudeCloudProjectState.settlingTime
        } else { settlement = false }
        guard sameTurn || sameMark || settlement else { return activity }
        var retained = old
        retained.setClaudeCloud(cloud)
        retained.mergeDisplayMetadata(from: activity)
        return retained
    }

    /// Disabling one module must not dismiss the other module's unread endings.
    public mutating func remove(provider: AgentProvider) {
        invalidateRetainedRows()
        entries = entries.filter { $0.value.activity.provider != provider }
        dismissed = dismissed.filter { $0.value.provider != provider }
        clearedUnconfirmed = clearedUnconfirmed.filter { $0.value.identity.provider != provider }
        previous = previous.filter { $0.value.provider != provider }
    }

    /// Remove a verified source mirror without acknowledging any real ending.
    public mutating func remove(activityIDs: Set<String>) {
        for id in activityIDs {
            removeEntry(id)
            dismissed.removeValue(forKey: id)
            clearedUnconfirmed.removeValue(forKey: id)
            previous.removeValue(forKey: id)
        }
    }

    /// A task whose state Pacer lost (a crashed writer, an unavailable source)
    /// can be cleared like an ending, by opening it or with Mark All Read.
    public func isClearableUnconfirmed(_ activity: SessionActivity) -> Bool {
        activity.phase == .unknown && activity.lastObserved != nil && !activity.isInternalReview &&
            clearedUnconfirmed[activity.id]?.identity != Identity(activity)
    }

    public var activities: [SessionActivity] {
        entries.values.map(\.activity)
    }
    /// Every retained ending, newest first. One first seen without live evidence
    /// (replayed after a relaunch or a reconnect) is listed but was never unread.
    public var endings: [SessionActivity] { Self.newestFirst(entries.values.map(\.activity)) }
    public var unreadActivities: [SessionActivity] { Self.newestFirst(entries.values.filter(\.unread).map(\.activity)) }
    private static func newestFirst(_ values: [SessionActivity]) -> [SessionActivity] {
        values.sorted {
            let left = $0.phaseChangedAt ?? .distantPast, right = $1.phaseChangedAt ?? .distantPast
            return left == right ? $0.id < $1.id : left > right
        }
    }
    public func isUnread(_ activity: SessionActivity) -> Bool {
        entries[activity.id].map { $0.unread && Identity($0.activity) == Identity(activity) } == true
    }
    public func acknowledgment(for activity: SessionActivity) -> AcknowledgmentToken? {
        let namespace = sourceNamespaces[activity.provider]?[activity.sourceHostID ?? "local"]
        if let entry = entries[activity.id] {
            guard Identity(entry.activity) == Identity(activity) else { return nil }
            return AcknowledgmentToken(activityID: activity.id, identity: Identity(entry.activity), namespace: namespace)
        }
        guard isClearableUnconfirmed(activity) else { return nil }
        return AcknowledgmentToken(activityID: activity.id, identity: Identity(activity), namespace: namespace)
    }
    public func sourceToken(for activity: SessionActivity) -> SourceToken {
        SourceToken(provider: activity.provider, sourceHostID: activity.sourceHostID,
            namespace: sourceNamespaces[activity.provider]?[activity.sourceHostID ?? "local"])
    }
    public func isCurrentSource(_ token: SourceToken) -> Bool {
        sourceNamespaces[token.provider]?[token.sourceHostID ?? "local"] == token.namespace
    }
    @discardableResult
    public mutating func dismiss(_ activity: SessionActivity) -> Bool {
        guard let token = acknowledgment(for: activity) else { return false }
        return dismiss(activity, acknowledging: token)
    }
    @discardableResult
    public mutating func dismiss(_ activity: SessionActivity, acknowledging token: AcknowledgmentToken) -> Bool {
        guard acknowledgment(for: activity) == token else { return false }
        guard let entry = entries[activity.id] else {
            guard let expires = activity.unconfirmedDisplayDeadline else { return false }
            clearedUnconfirmed[activity.id] = (Identity(activity), expires)
            return true
        }
        persistDismissal(entry.activity)
        dismissed[activity.id] = Identity(activity)
        removeEntry(activity.id)
        return true
    }
    public mutating func updateNames(_ updates: [SessionNameUpdate]) {
        for update in updates {
            guard var entry = entries[update.id] else { continue }
            update.apply(to: &entry.activity)
            entry.nameUpdate = update
            store(entry, for: update.id)
        }
    }
    public mutating func updatePerformance(_ updates: [SessionPerformanceUpdate]) {
        for update in updates {
            guard var entry = entries[update.id] else { continue }
            update.apply(to: &entry.activity)
            store(entry, for: update.id)
        }
    }
    /// True only for a complete, unique set of independent rows whose
    /// observation would preserve the baseline, cards and dismissal state.
    mutating func repeatsObservation(_ rows: [SessionActivity], at now: Date, retention: TimeInterval) -> Bool {
        guard rows.count == previous.count, clearedUnconfirmed.isEmpty else { return false }
        if retention > 0, entries.values.contains(where: {
            now.timeIntervalSince($0.activity.phaseChangedAt ?? .distantPast) >= retention
        }) { return false }
        for row in rows {
            guard previous[row.id] == row, dismissed[row.id] == nil, row.claudeCloud == nil else { return false }
            if row.phase == .running || row.phase == .waitingForInput {
                guard entries[row.id] == nil else { return false }
                continue
            }
            guard row.phase == .completed || row.phase == .interrupted,
                  let entry = entries[row.id], entry.activity == row, entry.nameUpdate == nil,
                  let end = row.phaseChangedAt, now.timeIntervalSince(end) >= -0.001,
                  persistentDigest(row).map(persistedDigestSet.contains) != true else { return false }
            // A self-merge can still correct duplicate response IDs or fill
            // missing measurement metadata. Let observe perform any such write.
            var replay = row
            replay.mergePerformance(from: entry.activity)
            guard replay == row else { return false }
        }
        return true
    }

    @discardableResult
    public mutating func observe(_ activities: [SessionActivity], at now: Date, retention: TimeInterval) -> [SessionActivity] {
        let energy = Energy.live?.span(.inbox, nil, .init(rows: activities.count, retained: entries.count))
        defer { energy?() }
        // A released stream may be followed by an older log baseline. Only a
        // newer state/new live turn can supersede a retained or dismissed ending.
        let current = Dictionary(activities.compactMap { row -> (String, SessionActivity)? in
            let activity = retainingCloudEnding(row)
            if let cleared = clearedUnconfirmed[activity.id] {
                if cleared.identity == Identity(activity), let expires = activity.unconfirmedDisplayDeadline {
                    if expires > cleared.expires { clearedUnconfirmed[activity.id]?.expires = expires }
                    return nil
                }
                clearedUnconfirmed.removeValue(forKey: activity.id)
            }
            let ended = entries[activity.id].map { Identity($0.activity) } ?? dismissed[activity.id]
            guard let ended, let endedAt = ended.changedAt else { return (activity.id, activity) }
            if activity.hasLiveEvidence, activity.liveTurnStarted, activity.turnID != ended.turnID { return (activity.id, activity) }
            if let turn = activity.turnID, turn != ended.turnID,
               let started = activity.turnStartedAt, let previousStart = ended.startedAt,
               started > previousStart { return (activity.id, activity) }
            // Source state can be reclaimed or its bounded idle marker evicted.
            // An unknown transport state alone cannot revoke a proven ending.
            if activity.phase == .unknown { return nil }
            let changed = activity.phaseChangedAt ?? activity.lastObserved ?? .distantPast
            guard changed > endedAt || (changed == endedAt && [.completed, .interrupted].contains(activity.phase)) else { return nil }
            return (activity.id, activity)
        }, uniquingKeysWith: { _, latest in latest })
        for activity in current.values {
            guard !activity.isInternalReview, [.completed, .interrupted].contains(activity.phase),
                  let changedAt = activity.phaseChangedAt else {
                removeEntry(activity.id); dismissed.removeValue(forKey: activity.id)
                if [.running, .waitingForInput].contains(activity.phase) { forgetCloudSettlement(activity) }
                continue
            }
            let identity = Identity(activity)
            if let old = entries[activity.id], Identity(old.activity) != identity { removeEntry(activity.id) }
            if (persistentDigest(activity).map { persistedDigestSet.contains($0) } ?? false) || isAcknowledgedCloudSettlement(activity) {
                persistDismissal(activity)
                dismissed[activity.id] = identity
                removeEntry(activity.id)
                continue
            }
            guard dismissed[activity.id] != identity else {
                persistDismissal(activity)
                continue
            }
            let age = now.timeIntervalSince(changedAt)
            // Converting Date through Unix seconds can round the same instant
            // slightly forward. Do not lose a just-delivered ending to that
            // sub-millisecond difference; genuinely future records stay out.
            guard age >= -0.001, retention == 0 || age < retention else { continue }
            if var entry = entries[activity.id] {
                let previousMetrics = entry.activity
                entry.activity = activity
                entry.activity.mergePerformance(from: previousMetrics)
                // Older log replay must not undo a later metadata-only rename.
                entry.nameUpdate?.apply(to: &entry.activity)
                store(entry, for: activity.id)
            } else {
                let old = previous[activity.id]
                let unread = !activity.isHistoricalCompletion && ((activity.hasLiveEvidence && activity.liveTurnStarted) || (old.map {
                    [.running, .waitingForInput].contains($0.phase) &&
                        ($0.turnID == activity.turnID || ($0.turnID == nil && $0.hasLiveEvidence))
                } ?? false))
                store(Entry(activity: activity, unread: unread, nameUpdate: nil), for: activity.id)
            }
        }
        previous = current.values.contains(where: \.isInternalReview) ? current.filter { !$0.value.isInternalReview } : current
        prune(at: now, retention: retention)
        return Array(current.values)
    }
    public mutating func prune(at now: Date, retention: TimeInterval) {
        for (id, cleared) in clearedUnconfirmed where cleared.expires <= now { clearedUnconfirmed.removeValue(forKey: id) }
        guard retention > 0 else { return }
        for (id, entry) in entries where now.timeIntervalSince(entry.activity.phaseChangedAt ?? .distantPast) >= retention {
            dismissed[id] = Identity(entry.activity)
            removeEntry(id)
        }
    }
}
