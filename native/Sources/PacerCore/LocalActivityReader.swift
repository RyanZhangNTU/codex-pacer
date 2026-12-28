import Foundation

/// Follows the rollouts that Pacer's Codex hook names in its spool. The spool is
/// the only discovery: it says which threads have turns, which turns are open and
/// which wait for a permission. Rollout reads are bounded and keep no conversation text.
public actor LocalActivityReader {
    private struct Cursor {
        var offset: UInt64
        var fragment: Data
        var activity: SessionActivity
        var identity: String
        var parentCompletion: SessionActivity.SubagentEvidence?
        var writerLostAt: Date?
        var gap: SessionActivity.CodexLogGap?
        var attention = CodexLogAttention()
        var historyCursor = CodexHistoryCursor()
    }
    private var cursors: [URL: Cursor] = [:]
    private var metadata: [URL: (identity: String, activity: SessionActivity)] = [:]
    /// Codex names a conversation seconds after it starts (11 s, seen 11/15)
    /// and reads while it runs are metrics-only, so names are reread from its
    /// index at most this often, across both discovery and metrics-only reads.
    static let titleRefreshInterval: TimeInterval = 5
    private var titlesReadAt: Date?
    private var originSizes: [URL: UInt64] = [:]
    private var ignoredIDs: Set<String> = []
    private var hooks = CodexHookState()
    private var observingSince: Date?
    /// How long a thread whose turn ended stays followed after its last hook row.
    static let recentWindow: TimeInterval = 30 * 60
    /// Request IDs for hook permission requests.
    static let approvalPrefix = "codex-hook-approval:"
    private let maxFiles = 16
    private let maxBytes = 128 * 1024
    private let startupBytes = 512 * 1024
    /// What History reads of one append, such as a screenshot or a long output, and of a
    /// conversation that started while it follows the source: hooks name an automation's
    /// conversation only when its turn ends, with the whole turn unread.
    private let historyBytes = 8 * 1024 * 1024

    private let fileMetadata: (@Sendable (URL) -> PlatformFileMetadata?)?
    typealias IndexReader = @Sendable (_ home: URL, _ files: [URL]) -> [SessionIndex.Entry]
    private let indexEntries: IndexReader
    /// Whether any process still holds a rollout (inside a Codex home) open for
    /// writing; nil when the platform cannot tell. Codex keeps a running thread's
    /// rollout open, so none means the writer is gone (crashed, killed, shut down).
    public typealias WriterProbe = @Sendable (_ rollout: URL, _ home: URL) -> Bool?
    private let writerProbe: WriterProbe?
    /// When each quiet running rollout may be asked about its writer again.
    private var writerChecks: [URL: Date] = [:]
    /// A turn's log must be this quiet before its writer is asked about, and is
    /// asked at most this often: a long tool call writes nothing for a while.
    static let writerCheckDelay: TimeInterval = 120
    static let writerCheckInterval: TimeInterval = 60
    public init(fileMetadata: (@Sendable (URL) -> PlatformFileMetadata?)? = nil, writerProbe: WriterProbe? = nil) {
        self.init(fileMetadata: fileMetadata, writerProbe: writerProbe, indexEntries: { SessionIndex.entries(home: $0, matching: $1) })
    }
    init(fileMetadata: (@Sendable (URL) -> PlatformFileMetadata?)? = nil, writerProbe: WriterProbe? = nil,
         indexEntries: @escaping IndexReader) {
        self.fileMetadata = fileMetadata; self.writerProbe = writerProbe; self.indexEntries = indexEntries
    }
    private func signature(_ url: URL) -> (identity: String, size: UInt64)? {
        if let fileMetadata { return fileMetadata(url).map { ($0.identity, $0.size) } }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value else { return nil }
        return (String((attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0), size)
    }
    public func reset() {
        cursors.removeAll(); metadata.removeAll(); originSizes.removeAll(); ignoredIDs.removeAll()
        hooks.reset(); writerChecks.removeAll(); nextRunningExpiry = nil; observingSince = nil
    }
    /// When a quiet turn needs another read for app access or expiring evidence.
    public private(set) var nextRunningExpiry: Date?
    /// The timestamp of the newest hook row the reader has seen.
    public var lastHookRow: Date? { hooks.lastRowAt }

    public func read(home: URL, now: Date = Date(), phaseAwareRate: Bool = false,
                     metricsOnly: Bool = false,
                     subagentStates: [String: SessionActivity.SubagentEvidence] = [:], history: HistorySource? = nil) -> (activities: [SessionActivity], watchURLs: [URL], excludedIDs: Set<String>, requests: [PendingAttentionRequest]) {
        var batch = HistoryBatch(), accounting = Set<String>(), attachingFiles = Set<URL>()
        let appendBytes = history == nil ? maxBytes : historyBytes
        let baseline = observingSince ?? now
        observingSince = baseline
        func retainingCompletion(_ cursor: Cursor) -> Cursor {
            var value = cursor
            if let id = value.activity.threadID, let evidence = subagentStates[id], evidence.state == "completed",
               value.parentCompletion.map({ evidence.observedAt > $0.observedAt }) ?? true {
                value.parentCompletion = evidence
            }
            return value
        }
        func projected(_ cursor: Cursor) -> SessionActivity {
            var value = cursor.activity
            // A confirmed ending survives the parent's subscription being
            // released. A new child turn rejects this older ending normally.
            if let completion = cursor.parentCompletion { value.applySubagentEvidence(completion) }
            if let id = value.threadID, let evidence = subagentStates[id],
               evidence.state != "running" || evidence.observedAt > (cursor.writerLostAt ?? .distantPast) {
                value.applySubagentEvidence(evidence)
            }
            if let id = value.threadID, let state = hooks.threads[id] {
                value.context.merge(state.context)
            }
            return value
        }
        var files: [(URL, Date)] = []
        var watchURLs: [URL] = []
        var watchedDirectories: Set<String> = []
        let manager = FileManager.default
        // A hook row can name a rollout no cursor follows yet; the spool's append is the only
        // event for it, so a metrics-only read that saw new rows discovers as well.
        let hooksChanged = hooks.read(home: home, now: now, retaining: recentlyActiveHookThreads(at: now)) { self.signature($0) }
        let metricsOnly = metricsOnly && !hooksChanged
        hooks.locateChildren(home: home, now: now) { folder in
            (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        }
        // The spool folder shows its creation and rotation; the file itself shows appends.
        var spool = CodexHookSpool.folder(home: home), isDirectory: ObjCBool = false
        while !manager.fileExists(atPath: spool.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
            if spool.path == home.path || spool.pathComponents.count <= 1 { break }
            spool.deleteLastPathComponent()
        }
        watchURLs.append(spool); watchedDirectories.insert(spool.path)
        if manager.fileExists(atPath: CodexHookSpool.current(home: home).path) { watchURLs.append(CodexHookSpool.current(home: home)) }
        if metricsOnly {
            files = cursors.keys.map { ($0, cursors[$0]?.activity.lastObserved ?? .distantPast) }
        } else {
            files = hooks.transcripts(now: now, recent: Self.recentWindow).map { ($0.url, $0.at) }
        }
        let titlesDue = titlesReadAt.map { now.timeIntervalSince($0) >= Self.titleRefreshInterval || $0 > now } ?? true
        let named: [SessionIndex.Entry]
        if titlesDue && !(files.isEmpty && cursors.isEmpty) {
            // SQLite can wait on a writer. Check readability and classify rollouts after it returns.
            // Selection starts with surviving cursors and adds only candidates from files.
            // The only later additions to files are themselves current cursor keys.
            named = indexEntries(home, files.map(\.0) + cursors.keys)
            titlesReadAt = now
        } else { named = [] }
        for file in Array(cursors.keys) {
            if let cursor = cursors[file] { cursors[file] = retainingCompletion(cursor) }
        }
        var unavailable: [SessionActivity] = []
        func lost(_ cursor: Cursor) {
            var activity = projected(cursor)
            if ![.completed, .interrupted].contains(activity.phase) {
                activity.markUnconfirmed()
                if history != nil, cursor.historyCursor.owns(activity) { batch.add(activity, at: now, .state(.gap)) }
            }
            unavailable.append(activity)
        }
        for (file, cursor) in cursors where !manager.isReadableFile(atPath: file.path) {
            lost(cursor)
            cursors.removeValue(forKey: file)
            metadata.removeValue(forKey: file)
        }
        for (file, cursor) in cursors where [.running, .waitingForInput].contains(projected(cursor).phase) && !files.contains(where: { $0.0 == file }) {
            files.append((file, cursor.activity.lastObserved ?? .distantPast))
        }
        var selected = metricsOnly ? Array(cursors.keys) : cursors.filter {
            [.running, .waitingForInput].contains(projected($0.value).phase)
        }.map(\.key)
        let candidates = Array(files.sorted { $0.1 > $1.1 }.prefix(256).map(\.0))
        metadata = metadata.filter { candidates.contains($0.key) }
        var inheritedReviews = Set<String>()
        if !metricsOnly { for file in candidates {
            let facts = signature(file)
            let identity = facts?.identity ?? "0", size = facts?.size ?? 0
            if metadata[file]?.identity != identity || (metadata[file]?.activity.isIgnoredCodexSession == true && originSizes[file] != size) {
                var activity = SessionActivity(id: file.lastPathComponent, phaseAwareRate: phaseAwareRate)
                activity.setCodexRollout(file)
                var header: Data?
                if let handle = try? FileHandle(forReadingFrom: file) {
                    defer { try? handle.close() }
                    // Session metadata can include a long instruction block.
                    var head = Data()
                    while head.count < 1024 * 1024 {
                        guard let chunk = try? handle.read(upToCount: 32768), !chunk.isEmpty else { break }
                        head.append(chunk)
                        if let end = head.firstIndex(of: 10) { activity.consume(head.prefix(upTo: end)); break }
                    }
                    header = head
                }
                if let latest = CodexRolloutMetadata.read(file, threadID: activity.threadID, head: header) {
                    activity.setCodexOrigin(latest.origin, at: latest.observedAt)
                    if let launch = latest.observedAt { activity.noteHostLaunch(at: launch) }
                }
                metadata[file] = (identity, activity)
                originSizes[file] = size
            }
        }
            let inherited = Dictionary(CodexSessionOrigin.inheriting(candidates.compactMap { metadata[$0]?.activity })
                .map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            ignoredIDs = Set(inherited.values.filter(\.isIgnoredCodexSession).map { $0.canonicalized().id })
            if history != nil {
                inheritedReviews = Set(inherited.values.filter { $0.isCodexReviewRun && !$0.isInternalReview }.compactMap(\.threadID))
            }
            selected.removeAll { file in metadata[file].flatMap { inherited[$0.activity.id] }?.isIgnoredCodexSession == true }
            for file in candidates {
                guard selected.count < maxFiles else { break }
                guard let value = metadata[file]?.activity,
                      !value.isInternalReview || inheritedReviews.contains(value.threadID ?? ""),
                      inherited[value.id]?.isIgnoredCodexSession != true, !selected.contains(file) else { continue }
                selected.append(file)
            }
            originSizes = originSizes.filter { metadata[$0.key] != nil }
        }
        if !metricsOnly { cursors = cursors.filter { selected.contains($0.key) } }
        for file in selected {
            guard let facts = signature(file) else {
                if let cursor = cursors.removeValue(forKey: file) {
                    lost(cursor)
                }
                metadata.removeValue(forKey: file)
                continue
            }
            let identity = facts.identity, size = facts.size
            if history != nil, var cursor = cursors[file], cursor.historyCursor.owns(cursor.activity) {
                cursor.historyCursor.hooks(hooks.historyEvents, activity: cursor.activity, into: &batch)
                cursors[file] = cursor
            }
            if var existing = cursors[file], existing.identity == identity, existing.offset == size {
                if let entry = named.first(where: { $0.url == file }) { existing.activity.updateTitle(entry.title); existing.activity.updateParent(entry.parentThreadID); cursors[file] = existing }
                continue
            }
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            var cursor = cursors[file]
            let attaching = cursor.map { $0.offset > size || $0.identity != identity } ?? true
            if attaching, let previous = cursor, history != nil, previous.historyCursor.owns(previous.activity) {
                batch.add(previous.activity, at: now, .state(.gap))
            }
            let launch = metadata[file]?.activity.hostLaunchAt?.historyMS
            let startup = history.map { (launch ?? .min) >= $0.since } == true ? historyBytes : startupBytes
            var initialHistory: SessionActivity?
            if attaching {
                var activity = metadata[file]?.activity ?? SessionActivity(id: file.lastPathComponent, phaseAwareRate: phaseAwareRate)
                activity.setCodexRollout(file)
                if history != nil, size <= UInt64(startup) {
                    // The display prelude jumps to the newest turn. Keep the
                    // contiguous read's earlier turns in History as well.
                    initialHistory = activity
                }
                if history == nil || size <= UInt64(startup) {
                    recoverTurnAnchor(handle: handle, size: size, into: &activity)
                }
                if activity.turnID == nil { initialHistory = nil }
                cursor = Cursor(offset: 0, fragment: Data(), activity: activity, identity: identity)
            }
            guard var current = cursor else { continue }
            if let history, attaching {
                attachingFiles.insert(file)
                current.historyCursor.pendingHooks = hooks.historyEvents
                // Its logs from before this source are read on their own.
                current.historyCursor.covered = now.historyMS - history.since < 15_000
            }
            var dropPartial = false
            var skipped: (turn: SessionActivity, follows: Bool, rows: Int)?
            let budget = current.offset == 0 ? startup : appendBytes
            if size - current.offset > UInt64(budget) {
                // Skipping a large append need not lose the turn. When nothing appended
                // since the last read starts, ends or sets a turn, the known turn is
                // still current: keep it and read on. Otherwise, or with no turn known,
                // start over from an anchor, which a turn longer than the anchor search
                // (8 MiB) no longer has in reach.
                let sameTurn = !attaching && current.activity.turnID != nil && size - current.offset <= Self.boundaryScanLimit
                    && !holdsTurnBoundary(handle: handle, fragment: current.fragment, from: current.offset, to: size)
                if !sameTurn, current.gap == nil { current.gap = .init(previous: attaching ? nil : current.activity) }
                let previous = current.activity
                let followed = history != nil && !attaching && current.historyCursor.owns(previous)
                current.offset = size - UInt64(budget)
                current.fragment.removeAll()
                if !attaching { current.attention.reset() }
                if !sameTurn, !attaching || history != nil {
                    if !attaching { current.activity.markDiscontinuity() }
                    // History needs the turn at the start of the tail. Later turns are read in order.
                    recoverTurnAnchor(handle: handle, size: size, before: history == nil ? nil : current.offset, into: &current.activity)
                    if !attaching, let turn = previous.turnID, turn == current.activity.turnID, previous.speedMode != .unspecified {
                        current.activity.speedMode = previous.speedMode
                    }
                }
                if current.activity.turnID != nil { current.gap = nil }
                dropPartial = true
                current.activity.markPartialRate()
                if history != nil {
                    current.historyCursor.partial = true
                    if !attaching { batch.gaps.append(now.historyMS); current.historyCursor.covered = false }
                    // Only the skipped bytes are lost while the same turn is still followed.
                    let follows = !attaching && previous.turnID != nil && current.activity.turnID == previous.turnID
                        && current.activity.parentThreadID == nil && !current.activity.isCodexDelegation
                    if followed { skipped = (previous, follows, batch.rows.count) }
                    if !follows { current.historyCursor.skip(at: now) }
                }
            }
            func owned(_ activity: SessionActivity) -> SessionActivity {
                guard activity.reviewSubthread, inheritedReviews.contains(activity.threadID ?? "") else { return activity }
                var value = activity
                value.inheritCodexOrigin(.init(embedded: true, ignored: false, delegated: true))
                return value
            }
            do {
                try handle.seek(toOffset: current.offset)
                let data = try handle.read(upToCount: budget) ?? Data()
                current.offset += UInt64(data.count)
                current.fragment.append(data)
                if dropPartial, let end = current.fragment.firstIndex(of: 10) {
                    current.fragment.removeSubrange(...end)
                }
                var rest = current.fragment[...]
                while let end = rest.firstIndex(of: 10) {
                    if let value = try? JSONSerialization.jsonObject(with: rest[..<end]) as? [String: Any] {
                        if let gap = current.gap { current.activity.recoverCodexEnding(value, after: gap, now: now) }
                        current.activity.consume(value)
                        if current.gap != nil, current.activity.turnID == nil, let thread = current.activity.threadID,
                           let hook = hooks.threads[thread], hook.transcript == file {
                            current.activity.recoverAppAccessTurn(value, hook: hook)
                        }
                        if let history {
                            initialHistory?.consume(value)
                            if let initial = initialHistory, let turn = initial.turnID, turn == current.activity.turnID {
                                current.activity.speedMode = initial.speedMode
                                current.activity.nextSpeedMode = initial.nextSpeedMode
                                initialHistory = nil
                            }
                            current.historyCursor.live(value, activity: owned(initialHistory ?? current.activity), since: history.since, into: &batch)
                        }
                        if current.activity.turnID != nil { current.gap = nil }
                        current.attention.consume(value, activity: current.activity, now: now)
                    }
                    rest = rest[(end + 1)...]
                }
                current.fragment = Data(rest)
                if let skipped, !batch.rows[skipped.rows...].contains(where: { $0.turn == skipped.turn.turnID && $0.ends }) {
                    batch.add(skipped.turn, at: now, .state(.gap))
                    if skipped.follows, [.running, .waitingForInput].contains(current.activity.phase) {
                        batch.state(current.activity, at: now.addingTimeInterval(0.001))
                    }
                }
                if let history { current.historyCursor.settle(owned(current.activity), since: history.since, into: &batch) }
                if current.fragment.count > appendBytes {
                    current.fragment.removeAll(); current.attention.reset()
                    if history != nil {
                        if !attaching, current.historyCursor.owns(current.activity) { batch.add(current.activity, at: now, .state(.gap)) }
                        current.historyCursor.skip(at: now); batch.gaps.append(now.historyMS)
                    }
                }
                if let entry = named.first(where: { $0.url == file }) { current.activity.updateTitle(entry.title); current.activity.updateParent(entry.parentThreadID) }
                if current.activity.isInternalReview || current.activity.isIgnoredCodexSession {
                    if current.activity.autoReviewThread, let thread = current.activity.threadID { inheritedReviews.remove(thread) }
                    if history != nil, current.activity.historyAccountingOnly, current.historyCursor.owns(current.activity),
                       let thread = current.activity.threadID { accounting.insert(thread) }
                    if current.activity.isIgnoredCodexSession { ignoredIDs.insert(current.activity.canonicalized().id) }
                    metadata[file] = (identity, current.activity)
                    cursors.removeValue(forKey: file)
                } else {
                    // Compare with the hook state, not the old cursor: a thread the spool names only
                    // after its context was read still receives the reviewer on a later read.
                    if let thread = current.activity.threadID, let reviewer = current.activity.codexApprovalReviewer,
                       reviewer != hooks.threads[thread]?.approvalReviewer {
                        hooks.recordReviewer(reviewer, for: thread)
                    }
                    cursors[file] = retainingCompletion(current)
                }
            } catch {
                lost(retainingCompletion(current))
                cursors.removeValue(forKey: file)
                metadata.removeValue(forKey: file)
            }
        }
        // A turn runs while its log moves or its hook holds it open; a Codex that
        // crashed does neither. Every read checks, including a file that did not
        // change, so a turn already followed cannot run on forever.
        nextRunningExpiry = nil
        writerChecks = writerChecks.filter { cursors[$0.key] != nil }
        for (file, cursor) in cursors {
            let activity = closedBySessionEnd(projected(cursor))
            guard [.running, .waitingForInput].contains(activity.phase) else { writerChecks.removeValue(forKey: file); continue }
            let quietSince = activity.lastObserved ?? .distantPast
            let logExpiry = quietSince.addingTimeInterval(Self.quietLimit)
            let hookExpiry = openHookDate(for: activity)?.addingTimeInterval(Self.hookOpenLimit) ?? .distantPast
            var expiry = max(logExpiry, hookExpiry)
            // Long before those limits, a quiet turn whose rollout no process
            // holds open any more has lost its writer: it can no longer finish.
            if expiry > now, !activity.awaitsCodexGoal, let writerProbe {
                var next = max(quietSince.addingTimeInterval(Self.writerCheckDelay), writerChecks[file] ?? .distantPast)
                if next <= now {
                    next = now.addingTimeInterval(Self.writerCheckInterval); writerChecks[file] = next
                    if writerProbe(file, home) == false {
                        cursors[file]?.writerLostAt = now
                        expiry = now
                    }
                }
                if expiry > now { nextRunningExpiry = min(nextRunningExpiry ?? next, next) }
            }
            if expiry <= now {
                if history != nil, !attachingFiles.contains(file), cursor.historyCursor.owns(activity) { batch.add(activity, at: now, .state(.gap)) }
                cursors[file]?.activity.markUnconfirmed(); writerChecks.removeValue(forKey: file)
            }
            else { nextRunningExpiry = min(nextRunningExpiry ?? expiry, expiry) }
        }
        // Parent hints affect the published view and cursor selection, never
        // the log baseline. Withdrawing a running hint must work at unchanged
        // EOF, while explicitly observed endings remain independently known.
        let watched = selected.filter { metadata[$0]?.activity.isIgnoredCodexSession != true }
        for file in watched {
            let directory = file.deletingLastPathComponent()
            if watchedDirectories.insert(directory.path).inserted { watchURLs.append(directory) }
        }
        let activities = CodexSessionOrigin.inheriting(cursors.values.map(projected) + unavailable)
            .filter { !$0.isInternalReview && !$0.isIgnoredCodexSession }.map(closedBySessionEnd)
            .sorted { ($0.lastObserved ?? .distantPast) > ($1.lastObserved ?? .distantPast) }
        // A quiet rollout still needs one read when a Computer Use call goes overdue.
        var requests = [PendingAttentionRequest]()
        for (file, cursor) in cursors {
            let activity = closedBySessionEnd(projected(cursor))
            var appAccess: PendingAttentionRequest?
            if cursor.attention.hasAppCalls, let thread = activity.threadID, hooks.threads[thread]?.openTurn == activity.turnID,
               let request = cursors[file]?.attention.nextAppAccess(for: activity, now: now) {
                if request.detectedAt > now { nextRunningExpiry = min(nextRunningExpiry ?? request.detectedAt, request.detectedAt) }
                else { appAccess = request; requests.append(request) }
            }
            requests += cursor.attention.requests(for: activity)
            guard let history, cursor.historyCursor.owns(cursor.activity) else { continue }
            if attachingFiles.contains(file) { batch.attach(activity, since: history.since) }
            if cursor.historyCursor.waitingForApp != (appAccess != nil) {
                cursors[file]?.historyCursor.appAccess(appAccess, activity: activity, since: history.since, now: now, into: &batch)
            }
        }
        requests += activities.compactMap { approval(for: $0) }
        if let history {
            let eligible = Set(activities.compactMap(\.threadID)).union(inheritedReviews)
            var owners = CodexHistoryGraph()
            owners.ignored = Set(ignoredIDs.compactMap(AgentProvider.codex.sessionID(in:)))
            owners.delegated = Set(activities.filter(\.isCodexDelegation).compactMap(\.threadID)).union(inheritedReviews)
            for value in activities {
                if let thread = value.threadID { owners.parents[thread] = value.parentThreadID }
            }
            owners.resolve()
            batch.rows = batch.rows.compactMap { row in
                guard !owners.ignored.contains(row.thread) else { return nil }
                if !eligible.contains(row.thread) {
                    guard accounting.contains(row.thread), row.model?.lowercased().hasPrefix("codex-auto-review") == true,
                          case .request = row.fact else { return nil }
                }
                var owned = row
                if owners.delegated.contains(row.thread) { owned.origin = .delegated }
                return owned
            }
            history.submit(batch)
        }
        return (activities,
                watchURLs + watched.sorted { (cursors[$0]?.activity.lastObserved ?? .distantPast) > (cursors[$1]?.activity.lastObserved ?? .distantPast) }, ignoredIDs,
                requests.filter { !ignoredIDs.contains($0.activity.id) }.map { request in
                    var value = request
                    value.isBackfill = request.detectedAt < baseline
                    return value
                })
    }

    /// How long a turn the hook opened counts as running without any word in its log;
    /// a Codex that crashed sends no Stop or SessionEnd.
    static let hookOpenLimit: TimeInterval = 3 * 60 * 60
    /// How long a running turn's log may stay quiet before only its hook can keep it running.
    static let quietLimit: TimeInterval = 15 * 60

    private func openHookDate(for activity: SessionActivity) -> Date? {
        guard let thread = activity.threadID else { return nil }
        if let state = hooks.threads[thread] {
            guard let turn = activity.turnID, state.openTurn == turn else { return nil }
            return state.lastAt
        }
        // A subagent runs within its parent's turn until SubagentStop.
        guard let child = hooks.children[thread], child.stoppedAt == nil,
              let parent = hooks.threads[child.parent], parent.openTurn != nil else { return nil }
        return max(parent.lastAt, child.startedAt)
    }

    private func recentlyActiveHookThreads(at now: Date) -> Set<String> {
        Set(cursors.values.compactMap { cursor in
            let value = cursor.activity
            guard [.running, .waitingForInput].contains(value.phase), openHookDate(for: value) != nil,
                  now.timeIntervalSince(value.lastObserved ?? .distantPast) < Self.quietLimit else { return nil }
            return value.threadID
        })
    }

    /// Codex closed the thread (usually by quitting) after the log's last word on
    /// a turn it never ended: that turn can no longer be confirmed as running.
    private func closedBySessionEnd(_ activity: SessionActivity) -> SessionActivity {
        guard let thread = activity.threadID, let ended = hooks.threads[thread]?.endedAt,
              [.running, .waitingForInput].contains(activity.phase), (activity.lastObserved ?? .distantPast) <= ended else { return activity }
        var value = activity; value.markUnconfirmed(); return value
    }

    /// The hook fires before Codex chooses who reviews the request.
    private func approval(for activity: SessionActivity) -> PendingAttentionRequest? {
        guard let thread = activity.threadID, activity.parentThreadID == nil,
              let state = hooks.threads[thread], let request = state.approval, let turn = request.turn,
              (activity.turnID ?? state.openTurn) == turn,
              let reviewer = state.approvalReviewer, reviewer.turn == turn, reviewer.kind == .user,
              [.running, .waitingForInput].contains(activity.phase),
              (activity.lastObserved ?? .distantPast) <= request.at else { return nil }
        return PendingAttentionRequest(id: Self.approvalPrefix + thread + ":" + turn, threadID: thread, sourceHostID: nil,
                                       sourceName: nil, kind: .approval, detectedAt: request.at)
    }
    /// The most unread log a skip still checks for turn boundaries; more falls back to an anchor.
    static let boundaryScanLimit: UInt64 = 8 * 1024 * 1024
    /// The records' own type fields. Inside a tool's output the same words
    /// appear with escaped quotes, so text that mentions them is no boundary.
    private static let turnBoundaries = ["task_started", "task_complete", "turn_aborted", "turn_context", "session_meta"].flatMap { kind in
        [#""type":"\#(kind)""#, #""type": "\#(kind)""#].map { Data($0.utf8) }
    }
    /// Whether the unread `fragment` and the file's `from..<to` hold a turn start,
    /// ending or context. Compares bytes in 1 MiB steps without parsing; an
    /// unreadable step counts as a boundary.
    private func holdsTurnBoundary(handle: FileHandle, fragment: Data, from: UInt64, to: UInt64) -> Bool {
        let overlap = (Self.turnBoundaries.map(\.count).max() ?? 1) - 1
        func found(_ data: Data) -> Bool { Self.turnBoundaries.contains { data.range(of: $0) != nil } }
        if found(fragment) { return true }
        var carry = Data(fragment.suffix(overlap)), offset = from
        while offset < to {
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let chunk = try? handle.read(upToCount: Int(min(1 << 20, to - offset))), !chunk.isEmpty else { return true }
            let data = carry + chunk
            if found(data) { return true }
            carry = Data(data.suffix(overlap)); offset += UInt64(chunk.count)
        }
        return false
    }
    /// Replay the latest turn's start and matching context within the 8 MiB scan budget.
    private func recoverTurnAnchor(handle: FileHandle, size: UInt64, before tail: UInt64? = nil, into activity: inout SessionActivity) {
        var offset = tail ?? size
        // The tail discards its first, possibly split, line.
        if let tail, (try? handle.seek(toOffset: tail)) != nil,
           let bytes = try? handle.read(upToCount: Int(min(1 << 20, size - tail))), let end = bytes.firstIndex(of: 10) {
            offset += UInt64(end + 1)
        }
        let floor = offset > Self.boundaryScanLimit ? offset - Self.boundaryScanLimit : 0
        var foundStart = false, laterSpeed: HistorySpeed?, contextSpeed: HistorySpeed?
        defer {
            if let laterSpeed { activity.nextSpeedMode = laterSpeed }
        }
        var fragment = Data()
        var latestContext: (turn: String, record: [String: Any])?
        var firstTimes: [String: Double] = [:]
        while offset > floor {
            let start = max(floor, offset > 128 * 1024 ? offset - 128 * 1024 : 0)
            do {
                try handle.seek(toOffset: start)
                var data = try handle.read(upToCount: Int(offset - start)) ?? Data()
                data.append(fragment)
                let lines = data.split(separator: 10, omittingEmptySubsequences: false)
                for line in lines.dropFirst(start == 0 ? 0 : 1).reversed() {
                    guard line.count <= 1024 * 1024 else { continue }
                    let settings = tail != nil && line.range(of: Data("thread_settings_applied".utf8)) != nil
                    guard settings || !foundStart && (line.range(of: Data("turn_context".utf8)) != nil ||
                          line.range(of: Data("task_started".utf8)) != nil || line.range(of: Data("item_completed".utf8)) != nil),
                          var value = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          var payload = value["payload"] as? [String: Any] else { continue }
                    if let speed = HistorySpeed.codexSettings(value["type"] as? String, payload, thread: activity.threadID) {
                        if foundStart {
                            activity.speedMode = speed; activity.nextSpeedMode = speed
                            return
                        }
                        if latestContext != nil, contextSpeed == nil { contextSpeed = speed }
                        if laterSpeed == nil { laterSpeed = speed }
                    }
                    guard !foundStart, let turn = payload["turn_id"] as? String else { continue }
                    if value["type"] as? String == "event_msg", payload["type"] as? String == "item_completed",
                       payload["thread_id"] as? String == activity.threadID, let ms = SessionActivity.loggedFirstOutput(payload), ms.isFinite,
                       let stamp = value["timestamp"] as? String, let reported = SessionActivity.parseDate(stamp),
                       ms / 1000 <= reported.timeIntervalSince1970,
                       firstTimes[turn] != nil || firstTimes.count < 64 {
                        firstTimes[turn] = min(firstTimes[turn] ?? ms, ms)
                    } else if value["type"] as? String == "turn_context", latestContext == nil {
                        latestContext = (turn, value)
                    } else if value["type"] as? String == "event_msg", payload["type"] as? String == "task_started",
                              latestContext == nil || latestContext?.turn == turn {
                        if let ms = firstTimes[turn], let stamp = value["timestamp"] as? String,
                           let began = SessionActivity.parseDate(stamp) {
                            let duration = ms - began.timeIntervalSince1970 * 1000
                            if duration >= 0, duration <= 3_600_000 { payload["first_output_latency_ms"] = duration; value["payload"] = payload }
                        }
                        activity.consume(value)
                        if let latestContext, activity.turnID == turn { activity.consume(latestContext.record) }
                        if tail == nil { return }
                        // The last settings before the start belong to this turn.
                        foundStart = true
                    }
                }
                fragment = lines.first.map { Data($0) } ?? Data()
                if fragment.count > 1024 * 1024 { fragment.removeAll() }
                offset = start
            } catch { return }
        }
        if !foundStart, let latestContext {
            if let contextSpeed { activity.nextSpeedMode = contextSpeed }
            activity.consume(latestContext.record)
        }
    }

}
