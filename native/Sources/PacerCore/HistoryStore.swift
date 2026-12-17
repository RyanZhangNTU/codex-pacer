import Foundation

/// Relative operations in a private directory. Implementations must reject links,
/// non-owned files and non-regular files and replace atomically with owner-only access.
package protocol HistoryStorage: Sendable {
    func prepare() throws
    func names() throws -> Set<String>
    func read(_ name: String) throws -> Data
    func replace(_ name: String, with bytes: Data) throws
    func remove(_ name: String) throws
}

package struct HistoryStatus: Sendable {
    package var retention: HistoryRetention = .year
    package var since = 0
    package var damaged = 0
    package var newer = false
    package var unsaved = false
    package var revision: UInt64 = 0
}

/// Serialized by HistoryRecorder. File names form the recoverable UTC day index.
/// One day can have several parts. Sealed parts are immutable.
final class HistoryStore {
    private struct Manifest: Codable {
        let version: Int
        let since: Int
        let retention: HistoryRetention
        let generation: String
    }
    private let files: any HistoryStorage
    private(set) var status = HistoryStatus()
    private(set) var key: HistoryKey?
    private var generation = ""
    private var index: [Int: [Int]] = [:]
    private var active: [Int: HistoryDay] = [:]
    private var dirty = Set<Int>()
    private var changes = 0
    private var flushed = 0
    private var lastPrune = 0
    private var quarantined = Set<String>()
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
        let manifest = Manifest(version: 1, since: since, retention: retention, generation: generation)
        try files.replace(Self.manifest, with: JSONEncoder().encode(manifest))
        status.since = since; status.retention = retention; self.generation = generation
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
            for (g, day, part) in entries {
                if g == generation { index[day, default: []].append(part) }
                else {
                    // Finish removal after an interrupted Clear. Skip files from unknown versions.
                    let old = "\(g)-\(day)-\(part).json"
                    if let bytes = try? files.read(old),
                       let h = try? JSONDecoder().decode(HistoryShard.Header.self, from: bytes), h.version == 1 {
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
                guard entries.isEmpty else { throw HistoryShard.Failure.unavailable }
                secret = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
                try files.replace(Self.secret, with: secret)
            }
            key = HistoryKey(secret: secret)
            flushed = now
            prune(now: now)
        } catch { status.unsaved = true; blocked = true }
    }

    private func read(_ day: Int, part: Int) -> HistoryDay? {
        let name = path(day, part)
        guard !quarantined.contains(name) else { return nil }
        do {
            let data = try files.read(name)
            do { return try HistoryShard.decode(data, base: day) }
            catch HistoryShard.Failure.newer { status.newer = true }
            catch { status.damaged += 1 }
            // Logical quarantine: leave the bytes untouched, exclude from the index of writable parts.
            quarantined.insert(name)
        } catch { status.unsaved = true }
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
    }

    var needsFlush: Bool { changes >= 512 && changes.isMultiple(of: 512) }
    func maintain(now: Int) {
        if !dirty.isEmpty && now - flushed >= 300_000 { flush(now: now) }
        if Self.day(now) != lastPrune { prune(now: now) }
    }
    func flush(now: Int) {
        guard !blocked, !dirty.isEmpty else { return }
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
    private func prune(now: Int) {
        lastPrune = Self.day(now)
        let cutoff = lastPrune - (status.retention.rawValue - 1) * HistoryShard.span
        for day in Array(index.keys) where day < cutoff {
            var remaining: [Int] = []
            for part in index[day] ?? [] {
                let name = path(day, part)
                do {
                    // Automatic retention must not remove a newer schema.
                    let bytes = try files.read(name)
                    if let h = try? JSONDecoder().decode(HistoryShard.Header.self, from: bytes), h.version > 1 {
                        status.newer = true; remaining.append(part); continue
                    }
                    try files.remove(name)
                } catch { remaining.append(part); status.unsaved = true }
            }
            index[day] = remaining.isEmpty ? nil : remaining
            dirty.remove(day); active[day] = nil; status.revision &+= 1
        }
    }

    func clear(now: Int) throws {
        guard !blocked else { throw HistoryShard.Failure.unavailable }
        let names = try files.names()
        // Commit the new epoch first. A crash during removal can never make the old rows current.
        try save(since: now, retention: status.retention, generation: Self.newGeneration())
        active.removeAll(); index.removeAll(); dirty.removeAll(); quarantined.removeAll()
        status.damaged = 0; status.revision &+= 1; changes = 0; flushed = now
        var failed = false
        for name in names where Self.components(name) != nil || name == "damaged-manifest" {
            do { try files.remove(name) } catch { failed = true }
        }
        status.unsaved = failed
        if failed { throw HistoryShard.Failure.unavailable }
    }

    func snapshots(from: Int, until: Int) -> [HistoryDay] {
        var result: [HistoryDay] = []
        for day in index.keys.sorted() where day < until && day + HistoryShard.span > from {
            for part in index[day] ?? [] {
                let pending = part == index[day]?.last ? active[day] : nil
                if let shard = pending ?? read(day, part: part) { result.append(shard) }
            }
        }
        return result
    }
}
