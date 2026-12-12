import Foundation

public struct ActivityVisibilityOptions: Equatable, Sendable {
    public var embeddedProviders: Set<AgentProvider>
    public var showsClaudeCloudProjects: Bool
    public init(embeddedProviders: Set<AgentProvider> = Set(AgentProvider.allCases), showsClaudeCloudProjects: Bool = true) {
        self.embeddedProviders = embeddedProviders; self.showsClaudeCloudProjects = showsClaudeCloudProjects
    }
}

public struct ActivityApplicationUpdate: Sendable {
    public let activities: [SessionActivity]
    public let requests: [PendingAttentionRequest]
    public let notices: [IslandNotice]
    public let latestFirstOutputLatency: TimeInterval?
}

/// One instance per application host. Collectors supply facts; this value owns
/// retention, visibility, acknowledgment, per-provider notices and display caches.
public struct ActivityApplicationState: Sendable {
    private var codex = CodexActivityInput()
    public var delegatedRollouts: [SessionActivity] {
        get { codex.delegatedRollouts }
        set {
            if !newValue.sharesRows(with: codex.delegatedRollouts) { prepared[.codex] = nil }
            codex.delegatedRollouts = newValue
        }
    }
    public var localActivities: [SessionActivity] {
        get { codex.logged }
        set {
            if !newValue.sharesRows(with: codex.logged) { prepared[.codex] = nil }
            codex.logged = newValue
        }
    }
    public var remoteActivities: [SessionActivity] {
        get { codex.streamed }
        set {
            if !newValue.sharesRows(with: codex.streamed) { prepared[.codex] = nil }
            codex.streamed = newValue
        }
    }
    private var contributions: [AgentProvider: ActivityTaskGroup.Contribution] = [:]
    private var harnesses: [AgentProvider: HarnessActivity] = [:]
    public var claudeActivities: [SessionActivity] {
        get { harnesses[.claude]?.activities ?? [] }
        set { replaceRows(.claude, with: newValue) }
    }
    public var deepseekActivities: [SessionActivity] {
        get { harnesses[.deepseek]?.activities ?? [] }
        set { replaceRows(.deepseek, with: newValue) }
    }
    public var codexReceivedRequests: [PendingAttentionRequest] {
        get { codex.streamedRequests }
        set { codex.streamedRequests = newValue }
    }
    public var codexLogRequests: [PendingAttentionRequest] {
        get { codex.loggedRequests }
        set { codex.loggedRequests = newValue }
    }
    public var claudeReceivedRequests: [PendingAttentionRequest] {
        get { harnesses[.claude]?.requests ?? [] }
        set { harnesses[.claude, default: HarnessActivity()].requests = newValue }
    }
    public var deepseekReceivedRequests: [PendingAttentionRequest] {
        get { harnesses[.deepseek]?.requests ?? [] }
        set { harnesses[.deepseek, default: HarnessActivity()].requests = newValue }
    }
    public var excludedCodexActivityIDs: Set<String> {
        get { codex.excludedIDs }
        set { codex.excludedIDs = newValue }
    }
    public var codexAttentionThreadIDs: Set<String> {
        get { codex.attentionThreads }
        set { codex.attentionThreads = newValue }
    }
    public var codexStreamConnected: Bool {
        get { codex.connected }
        set { codex.connected = newValue }
    }
    public var pendingCodexEndings: [String: SessionActivity] {
        get { codex.endings }
        set { prepared[.codex] = nil; codex.endings = newValue }
    }
    /// Demo source data is separate from observed data. Module switches only
    /// filter this snapshot; an I/O-isolated test can still supply observed facts.
    public var demoActivities: [SessionActivity] = [] { didSet { prepared.removeAll() } }
    public var demoRequests: [PendingAttentionRequest] = []
    public var includesDemoMetadata = false { didSet { prepared.removeAll() } }
    private var attention: [AgentProvider: AttentionPolicy] = [:]
    public var codexAttention: AttentionPolicy {
        get { attention[.codex] ?? .init() }
        set { attention[.codex] = newValue }
    }
    public var claudeAttention: AttentionPolicy {
        get { attention[.claude] ?? .init() }
        set { attention[.claude] = newValue }
    }
    public var deepseekAttention: AttentionPolicy {
        get { attention[.deepseek] ?? .init() }
        set { attention[.deepseek] = newValue }
    }
    public var inbox: CompletionInbox { didSet { cachedPresentation = nil } }
    public private(set) var activities: [SessionActivity] = []
    public private(set) var requests: [PendingAttentionRequest] = []
    public private(set) var latestFirstOutput: (at: Date, seconds: TimeInterval)?
    /// The last few first-output measurements for the collapsed bar's median.
    public private(set) var firstOutputHistory = CompactFirstOutputHistory()
    /// The total rate over the last minute while tasks run.
    public private(set) var taskGroupingComputations = 0
    private var cachedGroups: [ActivityTaskGroup]?
    private var cachedOverview: (at: Date, value: ActivityOverview)?
    private var cachedPresentation: (at: Date, options: TaskPresentationOptions, value: ActivityTaskPresentation)?
    public init(inbox: CompletionInbox = CompletionInbox()) { self.inbox = inbox }
    /// Codex for Claude's ledger, keyed by Codex activity ID
    /// (`ClaudeCodexDelegation.links`). The next reconcile applies it.
    public var codexDelegations: [String: CodexDelegationLink] = [:]
    /// The ledger entry a Codex thread or one of its sub-threads belongs to.
    /// The runner names a run's sub-threads only once it ends, so until then
    /// a sub-thread finds the run through its parent.
    public func codexDelegation(for activity: SessionActivity) -> CodexDelegationLink? {
        guard activity.provider == .codex else { return nil }
        if let link = codexDelegations[activity.canonicalID] { return link }
        return activity.parentThreadID.flatMap { codexDelegations[AgentProvider.codex.activityID(sessionID: $0, sourceHostID: activity.sourceHostID)] }
    }
    /// The ledger entry for a row a host shows by ID, such as the one Stop
    /// names; a review run's row is its sub-thread, found through its parent.
    public func codexDelegation(forActivityID id: String) -> CodexDelegationLink? {
        activities.first { $0.id == id || $0.canonicalID == id }.flatMap(codexDelegation(for:)) ?? codexDelegations[id]
    }

    private mutating func replaceRows(_ provider: AgentProvider, with rows: [SessionActivity]) {
        var snapshot = harnesses[provider] ?? HarnessActivity()
        snapshot.activities = rows
        replaceHarness(provider, with: snapshot)
    }

    public mutating func replaceHarness(_ provider: AgentProvider, with snapshot: HarnessActivity) {
        if provider == .codex {
            // Codex reconciles its logged and streamed views before the shared inbox.
            localActivities = snapshot.activities
            codex.loggedRequests = snapshot.requests
        } else {
            if !snapshot.activities.sharesRows(with: harnesses[provider]?.activities ?? []) {
                contributions[provider] = nil; prepared[provider] = nil
            }
            harnesses[provider] = snapshot
        }
    }

    public mutating func removeHarness(_ provider: AgentProvider) {
        if provider == .codex { codex = CodexActivityInput() }
        contributions[provider] = nil; prepared[provider] = nil
        harnesses.removeValue(forKey: provider)
        attention.removeValue(forKey: provider)
        inbox.remove(provider: provider)
    }

    public func knownActivities(for provider: AgentProvider) -> [SessionActivity] {
        let energy = Energy.live?.span(.known, nil, .init(retained: inbox.energyRetainedCount))
        defer { energy?() }
        let incoming: [SessionActivity]
        if provider == .codex { incoming = codex.knownActivities }
        else { incoming = harnesses[provider]?.activities ?? [] }
        Energy.live?.hit(.knownInput, nil, .init(rows: incoming.count))
        var values: [String: SessionActivity] = [:]
        for item in inbox.activities where item.provider == provider {
            let value = item.canonicalized()
            values[value.id] = value
        }
        func add(_ item: SessionActivity) {
            var value = item.canonicalized()
            if let old = values[value.id] { value.mergeDisplayMetadata(from: old) }
            values[value.id] = value
        }
        if includesDemoMetadata {
            for sample in demoActivities where sample.provider == provider { add(sample) }
        }
        for item in incoming { add(item) }
        let rows = Array(values.values)
        if provider == .codex, rows.contains(where: { $0.parentThreadID != nil }) { return CodexSessionOrigin.inheriting(rows) }
        return rows
    }
    // Only for set/lookup consumers. The public knownActivities API still
    // performs a fresh dictionary traversal. A retained change between
    // request visibility and task visibility must be visible immediately.
    private struct PreparedRows: Sendable {
        let revision: CompletionInbox.RetainedRevision
        let rows: [SessionActivity]
        var embedded: Set<String>?
        var local: [SessionActivity]?
    }
    private var prepared: [AgentProvider: PreparedRows] = [:]

    private mutating func prepare(_ provider: AgentProvider) -> [SessionActivity] {
        let revision = inbox.retainedRevision(for: provider)
        if let cached = prepared[provider], cached.revision === revision { return cached.rows }
        let rows = knownActivities(for: provider)
        if provider == .codex {
            // The bounded origin walk can depend on traversal for cycles
            // and long chains. Only reuse independent roots and direct children.
            let children = Set(rows.lazy.filter { $0.parentThreadID != nil }.map(\.id))
            for row in rows {
                if let parent = row.parentThreadID,
                   children.contains(AgentProvider.codex.activityID(sessionID: parent, sourceHostID: row.sourceHostID)) {
                    prepared[provider] = nil
                    return rows
                }
            }
        }
        prepared[provider] = PreparedRows(revision: revision, rows: rows)
        return rows
    }

    // Tracking reduces local references by session using OR and maximum
    // launch date. Navigation resolution, version checks, scans and retries
    // still use current facts on every call.
    package mutating func hostReferences(for provider: AgentProvider) -> [SessionActivity] {
        let rows = prepare(provider)
        if let local = prepared[provider]?.local { return local }
        // The Windows scan also uses the last local rollout per folded
        // session, including rows that did not themselves trigger a scan.
        var files = Set<String>()
        var local: [SessionActivity] = []
        for row in rows where row.sourceHostID == nil {
            if let session = row.threadID, row.rolloutURL != nil {
                guard files.insert(session.lowercased()).inserted else { return knownActivities(for: provider) }
            } else if row.provider != provider || row.isIgnoredCodexSession ||
                        (provider != .claude && !row.launchedByEmbeddingApp) { continue }
            local.append(row)
        }
        prepared[provider]?.local = local
        return local
    }

    private mutating func knownForVisibility() -> [SessionActivity] {
        // If a malformed ledger names another delegated row as an owner,
        // processing that owner may change the hidden set during traversal.
        if !codexDelegations.isEmpty {
            let owners = Set(codexDelegations.values.map(\.parentID))
            if let rows = prepared[.codex]?.rows, rows.contains(where: { $0.isCodexDelegation && owners.contains($0.id) }) {
                prepared[.codex] = nil
            }
        }
        return prepare(.codex)
    }

    /// Ignored Codex threads, and Codex for Claude threads no ledger entry
    /// names any more: their runs were cleaned up, or never filed.
    public var ignoredCodexActivityIDs: Set<String> {
        ignoredCodexActivityIDs(in: knownActivities(for: .codex))
    }
    private func ignoredCodexActivityIDs(in known: [SessionActivity]) -> Set<String> {
        excludedCodexActivityIDs.union(known.filter {
            $0.isIgnoredCodexSession || ($0.isCodexDelegation && codexDelegation(for: $0) == nil)
        }.map(\.id))
    }
    public func hiddenActivityIDs(_ visibility: ActivityVisibilityOptions) -> Set<String> {
        let knownCodex = knownActivities(for: .codex)
        return hiddenActivityIDs(visibility, knownCodex: knownCodex, ignoring: ignoredCodexActivityIDs(in: knownCodex))
    }
    package mutating func preparedHiddenActivityIDs(_ visibility: ActivityVisibilityOptions) -> Set<String> {
        let codex = knownForVisibility()
        return preparedHidden(visibility, knownCodex: codex, ignoring: ignoredCodexActivityIDs(in: codex))
    }

    private mutating func preparedHidden(_ visibility: ActivityVisibilityOptions, knownCodex: [SessionActivity],
                                         ignoring ignored: Set<String>) -> Set<String> {
        var known: [AgentProvider: [SessionActivity]] = [:]
        var embedded: [AgentProvider: Set<String>] = [:]
        let providers = Set(harnesses.keys).union(HarnessRegistry.legacyIDs)
        for provider in providers where !visibility.embeddedProviders.contains(provider) {
            let rows = provider == .codex ? knownCodex : prepare(provider)
            known[provider] = rows
            if let ids = prepared[provider]?.embedded { embedded[provider] = ids }
            else {
                let ids = EmbeddedSessionVisibility.embeddedActivityIDs(rows)
                prepared[provider]?.embedded = ids
                embedded[provider] = ids
            }
        }
        if known[.claude] == nil && (!visibility.showsClaudeCloudProjects || knownCodex.contains(where: \.isCodexDelegation)) {
            known[.claude] = prepare(.claude)
        }
        return hiddenActivityIDs(visibility, knownCodex: knownCodex, ignoring: ignored, knownRows: known, embedded: embedded)
    }

    private func hiddenActivityIDs(_ visibility: ActivityVisibilityOptions, knownCodex: [SessionActivity],
                                   ignoring ignored: Set<String>, knownRows: [AgentProvider: [SessionActivity]] = [:],
                                   embedded: [AgentProvider: Set<String>] = [:]) -> Set<String> {
        let energy = Energy.live?.span(.visibility, nil, .init(rows: knownCodex.count))
        defer { energy?() }
        var knownClaude: [SessionActivity]?
        func known(_ provider: AgentProvider) -> [SessionActivity] {
            if let rows = knownRows[provider] { return rows }
            guard provider == .claude else { return knownActivities(for: provider) }
            if let knownClaude { return knownClaude }
            let values = knownActivities(for: .claude)
            knownClaude = values
            return values
        }
        var hidden = ignored
        if !visibility.showsClaudeCloudProjects {
            hidden.formUnion(known(.claude).filter { $0.claudeCloud != nil }.map(\.id))
            hidden.formUnion(claudeReceivedRequests.filter { $0.claudeCloud != nil }.map { $0.activity.id })
        }
        if !visibility.embeddedProviders.contains(.codex) {
            hidden.formUnion(embedded[.codex] ?? EmbeddedSessionVisibility.embeddedActivityIDs(knownCodex))
        }
        for provider in harnesses.keys where provider != .codex && !visibility.embeddedProviders.contains(provider) {
            hidden.formUnion(embedded[provider] ?? EmbeddedSessionVisibility.embeddedActivityIDs(known(provider)))
        }
        // A retained completion may still be present before its collector's first update.
        for provider in HarnessRegistry.legacyIDs where provider != .codex && harnesses[provider] == nil && !visibility.embeddedProviders.contains(provider) {
            hidden.formUnion(embedded[provider] ?? EmbeddedSessionVisibility.embeddedActivityIDs(known(provider)))
        }
        // A Codex for Claude thread shows exactly when its Claude task shows,
        // whatever the embedded-app preference says about Codex.
        let delegated = knownCodex.filter(\.isCodexDelegation)
        if !delegated.isEmpty {
            let claude = Set(known(.claude).map(\.id))
            for value in delegated {
                if let owner = codexDelegation(for: value)?.parentID, claude.contains(owner), !hidden.contains(owner), !ignored.contains(value.id) {
                    hidden.remove(value.id)
                } else { hidden.insert(value.id) }
            }
        }
        return hidden
    }
    public mutating func replaceActivities(_ values: [SessionActivity], at now: Date) {
        if values != activities { activities = values; cachedGroups = nil; cachedOverview = nil; cachedPresentation = nil }
        observeFirstOutputs(values, at: now)
    }
    public mutating func taskGroups() -> [ActivityTaskGroup] {
        if let cachedGroups { return cachedGroups }
        let groups = ActivityTaskGroup.make(activities)
        cachedGroups = groups; taskGroupingComputations += 1; return groups
    }
    public mutating func overview(at now: Date) -> ActivityOverview {
        if let cachedOverview, cachedOverview.at == now { return cachedOverview.value }
        let energy = Energy.live?.span(.overview, nil, .init(rows: activities.count))
        defer { energy?() }
        let value = ActivityOverview(groups: taskGroups(), at: now)
        cachedOverview = (now, value); return value
    }
    public mutating func presentation(at now: Date, options: TaskPresentationOptions = .init()) -> ActivityTaskPresentation {
        if let cachedPresentation, cachedPresentation.at == now, cachedPresentation.options == options {
            Energy.live?.hit(.taskCacheHit)
            return cachedPresentation.value
        }
        let energy = Energy.live?.span(.taskPresentation, nil, .init(rows: activities.count, requests: requests.count, retained: inbox.energyRetainedCount))
        defer { energy?() }
        let groups = taskGroups(), overview = overview(at: now)
        let value = ActivityTaskPresentation(activities: activities, requests: requests, inbox: inbox,
            groups: groups, overview: overview, options: options, at: now)
        cachedPresentation = (now, options, value); return value
    }
    /// The latest value takes only a newer measurement; the history of recent
    /// ones also keeps those that arrive after a newer one.
    public mutating func rememberFirstOutput(_ latency: TimeInterval?, reportedAt: Date?, at now: Date) {
        guard let latency, latency.isFinite, (0...3600).contains(latency), let reportedAt, reportedAt <= now else { return }
        firstOutputHistory.record(latency, measuredAt: reportedAt)
        if latestFirstOutput.map({ reportedAt > $0.at }) ?? true { latestFirstOutput = (reportedAt, latency) }
    }
    public mutating func clearFirstOutput() { latestFirstOutput = nil; firstOutputHistory = CompactFirstOutputHistory() }
    public mutating func replacePendingRequests(for provider: AgentProvider, with values: [PendingAttentionRequest]) {
        requests = requests.filter { $0.provider != provider } + values; cachedPresentation = nil
    }
    public mutating func replacePendingRequests(_ values: [PendingAttentionRequest]) { requests = values; cachedPresentation = nil }
    public mutating func rememberCodexEndings(_ values: [SessionActivity]) {
        for value in values where [.completed, .interrupted].contains(value.phase) { pendingCodexEndings[value.id] = value }
        if pendingCodexEndings.count > 256 {
            for id in pendingCodexEndings.keys.sorted(by: {
                (pendingCodexEndings[$0]?.phaseChangedAt ?? .distantPast) > (pendingCodexEndings[$1]?.phaseChangedAt ?? .distantPast)
            }).dropFirst(256) { pendingCodexEndings.removeValue(forKey: id) }
        }
    }
    public mutating func applyCodexMetadata(names: [SessionNameUpdate], performance: [SessionPerformanceUpdate],
                                           at now: Date, visibility: ActivityVisibilityOptions) {
        inbox.updateNames(names); inbox.updatePerformance(performance)
        for index in localActivities.indices {
            for name in names where name.id == localActivities[index].id { name.apply(to: &localActivities[index]) }
            for sample in performance where sample.id == localActivities[index].id { sample.apply(to: &localActivities[index]) }
        }
        for index in remoteActivities.indices {
            for name in names where name.id == remoteActivities[index].id { name.apply(to: &remoteActivities[index]) }
            for sample in performance where sample.id == remoteActivities[index].id { sample.apply(to: &remoteActivities[index]) }
        }
        let hidden = preparedHiddenActivityIDs(visibility)
        for sample in performance where !hidden.contains(sample.id) {
            rememberFirstOutput(sample.firstTokenLatency, reportedAt: sample.firstTokenReportedAt, at: now)
        }
    }
    private mutating func observeFirstOutputs(_ values: [SessionActivity], at now: Date) {
        for activity in values where !activity.isInternalReview {
            rememberFirstOutput(activity.firstTokenLatency, reportedAt: activity.firstTokenReportedAt, at: now)
        }
    }
    public mutating func observeAttentionRequests(_ values: [PendingAttentionRequest], visibility: ActivityVisibilityOptions) -> [IslandNotice] {
        observeAttentionRequests(values, hiding: values.isEmpty ? [] : hiddenActivityIDs(visibility))
    }
    private mutating func observeAttentionRequests(_ values: [PendingAttentionRequest], hiding hidden: Set<String>) -> [IslandNotice] {
        let shown = hidden.isEmpty ? values : values.filter { !hidden.contains($0.activity.id) }
        if requests != shown { requests = shown; cachedPresentation = nil }
        if shown.isEmpty {
            for provider in Array(attention.keys) { _ = attention[provider]?.requestNotices([]) }
            return []
        }
        let grouped = Dictionary(grouping: shown, by: \.provider)
        // Every registered module keeps a baseline from the first reconcile, so a
        // task first seen already waiting still notifies.
        return Set(grouped.keys).union(attention.keys).union(HarnessRegistry.ids).sorted(by: HarnessRegistry.orderedBefore).flatMap { provider in
            attention[provider, default: AttentionPolicy()].requestNotices(grouped[provider] ?? [])
        }
    }
    @discardableResult public mutating func reconcile(at now: Date, retention: TimeInterval, visibility: ActivityVisibilityOptions) -> ActivityApplicationUpdate {
        let energy = Energy.live?.span(.reconcile, nil, .init(retained: inbox.energyRetainedCount))
        defer { energy?() }
        let knownCodex = knownForVisibility(), ignored = ignoredCodexActivityIDs(in: knownCodex)
        // Removing a retained Codex row can also change its descendants' inherited origin.
        let removesKnownCodex = !ignored.isEmpty && inbox.activities.contains { $0.provider == .codex && ignored.contains($0.id) }
        if !ignored.isEmpty { inbox.remove(activityIDs: ignored) }
        let snapshotEnergy = Energy.live?.span(.codexSnapshot, nil, .init(
            rows: codex.logged.count + codex.streamed.count + codex.delegatedRollouts.count,
            requests: codex.loggedRequests.count + codex.streamedRequests.count, retained: codex.endings.count))
        let codexSnapshot = codex.incrementalSnapshot(inbox: inbox)
        snapshotEnergy?()
        let providers = harnesses.keys.sorted(by: HarnessRegistry.orderedBefore)
        let count = codexSnapshot.activities.count + harnesses.values.reduce(0) { $0 + $1.activities.count }
        var sourceRequests = codexSnapshot.requests
        let previous = Dictionary(activities.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        var input = ActivityTaskGroup.NodeInput(capacity: count)
        var mergedCount = 0
        func append(_ rows: [SessionActivity], canonical: Bool) {
            for item in rows where !ignored.contains(item.id) && !item.codexGoalExpired(at: now) {
                var row = item
                if let old = previous[row.id] { row.mergeDisplayMetadata(from: old) }
                if row.provider == .codex { row.codexDelegation = codexDelegation(for: row) }
                input.append(canonical ? row : row.canonicalized())
                mergedCount += 1
            }
        }
        append(codexSnapshot.activities, canonical: true)
        for provider in providers {
            guard let source = harnesses[provider] else { continue }
            sourceRequests.append(contentsOf: source.requests)
            guard !source.activities.isEmpty else { continue }
            if contributions[provider] == nil {
                contributions[provider] = ActivityTaskGroup.Contribution(source.activities)
            }
            if let contribution = contributions[provider], input.append(contribution, previous: previous, ignoring: ignored) {
                mergedCount += source.activities.count
            } else {
                append(source.activities, canonical: false)
            }
        }
        Energy.live?.hit(.sourceInput, nil, .init(rows: count, requests: sourceRequests.count))
        let nodeEnergy = Energy.live?.span(.nodes, nil, .init(rows: mergedCount))
        let nodes = input.resolve()
        nodeEnergy?()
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
        let hiddenRequests = sourceRequests.isEmpty ? [] : preparedHidden(visibility,
            knownCodex: removesKnownCodex ? knownForVisibility() : knownCodex, ignoring: ignored)
        let notices = observeAttentionRequests(sourceRequests, hiding: hiddenRequests)
        let observed = inbox.observe(rows, at: now, retention: retention)
        if !codex.endings.isEmpty { prepared[.codex] = nil }
        codex.releaseVisibleEndings(inbox: inbox)
        for ending in inbox.activities where ending.claudeCloud?.readInClaude == true { inbox.dismiss(ending) }
        let hidden = preparedHidden(visibility, knownCodex: knownForVisibility(), ignoring: ignored)
        let shown = hidden.isEmpty ? observed : observed.filter { !hidden.contains($0.id) }
        observeFirstOutputs(shown, at: now)
        let activeRoots = ActivityTaskGroup.runningRoots(in: shown)
        let endings = inbox.activities
        let retained = Set(endings.map(\.id))
        let combined = shown.filter {
            guard !$0.isInternalReview else { return false }
            // /compact can run on a task whose ending was read or aged out; it is listed while it compacts.
            if !retained.contains($0.id), $0.compactingSince(at: now) != nil { return true }
            return (activeRoots.contains($0.id) || ![.completed, .interrupted].contains($0.phase)) &&
                (activeRoots.contains($0.id) || [.running, .waitingForInput].contains($0.phase) || now < ($0.unconfirmedDisplayDeadline ?? .distantPast))
        } + endings.filter { !activeRoots.contains($0.id) && !hidden.contains($0.id) }.map { ending in
            // A retained ending carries the run's current ledger status.
            guard let link = codexDelegation(for: ending) else { return ending }
            var value = ending; value.codexDelegation = link; return value
        }
        replaceActivities(combined, at: now)
        return finishNotices(notices, at: now)
    }

    /// The host has already consumed a repeated remote publication and
    /// refreshed the ledger. Prove the result from current inputs, including
    /// other providers and the retained cards. A miss leaves reconciliation
    /// to the ordinary path.
    package mutating func reconcileRepeatedRemote(at now: Date, retention: TimeInterval,
                                                  visibility: ActivityVisibilityOptions) -> ActivityApplicationUpdate? {
        guard !includesDemoMetadata, codex.endings.isEmpty, codex.excludedIDs.isEmpty,
              codexDelegations.isEmpty, codex.delegatedRollouts.isEmpty,
              codex.streamedRequests.isEmpty, codex.loggedRequests.isEmpty, requests.isEmpty,
              harnesses.values.allSatisfy({ $0.requests.isEmpty }) else { return nil }

        // Without overlaps, families, origin inheritance or hidden rows,
        // normalization only canonicalizes IDs and carries display metadata.
        func independent(_ row: SessionActivity) -> Bool {
            row.parentThreadID == nil && row.subagentStates.isEmpty && row.claudeCloud == nil &&
                !row.isInternalReview && !row.isIgnoredCodexSession && !row.isCodexDelegation &&
                !row.awaitsCodexGoal && (!row.launchedByEmbeddingApp || visibility.embeddedProviders.contains(row.provider))
        }
        let retained = inbox.activities
        guard retained.allSatisfy(independent) else { return nil }
        var rows = codex.logged + codex.streamed
        for source in harnesses.values { rows.append(contentsOf: source.activities) }
        let previous = Dictionary(activities.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        var ids = Set<String>(), reports = Set<Date>()
        var active: SessionActivity?
        for index in rows.indices {
            var row = rows[index]
            guard independent(row), row.canonicalID == row.id, ids.insert(row.id).inserted else { return nil }
            if let old = previous[row.id] {
                row.mergeDisplayMetadata(from: old)
                guard independent(row) else { return nil }
            }
            // A dictionary traversal may change the order of live rows or
            // the winner among first-output samples with identical dates.
            if let stamp = row.firstTokenReportedAt, !reports.insert(stamp).inserted { return nil }
            if row.phase == .running || row.phase == .waitingForInput {
                guard active == nil else { return nil }
                active = row
            }
            rows[index] = row
        }
        let combined = active.map { [$0] + retained } ?? retained
        guard combined == activities, inbox.repeatsObservation(rows, at: now, retention: retention) else { return nil }
        // Even identical rows can now have an eligible measurement or notice.
        // Advance both notice baselines and the 60-second deduplication window.
        let notices = observeAttentionRequests([], hiding: [])
        observeFirstOutputs(rows, at: now)
        observeFirstOutputs(activities, at: now)
        return finishNotices(notices, at: now)
    }

    private mutating func finishNotices(_ requestNotices: [IslandNotice], at now: Date) -> ActivityApplicationUpdate {
        var notices = requestNotices
        let tasks = taskGroups().filter { !($0.isRunning && [.completed, .interrupted].contains($0.primary.phase)) }.map(\.primary)
        let grouped = Dictionary(grouping: tasks, by: \.provider)
        let activityNotices = Set(grouped.keys).union(attention.keys).union(HarnessRegistry.ids).sorted(by: HarnessRegistry.orderedBefore).flatMap { provider in
            attention[provider, default: AttentionPolicy()].activityNotices(grouped[provider] ?? [], at: now)
        }
        notices += AttentionPolicy.excludingPendingReplies(activityNotices, activityIDs: Set(requests.map { $0.activity.id }))
        return update(notices: notices)
    }
    @discardableResult public mutating func applyDemoSnapshot(enabled: Set<AgentProvider>, at now: Date,
                                                             visibility: ActivityVisibilityOptions) -> ActivityApplicationUpdate {
        let hidden = hiddenActivityIDs(visibility)
        replaceActivities(demoActivities.filter { enabled.contains($0.provider) && !hidden.contains($0.id) }, at: now)
        let notices = observeAttentionRequests(demoRequests.filter { enabled.contains($0.provider) && !hidden.contains($0.activity.id) }, visibility: visibility)
        return update(notices: notices)
    }
    public func update(notices: [IslandNotice] = []) -> ActivityApplicationUpdate {
        .init(activities: activities, requests: requests, notices: notices, latestFirstOutputLatency: latestFirstOutput?.seconds)
    }
    public func visibleNotices(_ notices: [IslandNotice], visibility: ActivityVisibilityOptions) -> [IslandNotice] {
        guard !notices.isEmpty else { return [] }
        let hidden = hiddenActivityIDs(visibility)
        guard !hidden.isEmpty else { return notices }
        let allRequests = codexReceivedRequests + codexLogRequests + harnesses.values.flatMap(\.requests) + demoRequests
        let hiddenRequests = Set(allRequests.filter { hidden.contains($0.activity.canonicalID) }.map { "request:" + $0.id })
        return notices.filter { notice in
            !hiddenRequests.contains(notice.id) && (notice.kind == .lowQuota || !hidden.contains { notice.id.hasPrefix($0 + ":") })
        }
    }
    public mutating func removeActivities(_ ids: Set<String>, at now: Date) { replaceActivities(activities.filter { !ids.contains($0.id) }, at: now) }
    @discardableResult public mutating func markAllRead(at now: Date) -> Bool {
        markRead(activityID: nil, at: now)
    }
    @discardableResult public mutating func markRead(activityID: String?, at now: Date) -> Bool {
        let value = presentation(at: now)
        let family = activityID.flatMap { id in value.groups.first { $0.primary.id == id } }.map { Set($0.members.map(\.id)) }
        let readable = value.readableCompletions.filter { activityID == nil || family?.contains($0.id) == true }
        let removed = Set(readable.filter { inbox.dismiss($0) }.map(\.id))
        guard !removed.isEmpty else { return false }
        removeActivities(removed, at: now); return true
    }
    public mutating func prune(at now: Date, retention: TimeInterval) {
        inbox.prune(at: now, retention: retention)
        let retained = Set(inbox.activities.map(\.id)).union(taskGroups().filter(\.isRunning).map { $0.primary.id })
        replaceActivities(activities.filter {
            !$0.codexGoalExpired(at: now) && (![.completed, .interrupted].contains($0.phase) ||
                retained.contains($0.id) || $0.compactingSince(at: now) != nil)
        }, at: now)
    }
    /// Display-only wake-ups never request collection or reset a notice baseline.
    public func nextDisplayDeadline(at now: Date, retention: TimeInterval, progressRingProviders: Set<AgentProvider> = []) -> Date? {
        var dates = activities.compactMap(\.rateExpiresAt) + activities.compactMap(\.codexGoalDeadline)
        dates += activities.filter { ![.running, .waitingForInput, .completed, .interrupted].contains($0.phase) }
            .compactMap(\.unconfirmedDisplayDeadline)
        dates += activities.compactMap { $0.compactingSince(at: now)?.addingTimeInterval(TaskContextState.timeout) }
        if retention > 0 { dates += inbox.activities.compactMap { $0.phaseChangedAt?.addingTimeInterval(retention) } }
        for value in activities where value.phase == .running {
            if let start = value.turnStartedAt, start <= now {
                dates.append(start.addingTimeInterval((floor(now.timeIntervalSince(start) / 60) + 1) * 60))
            }
            if progressRingProviders.contains(value.provider) {
                if let start = value.toolWaitStartedAt { dates.append(start.addingTimeInterval(TaskProgressRing.longStepInterval)) }
                if let report = value.currentProgress { dates.append(report.reportedAt.addingTimeInterval(TaskProgressRing.staleInterval)) }
            }
        }
        return dates.filter { $0 > now && $0.timeIntervalSince1970.isFinite }.min()
    }
}
