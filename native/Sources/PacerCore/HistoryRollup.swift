import Foundation

/// The service, model, folder and source that a share of work has in common.
/// Tokens and prices follow each request's model. Running time and task counts
/// follow the task's latest reply, so a task is never split between models or speeds.
package struct HistoryGroupKey: Hashable, Sendable {
    package let provider: AgentProvider
    package let model: String?
    package let speedMode: HistorySpeed
    package let project: String?
    package let host: String?
    package let delegated: Bool
    package let transport: HistoryTransport
    /// Work of a subagent rather than of the task's main conversation.
    package var subagent = false
}

struct HistoryRollupCell: Sendable {
    let key: HistoryGroupKey
    /// The local clock hour, 0 to 23. A repeated hour on a 25-hour day shares its index.
    let hour: Int
    var usage = HistoryUsage()
}

/// One response's speed and first-token time. Missing values are NaN to keep the sample small.
struct HistorySpeedSample: Sendable {
    // The start hour can differ from the accounting hour of the usage cell.
    private let slot: UInt32
    var hour: UInt8 { UInt8(slot & 31) }
    var cell: Int { Int(slot >> 5) }
    let speed, ttft: Float
    /// How many responses this one stands for on a thinned day.
    var weight: Float = 1

    init?(_ r: HistoryRequest, hour: Int, cell: Int) {
        guard let sample = HistoryRate.Sample(r) else { return nil }
        slot = UInt32(cell << 5 | hour)
        speed = sample.speed.map(Float.init) ?? .nan
        ttft = sample.ttft.map(Float.init) ?? .nan
    }

    /// Orders a day by hour and then by speed.
    var order: (UInt8, Float, Float) { (hour, speed.isNaN ? -1 : speed, ttft.isNaN ? -1 : ttft) }
}

struct HistoryModelKey: Hashable, Sendable {
    let provider: AgentProvider
    let model: String
    /// Fast replies are a series of their own.
    let speedMode: HistorySpeed
}

/// What the cache and compactions did in one folder for one service.
struct HistoryCachePart: Sendable {
    let meter: HistoryQuotaMeter
    var provider: AgentProvider { meter.provider }
    let project, host: String?
    /// Automatic compactions, cache rewrites and the requests that could be one.
    var automatic = 0, rewrites = 0, eligible = 0
    /// What the rewrites cost beyond reading the cache: points of the weekly
    /// quota, or the wallet currency for DeepSeek.
    var extra: Double?
    /// The cost of some rewrites is unknown.
    var unpriced = false
}

/// Stats inputs for one local day. Every field adds across days, so a week, a
/// month or a year never decodes more than the days it has not seen yet.
struct HistoryDayRollup: Sendable {
    static let speedCap = 512

    let day, end: Int
    /// Built after the day ended. An unfinished day's running tasks become
    /// unconfirmed once it ends, so it is rebuilt then.
    let complete: Bool
    var tasks: [HistoryTaskRow] = []
    /// Task medians need every reply, even on a day whose Stats curve was thinned.
    struct Replies: Sendable {
        let main: Bool
        var samples: [(mode: HistorySpeed, speeds: [Float], times: [Float])] = []
    }
    var replies: [String: Replies] = [:]
    var cells: [HistoryRollupCell] = []
    var speeds: [HistoryModelKey: [HistorySpeedSample]] = [:]
    /// Observed weekly quota rise per local hour, for each quota with readings.
    var quota: [HistoryQuotaMeter: [HistoryQuotaBar]] = [:]
    /// What a point of each weekly quota was worth at the end of the day.
    var points: [HistoryQuotaMeter: HistoryQuotaPoint] = [:]
    var taskPrices = HistoryPrices()
    /// When each quota window first reached 100% this day, by quota and
    /// window length in minutes.
    var exhausted: [HistoryQuotaMeter: [Int: [Int]]] = [:]
    var cache: [HistoryCachePart] = []
    var providers = Set<AgentProvider>()
    var peak = 0

    init(day: Int, end: Int, complete: Bool) {
        self.day = day; self.end = end; self.complete = complete
    }
}

extension HistoryAnalytics {
    /// The rollup of this Day query's local day. The query must keep project
    /// names: presentation applies Hide Project Names later.
    func rollup() -> HistoryDayRollup {
        let range = current
        let day = calendar.startOfDay(for: range.lowerBound.historyDate).historyMS
        var result = HistoryDayRollup(day: day, end: bounds.end, complete: bounds.end <= clock)
        guard !range.isEmpty else { return result }
        let rows = taskRows { row, main, requests in
            var replies = HistoryDayRollup.Replies(main: main)
            // The row's counts tell us how many copies of its medians to put back.
            if requests.count > 1 {
                for request in requests {
                    guard let sample = HistoryRate.Sample(request) else { continue }
                    let mode = request.speed.known
                    let speed = mode == row.speedMode && sample.speed == row.rate.median ? nil : sample.speed
                    let time = mode == row.speedMode && sample.ttft == row.rate.ttftMS ? nil : sample.ttft
                    guard speed != nil || time != nil else { continue }
                    let index = replies.samples.firstIndex { $0.mode == mode } ?? replies.samples.count
                    if index == replies.samples.count {
                        replies.samples.append((mode, [], []))
                        if mode == row.speedMode {
                            if speed != nil { replies.samples[index].speeds.reserveCapacity(row.rate.samples) }
                            if time != nil { replies.samples[index].times.reserveCapacity(row.rate.ttftSamples) }
                        }
                    }
                    if let speed { replies.samples[index].speeds.append(Float(speed)) }
                    if let time { replies.samples[index].times.append(Float(time)) }
                }
            }
            if !main || !replies.samples.isEmpty { result.replies[row.id] = replies }
        }
        result.tasks = rows
        result.providers = Set(providers)
        let byRoot = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        struct Slot: Hashable { let key: HistoryGroupKey; let hour: Int }
        var indices: [Slot: Int] = [:]
        func hour(_ at: Int) -> Int { calendar.component(.hour, from: at.historyDate) }
        @discardableResult
        func add(_ key: HistoryGroupKey, at: Int, _ change: (inout HistoryRollupCell) -> Void) -> Int {
            let slot = Slot(key: key, hour: hour(at))
            let index = indices[slot] ?? result.cells.count
            if index == result.cells.count {
                indices[slot] = index
                result.cells.append(HistoryRollupCell(key: key, hour: slot.hour))
            }
            change(&result.cells[index])
            return index
        }
        func rowKey(_ row: HistoryTaskRow) -> HistoryGroupKey {
            .init(provider: row.provider, model: row.model, speedMode: row.speedMode, project: row.project, host: row.host,
                  delegated: row.origin == .delegated, transport: row.transport)
        }
        var spans: [String: [HistoryRange]] = [:]
        var samples: [HistoryModelKey: [HistorySpeedSample]] = [:]
        for item in work where item.intersects(range) {
            let s = item.segment
            let row = byRoot[item.root]
            let delegated = (row?.origin ?? s.origin) == .delegated
            func key(_ model: String?, _ mode: HistorySpeed = .standard) -> HistoryGroupKey {
                .init(provider: s.provider, model: model, speedMode: mode, project: row?.project ?? item.project, host: s.host,
                      delegated: delegated, transport: row?.transport ?? s.transport, subagent: s.session != item.root)
            }
            let cycles = weeklies(s.provider)
            for r in s.requests.values where range.contains(r.at) {
                let model = r.model ?? s.model
                let index = add(key(model, r.speed.known), at: r.at) { cell in
                    cell.usage.requests += 1
                    cell.usage.tokens.add(r.tokens)
                    cell.usage.api.add(pricing.value(r, provider: s.provider))
                    cell.usage.partial = cell.usage.partial || item.partial || !r.tokens.valid
                    if let cost = r.costNanoCNY { cell.usage.addCost(cost, model: model, currency: query.deepseekCurrency) }
                    else if s.provider == .deepseek { cell.usage.partial = true }
                    if let cost = r.creditMicros { cell.usage.credits = (cell.usage.credits ?? 0) + Double(cost) / 1e6 }
                    // A folder's work before the first reading, or on another
                    // account, took nothing of this quota.
                    if let point = cycles[HistoryQuotaMeter(s.provider, model: r.model)]?.point(at: r.at, scope: r.scope) {
                        cell.usage.share.add(pricing.share(r, provider: s.provider, point: point))
                    }
                }
                if let model, let sample = HistorySpeedSample(r, hour: hour(r.start ?? r.at), cell: index) {
                    samples[HistoryModelKey(provider: s.provider, model: model, speedMode: r.speed.known), default: []].append(sample)
                }
            }
            for tool in s.tools.values {
                guard let at = tool.start ?? tool.end, range.contains(at), let cost = tool.costNanoCNY else { continue }
                add(key(s.model), at: at) { $0.usage.addToolCost(cost, currency: query.deepseekCurrency) }
            }
            guard !item.accounting else { continue }
            spans[item.root, default: []] += item.running.compactMap { $0.overlap(range) }
        }
        // Task time is the union of each root's spans, split at local hours.
        var edges: [(Int, Int)] = []
        for (root, list) in spans {
            guard let row = byRoot[root] else { continue }
            let key = rowKey(row)
            for span in HistoryRange.union(list) {
                edges.append((span.lowerBound, 1)); edges.append((span.upperBound, -1))
                var from = span.lowerBound
                while from < span.upperBound {
                    let next = calendar.dateInterval(of: .hour, for: from.historyDate).map { $0.end.historyMS } ?? span.upperBound
                    let to = min(span.upperBound, max(next, from + 1))
                    add(key, at: from) { $0.usage.runningMS += to - from }
                    from = to
                }
            }
        }
        for row in rows {
            add(rowKey(row), at: row.start) { cell in
                cell.usage.tasks += 1
                cell.usage.partial = cell.usage.partial || row.usage.partial
            }
        }
        var active = 0
        for (_, delta) in edges.sorted(by: <) { active += delta; result.peak = max(result.peak, active) }
        for (key, unordered) in samples {
            let list = unordered.sorted { $0.order < $1.order }
            guard list.count > HistoryDayRollup.speedCap else { result.speeds[key] = list; continue }
            // Give small projects a sample before distributing the remaining
            // slots by volume, so filtering never drops a project's only reply.
            let folders = Dictionary(grouping: list) { sample in
                let key = result.cells[sample.cell].key
                return HistoryFolder(name: key.project ?? "", host: key.host)
            }
            var available = max(folders.count, HistoryDayRollup.speedCap), remaining = list.count
            result.speeds[key, default: []].reserveCapacity(available)
            for (_, replies) in folders.sorted(by: {
                ($0.value.count, $0.key.name, $0.key.host ?? "") < ($1.value.count, $1.key.name, $1.key.host ?? "")
            }) {
                let count = max(1, replies.count * available / remaining)
                let step = Double(replies.count) / Double(count)
                for i in 0..<count {
                    var sample = replies[Int((Double(i) + 0.5) * step)]
                    sample.weight = Float(step)
                    result.speeds[key, default: []].append(sample)
                }
                available -= count
                remaining -= replies.count
            }
        }
        var hours: [HistoryRange] = []
        var from = range.lowerBound
        while from < bounds.end {
            let next = calendar.dateInterval(of: .hour, for: from.historyDate).map { $0.end.historyMS } ?? bounds.end
            let to = min(bounds.end, max(next, from + 1))
            hours.append(from..<to)
            from = to
        }
        result.taskPrices = HistoryPrices(allowances).during(range)
        for allowance in allowances {
            if allowance.minutes == 10080 {
                result.quota[allowance.meter] = allowance.bars(hours.map { $0.clamped(to: range) }, keepingKnownShares: true)
                result.points[allowance.meter] = allowance.latest
            }
            // Only a rise to 100% counts, so a window that is still full from an earlier day is not counted again.
            let times = allowance.cycles.compactMap(\.exhausted).filter(range.contains)
            if !times.isEmpty { result.exhausted[allowance.meter, default: [:]][allowance.minutes] = times }
        }
        result.cache = cacheParts(in: range) { byRoot[$0.root]?.project ?? $0.project }
        return result
    }
}

/// Day rollups stay in memory for the recorder's lifetime. Each entry remembers
/// the revisions of the UTC shards it read; a write to any of them, an import,
/// pruning or Clear changes a revision and rebuilds that day on the next read.
final class HistoryRollupCache: @unchecked Sendable {
    struct Context: Equatable {
        let calendar: Calendar
        let pricing: String
        let deepseekCurrency: DeepSeekCurrency
        let scopes: [AgentProvider: String]
        let generation: String

        init(_ epoch: HistoryRecorder.Epoch, calendar: Calendar, pricing: HistoryPricing) {
            deepseekCurrency = epoch.deepseekCurrency
            self.calendar = calendar; self.pricing = pricing.revision; scopes = epoch.scopes; generation = epoch.generation
        }
    }
    struct Entry {
        let context: Context
        let revisions: [Int: UInt64]
        let prices: HistoryPrices
        let rollup: HistoryDayRollup
    }
    private let lock = NSLock()
    private var entries: [Int: Entry] = [:]
    private var shared: (context: Context, at: Int, backfills: Int, prices: HistoryPrices)?
    private var filled = 0

    /// How often logs of earlier times were read. An estimate that was begun
    /// before the last time lacks what they told.
    var backfills: Int { lock.withLock { filled } }
    func noteBackfill() { lock.withLock { filled += 1 } }
    func prices(_ context: Context) -> (at: Int, backfills: Int, prices: HistoryPrices)? {
        lock.withLock { shared.flatMap { $0.context == context ? ($0.at, $0.backfills, $0.prices) : nil } }
    }
    func store(_ prices: HistoryPrices, at: Int, backfills: Int, context: Context) {
        lock.withLock { shared = (context, at, backfills, prices) }
    }

    func entry(_ day: Int, context: Context) -> Entry? {
        lock.withLock { entries[day].flatMap { $0.context == context ? $0 : nil } }
    }
    func lookup(_ day: Int, context: Context, now: Int, prices: HistoryPrices, revision: (Int) -> UInt64) -> HistoryDayRollup? {
        guard let entry = entry(day, context: context), entry.prices == prices,
              entry.rollup.complete || now < entry.rollup.end,
              entry.revisions.allSatisfy({ revision($0.key) == $0.value }) else { return nil }
        return entry.rollup
    }
    func store(_ rollup: HistoryDayRollup, context: Context, prices: HistoryPrices, revisions: [Int: UInt64]) {
        lock.lock(); defer { lock.unlock() }
        entries[rollup.day] = Entry(context: context, revisions: revisions, prices: prices, rollup: rollup)
        // Retention bounds the days, but a time zone change leaves stale keys.
        if entries.count > 800 {
            let stale = entries.filter { $0.value.context != context }.keys
            for key in stale { entries[key] = nil }
        }
    }
    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
        shared = nil
    }
}

extension HistoryRecorder {
    /// The whole local days overlapping an interval, oldest first.
    static func localDays(_ interval: DateInterval, calendar: Calendar) -> [DateInterval] {
        var days: [DateInterval] = []
        var start = calendar.startOfDay(for: interval.start)
        while start < interval.end, days.count < 1200 {
            guard let day = calendar.dateInterval(of: .day, for: start) else { break }
            days.append(day)
            start = day.end
        }
        return days
    }

    /// Only whole days and today so far can reuse the day cache.
    /// A cold day reads its UTC shards, the quota readings and usage beside
    /// them, and adjacent shards for a turn across midnight.
    func rollups(in interval: DateInterval, now: Date, calendar: Calendar,
                 epoch expected: Epoch) async throws -> [HistoryDayRollup] {
        let pricing = try HistoryPricing.current()
        let context = HistoryRollupCache.Context(expected, calendar: calendar, pricing: pricing)
        let shared = try await prices(now: now, calendar: calendar, context: context)
        let floor = HistoryStore.day(now.historyMS) - (expected.retention.rawValue - 1) * HistoryShard.span
        var result: [HistoryDayRollup] = []
        for day in Self.localDays(interval, calendar: calendar) {
            try Task.checkCancellation()
            let start = day.start.historyMS, end = day.end.historyMS
            // Imported days can precede the recording boundary; retention cannot.
            guard end > floor, start <= now.historyMS else { continue }
            let first = HistoryStore.day(start), last = HistoryStore.day(end - 1), span = HistoryShard.span
            let prices = shared.during(start..<end)
            let revisions = await dayRevisions(Array(stride(from: first - Self.quotaReach * span, through: last + Self.quotaReach * span, by: span)))
            let whole = interval.start <= day.start && interval.end >= min(day.end, now)
            if whole, let cached = rollupCache.lookup(start, context: context, now: now.historyMS, prices: prices,
                                                      revision: { revisions[$0] ?? self.unknownRevision }) {
                result.append(cached)
                continue
            }
            let loaded = try await rollupParts(day, calendar: calendar, pricing: pricing, epoch: expected)
            var query = HistoryQuery(.day, anchor: day.start, deepseekCurrency: expected.deepseekCurrency)
            if !whole { query.clip = max(start, interval.start.historyMS)..<min(end, interval.end.historyMS) }
            let data = HistoryAnalytics(days: loaded.days, query: query, now: now,
                                        calendar: calendar, pricing: pricing, since: expected.since, earlier: loaded.earlier, prices: prices)
            let rollup = data.rollup()
            if whole {
                let beside = first - span...last + span
                rollupCache.store(rollup, context: context, prices: prices, revisions: revisions.filter { beside.contains($0.key) || loaded.keys.contains($0.key) })
            }
            result.append(rollup)
        }
        try await checkEpoch(expected)
        return result
    }

    private var unknownRevision: UInt64 { .max }

    func dayRevisions(_ keys: [Int]) async -> [Int: UInt64] {
        await withCheckedContinuation { next in
            queue.async { next.resume(returning: self.store.revisions(keys)) }
        }
    }

    // The task parts, plus the quota readings, gaps and usage beside them: the
    // first rise of a day reports everything since the reading before it, and
    // the first reading after a day what was used since its last one. While
    // this Mac slept or was away, that can be days off.
    private func rollupParts(_ day: DateInterval, calendar: Calendar, pricing: HistoryPricing, epoch: Epoch) async throws
        -> (days: [HistoryDay], earlier: [HistoryQuotaMeter: [HistoryCharge]], keys: Set<Int>) {
        let loaded = try await loadTaskParts(in: day, calendar: calendar, revision: pricing.revision, epoch: epoch)
        let start = day.start.historyMS, end = day.end.historyMS, span = HistoryShard.span
        var keys = loaded.keys, context: [HistoryDay] = [], charges: [HistoryQuotaMeter: [HistoryCharge]] = [:]
        var first: [AgentProvider: Int] = [:], last: [AgentProvider: Int] = [:]
        func note(_ part: HistoryDay) {
            for q in part.quota where q.serviceWide {
                first[q.provider] = min(q.at, first[q.provider] ?? q.at)
                last[q.provider] = max(q.at, last[q.provider] ?? q.at)
            }
        }
        loaded.days.forEach(note)
        func load(_ key: Int) async throws {
            guard keys.insert(key).inserted else { return }
            let range = DateInterval(start: key.historyDate, duration: 86_400)
            let snapshot = try await visitDays(in: range, calendar: calendar, pricingRevision: pricing.revision) { _, parts, _ in
                var part = HistoryDay.joinedImports(parts)
                note(part)
                for s in part.segments.values where epoch.scopes[s.provider] != nil {
                    for r in s.requests.values {
                        charges[HistoryQuotaMeter(s.provider, model: r.model), default: []].append(HistoryCharge(r, provider: s.provider, pricing: pricing))
                    }
                }
                part.segments.removeAll()
                context.append(part)
            }
            guard snapshot == epoch else { throw CancellationError() }
        }
        // Imported days before the recording have next to no readings.
        let reach = epoch.scopes.isEmpty ? 0 : start < epoch.since ? 1 : Self.quotaReach
        for n in 0..<reach where n == 0 || first.isEmpty || first.values.contains(where: { $0 >= start }) {
            try await load(HistoryStore.day(start) - (n + 1) * span)
        }
        for n in 0..<reach where last.values.contains(where: { $0 < end - 1_200_000 }) {
            try await load(HistoryStore.day(end - 1) + (n + 1) * span)
        }
        return (context + loaded.days, charges, keys)
    }
    /// How many days away a day's rollup looks for quota readings.
    private static let quotaReach = 7
}
