import Foundation

/// Times are Unix milliseconds. IDs are domain-separated, installation-local digests.
/// A physical turn can occupy several days. Its segment ID stays the same.
package enum HistoryRetention: Int, Codable, Sendable, CaseIterable {
    case month = 30, quarter = 90, halfYear = 180, year = 365, twoYears = 730
}

package enum HistoryState: Int, Sendable {
    case running, waitingForUser, waitingForBackground, paused, completed, interrupted, failed, gap
    package var terminal: Bool { self == .completed || self == .interrupted || self == .failed }
}
package enum HistoryQuality: Int, Sendable { case unavailable, observed, reported }
package enum HistoryToolMode: Int, Sendable { case unknown, foreground, background }
package enum HistorySpeed: Int, Codable, Sendable { case unspecified, standard, fast }
package enum HistoryTrigger: Int, Sendable { case unknown, manual, automatic }

package struct HistoryTokens: Codable, Equatable, Sendable {
    package var input: Int?
    package var read: Int?
    package var write: Int?
    // Subsets of write. An absent breakdown cannot establish the cache lifetime.
    package var write5m: Int?
    package var write1h: Int?
    package var output: Int?
    // Reasoning is already included in output.
    package var reasoning: Int?
    package var total: Int? {
        guard let input, let read, let write, let output else { return nil }
        return input + read + write + output
    }
    var valid: Bool {
        guard [input, read, write, write5m, write1h, output, reasoning].compactMap({ $0 }).allSatisfy({ (0...1_000_000_000_000).contains($0) }) else { return false }
        return (write5m ?? 0) + (write1h ?? 0) <= (write ?? 0)
    }
}

package enum HistoryOrigin: String, Codable, Sendable { case direct, delegated }

package struct HistoryRequest: Equatable, Sendable {
    package var id: String
    package var at: Int             // Accounting time, even when timing is absent.
    package var model: String?
    package var tokens: HistoryTokens
    package var speed: HistorySpeed = .unspecified
    package var start: Int?
    package var end: Int?
    package var ttft: Int?
    package var timing: HistoryQuality = .unavailable
    package var firstOutput: HistoryQuality = .unavailable
    package var context: Int?
    package var capacity: Int?
    package var costNanoCNY: Int?
    package var scope: String?
    package var partial = false
    package var origin: HistoryOrigin = .direct
    var imported = false

    mutating func setImportWindow(from boundary: Int?, after previous: Int?, through finish: Int) {
        imported = true
        guard let boundary, boundary >= 0 else { return }
        let begin = max(boundary, previous ?? boundary)
        guard finish > begin, finish - begin <= 30 * 60_000 else { return }
        start = begin; end = finish; timing = .reported
    }

    /// Include these tokens in pricing coverage, without exposing an internal-review task.
    package var accountingOnly: Bool { origin == .delegated || model?.lowercased().hasPrefix("codex-auto-review") == true }
    package var duration: Int? {
        guard let start, let end, end > start else { return nil }
        return end - start
    }
    package var generation: Int? {
        guard let duration, let ttft, duration > ttft else { return nil }
        return duration - ttft
    }
    package var tokensPerSecond: Double? {
        guard let output = tokens.output, let ms = generation ?? duration else { return nil }
        return Double(output) * 1000 / Double(ms)
    }
    mutating func merge(_ next: Self) {
        // Usage and OTLP arrive independently, sometimes in the opposite order.
        if next.tokens.input != nil, tokens.input == nil || next.at >= at {
            let exactOutput = timing == .reported && !imported ? tokens.output : nil
            tokens = next.tokens
            if let exactOutput { tokens.output = exactOutput }
            at = next.at
            speed = next.speed
        }
        // A live observation wins over an imported envelope of the same response.
        let preferNext = imported == next.imported ? next.timing >= timing : !next.imported || start == nil
        if next.start != nil, preferNext {
            start = next.start; end = next.end; timing = next.timing; imported = next.imported
            if let output = next.tokens.output { tokens.output = output }
        }
        if next.firstOutput >= firstOutput, let latency = next.ttft {
            ttft = latency; firstOutput = next.firstOutput
        }
        if let duration, let ttft, ttft > duration { self.ttft = nil; firstOutput = .unavailable }
        if model == nil || next.tokens.input != nil { model = next.model ?? model }
        context = next.context ?? context; capacity = next.capacity ?? capacity
        costNanoCNY = next.costNanoCNY ?? costNanoCNY
        // A later block or a linked import fragment can supply attribution
        // missing from the first observation of this request.
        if scope == nil { scope = next.scope }
        partial = partial || next.partial
        if next.origin == .delegated { origin = .delegated }
    }
}

extension HistoryQuality: Comparable {
    package static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

package struct HistoryTool: Equatable, Sendable {
    package var id: String
    package var name: String?
    package var start: Int?
    package var end: Int?
    package var mode: HistoryToolMode = .unknown
    package var parent: String?
    package var costNanoCNY: Int?
    mutating func merge(_ next: Self) {
        if let at = next.start { start = min(at, start ?? at) }
        if let at = next.end { end = min(at, end ?? at) }
        name = next.name ?? name
        if next.mode == .background || mode == .unknown { mode = next.mode }
        parent = parent ?? next.parent
        costNanoCNY = costNanoCNY ?? next.costNanoCNY
    }
}

package struct HistoryMark: Equatable, Hashable, Sendable {
    package var at: Int
    package var state: HistoryState
    var evidenceEnd = false
}
package struct HistoryCompaction: Equatable, Sendable {
    package var at: Int
    package var trigger: HistoryTrigger
    package var before: Int?
    package var after: Int?
}
package struct HistorySegment: Equatable, Sendable {
    package var id: String
    package var session: String
    package var provider: AgentProvider
    package var parent: String?
    package var host: String?
    package var project: String?
    package var model: String?
    package var start: Int
    package var last: Int
    package var partial: Bool
    package var continuation = false
    package var marks: [HistoryMark] = []
    package var requests: [String: HistoryRequest] = [:]
    package var tools: [String: HistoryTool] = [:]
    package var compactions: [HistoryCompaction] = []
    package var context: Int?
    package var capacity: Int?
    package var contextAt: Int?
    var accountingOnly: Bool { !requests.isEmpty && requests.values.allSatisfy(\.accountingOnly) }

    /// Matched charge per conversation request, supplied by credit-based collectors.
    package var creditMicros: Int?
}
package struct HistoryQuota: Hashable, Sendable {
    package var provider: AgentProvider
    package var scope: String
    package var window: String
    package var minutes: Int
    package var reset: Int?
    package var at: Int
    package var used: Double
    package var serviceWide = true
    package var rollout = false
    package var gap = false
    package var redeemed = false
    package var plan: String?
}
package struct HistoryDay: Equatable, Sendable {
    package var segments: [String: HistorySegment] = [:]
    package var quota: [HistoryQuota] = []
    package var gaps: [AgentProvider: [Int]] = [:]

    /// Used by both consolidation and reads after an interrupted replacement.
    /// Segment identities cover requests, tools and marks. Quota and source
    /// gaps have no segment, so deduplicate their observations separately.
    static func joinedImports(_ parts: [Self]) -> Self {
        if parts.count == 1 { return parts[0] }
        var day = Self()
        for segment in joinedSegments(parts) { day.segments[segment.id] = segment }
        var seen = Set<HistoryQuota>()
        for part in parts {
            for q in part.quota where seen.insert(q).inserted { day.quota.append(q) }
            for (provider, gaps) in part.gaps { day.gaps[provider, default: []] += gaps }
        }
        day.quota.sort { $0.at < $1.at }
        for (provider, gaps) in day.gaps { day.gaps[provider] = Set(gaps).sorted() }
        return day
    }

    /// Only import parts enter here. Pre-window Claude shards retained the
    /// prompt mark, tool results, compactions and last block's accounting time.
    /// Recover them in memory, without reopening a transcript or changing live data.
    static func importedDay(_ parts: [Self]) -> Self {
        var day = joinedImports(parts)
        guard day.segments.values.contains(where: { segment in
            segment.provider == .claude && segment.requests.values.contains { !$0.imported }
        }) else { return day }
        var previous = [String: Int]()
        let ids = day.segments.values.filter { $0.provider == .claude && !$0.requests.isEmpty }
            .sorted { ($0.start, $0.id) < ($1.start, $1.id) }.map(\.id)
        for id in ids {
            guard var segment = day.segments.removeValue(forKey: id) else { continue }
            let session = segment.session
            var starts = segment.tools.values.compactMap(\.end) + segment.compactions.map(\.at)
            if segment.marks.contains(where: { $0.state == .running && $0.at == segment.start }) {
                starts.append(segment.start)
            }
            starts.sort(by: >)
            var boundary: Int?
            let order = segment.requests.values.map { ($0.at, $0.id) }.sorted(by: <)
            for (at, key) in order {
                while let start = starts.last, start <= at { boundary = starts.removeLast() }
                if let request = segment.requests[key], !request.imported, request.timing == .unavailable {
                    segment.requests[key]?.setImportWindow(from: boundary, after: previous[session], through: at)
                }
                previous[session] = max(previous[session] ?? 0, at)
            }
            day.segments[id] = segment
        }
        return day
    }

    /// A query may intersect several UTC days or a sealed part. Join before
    /// counting, so a tool straddling midnight is still one invocation.
    package static func joinedSegments(_ days: [Self]) -> [HistorySegment] {
        var result: [String: HistorySegment] = [:]
        for day in days {
            for (id, next) in day.segments {
                guard var old = result.removeValue(forKey: id) else { result[id] = next; continue }
                old.start = min(old.start, next.start); old.last = max(old.last, next.last)
                old.partial = old.partial || next.partial; old.continuation = old.continuation || next.continuation
                old.project = next.project ?? old.project; old.model = next.model ?? old.model
                old.parent = next.parent ?? old.parent
                old.creditMicros = next.creditMicros ?? old.creditMicros
                if let at = next.contextAt, at >= (old.contextAt ?? 0) {
                    old.context = next.context; old.contextAt = at; old.capacity = next.capacity
                }
                var known = Set(old.marks)
                old.marks += next.marks.filter { known.insert($0).inserted }
                for item in next.compactions where !old.compactions.contains(item) { old.compactions.append(item) }
                for (key, request) in next.requests {
                    if old.requests[key] != nil { old.requests[key]?.merge(request) }
                    else { old.requests[key] = request }
                }
                for (key, tool) in next.tools {
                    if old.tools[key] != nil { old.tools[key]?.merge(tool) }
                    else { old.tools[key] = tool }
                }
                result[id] = old
            }
        }
        return result.values.map { s in
            var value = s
            value.marks.sort { lhs, rhs in
                if lhs.at != rhs.at { return lhs.at < rhs.at }
                return !lhs.evidenceEnd && rhs.evidenceEnd
            }
            return value
        }.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }
}

extension Date {
    var historyMS: Int {
        let ms = timeIntervalSince1970 * 1000
        return (0...253_402_300_799_999).contains(ms) ? Int(ms.rounded()) : 0
    }
}

struct HistoryKey: Sendable {
    let secret: Data
    func digest(_ domain: String, _ fields: String...) -> String {
        let input = ([domain] + fields).map { "\($0.utf8.count):" + $0 }.joined()
        let bytes = DeepSeekHistoryCredential.authenticationCode(message: Data(input.utf8), key: secret)
        return String(Data(bytes.prefix(16)).base64EncodedString().prefix(22))
    }
    func session(_ provider: AgentProvider, home: URL, thread: String) -> String {
        digest("session", provider.rawValue, home.standardizedFileURL.path, thread)
    }
}

enum HistoryMetadata {
    static func project(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw != ".", raw != "..", raw.utf8.count <= 240,
              !raw.contains("/"), !raw.contains("\\"), !raw.contains("@"),
              raw.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return raw
    }
    static func identifier(_ raw: String?) -> String? {
        guard let raw, (1...128).contains(raw.utf8.count),
              raw.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 46, 58, 95, 91, 93].contains($0) }) else { return nil }
        return raw
    }
}

/// The only type crossing from a collector to the recorder. No source dictionaries,
/// transcript paths, display titles, command fields or diagnostic descriptions.
struct HistoryObservation: Sendable {
    enum Fact: Sendable {
        case state(HistoryState)
        case request(HistoryRequest)
        case tool(HistoryTool)
        case compact(HistoryCompaction)
        case context(Int, Int)
        case rollout(window: String, minutes: Int, reset: Int, used: Double)
    }
    let thread: String
    let turn: String
    let parent: String?
    let project: String?
    let model: String?
    let started: Int?
    let continuation: Bool
    let at: Int
    let fact: Fact
}

struct HistoryBatch: Sendable {
    var rows: [HistoryObservation] = []
    var gaps: [Int] = []
    mutating func add(_ activity: SessionActivity, at date: Date, _ fact: HistoryObservation.Fact, continuation: Bool = false) {
        guard let thread = activity.threadID, let turn = activity.turnID, !turn.isEmpty, turn.utf8.count <= 256 else { return }
        if activity.isCodexDelegation {
            guard case .request = fact else { return }
        }
        let raw = activity.isCodexDelegation ? "" : activity.project
        let folder = raw == activity.provider.displayName || raw == "Claude Code" || raw == L10n.text("activity.local_task") ? nil : raw
        rows.append(.init(thread: thread, turn: turn, parent: activity.parentThreadID,
                          project: HistoryMetadata.project(folder), model: HistoryMetadata.identifier(activity.modelName),
                          started: activity.turnStartedAt?.historyMS, continuation: continuation, at: date.historyMS, fact: fact))
    }
    mutating func attach(_ activity: SessionActivity, since: Int) {
        guard activity.phase == .running, (activity.turnStartedAt?.historyMS ?? 0) < since else { return }
        state(activity, at: Date(timeIntervalSince1970: Double(since) / 1000))
    }
    mutating func state(_ activity: SessionActivity, at date: Date, continuation: Bool = false) {
        let state: HistoryState
        switch activity.phase {
        case .completed: state = .completed
        case .interrupted: state = activity.turnFailed ? .failed : .interrupted
        case .waitingForInput: state = .waitingForUser
        case .running: state = activity.codexGoalPause != nil ? .paused : activity.currentBackgroundWait == nil ? .running : .waitingForBackground
        case .unknown: state = .gap
        }
        add(activity, at: date, .state(state), continuation: continuation)
    }
    mutating func timing(_ sample: ResponsePerformance, for activity: SessionActivity, latency: Double? = nil,
                         quality: HistoryQuality = .observed) {
        guard let id = sample.responseID else { return }
        let request = HistoryRequest(id: id, at: sample.completedAt.historyMS, tokens: .init(output: sample.outputTokens),
                                     start: sample.startedAt.historyMS, end: sample.completedAt.historyMS,
                                     ttft: latency.map { Int(($0 * 1000).rounded()) }, timing: quality,
                                     firstOutput: latency == nil ? .unavailable : quality)
        add(activity, at: sample.completedAt, .request(request))
    }
}

