import Foundation

/// Relative operations in a private directory. Implementations must reject links,
/// non-owned files and non-regular files and replace atomically with owner-only access.
package protocol HistoryStorage: Sendable {
    func withImportBatch(_ body: () throws -> Void) rethrows
    func prepare() throws
    func names() throws -> Set<String>
    func read(_ name: String) throws -> Data
    func replace(_ name: String, with bytes: Data) throws
    func remove(_ name: String) throws
}

extension HistoryStorage {
    package func withImportBatch(_ body: () throws -> Void) rethrows { try body() }
}

package struct HistoryStatus: Sendable {
    package var retention: HistoryRetention = .year
    package var since = 0
    package var damaged = 0
    package var newer = false
    package var unsaved = false
    package var revision: UInt64 = 0

    package var issue: String? {
        if unsaved { return "unsaved" }
        if newer { return "newer" }
        return damaged > 0 ? "damaged" : nil
    }
}

/// How far one service's logs on this Mac are recorded.
struct HistoryLocalPosition: Codable, Equatable, Sendable {
    /// The time between two readers.
    struct Pause: Codable, Equatable, Sendable {
        let stop, start: Int
        /// This Mac slept and used nothing.
        let asleep: Bool
    }
    /// The digest of the home whose logs these are.
    var home: String
    /// Recorded from `since` through `through`, apart from the pauses.
    private(set) var since: Int
    var through: Int
    /// Nobody follows them after `through`: the module is off or reads another home.
    var off = false
    /// The pauses still to be read and the number of unsuccessful attempts.
    private(set) var pauses: [Pause] = []
    var tries = 0
    /// Neither recorded nor read later.
    private(set) var lost: [Range<Int>] = []

    init(home: String, at now: Int) { self.home = home; since = now; through = now }
    mutating func resume(at now: Int, asleep: Bool) {
        guard through < now else { return }
        pauses.append(.init(stop: through, start: now, asleep: asleep))
        through = now
    }
    mutating func read() { pauses.removeAll(); tries = 0 }
    /// What the logs say of the pauses before `time` is not read any more.
    mutating func lose(before time: Int = .max) {
        var kept: [Pause] = []
        for pause in pauses {
            let end = min(pause.start, time)
            if pause.stop < end, !pause.asleep { lost.append(pause.stop..<end); since = end }
            if pause.start > time { kept.append(.init(stop: max(pause.stop, time), start: pause.start, asleep: pause.asleep)) }
        }
        lost = Array(HistoryRange.union(lost).suffix(256))
        pauses = kept
        if kept.isEmpty { tries = 0 }
    }
}

/// How far each reader's logs are recorded, so that the next one goes on where
/// the last one stopped.
struct HistoryResume: Codable, Equatable, Sendable {
    /// Recorded without a break from `since`, and stored through `through`.
    struct Point: Codable, Equatable, Sendable {
        var since: Int
        var through: Int
    }
    var points: [String: Point] = [:]
    /// The identity a machine was first recorded under, by the digest of each
    /// name or route that has reached it.
    var hosts: [String: String] = [:]
    /// This Mac's own logs, by service.
    var local: [String: HistoryLocalPosition] = [:]

    mutating func bound() {
        while points.count > 64, let oldest = points.min(by: { $0.value.through < $1.value.through }) { points[oldest.key] = nil }
        while hosts.count > 256, let first = hosts.keys.min() { hosts[first] = nil }
    }
}

extension HistoryResume {
    /// A reader without a position starts afresh, so one that another version
    /// wrote differently must not cost the manifest.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        points = (try? values.decode([String: Point].self, forKey: .points)) ?? [:]
        hosts = (try? values.decode([String: String].self, forKey: .hosts)) ?? [:]
        local = (try? values.decode([String: HistoryLocalPosition].self, forKey: .local)) ?? [:]
    }
}

struct HistoryCacheContext: Equatable, Sendable {
    let calendar: Calendar
    let pricingRevision: String
    /// The verified account of each service.
    let scopes: [AgentProvider: String]
}

/// Serialized by HistoryRecorder. File names form the recoverable UTC day index.
/// One day can have several parts. Sealed parts are immutable.
final class HistoryStore {
    private struct Manifest: Codable {
        let version: Int
        let since: Int
        let retention: HistoryRetention
        let generation: String
        var live: [String: Int]?
        var resume: HistoryResume?
    }
    let files: any HistoryStorage
    private(set) var live: [String: Int] = [:]
    private(set) var resume = HistoryResume()
    /// The recorder's reading positions once everything up to now is stored.
    var positions: (Int) -> HistoryResume? = { _ in nil }
    private var imported: [Int: Set<String>] = [:]
    private var hasCheckpoint = false
    private var checkpointName: String { "import." + generation + ".checkpoints" }
    func checkpoint() throws -> Data? { try hasCheckpoint ? files.read(checkpointName) : nil }
    func saveCheckpoint(_ data: Data) throws {
        try files.replace(checkpointName, with: data)
        hasCheckpoint = true
    }

    func bind(_ provider: AgentProvider, at: Int) {
        guard !blocked, live[provider.rawValue] == nil else { return }
        live[provider.rawValue] = at
        do { try save(since: status.since, retention: status.retention, generation: generation) }
        catch { status.unsaved = true }
    }
    func releaseCache() { decoded.removeAll() }
    /// In-memory write counters of UTC days. A day without a write since
    /// launch reads as zero until something changes it.
    func revisions(_ days: [Int]) -> [Int: UInt64] {
        Dictionary(days.map { ($0, dayRevision[$0] ?? 0) }, uniquingKeysWith: { first, _ in first })
    }
    // The importer obtains one immutable value or one encoded part at a
    // time. A cold decode must not block live submissions on this queue.
    var liveParts: [(Int, Int)] {
        index.flatMap { day, parts in parts.map { (day, $0) } }
    }
    func livePart(_ day: Int, part: Int) -> (HistoryDay?, Data?) {
        if index[day]?.last == part, let value = active[day] { return (value, nil) }
        return (nil, try? files.read(path(day, part)))
    }

    /// One day as a reader beside the recorder's queue takes it: its parts,
    /// or their bytes to be decoded there.
    func parts(_ day: Int) -> [(live: Bool, value: HistoryDay?, data: Data?)] {
        importParts(day).map { (false, nil, try? files.read($0)) } + (index[day] ?? []).map {
            let (value, data) = livePart(day, part: $0)
            return (true, value, data)
        }
    }

    // Immutable import parts never compete with the live day's writable tail.
    func publishImport(_ bytes: Data, day: Int, name: String) throws {
        guard !blocked, day >= lastPrune - (status.retention.rawValue - 1) * HistoryShard.span else { return }
        try files.replace(name, with: bytes)
        imported[day, default: []].insert(name)
        status.revision &+= 1
        dayRevision[day] = status.revision
        decoded[day] = nil
    }

    var importDays: [Int] { imported.keys.sorted() }
    func importParts(_ day: Int) -> [String] { (imported[day] ?? []).sorted() }

    func retireImport(_ name: String, day: Int, replacedBy replacement: String) throws {
        guard name != replacement, imported[day]?.contains(replacement) == true,
              imported[day]?.contains(name) == true else { return }
        try files.remove(name)
        imported[day]?.remove(name)
    }

    private func importDay(_ name: String) -> Int? {
        let fields = name.split(separator: ".")
        guard fields.count == 4, fields[0] == "import", fields[1] == generation,
              let day = Int(fields[2]), (0...253_402_300_799_999).contains(day), day == Self.day(day) else { return nil }
        return day
    }
    private(set) var status = HistoryStatus()
    private(set) var key: HistoryKey?
    private(set) var generation = ""
    private var index: [Int: [Int]] = [:]
    private var active: [Int: HistoryDay] = [:]
    private var dirty = Set<Int>()
    private struct CachedDay {
        let revision: UInt64
        let context: HistoryCacheContext
        let parts: [HistoryDay]
        var access: UInt64
    }
    private var dayRevision: [Int: UInt64] = [:]
    private var decoded: [Int: CachedDay] = [:]
    private var access: UInt64 = 0
    private var changes = 0
    private var flushed = 0
    private var lastPrune = 0
    private var quarantined = [String: HistoryShard.Failure]()
    private var readFailed = false
    private var blocked = false
    private static let manifest = "manifest.json", secret = "key-v1.bin"
    init(_ storage: any HistoryStorage) { files = storage }

    static func day(_ at: Int) -> Int { at / HistoryShard.span * HistoryShard.span }
    private func path(_ day: Int, _ part: Int) -> String { "\(generation)-\(day)-\(part).json" }
    private static func components(_ name: String) -> (String, Int, Int)? {
        guard name.hasSuffix(".json") else { return nil }
        let parts = name.dropLast(5).split(separator: "-")
        guard parts.count == 3, parts[0].count == 32, parts[0].allSatisfy(\.isHexDigit),
              let day = Int(parts[1]), (0...253_402_300_799_999).contains(day), day == Self.day(day),
              let part = Int(parts[2]), (0...65535).contains(part), name == "\(parts[0])-\(day)-\(part).json" else { return nil }
        return (String(parts[0]), day, part)
    }
    private static func newGeneration() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "") }
    private func save(since: Int, retention: HistoryRetention, generation: String) throws {
        let same = generation == self.generation
        let manifest = Manifest(version: 1, since: since, retention: retention, generation: generation,
                                live: same ? live : [:], resume: same ? resume : nil)
        try files.replace(Self.manifest, with: JSONEncoder().encode(manifest))
        live = manifest.live ?? [:]; resume = manifest.resume ?? .init()
        status.since = since; status.retention = retention; self.generation = generation
        if dirty.isEmpty { status.unsaved = false }
    }

    func open(now: Int) {
        do {
            try files.prepare()
            let names = try files.names()
            let entries = names.compactMap(Self.components)
            if names.contains(Self.manifest) {
                let data = try files.read(Self.manifest)
                if let header = try? JSONDecoder().decode(HistoryShard.Header.self, from: data), header.version > 1 {
                    blocked = true; status.newer = true; return
                }
                if let m = try? JSONDecoder().decode(Manifest.self, from: data), m.version == 1,
                   (1...253_402_300_799_999).contains(m.since), m.generation.count == 32, m.generation.allSatisfy(\.isHexDigit) {
                    generation = m.generation; status.since = m.since; status.retention = m.retention
                    live = m.live ?? [:]; resume = m.resume ?? .init()
                } else {
                    try files.replace("damaged-manifest", with: data)
                    status.damaged += 1
                }
            }
            if generation.isEmpty {
                // Ambiguous generations can follow an interrupted Clear. Never resurrect an old one.
                let prior = Set(entries.map { $0.0 })
                let recovered = prior.count == 1 ? prior.first : nil
                try save(since: recovered == nil ? now : entries.map { $0.1 }.min() ?? now,
                         retention: .year, generation: recovered ?? Self.newGeneration())
            }
            // A lost installation key makes every old identity unmatchable. Commit
            // the new epoch before deleting any old data or installing a fresh key.
            if !names.contains(Self.secret), !entries.isEmpty || names.contains(where: { $0.hasPrefix("import.") }) {
                try save(since: now, retention: status.retention, generation: Self.newGeneration())
            }
            hasCheckpoint = names.contains(checkpointName)
            for name in names where name.hasPrefix("import.") || name.hasPrefix("stage.") {
                if let day = importDay(name) { imported[day, default: []].insert(name) }
                else if !name.contains("." + generation + ".") { try? files.remove(name) }
            }
            for (g, day, part) in entries {
                if g == generation { index[day, default: []].append(part) }
                else {
                    // Finish removal after an interrupted Clear. Skip files from unknown versions.
                    let old = "\(g)-\(day)-\(part).json"
                    if let bytes = try? files.read(old),
                       let h = try? JSONDecoder().decode(HistoryShard.Header.self, from: bytes), (1...HistoryShard.version).contains(h.version) {
                        try? files.remove(old)
                    }
                }
            }
            for day in index.keys { index[day]?.sort() }
            let secret: Data
            if names.contains(Self.secret) {
                secret = try files.read(Self.secret)
                guard secret.count == 32 else { throw HistoryShard.Failure.corrupt }
            } else {
                secret = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
                try files.replace(Self.secret, with: secret)
            }
            key = HistoryKey(secret: secret)
            flushed = now
            prune(now: now)
        } catch { status.unsaved = true; blocked = true }
    }

    private func read(_ day: Int, part: Int) -> HistoryDay? {
        read(day, name: path(day, part))
    }
    private func read(_ day: Int, name: String) -> HistoryDay? {
        guard quarantined[name] == nil else { return nil }
        guard let data = try? files.read(name) else { readFailed = true; return nil }
        // Logical quarantine: leave the bytes untouched, exclude from the index of writable parts.
        do { return try HistoryShard.decode(data, base: day) }
        catch HistoryShard.Failure.newer { status.newer = true; quarantined[name] = .newer }
        catch { status.damaged += 1; quarantined[name] = .corrupt }
        return nil
    }

    func edit(_ day: Int, _ body: (inout HistoryDay) -> Void) {
        guard !blocked, key != nil else { return }
        if active[day] == nil {
            if let last = index[day]?.last, let shard = read(day, part: last) {
                active[day] = shard
            } else {
                let part = (index[day]?.last ?? -1) + 1
                guard part <= 65535 else { status.unsaved = true; return }
                index[day, default: []].append(part)
                active[day] = HistoryDay()
            }
        }
        body(&active[day]!)
        dirty.insert(day); changes += 1; status.revision &+= 1
        dayRevision[day] = status.revision
        decoded[day] = nil
    }

    var needsFlush: Bool { changes >= 512 && changes.isMultiple(of: 512) }
    func maintain(now: Int) {
        if !dirty.isEmpty && now - flushed >= 300_000 { flush(now: now) }
        if Self.day(now) != lastPrune { prune(now: now) }
    }
    func flush(now: Int) {
        guard !blocked else { return }
        if !dirty.isEmpty { write(now: now) }
        // A position follows the parts it describes: after a crash in between,
        // a host's last minutes are only read once more.
        guard dirty.isEmpty, let next = positions(now), next != resume else { return }
        let previous = resume
        resume = next
        do { try save(since: status.since, retention: status.retention, generation: generation) }
        catch { resume = previous; status.unsaved = true }
    }
    private func write(now: Int) {
        for day in dirty.sorted() {
            guard let shard = active[day], let part = index[day]?.last else { continue }
            do {
                let data = try HistoryShard.encode(shard, base: day)
                try files.replace(path(day, part), with: data)
                dirty.remove(day)
                if data.count >= 1_048_576 {
                    // Roll over without leaving a partial file if writing the next part fails.
                    guard part < 65535 else { status.unsaved = true; continue }
                    index[day]?.append(part + 1); active[day] = HistoryDay()
                }
            } catch { status.unsaved = true }
        }
        if dirty.isEmpty { changes = 0; flushed = now; status.unsaved = false }
        active = active.filter { dirty.contains($0.key) || $0.key >= Self.day(now) - HistoryShard.span }
    }

    func setRetention(_ retention: HistoryRetention, now: Int) throws {
        guard !blocked else { throw HistoryShard.Failure.unavailable }
        try save(since: status.since, retention: retention, generation: generation)
        prune(now: now)
    }
    private func removeShard(_ name: String) throws {
        try files.remove(name)
        switch quarantined.removeValue(forKey: name) {
        case .corrupt: status.damaged -= 1
        case .newer: status.newer = quarantined.values.contains(.newer)
        default: break
        }
    }
    private func prune(now: Int) {
        lastPrune = Self.day(now)
        let cutoff = lastPrune - (status.retention.rawValue - 1) * HistoryShard.span
        for day in Array(imported.keys) where day < cutoff {
            for name in imported[day] ?? [] {
                do { try removeShard(name); imported[day]?.remove(name) }
                catch { continue }
            }
            if imported[day]?.isEmpty == true { imported[day] = nil }
            decoded[day] = nil; status.revision &+= 1
        }
        for day in Array(index.keys) where day < cutoff {
            var remaining: [Int] = []
            for part in index[day] ?? [] {
                let name = path(day, part)
                do {
                    // Automatic retention must not remove a newer schema.
                    let bytes = try files.read(name)
                    if let h = try? JSONDecoder().decode(HistoryShard.Header.self, from: bytes), h.version > HistoryShard.version {
                        status.newer = true; quarantined[name] = .newer; remaining.append(part); continue
                    }
                    try removeShard(name)
                } catch { remaining.append(part) }
            }
            index[day] = remaining.isEmpty ? nil : remaining
            dirty.remove(day); active[day] = nil; status.revision &+= 1
            dayRevision[day] = nil; decoded[day] = nil
        }
    }

    func clear(now: Int) throws {
        guard !blocked else { throw HistoryShard.Failure.unavailable }
        let names = try files.names()
        // Commit the new epoch first. A crash during removal can never make the old rows current.
        try save(since: now, retention: status.retention, generation: Self.newGeneration())
        hasCheckpoint = false
        dayRevision.removeAll(); decoded.removeAll()
        active.removeAll(); index.removeAll(); imported.removeAll(); dirty.removeAll(); quarantined.removeAll()
        status.damaged = 0; status.newer = false; status.revision &+= 1; changes = 0; flushed = now
        var failed = false
        for name in names where Self.components(name) != nil || name == "damaged-manifest" || name.hasPrefix("import.") || name.hasPrefix("stage.") {
            do { try files.remove(name) } catch { failed = true }
        }
        status.unsaved = false
        if failed { throw HistoryShard.Failure.unavailable }
    }

    // Only user queries populate this cache. Maintenance, recovery and appends
    // always validate the actual on-disk bytes.
    func dayKeys(from: Int, until: Int) -> [Int] {
        Set(index.keys).union(imported.keys).filter { $0 < until && $0 + HistoryShard.span > from }.sorted()
    }

    func records(from: Int, until: Int, context: HistoryCacheContext) -> [HistoryDay] {
        records(days: dayKeys(from: from, until: until), context: context)
    }

    func records(days: [Int], context: HistoryCacheContext) -> [HistoryDay] {
        var result: [HistoryDay] = []
        for day in days {
            access &+= 1
            let revision = dayRevision[day] ?? 0
            if let cached = decoded[day], cached.revision == revision, cached.context == context {
                decoded[day]?.access = access
                result += cached.parts
                continue
            }
            readFailed = false
            var parts = snapshots(from: day, until: day + HistoryShard.span)
            let recorded = live[AgentProvider.codex.rawValue] ?? .max
            for i in parts.indices {
                parts[i].quota.removeAll { context.scopes[$0.provider] != $0.scope }
                for (id, segment) in parts[i].segments {
                    let account = context.scopes[segment.provider]
                    for (request, row) in segment.requests where row.scope != account {
                        // Usage recorded while no account was verified counts
                        // toward the current one, also if it was read later. A
                        // Codex import from before the recording is linked by its
                        // rate limits instead, so without a link it stays out.
                        let unlinked = row.imported && segment.provider == .codex && row.at < recorded
                        parts[i].segments[id]?.requests[request]?.scope = row.scope == nil && !unlinked ? account : nil
                    }
                }
            }
            if !parts.isEmpty, !readFailed, !status.unsaved {
                decoded[day] = CachedDay(revision: revision, context: context, parts: parts, access: access)
                // A month of tool-heavy days can occupy tens of MB decoded.
                // Keep a small working set for the day/task navigation path.
                if decoded.count > 3, let oldest = decoded.min(by: { $0.value.access < $1.value.access }) {
                    decoded[oldest.key] = nil
                }
            }
            result += parts
        }
        return result
    }

    func snapshots(from: Int, until: Int) -> [HistoryDay] {
        var result: [HistoryDay] = []
        var day = Self.day(from)
        while day < until {
            defer { day += HistoryShard.span }
            let parts = importParts(day).compactMap { read(day, name: $0) }
            if !parts.isEmpty { result.append(HistoryDay.joinedImports(parts)) }
            result += liveDays(from: day, until: day + 1)
        }
        return result
    }
    /// Without what was read from logs later, which has neither gaps nor readings of the meter.
    func liveDays(from: Int, until: Int) -> [HistoryDay] {
        stride(from: Self.day(from), to: until, by: HistoryShard.span).flatMap { day in
            (index[day] ?? []).compactMap { part in (part == index[day]?.last ? active[day] : nil) ?? read(day, part: part) }
        }
    }
}
