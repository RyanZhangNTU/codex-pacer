import Foundation

/// Reads local DeepSeek Harness session logs. File events drive reads;
/// a minute tick rediscovers sessions and checks open turns for a live writer.
public actor DeepSeekActivityMonitor {
    public typealias Update = @Sendable ([SessionActivity], [String: RuntimeStreamStatus], [PendingAttentionRequest],
                                         [SessionPerformanceUpdate], DeepSeekLocalUsage) async -> Void
    private var callback: Update?
    private var generation = UUID()
    private var home: URL?
    private var reader: DeepSeekSessionReader
    private var state = DeepSeekActivityState()
    private var baselinePending = false
    private var watcher: ActivityLogWatcher?
    private var discovery: Task<Void, Never>?
    private var catchup: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var pendingPublish: Task<Void, Never>?
    private var wake: Task<Void, Never>?
    private var wakeDeadline: Date?
    private var policy: ActivityRefreshPolicy = .collapsed
    private let files: any PlatformFileSystem
    private let fileEvents: any ActivityFileEvents
    private let clock: @Sendable () -> Date
    private let liveSessions: @Sendable ([String: URL]) -> Set<String>
    public init(files: any PlatformFileSystem, fileEvents: any ActivityFileEvents,
                liveSessions: @escaping @Sendable ([String: URL]) -> Set<String>, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.files = files; self.fileEvents = fileEvents; self.clock = clock
        reader = DeepSeekSessionReader(files: files); self.liveSessions = liveSessions
    }

    public func start(home: URL, history: HistorySource? = nil, refreshPolicy: ActivityRefreshPolicy = .collapsed, update: @escaping Update) async {
        callback = update; policy = refreshPolicy
        guard self.home != home else {
            state.publishHistory()
            state.historySource = history
            await publish()
            return
        }
        stop(); self.home = home; reader.reset(); state = DeepSeekActivityState(); state.historySource = history; baselinePending = true
        let generation = self.generation
        watcher = ActivityLogWatcher(files: files, events: fileEvents, interval: 0.1, maximumDirectoryWatches: 4) { [weak self] discover in Task { await self?.fileChanged(discover: discover, generation: generation) } }
        await read(discover: true)
        guard self.generation == generation, self.home == home else { return }
        discovery = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled else { break }
                await self?.maintain()
            }
        }
        await publish()
    }
    public func refresh() async { guard home != nil else { return }; await read(discover: true); await publish() }
    public func updateRefreshPolicy(_ value: ActivityRefreshPolicy, flushPending: Bool = false) {
        policy = value
        if flushPending { Task { await read(discover: false); await publish() } }
    }
    public func shutdown() async {
        callback = nil; stop(); home = nil; reader.reset(); state = DeepSeekActivityState()
    }
    private func stop() {
        generation = UUID()
        discovery?.cancel(); discovery = nil; catchup?.cancel(); catchup = nil; retry?.cancel(); retry = nil
        pendingPublish?.cancel(); pendingPublish = nil; watcher?.stop(); watcher = nil
        wake?.cancel(); wake = nil; wakeDeadline = nil
    }
    private func fileChanged(discover: Bool, generation: UUID) async {
        guard self.generation == generation else { return }
        await read(discover: discover)
    }
    private func maintain() async {
        await read(discover: true)
        state.pruneLedger(now: clock())
        // A turn quiet for a minute is live only while Harness holds its lock.
        let quiet = state.openSessions(quietFor: 60, now: clock())
        if !quiet.isEmpty { state.expire(candidates: quiet, live: liveSessions(reader.lockURLs(sessions: quiet))) }
        state.publishHistory()
        await publish()
    }
    private func read(discover: Bool, publishNow: Bool = false) async {
        guard let home else { return }
        let date = clock(), result = reader.read(home: home, discover: discover, retaining: state.openSessions(now: date), now: date)
        for line in result.lines { state.consume(line.record, session: line.session, attaching: line.attaching, now: date) }
        state.measureContext(result.levels)
        for session in result.gaps { state.historyGap(session, at: date) }
        var finished = false
        if result.caughtUp { finished = state.finishSettledWaits(now: date) }
        state.setAvailable(result.available, watching: !result.watchURLs.isEmpty)
        if baselinePending, result.caughtUp {
            baselinePending = false
            let open = state.openSessions()
            state.finalizeHistoricalBaseline(live: open.isEmpty ? [] : liveSessions(reader.lockURLs(sessions: open)))
        }
        state.publishHistory()
        watcher?.update(result.watchURLs, interval: 0.1)
        if !result.caughtUp, catchup == nil {
            catchup = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { return }
                await self?.continueRead()
            }
        }
        if result.awaitingLog, retry == nil {
            retry = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                await self?.retryDiscovery()
            }
        }
        if result.caughtUp {
            scheduleWake(state.nextWakeDeadline)
            await schedulePublish(immediate: publishNow || finished || result.lines.contains { Self.urgent($0.record.event) })
        }
    }
    private func scheduleWake(_ deadline: Date?) {
        guard wakeDeadline != deadline else { return }
        wake?.cancel(); wake = nil; wakeDeadline = deadline
        guard let deadline else { return }
        let delay = max(0, deadline.timeIntervalSince(clock())), generation = generation
        wake = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.wakeDue(generation: generation, deadline: deadline)
        }
    }
    private func wakeDue(generation: UUID, deadline: Date) async {
        guard self.generation == generation, wakeDeadline == deadline else { return }
        wake = nil; wakeDeadline = nil
        // Read a wake already in the log before committing the deferred ending;
        // the caught-up read publishes the result once.
        await read(discover: false, publishNow: true)
    }
    private func continueRead() async { catchup = nil; await read(discover: false) }
    private func retryDiscovery() async { retry = nil; await read(discover: true) }
    private func publish() async {
        pendingPublish?.cancel(); pendingPublish = nil
        let statuses = home == nil ? [:] : ["local": state.status]
        await callback?(state.activities, statuses, state.attention, state.performanceUpdates,
            DeepSeekLocalUsage(ledger: state.ledger, provider: state.latestProvider?.name, parents: state.parents, titles: state.titles))
    }
    private func schedulePublish(immediate: Bool) async {
        if immediate { await publish(); return }
        guard pendingPublish == nil else { return }
        let delay = UInt64(policy.interval * 1_000_000_000)
        pendingPublish = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            await self?.publish()
        }
    }
    private static func urgent(_ event: DeepSeekLogEvent) -> Bool {
        switch event {
        case .turnStart, .turnEnd, .toolCall, .toolResult, .progressAccepted, .nestedProgress, .nestedQuestion, .approvalAsked, .approvalDecided: true
        default: false
        }
    }
}
