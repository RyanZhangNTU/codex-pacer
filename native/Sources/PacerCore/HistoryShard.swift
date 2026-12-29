import Foundation

/// Integer columns are frozen by version. IDs, labels and model names are interned
/// once per shard. Times are relative to UTC midnight, -1 denotes a missing count.
struct HistoryShard {
    static let version = 5
    static let span = 86_400_000
    static let maximum = 2 * 1024 * 1024
    enum Failure: Error { case corrupt, newer, oversized, unavailable }
    struct Header: Decodable { let version: Int }
    /// Zig-zag varints keep short timestamps, counts, flags and references small.
    /// Each column group is one base64 JSON value. Bound expansion before allocating rows.
    private struct Rows: Codable, Sequence {
        var values: [[Int]] = []
        init() {}
        mutating func append(_ row: [Int]) { values.append(row) }
        func makeIterator() -> IndexingIterator<[[Int]]> { values.makeIterator() }

        func encode(to encoder: Encoder) throws {
            var bytes = Data()
            for row in values {
                bytes.append(UInt8(row.count))
                for value in row {
                    var bits = UInt(bitPattern: (value << 1) ^ (value >> 63))
                    while bits >= 128 {
                        bytes.append(UInt8(bits & 127) | 128)
                        bits >>= 7
                    }
                    bytes.append(UInt8(bits))
                }
            }
            var container = encoder.singleValueContainer()
            try container.encode(bytes)
        }

        init(from decoder: Decoder) throws {
            let data = try decoder.singleValueContainer().decode(Data.self)
            var i = 0
            while i < data.count {
                let length = Int(data[i]); i += 1
                guard (2...22).contains(length), values.count < 65536 else { throw Failure.corrupt }
                var row: [Int] = []
                row.reserveCapacity(length)
                for _ in 0..<length {
                    var bits: UInt = 0, shift = 0
                    while true {
                        guard i < data.count, shift < 63 || (shift == 63 && data[i] == 1) else { throw Failure.corrupt }
                        let byte = data[i]; i += 1
                        bits |= UInt(byte & 127) << shift
                        if byte < 128 { break }
                        shift += 7
                    }
                    row.append(Int(bits >> 1) ^ -Int(bits & 1))
                }
                values.append(row)
            }
        }
    }
    private struct Wire: Codable {
        // Use the oldest version that can read every row in this part.
        var version = 3
        // Import parts are separate from live parts. Their windows supply
        // speeds the same way live windows do.
        var importWindows: Bool?
        // Replies among live ones that were read later from a host's logs.
        var recovered: [String]?
        var reasoning: [String: Int]?
        var evidenceEnds: [String: [Int]]?
        // Gaps of a turn that a later read of the host's logs covered.
        var filled: [String: [Int]]?
        // Gaps that lost part of a service's record, by service.
        var skips: [String: [Int]]?
        // Breaks of a service's record that a later read of its logs covered.
        var filledBreaks: [String: [Int]]?
        var strings = [""]
        var segments = Rows()
        var marks = Rows()
        var requests = Rows()
        var tools = Rows()
        var compactions = Rows()
        var quota = Rows()
        var gaps = Rows()
    }

    static func encode(_ day: HistoryDay, base: Int) throws -> Data {
        var wire = Wire(), table: [String: Int] = [:]
        func index(_ value: String?) -> Int {
            guard let value else { return 0 }
            if let n = table[value] { return n }
            let n = wire.strings.count
            table[value] = n; wire.strings.append(value)
            return n
        }
        func time(_ value: Int?) -> Int { value.map { $0 - base } ?? Int.min }
        for s in day.segments.values {
            let id = index(s.id)
            wire.segments.append([id, index(s.session), index(s.provider.rawValue), index(s.parent), index(s.host),
                                  index(s.project), index(s.model), time(s.start), time(s.last), s.partial ? 1 : 0,
                                  s.continuation ? 1 : 0, s.context ?? -1, s.capacity ?? -1, time(s.contextAt),
                                  s.origin == .delegated ? 1 : 0, s.transport.rawValue])
            for m in s.marks { wire.marks.append([id, time(m.at), m.state.rawValue]) }
            let stops = s.marks.filter(\.evidenceEnd).map(\.at)
            if !stops.isEmpty {
                if wire.evidenceEnds == nil { wire.evidenceEnds = [:] }
                wire.evidenceEnds?[s.id] = stops
            }
            if !s.filled.isEmpty {
                if wire.filled == nil { wire.filled = [:] }
                wire.filled?[s.id] = s.filled.sorted()
            }
            for r in s.requests.values {
                if r.imported, s.host == nil { wire.importWindows = true }
                else if r.imported {
                    if wire.recovered == nil { wire.recovered = [] }
                    wire.recovered?.append(r.id)
                }
                if let n = r.tokens.reasoning {
                    if wire.reasoning == nil { wire.reasoning = [:] }
                    wire.reasoning?[r.id] = n
                }
                let t = r.tokens
                var row = [id, index(r.id), time(r.at), index(r.model), t.input ?? -1, t.read ?? -1, t.write ?? -1]
                row += [t.write5m ?? -1, t.write1h ?? -1, t.output ?? -1, r.speed.rawValue,
                        r.start.map { r.at - $0 } ?? Int.min, r.end.map { r.at - $0 } ?? Int.min]
                row += [r.ttft ?? -1, r.timing.rawValue, r.firstOutput.rawValue, r.context ?? -1,
                        r.capacity ?? -1, r.costNanoCNY ?? -1, index(r.scope), (r.partial ? 1 : 0) | (r.origin == .delegated ? 2 : 0)]
                if let credits = r.creditMicros { row.append(credits); wire.version = max(wire.version, 4) }
                // Older readers reject the whole day on an unknown speed.
                if r.speed == .ultrafast { wire.version = 5 }
                wire.requests.append(row)
            }
            for t in s.tools.values {
                wire.tools.append([id, index(t.id), index(t.name), time(t.start), time(t.end),
                                   t.mode.rawValue, index(t.parent), t.costNanoCNY ?? -1])
            }
            for c in s.compactions {
                wire.compactions.append([id, time(c.at), c.trigger.rawValue, c.before ?? -1, c.after ?? -1])
            }
        }
        for q in day.quota {
            let flags = (q.rollout ? 1 : 0) | (q.gap ? 2 : 0) | (q.redeemed ? 4 : 0) | (q.serviceWide ? 0 : 8)
            var row = [index(q.provider.rawValue), index(q.scope), index(q.window), q.minutes, time(q.reset),
                       time(q.at), Int((q.used * 10000).rounded()), flags, index(q.plan)]
            if let group = q.group { row.append(index(group)); wire.version = max(wire.version, 4) }
            wire.quota.append(row)
        }
        for (provider, gaps) in day.gaps {
            for at in gaps { wire.gaps.append([index(provider.rawValue), time(at)]) }
            let skips = Set(day.skips[provider] ?? []).intersection(gaps).sorted()
            if !skips.isEmpty {
                if wire.skips == nil { wire.skips = [:] }
                wire.skips?[provider.rawValue] = skips
            }
        }
        for (provider, times) in day.filled where !times.isEmpty {
            if wire.filledBreaks == nil { wire.filledBreaks = [:] }
            wire.filledBreaks?[provider.rawValue] = times.sorted()
        }
        // Consolidated days must also fit the decoder's column and table limits.
        guard wire.strings.count <= 65536,
              [wire.segments, wire.marks, wire.requests, wire.tools, wire.compactions, wire.quota, wire.gaps]
                .allSatisfy({ $0.values.count <= 65536 }) else { throw Failure.oversized }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(wire)
        guard data.count <= maximum else { throw Failure.oversized }
        return data
    }

    static func decode(_ data: Data, base: Int) throws -> HistoryDay {
        guard data.count <= maximum else { throw Failure.oversized }
        let decoder = JSONDecoder()
        let version = try decoder.decode(Header.self, from: data).version
        guard version <= Self.version else { throw Failure.newer }
        guard version >= 1, base >= 0, base <= 253_402_300_799_999 else { throw Failure.corrupt }
        let wire = try decoder.decode(Wire.self, from: data)
        var day = HistoryDay()
        let bad = Failure.corrupt
        guard wire.strings.first == "", wire.strings.count <= 65536 else { throw bad }
        func text(_ n: Int) throws -> String {
            guard n > 0, n < wire.strings.count else { throw bad }
            return wire.strings[n]
        }
        func key(_ n: Int) throws -> String {
            let value = try text(n)
            guard value.utf8.count == 22, Data(base64Encoded: value + "==")?.count == 16 else { throw bad }
            return value
        }
        func label(_ n: Int) throws -> String? {
            if n == 0 { return nil }
            guard let value = HistoryMetadata.identifier(try text(n)) else { throw bad }
            return value
        }
        func provider(_ n: Int) throws -> AgentProvider {
            guard let p = AgentProvider(rawValue: try text(n)) else { throw bad }
            return p
        }
        func count(_ n: Int) throws -> Int? {
            guard (-1...1_000_000_000_000_000).contains(n) else { throw bad }
            return n == -1 ? nil : n
        }
        // A window of 31 days read late in the day resets almost 32 days after the day began.
        func date(_ n: Int) throws -> Int {
            guard (-31 * span...32 * span).contains(n), base + n >= 0 else { throw bad }
            return base + n
        }
        func optional(_ n: Int) throws -> Int? { n == Int.min ? nil : try date(n) }
        func segment(_ row: [Int], _ size: Int) throws -> String {
            guard row.count == size else { throw bad }
            let id = try key(row[0])
            guard day.segments[id] != nil else { throw bad }
            return id
        }
        for r in wire.segments {
            guard r.count == (version >= 3 ? 16 : 14), (0...1).contains(r[9]), (0...1).contains(r[10]),
                  version < 3 || (0...1).contains(r[14]),
                  let transport = HistoryTransport(rawValue: version >= 3 ? r[15] : 0) else { throw bad }
            let id = try key(r[0]), p = r[5] == 0 ? nil : try text(r[5])
            guard HistoryMetadata.project(p) == p, day.segments[id] == nil, r[8] >= r[7] else { throw bad }
            day.segments[id] = try HistorySegment(id: id, session: key(r[1]), provider: provider(r[2]),
                parent: r[3] == 0 ? nil : key(r[3]), host: r[4] == 0 ? nil : key(r[4]), project: p,
                model: label(r[6]), start: date(r[7]), last: date(r[8]), partial: r[9] == 1, continuation: r[10] == 1,
                context: count(r[11]), capacity: count(r[12]), contextAt: optional(r[13]),
                origin: version >= 3 && r[14] == 1 ? .delegated : .direct, transport: transport)
        }
        for (id, times) in wire.filled ?? [:] { day.segments[id]?.filled = Set(times) }
        for r in wire.marks {
            let id = try segment(r, 3)
            guard let state = HistoryState(rawValue: r[2]) else { throw bad }
            let at = try date(r[1])
            day.segments[id]?.marks.append(.init(at: at, state: state,
                evidenceEnd: state == .gap && wire.evidenceEnds?[id]?.contains(at) == true))
        }
        let recovered = Set(wire.recovered ?? [])
        for r in wire.requests {
            let id = try segment(r, version >= 4 ? max(21, min(22, r.count)) : 21), request = try key(r[1]), at = try date(r[2])
            let tokens = try HistoryTokens(input: count(r[4]), read: count(r[5]), write: count(r[6]),
                                           write5m: count(r[7]), write1h: count(r[8]), output: count(r[9]), reasoning: count(wire.reasoning?[request] ?? -1))
            guard (0...(version == 1 ? 1 : 3)).contains(r[20]), tokens.valid,
                  let speed = HistorySpeed(rawValue: r[10]), version >= 5 || speed != .ultrafast,
                  let timing = HistoryQuality(rawValue: r[14]),
                  let first = HistoryQuality(rawValue: r[15]) else { throw bad }
            func relative(_ n: Int) throws -> Int? {
                if n == Int.min { return nil }
                guard (-span...span).contains(n) else { throw bad }
                return at - n
            }
            // Recover v2 provenance before the analytics lookback drops older requests.
            if version == 2, r[20] & 2 != 0 {
                day.segments[id]?.origin = .delegated
                if day.segments[id]?.marks.isEmpty == true { day.segments[id]?.partial = true }
            }
            day.segments[id]?.requests[request] = try HistoryRequest(id: request, at: at, model: label(r[3]), tokens: tokens,
                speed: speed, start: relative(r[11]), end: relative(r[12]), ttft: count(r[13]), timing: timing,
                firstOutput: first, context: count(r[16]), capacity: count(r[17]), costNanoCNY: count(r[18]),
                creditMicros: r.count > 21 ? count(r[21]) : nil, scope: r[19] == 0 ? nil : key(r[19]), partial: r[20] & 1 != 0, origin: r[20] & 2 != 0 ? .delegated : .direct,
                imported: wire.importWindows == true || recovered.contains(request))
        }
        for r in wire.tools {
            let id = try segment(r, 8), tool = try key(r[1])
            guard let mode = HistoryToolMode(rawValue: r[5]) else { throw bad }
            day.segments[id]?.tools[tool] = try HistoryTool(id: tool, name: label(r[2]), start: optional(r[3]),
                end: optional(r[4]), mode: mode, parent: r[6] == 0 ? nil : key(r[6]), costNanoCNY: count(r[7]))
        }
        for r in wire.compactions {
            let id = try segment(r, 5)
            guard let trigger = HistoryTrigger(rawValue: r[2]) else { throw bad }
            day.segments[id]?.compactions.append(try .init(at: date(r[1]), trigger: trigger, before: count(r[3]), after: count(r[4])))
        }
        for r in wire.quota {
            guard r.count == 9 || version >= 4 && r.count == 10, (1...44640).contains(r[3]), (0...1_000_000).contains(r[6]) else { throw bad }
            day.quota.append(try .init(provider: provider(r[0]), scope: key(r[1]), window: key(r[2]), minutes: r[3],
                reset: optional(r[4]), at: date(r[5]), used: Double(r[6]) / 10000,
                group: r.count > 9 ? label(r[9]) : nil, serviceWide: r[7] & 8 == 0, rollout: r[7] & 1 != 0,
                gap: r[7] & 2 != 0, redeemed: r[7] & 4 != 0, plan: r[8] == 0 ? nil : key(r[8])))
        }
        for r in wire.gaps {
            guard r.count == 2 else { throw bad }
            day.gaps[try provider(r[0]), default: []].append(try date(r[1]))
        }
        for (raw, times) in wire.skips ?? [:] {
            guard let service = AgentProvider(rawValue: raw), let gaps = day.gaps[service] else { continue }
            let skips = Set(times).intersection(gaps).sorted()
            if !skips.isEmpty { day.skips[service] = skips }
        }
        for (raw, times) in wire.filledBreaks ?? [:] {
            if let service = AgentProvider(rawValue: raw) { day.filled[service] = Set(times) }
        }
        return day
    }
}
