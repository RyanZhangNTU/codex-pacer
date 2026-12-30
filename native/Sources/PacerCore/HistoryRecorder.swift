import Foundation

/// A collector keeps its original ticket for the entire read, including any callbacks.
public struct HistorySource: Sendable {
    let provider: AgentProvider
    let home: URL
    let id: UUID
    let since: Int
    let recorder: HistoryRecorder

    func submit(_ batch: HistoryBatch) {
        if !batch.rows.isEmpty || !batch.gaps.isEmpty { recorder.record(batch, from: self) }
    }
    package func quota(_ reading: QuotaSnapshot?) { recorder.quota(reading, from: self) }
}

/// Why a service's logs on this Mac are no longer followed.
package enum HistoryPause: Sendable {
    /// The Mac sleeps and uses nothing until the next `bind`.
    case sleep
    case quit
    /// Its module is off or changes to another home. The service can still be
    /// used, and what it does then is not recorded.
    case off
}

/// A single FIFO orders publication, revocation, Clear and durable writes. A flush
/// joins earlier batches without ever blocking the host's main actor.
package final class HistoryRecorder: @unchecked Sendable {
    let queue = DispatchQueue(label: "pacer.history", qos: .utility)
    let clock: @Sendable () -> Date
    let store: HistoryStore
    let imports = HistoryImportControl()
    /// Imports and read-backs take turns.
    let importQueue = DispatchQueue(label: "pacer.history.import", qos: .utility)
    let remote = RemoteHistoryState()
    let rollupCache = HistoryRollupCache()

    package func releaseHistoryCache() { queue.async { self.store.releaseCache() } }
    private var bindings: [AgentProvider: UUID] = [:]
    private struct Account {
        let scope: String
        var since: Int
        var captured: Int
        var windows: [String: QuotaWindow] = [:]
        var redeemed = Set<String>()
        var plan: String?
    }
    private var accounts: [AgentProvider: Account] = [:]
    private var lastSample: [String: HistoryQuota] = [:]
    /// The home that each service was last followed in, the account its meter
    /// was last read for, and when usage that the meter counts was last missed.
    private var homes: [AgentProvider: URL] = [:]
    private var metered: [AgentProvider: String] = [:]
    private var missed: [AgentProvider: Int] = [:]
    private var seen: [String: Int] = [:]
    /// The services whose logs of the time between two readers are being read.
    private var reading = Set<AgentProvider>()
    let readers = HistoryReaders()
    package init(storage: any HistoryStorage, clock: @escaping @Sendable () -> Date = { Date() }) {
        store = HistoryStore(storage); self.clock = clock
        let now = clock().historyMS
        store.positions = { [unowned self] in self.positions(at: $0) }
        queue.async {
            self.store.open(now: now)
            self.remote.open(self.store.resume)
        }
    }

    package func bind(_ provider: AgentProvider, home: URL) -> HistorySource {
        let source = HistorySource(provider: provider, home: home, id: UUID(), since: clock().historyMS, recorder: self)
        readers[provider] = source.id
        queue.async {
            self.store.bind(provider, at: source.since)
            self.bindings[provider] = source.id
            self.accounts[provider] = nil
            // A reader that starts afresh ends what its tasks tell of
            // themselves. After sleep it has still seen what this Mac used.
            let resumes = self.homes.updateValue(home, forKey: provider)?.standardizedFileURL.path == home.standardizedFileURL.path
            self.gap(provider, at: source.since, missed: !resumes)
            self.follow(provider, home: home, resumes: resumes, at: source.since)
        }
        return source
    }
    package func invalidate(_ provider: AgentProvider, _ pause: HistoryPause = .off) {
        let now = clock().historyMS
        readers[provider] = nil
        queue.async {
            guard self.bindings.removeValue(forKey: provider) != nil else { return }
            self.accounts[provider] = nil
            if pause != .sleep { self.homes[provider] = nil }
            self.gap(provider, at: now, missed: pause != .sleep)
            self.remote.resume.local[provider.rawValue]?.through = now
            if pause == .off { self.remote.resume.local[provider.rawValue]?.off = true }
            // An attempt that stops in good order can be made again.
            if self.reading.remove(provider) != nil { self.remote.resume.local[provider.rawValue]?.tries = 0 }
        }
    }

    /// Goes on from where the last reader of this home stopped. What the logs
    /// say of the time since then is still to be read.
    private func follow(_ provider: AgentProvider, home: URL, resumes: Bool, at now: Int) {
        guard let key = store.key else { return }
        let home = key.digest("history-home", provider.rawValue, home.standardizedFileURL.path)
        var position = remote.resume.local[provider.rawValue] ?? .init(home: home, at: now)
        let stops = position.pauses.flatMap { [$0.stop, $0.start] }
        position.resume(at: now, asleep: resumes)
        if position.off || position.home != home || position.tries >= HistoryUnread.attempts {
            // Turns that ran on through an earlier pause counted on its logs.
            for at in stops { cut(provider, at: at) }
            position.lose()
        } else { position.lose(before: now - HistoryUnread.longest) }
        position.home = home; position.off = false
        remote.resume.local[provider.rawValue] = position
    }
    private func cut(_ provider: AgentProvider, at: Int) {
        for s in HistoryDay.joinedSegments(store.snapshots(from: at, until: at + 1))
        where s.provider == provider && s.host == nil && s.start < at && s.last >= at {
            store.edit(HistoryStore.day(at)) { $0.segments[s.id]?.partial = true }
        }
    }
    private func positions(at now: Int) -> HistoryResume {
        for provider in bindings.keys { remote.resume.local[provider.rawValue]?.through = now }
        return remote.positions(at: now)
    }
    /// When each service's tasks on this Mac were not recorded, apart from
    /// sleep, in which there are none.
    func lostTimes(now: Date) async -> [AgentProvider: [HistoryRange]] {
        await withCheckedContinuation { next in
            queue.async { next.resume(returning: self.lost(at: now.historyMS)) }
        }
    }
    private func lost(at now: Int) -> [AgentProvider: [HistoryRange]] {
        var result: [AgentProvider: [HistoryRange]] = [:]
        for provider in AgentProvider.allCases {
            let first = store.live[provider.rawValue] ?? 0, position = remote.resume.local[provider.rawValue]
            var spans = position?.lost ?? []
            if first > store.status.since { spans.append(store.status.since..<first) }
            if let position, position.off, position.through < now { spans.append(position.through..<now) }
            spans += (position?.pauses ?? []).filter { !$0.asleep }.map { $0.stop..<$0.start }
            if !spans.isEmpty { result[provider] = HistoryRange.union(spans) }
        }
        return result
    }
    package func maintenance() {
        let now = clock().historyMS
        queue.async { self.store.maintain(now: now) }
    }
    package func flush() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.store.flush(now: self.clock().historyMS)
                continuation.resume()
            }
        }
    }
    package func status() async -> HistoryStatus {
        await withCheckedContinuation { next in queue.async { next.resume(returning: self.store.status) } }
    }
    package func setRetention(_ retention: HistoryRetention) async throws {
        try await withCheckedThrowingContinuation { (next: CheckedContinuation<Void, Error>) in
            queue.async {
                if self.store.status.retention != retention { self.stopImport() }
                next.resume(with: Result { try self.store.setRetention(retention, now: self.clock().historyMS) })
            }
        }
    }
    package func clear() async throws {
        try await withCheckedThrowingContinuation { (next: CheckedContinuation<Void, Error>) in
            queue.async {
                self.stopImport()
                self.remote.clear()
                self.lastSample.removeAll(); self.seen.removeAll(); self.reading.removeAll()
                self.rollupCache.removeAll()
                let now = self.clock().historyMS
                // The accounts stay verified: an import that follows at once links its quota to them.
                for provider in self.accounts.keys { self.accounts[provider]?.since = now }
                next.resume(with: Result {
                    try self.store.clear(now: now)
                    for provider in self.bindings.keys {
                        self.store.bind(provider, at: now)
                        if let home = self.homes[provider] { self.follow(provider, home: home, resumes: true, at: now) }
                    }
                })
            }
        }
    }
    /// Returns overlapping UTC shards. Clip to calendar boundaries in the query.
    /// Account-derived fields are available only for currently verified scopes.
    package func records(in interval: DateInterval, calendar: Calendar = .current, pricingRevision: String = "") async -> [HistoryDay] {
        (try? await snapshot(in: interval, calendar: calendar, pricingRevision: pricingRevision).days) ?? []
    }

    private var deepseekCurrency: DeepSeekCurrency = .cny
    package func setDeepSeekCurrency(_ currency: DeepSeekCurrency) {
        queue.async { self.deepseekCurrency = currency }
    }

    struct Epoch: Equatable, Sendable {
        let deepseekCurrency: DeepSeekCurrency
        let generation: String
        let since: Int
        let retention: HistoryRetention
        let bindings: [AgentProvider: UUID]
        let scopes: [AgentProvider: String]
        let remoteRevision: UInt64
    }
    private var epoch: Epoch {
        Epoch(deepseekCurrency: deepseekCurrency, generation: store.generation, since: store.status.since, retention: store.status.retention,
              bindings: bindings, scopes: accounts.mapValues(\.scope), remoteRevision: remote.revision)
    }
    func currentEpoch() async -> Epoch {
        await withCheckedContinuation { next in queue.async { next.resume(returning: self.epoch) } }
    }

    func checkEpoch(_ expected: Epoch) async throws {
        let valid = await withCheckedContinuation { next in queue.async { next.resume(returning: self.epoch == expected) } }
        guard valid else { throw CancellationError() }
        try Task.checkCancellation()
    }

    // Yield the recorder queue between days so a cold query cannot put months
    // of decoding ahead of lifecycle cleanup. Never join different generations.
    func snapshot(in interval: DateInterval, calendar: Calendar, pricingRevision: String) async throws -> (days: [HistoryDay], epoch: Epoch) {
        var days: [HistoryDay] = []
        let expected = try await visitDays(in: interval, calendar: calendar, pricingRevision: pricingRevision) { _, parts, _ in
            days += parts
        }
        return (days, expected)
    }

    func visitDays(in interval: DateInterval, calendar: Calendar, pricingRevision: String,
                   consume: (Int, [HistoryDay], Epoch) -> Void) async throws -> Epoch {
        let (expected, keys) = await withCheckedContinuation { next in
            queue.async {
                let keys = self.store.dayKeys(from: interval.start.historyMS, until: interval.end.historyMS)
                next.resume(returning: (self.epoch, keys))
            }
        }
        let context = HistoryCacheContext(calendar: calendar, pricingRevision: pricingRevision, scopes: expected.scopes)
        for key in keys {
            try Task.checkCancellation()
            let parts: [HistoryDay]? = await withCheckedContinuation { next in
                queue.async {
                    next.resume(returning: self.epoch == expected ? self.store.records(days: [key], context: context) : nil)
                }
            }
            guard let parts else { throw CancellationError() }
            consume(key, parts, expected)
        }
        return expected
    }

    /// Changes whenever a record in the interval's UTC days changes, so a
    /// live page reads again only after something happened.
    package func revision(in interval: DateInterval) async -> UInt64 {
        await withCheckedContinuation { next in
            queue.async {
                let first = HistoryStore.day(interval.start.historyMS)
                let last = HistoryStore.day(max(interval.start.historyMS, interval.end.historyMS - 1))
                let days = Array(stride(from: first, through: last, by: HistoryShard.span))
                var value = UInt64(bitPattern: Int64(self.store.generation.hashValue))
                for (_, revision) in self.store.revisions(days) { value &+= revision }
                next.resume(returning: value)
            }
        }
    }

    func lookupKey() async -> HistoryKey? {
        await withCheckedContinuation { next in queue.async { next.resume(returning: self.store.key) } }
    }
    func verifiedAccount(_ provider: AgentProvider) -> (scope: String, plan: String?, windows: [QuotaWindow])? {
        accounts[provider].map { ($0.scope, $0.plan, Array($0.windows.values)) }
    }
    /// `skip`: only part of the service's record was lost, and its other
    /// tasks were still followed. `missed`: some usage may not be recorded.
    private func gap(_ provider: AgentProvider, at: Int, skip: Bool = false, missed: Bool = true) {
        if missed { self.missed[provider] = max(at, self.missed[provider] ?? 0) }
        guard at >= store.status.since else { return }
        store.edit(HistoryStore.day(at)) { day in
            if day.gaps[provider]?.last != at {
                day.gaps[provider, default: []].append(at)
                if skip { day.skips[provider, default: []].append(at) }
            } else if !skip {
                // A stop at the same moment outweighs a skip.
                day.skips[provider]?.removeAll { $0 == at }
            }
        }
    }

    fileprivate func record(_ batch: HistoryBatch, from source: HistorySource) {
        queue.async {
            guard self.bindings[source.provider] == source.id, let key = self.store.key else { return }
            let now = self.clock().historyMS
            let floor = max(source.since, self.store.status.since)
            // A source reports what one of its files or sessions lost.
            for at in batch.gaps where at >= floor && at <= now + 300_000 { self.gap(source.provider, at: at, skip: true) }
            for row in batch.rows where row.at >= floor && row.at <= now + 300_000 {
                self.accept(row, source: source, key: key, floor: floor)
                if self.store.needsFlush { self.store.flush(now: now) }
            }
            self.store.maintain(now: now)
        }
    }
    private func accept(_ row: HistoryObservation, source: HistorySource, key: HistoryKey, floor: Int) {
        let provider = source.provider
        if case let .rollout(window, minutes, reset, used) = row.fact {
            guard provider == .codex, let bound = account(provider, at: row.at), let verified = bound.windows[window],
                  verified.durationMinutes == minutes, let deadline = verified.resetsAt?.historyMS,
                  abs(deadline - reset) <= 60_000, reset > row.at else { return }
            sample(.init(provider: provider, scope: bound.scope, window: key.digest("window", window),
                         minutes: minutes, reset: reset, at: row.at, used: used, serviceWide: window.hasPrefix("codex/"), rollout: true, plan: bound.plan))
            return
        }

        let session = key.session(provider, home: source.home, thread: row.thread)
        let id = key.digest("segment", session, row.turn)
        let parent = row.parent.map { key.session(provider, home: source.home, thread: $0) }
        // A turn from before this reader is whole if nothing is missing since then, or is still read.
        let coverage = remote.resume.local[provider.rawValue]?.since ?? floor
        append(row, provider: provider, session: session, id: id, parent: parent, host: nil,
               transport: row.transport, key: key, floor: min(floor, max(coverage, store.status.since)))
    }

    private func account(_ provider: AgentProvider, at: Int) -> Account? {
        accounts[provider].flatMap { at >= $0.since && at <= $0.captured + 600_000 ? $0 : nil }
    }

    // Both collectors use the same segment, request and tool projection. An SSH
    // or WSL host's usage counts toward the account this Mac has verified, too.
    func append(_ row: HistoryObservation, provider: AgentProvider, session: String, id: String,
                parent: String?, host: String?, transport: HistoryTransport, key: HistoryKey, floor: Int) {
        let started = min(row.started ?? row.at, row.at), scope = account(provider, at: row.at)?.scope
        // A late latency/accounting correction belongs to the request's day even
        // if the turn finished across midnight.
        let base: Int
        if case let .request(request) = row.fact {
            guard request.at >= floor else { return }
            base = HistoryStore.day(request.at)
        } else { base = HistoryStore.day(row.at) }
        store.edit(base) { day in
            if day.segments[id] == nil {
                day.segments[id] = HistorySegment(id: id, session: session, provider: provider, parent: parent, host: host,
                    project: HistoryMetadata.project(row.project), model: HistoryMetadata.identifier(row.model),
                    start: max(floor, base, started), last: row.at, partial: started < floor || row.started == nil,
                    origin: row.origin, transport: transport)
            }
            guard day.segments[id]?.session == session, day.segments[id]?.provider == provider,
                  day.segments[id]?.host == host else { return }
            if let parent { day.segments[id]?.parent = parent }
            day.segments[id]?.apply(row, key: key, floor: floor, scope: scope)
        }
    }

    fileprivate func quota(_ reading: QuotaSnapshot?, from source: HistorySource) {
        queue.async {
            let provider = source.provider
            guard self.bindings[provider] == source.id, let key = self.store.key else { return }
            guard let reading, let identity = reading.accountScope, !identity.isEmpty else {
                if self.accounts.removeValue(forKey: provider) != nil {
                    self.gap(provider, at: self.clock().historyMS, skip: true, missed: false)
                }
                return
            }
            let at = reading.capturedAt.historyMS, now = self.clock().historyMS
            guard at >= max(source.since, self.store.status.since), at <= now + 5000 else { return }
            let scope = key.digest("quota", provider.rawValue, source.home.standardizedFileURL.path, identity)
            let old = self.accounts[provider]
            guard old == nil || at >= old!.captured else { return }
            let changed = old?.scope != scope
            if changed, old != nil { self.gap(provider, at: at, skip: true, missed: false) }
            let switched = self.metered.updateValue(scope, forKey: provider) != scope
            var account = changed ? Account(scope: scope, since: at, captured: at) : old!
            let redeems = Set((reading.resetCredits?.credits ?? []).filter { $0.status == "redeemed" }.map { key.digest("reset", $0.id) })
            let redeemed = !changed && !redeems.subtracting(account.redeemed).isEmpty
            if reading.resetCredits?.credits != nil { account.redeemed.formUnion(redeems) }
            account.captured = at; account.windows.removeAll()
            for bucket in reading.buckets.prefix(64) {
                let plan = bucket.plan.map { key.digest("plan", $0) }
                if bucket.id == provider.rawValue { account.plan = plan }
                let group = provider.quotaGroups?.ids.contains(bucket.id) == true ? bucket.id : nil
                for w in bucket.windows.prefix(8) {
                    guard let minutes = w.durationMinutes, (1...44640).contains(minutes),
                          let used = w.usedPercent, (0...100).contains(used) else { continue }
                    let reset = w.resetsAt?.historyMS
                    if let reset, reset <= at || reset - at > 31 * HistoryShard.span { continue }
                    account.windows[w.id] = w
                    self.sample(.init(provider: provider, scope: scope, window: key.digest("window", w.id),
                        minutes: minutes, reset: reset, at: at, used: used, group: group, serviceWide: group != nil || bucket.id == provider.rawValue,
                        gap: switched, redeemed: redeemed, plan: plan))
                }
            }
            self.accounts[provider] = account
            self.store.maintain(now: now)
        }
    }

    /// Keep every change, including the final lower observation before each step.
    /// Flat runs otherwise need only the first and latest reading per display bin.
    private func sample(_ q: HistoryQuota) {
        guard (0...100).contains(q.used) else { return }
        let id = q.scope + q.window
        let prior = lastSample[id]
        guard prior == nil || q.at > prior!.at else { return }
        var next = q
        // However long nobody read the meter, as while this Mac slept: the rise
        // is only in doubt if some usage of that time was not recorded.
        next.gap = q.gap || prior.map { $0.at < missed[q.provider] ?? 0 } != false
        // A host's last word can come a moment before the reading that precedes the loss.
        if !next.gap, let from = prior.map({ $0.at - 120_000 }), remote.lost(q.provider, after: from, through: q.at) {
            next.gap = true
            remote.interrupt(.init(provider: q.provider, id: id, prior: from, at: q.at))
        }
        let same = prior.map { $0.used == q.used && $0.reset == q.reset && $0.plan == q.plan && $0.at / 900_000 == q.at / 900_000 } == true
        store.edit(HistoryStore.day(q.at)) { day in
            if same, !next.gap, !next.redeemed, let i = seen[id], day.quota.indices.contains(i),
               day.quota[i] == prior, !day.quota[i].gap, !day.quota[i].redeemed {
                day.quota[i] = next
            } else {
                day.quota.append(next)
                seen[id] = same ? day.quota.count - 1 : nil
            }
        }
        lastSample[id] = next
    }

    /// What is still to be read of a service's logs, for the reader that went on after it.
    func unreadPart(_ provider: AgentProvider) -> HistoryReadBackScope? {
        guard let position = remote.resume.local[provider.rawValue], position.tries < HistoryUnread.attempts,
              let first = position.pauses.first, let last = position.pauses.last,
              let home = homes[provider], let source = bindings[provider], let key = store.key,
              let since = store.live[provider.rawValue] else { return nil }
        return .init(part: .init(loss: first.stop, bind: last.start), home: home, source: source, key: key, generation: store.generation,
                     retention: store.status.retention, since: max(since, store.status.since))
    }
    func reads(_ provider: AgentProvider, for source: UUID) -> Bool { bindings[provider] == source }
    /// Stored before the attempt: one that ends Pacer must not do so on every start.
    func attemptReadBack(_ provider: AgentProvider) {
        reading.insert(provider)
        remote.resume.local[provider.rawValue]?.tries += 1
        store.flush(now: clock().historyMS)
    }
    func failReadBack(_ provider: AgentProvider) {
        guard reading.remove(provider) != nil else { return }
        rollupCache.noteBackfill()
    }
    /// Everything the logs have of `part` is stored now. `whole`: the turns
    /// that they show without a break, with their requests. A reader that
    /// began within one of them knew less of it.
    func finishReadBack(_ provider: AgentProvider, of part: HistoryUnread, whole: [String: Set<String>]) {
        guard let position = remote.resume.local[provider.rawValue] else { return }
        let now = clock().historyMS
        reading.remove(provider)
        remote.resume.local[provider.rawValue]?.read()
        for (day, stops) in Dictionary(grouping: position.pauses.flatMap { [$0.stop, $0.start] }, by: HistoryStore.day) {
            store.edit(day) { $0.filled[provider, default: []].formUnion(stops) }
        }
        for day in Set(store.liveParts.map(\.0)).sorted() where day >= HistoryStore.day(part.loss) && !whole.isEmpty {
            store.edit(day) { day in
                for (id, requests) in whole where day.segments[id]?.partial == true {
                    guard var s = day.segments.removeValue(forKey: id) else { continue }
                    for request in requests { s.requests[request]?.partial = false }
                    s.partial = s.requests.values.contains(where: \.partial)
                    day.segments[id] = s
                }
            }
        }
        if position.pauses.contains(where: { !$0.asleep }) { countReadings(provider, across: part, now: now) }
        rollupCache.noteBackfill()
        store.maintain(now: now)
    }
    /// The meter's rise from its last reading before a loss to the first one
    /// after it counts once all usage in between is known.
    private func countReadings(_ provider: AgentProvider, across part: HistoryUnread, now: Int) {
        let days = store.liveDays(from: part.loss - HistoryShard.span, until: now + 1), filled = HistoryDay.filled(days)[provider] ?? []
        let open = days.flatMap { $0.gaps[provider] ?? [] }.filter { !filled.contains($0) }
        var last: [String: HistoryQuota] = [:], restored: [HistoryQuotaReading] = []
        for q in days.flatMap(\.quota).filter({ $0.provider == provider }).sorted(by: { $0.at < $1.at }) {
            let id = q.scope + q.window
            if q.gap, q.at > part.loss, let prior = last[id], !open.contains(where: { prior.at < $0 && $0 <= q.at }) {
                let reading = HistoryQuotaReading(provider: provider, id: id, prior: prior.at, at: q.at)
                if remote.lost(provider, after: prior.at - 120_000, through: q.at) { remote.interrupt(reading) } else { restored.append(reading) }
            }
            last[id] = q
        }
        restoreQuota(restored)
        // No reading yet: the next one goes on from the last one before the loss.
        if let at = missed[provider], at >= part.loss, at <= part.bind { missed[provider] = nil }
        for (id, q) in last where lastSample[id] == nil && !open.contains(where: { $0 > q.at }) { lastSample[id] = q }
        if metered[provider] == nil { metered[provider] = last.values.max { $0.at < $1.at }?.scope }
    }

    /// What an SSH host did between these readings is recorded after all.
    func restoreQuota(_ readings: [HistoryQuotaReading]) {
        for reading in readings {
            store.edit(HistoryStore.day(reading.at)) { day in
                guard let i = day.quota.lastIndex(where: { $0.at == reading.at && $0.scope + $0.window == reading.id }) else { return }
                day.quota[i].gap = false
            }
            if lastSample[reading.id]?.at == reading.at { lastSample[reading.id]?.gap = false }
        }
    }
}

extension HistorySegment {
    mutating func apply(_ row: HistoryObservation, key: HistoryKey, floor: Int, scope: String?, requestKeyed: Bool = false) {
        last = max(last, row.at)
        if row.origin == .delegated, origin != .delegated { markDelegated() }
        if transport == .local { transport = row.transport }
        if let name = HistoryMetadata.identifier(row.model) { model = name }
        if let folder = HistoryMetadata.project(row.project) { project = folder }
        continuation = continuation || row.continuation
        switch row.fact {
        case .state(let state):
            let mark = HistoryMark(at: row.at, state: state)
            guard !marks.contains(mark) else { return }
            marks.append(mark)
        case .request(var request):
            guard request.at >= floor, request.tokens.valid, request.id.utf8.count <= 512 else { return }
            if !requestKeyed { request.id = key.digest("request", id, request.id) }
            request.model = HistoryMetadata.identifier(request.model) ?? model
            request.scope = scope
            if origin == .delegated { request.origin = .delegated }
            if request.partial { partial = true }
            if let start = request.start, start < floor {
                request.start = nil; request.ttft = nil; request.timing = .unavailable; request.partial = true; partial = true
            }
            if requests[request.id] != nil { requests[request.id]?.merge(request) }
            else { requests[request.id] = request }
        case .tool(var tool):
            tool.id = key.digest("tool", id, tool.id)
            tool.name = HistoryMetadata.identifier(tool.name)
            tool.parent = tool.parent.map { key.digest("tool", id, $0) }
            if tools[tool.id] != nil { tools[tool.id]?.merge(tool) }
            else { tools[tool.id] = tool }
        case .compact(let c):
            if !compactions.contains(c) { compactions.append(c) }
        case let .context(used, capacity):
            context = used; self.capacity = capacity; contextAt = row.at
        case .rollout: break
        }
    }
}
