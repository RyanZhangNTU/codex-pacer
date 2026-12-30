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
package enum HistorySpeed: Int, Codable, Sendable {
    case unspecified, standard, fast, ultrafast

    static func codexSettings(_ outer: String?, _ payload: [String: Any], thread: String?) -> Self? {
        guard outer == "event_msg", payload["type"] as? String == "thread_settings_applied",
              let owner = payload["thread_id"] as? String, owner.lowercased() == thread else { return nil }
        return Self(codexTier: (payload["thread_settings"] as? [String: Any])?["service_tier"])
    }

    init(codexTier: Any?) {
        switch codexTier as? String {
        case "default": self = .standard
        case "priority", "fast": self = .fast
        case "ultrafast": self = .ultrafast
        default: self = .unspecified
        }
    }

    init(claude value: Any?) {
        switch value as? String {
        case "standard": self = .standard
        case "fast": self = .fast
        default: self = .unspecified
        }
    }

    /// A reply that names no speed counts as a standard one.
    package var known: Self { self == .unspecified ? .standard : self }
    /// The bolts beside a model at this speed.
    package var bolts: Int { self == .fast ? 1 : self == .ultrafast ? 2 : 0 }
    /// Said and written beside a faster model; standard speed goes unnamed.
    package var name: String? {
        switch self {
        case .unspecified, .standard: nil
        case .fast: L10n.text("collab.fast")
        case .ultrafast: L10n.text("model.ultrafast")
        }
    }
}
package enum HistoryTrigger: Int, Sendable {
    case unknown, manual, automatic
    /// As Claude's transcripts and Codex's hooks name it.
    init(_ name: String?) {
        self = name == "auto" || name == "automatic" ? .automatic : name == "manual" ? .manual : .unknown
    }
}

package struct HistoryTokens: Codable, Hashable, Sendable {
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
        // Asked several times for every request on a page, so without arrays.
        func fits(_ count: Int?) -> Bool { (0...1_000_000_000_000).contains(count ?? 0) }
        return fits(input) && fits(read) && fits(write) && fits(write5m) && fits(write1h) && fits(output) && fits(reasoning)
            && (write5m ?? 0) + (write1h ?? 0) <= (write ?? 0)
    }
}

package enum HistoryTransport: Int, Codable, Sendable { case local, ssh, wsl }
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
    /// What the service charged in its account credits, in millionths.
    package var creditMicros: Int?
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
    package var accountingOnly: Bool { model?.lowercased().hasPrefix("codex-auto-review") == true }
    package var duration: Int? {
        guard let start, let end, end > start else { return nil }
        return end - start
    }
    package var generation: Int? {
        guard let duration, let ttft, duration > ttft else { return nil }
        return duration - ttft
    }
    /// Output tokens, reasoning included, over the time from sending the
    /// request to the end of its reply. The wait for the first token counts:
    /// a reasoning model is already producing tokens then, and imported
    /// requests have no first-token time, so one measure covers every request.
    package var tokensPerSecond: Double? {
        // Reject implausible speeds without losing measured intervals used
        // for the time split, request details and CSV.
        guard let ms = duration, ms >= 250, let output = tokens.output else { return nil }
        let speed = Double(output) * 1000 / Double(ms)
        return speed <= 2_000 ? speed : nil
    }
    mutating func merge(_ next: Self) {
        // Usage and OTLP arrive independently, sometimes in the opposite order.
        if next.tokens.input != nil, tokens.input == nil || next.at >= at {
            let exactOutput = timing == .reported && !imported ? tokens.output : nil
            tokens = next.tokens
            if let exactOutput { tokens.output = exactOutput }
            at = next.at
            if next.speed != .unspecified { speed = next.speed }
        } else if speed == .unspecified { speed = next.speed }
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
        creditMicros = next.creditMicros ?? creditMicros
        // A linked import can supply a missing account; a later one never moves it.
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
    /// Gaps read later from the host's own logs. The mark itself can lie in a
    /// sealed part, so any part of its day can name it.
    var filled = Set<Int>()
    /// The turn's beginning, the timing of a request or a stretch in between
    /// is missing.
    var incomplete: Bool {
        partial || marks.contains { $0.state == .gap && !$0.evidenceEnd && !filled.contains($0.at) }
    }
    var accountingOnly: Bool { !requests.isEmpty && requests.values.allSatisfy(\.accountingOnly) }

    package var origin: HistoryOrigin = .direct
    package var transport: HistoryTransport = .local

    var isLocal: Bool { host == nil && transport == .local }

    /// Every moment that a record of this turn's work names.
    var facts: [Int] {
        marks.lazy.filter { $0.state != .gap }.map(\.at) + requests.values.map(\.at) + compactions.map(\.at) +
            tools.values.flatMap { [$0.start, $0.end].compactMap { $0 } }
    }

    mutating func markDelegated() {
        origin = .delegated
        for id in requests.keys where requests[id]?.origin != .delegated { requests[id]?.origin = .delegated }
    }
    /// What a resolved graph says of an imported thread. Codex's own approval
    /// reviews only count as usage: false if there is none.
    mutating func link(_ owners: CodexHistoryGraph, guardian: Bool) -> Bool {
        parent = parent ?? owners.parents[session]
        if owners.delegated.contains(session) { markDelegated() }
        guard guardian else { return true }
        requests = requests.filter { $0.value.accountingOnly }
        project = nil; tools.removeAll(); marks.removeAll(); compactions.removeAll()
        return !requests.isEmpty
    }
}
/// One of a service's quotas. Antigravity counts Gemini models and the others
/// apart; every other service has one quota for all of its models.
extension AgentProvider {
    /// Antigravity and WorkBuddy offer several vendors' models.
    package var mixesVendors: Bool { [.antigravity, .workbuddy, .workbuddyAI].contains(self) }
}
package struct HistoryQuotaMeter: Hashable, Sendable {
    package let provider: AgentProvider
    package let group: String?
    package init(_ provider: AgentProvider, group: String? = nil) { self.provider = provider; self.group = group }
    /// The quota that a model's requests count against.
    package init(_ provider: AgentProvider, model: String?) {
        self.init(provider, group: provider == .antigravity ? AntigravityQuotaGroup(model: model).rawValue : nil)
    }
    package static let codex = Self(.codex), claude = Self(.claude)

    /// The group's name, for a service with several quotas.
    package var groupName: String? {
        group.flatMap { HarnessRegistry.descriptor(for: provider)?.quotaGroups?.name($0) }
    }
    /// "Codex", or "Antigravity · Gemini".
    package var name: String { [provider.displayName, groupName].compactMap { $0 }.joined(separator: " · ") }
    /// Its name within a sentence: "Antigravity (Gemini)".
    package var phrase: String { groupName.map { L10n.text("history.quotaOf", provider.displayName, $0) } ?? provider.displayName }
    package static func orderedBefore(_ a: Self, _ b: Self) -> Bool {
        guard a.provider == b.provider else { return HarnessRegistry.orderedBefore(a.provider, b.provider) }
        let ids = HarnessRegistry.descriptor(for: a.provider)?.quotaGroups?.ids ?? []
        func place(_ group: String?) -> Int { group.flatMap(ids.firstIndex) ?? -1 }
        return place(a.group) < place(b.group)
    }
}
package struct HistoryQuota: Hashable, Sendable {
    package var provider: AgentProvider
    package var scope: String
    package var window: String
    package var minutes: Int
    package var reset: Int?
    package var at: Int
    package var used: Double
    /// Which of the service's quotas it is, for one with several.
    package var group: String?
    package var serviceWide = true
    package var rollout = false
    package var gap = false
    package var redeemed = false
    package var plan: String?
    package var meter: HistoryQuotaMeter { .init(provider, group: group) }
}
/// One graph per reader or set of home-scoped digests. An ancestor can
/// arrive after a child, in another file, checkpoint or UTC day.
struct CodexHistoryGraph {
    var delegated = Set<String>()
    var ignored = Set<String>()
    var parents = [String: String]()

    mutating func observe(_ segment: HistorySegment) {
        guard segment.provider == .codex else { return }
        if let parent = segment.parent { parents[segment.session] = parent }
        if segment.origin == .delegated { delegated.insert(segment.session) }
    }

    private var roots = [String: String]()
    func root(of session: String) -> String { roots[session] ?? session }

    mutating func resolve() {
        let excluded = ignored, runners = delegated
        for child in parents.keys {
            var current = child, seen = Set<String>()
            while seen.count < 64, seen.insert(current).inserted, let parent = parents[current] {
                if excluded.contains(parent) { ignored.insert(child) }
                if runners.contains(parent) { delegated.insert(child) }
                current = parent
            }
            roots[child] = current
        }
    }
}

package struct HistoryDay: Equatable, Sendable {
    package var segments: [String: HistorySegment] = [:]
    package var quota: [HistoryQuota] = []
    package var gaps: [AgentProvider: [Int]] = [:]
    /// The gaps that lost only part of a service's record: bytes skipped in
    /// one file, whose task marks its own gap, or an account change. Other
    /// tasks were still followed through them.
    package var skips: [AgentProvider: [Int]] = [:]
    /// The breaks whose time was read later from the logs. A break can lie in
    /// a sealed part, so any part of its day can name it.
    var filled: [AgentProvider: Set<Int>] = [:]

    /// Gaps in which the service's whole record stopped.
    package var breaks: [AgentProvider: [Int]] {
        gaps.reduce(into: [:]) { result, entry in
            let skipped = Set(skips[entry.key] ?? [])
            let kept = entry.value.filter { !skipped.contains($0) }
            if !kept.isEmpty { result[entry.key] = kept }
        }
    }

    /// A break and the word that it was read later can lie in different parts.
    static func filled(_ days: [Self]) -> [AgentProvider: Set<Int>] {
        days.reduce(into: [:]) { $0.merge($1.filled) { $0.union($1) } }
    }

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
            for (provider, skips) in part.skips { day.skips[provider, default: []] += skips }
        }
        day.filled = filled(parts)
        day.quota.sort { $0.at < $1.at }
        for (provider, gaps) in day.gaps { day.gaps[provider] = Set(gaps).sorted() }
        for (provider, skips) in day.skips { day.skips[provider] = Set(skips).sorted() }
        return day
    }

    /// A query may intersect several UTC days or a sealed part. Join before
    /// counting, so a tool straddling midnight is still one invocation.
    package static func joinedSegments(_ days: [Self]) -> [HistorySegment] {
        var result: [String: HistorySegment] = [:]
        for day in days {
            for (id, next) in day.segments {
                guard var old = result.removeValue(forKey: id) else { result[id] = next; continue }
                guard old.provider == next.provider, old.host == next.host, old.session == next.session else {
                    result[id] = old
                    continue
                }
                old.start = min(old.start, next.start); old.last = max(old.last, next.last)
                old.partial = old.partial || next.partial; old.continuation = old.continuation || next.continuation
                old.project = next.project ?? old.project; old.model = next.model ?? old.model
                old.parent = next.parent ?? old.parent
                if next.origin == .delegated { old.origin = .delegated }
                if old.transport == .local { old.transport = next.transport }
                if let at = next.contextAt, at >= (old.contextAt ?? 0) {
                    old.context = next.context; old.contextAt = at; old.capacity = next.capacity
                }
                old.filled.formUnion(next.filled)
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
        var graphs = [String?: CodexHistoryGraph]()
        for s in result.values where s.provider == .codex { graphs[s.host, default: .init()].observe(s) }
        for host in graphs.keys { graphs[host]?.resolve() }
        return result.values.map { s in
            var value = s
            if s.provider == .codex, let graph = graphs[s.host] {
                value.parent = s.parent ?? graph.parents[s.session]
                if graph.delegated.contains(s.session) { value.markDelegated() }
            }
            if !value.filled.isEmpty { value.marks.removeAll { $0.state == .gap && value.filled.contains($0.at) } }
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
    func session(_ provider: AgentProvider, home: URL, thread: String) -> String { session(provider, home: home)(thread) }
    /// For a look through many threads of one home.
    func session(_ provider: AgentProvider, home: URL) -> (_ thread: String) -> String {
        let path = home.standardizedFileURL.path
        return { digest("session", provider.rawValue, path, $0) }
    }
}

enum HistoryMetadata {
    static func machine(_ raw: String, transport: HistoryTransport = .ssh) -> String? {
        let separators = transport == .wsl ? " _-." : " _-"
        guard (1...64).contains(raw.utf8.count), raw == raw.trimmingCharacters(in: .whitespaces),
              raw.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || separators.unicodeScalars.contains($0) })
        else { return nil }
        if transport == .wsl {
            guard raw.contains(where: \.isLetter) else { return nil }
            if raw.hasPrefix("wsl-"), raw.range(of: #"^wsl-(codex|claude)-[a-f0-9]{32}$"#, options: .regularExpression) != nil { return nil }
        }
        return raw
    }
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
    var started: Int?
    let continuation: Bool
    var at: Int
    var fact: Fact
    var origin: HistoryOrigin = .direct
    var transport: HistoryTransport = .local
    /// Whether this row ends its turn.
    var ends: Bool { if case .state(let state) = fact { state.terminal } else { false } }
}

struct HistoryBatch: Sendable {
    var rows: [HistoryObservation] = []
    var gaps: [Int] = []
    /// From a host's clock to this Mac's.
    mutating func shift(by offset: Int) {
        guard offset != 0 else { return }
        for n in gaps.indices { gaps[n] += offset }
        for n in rows.indices {
            rows[n].at += offset
            rows[n].started = rows[n].started.map { $0 + offset }
            switch rows[n].fact {
            case .request(var request):
                request.at += offset
                request.start = request.start.map { $0 + offset }
                request.end = request.end.map { $0 + offset }
                rows[n].fact = .request(request)
            case .tool(var tool):
                tool.start = tool.start.map { $0 + offset }
                tool.end = tool.end.map { $0 + offset }
                rows[n].fact = .tool(tool)
            case .compact(var compaction):
                compaction.at += offset
                rows[n].fact = .compact(compaction)
            case .state, .context, .rollout: break
            }
        }
    }
    mutating func add(_ activity: SessionActivity, at date: Date, _ fact: HistoryObservation.Fact, continuation: Bool = false, partial: Bool = false) {
        guard let thread = activity.threadID, let turn = activity.turnID, !turn.isEmpty, turn.utf8.count <= 256 else { return }
        let folder = activity.historyAccountingOnly ? nil : activity.folderName
        rows.append(.init(thread: thread, turn: turn, parent: activity.parentThreadID,
                          project: HistoryMetadata.project(folder), model: HistoryMetadata.identifier(activity.modelName),
                          started: partial ? nil : activity.turnStartedAt?.historyMS, continuation: continuation, at: date.historyMS, fact: fact,
                          origin: activity.isCodexDelegation ? .delegated : .direct))
    }
    mutating func attach(_ activity: SessionActivity, since: Int) {
        guard activity.phase == .running || (activity.sourceHostID != nil && activity.phase == .waitingForInput),
              (activity.turnStartedAt?.historyMS ?? 0) < since else { return }
        state(activity, at: Date(timeIntervalSince1970: Double(since) / 1000))
    }
    mutating func state(_ activity: SessionActivity, at date: Date, continuation: Bool = false, partial: Bool = false) {
        let state: HistoryState
        switch activity.phase {
        case .completed: state = .completed
        case .interrupted: state = activity.turnFailed ? .failed : .interrupted
        case .waitingForInput: state = .waitingForUser
        case .running: state = activity.codexGoalPause != nil ? .paused : activity.currentBackgroundWait == nil ? .running : .waitingForBackground
        case .unknown: state = .gap
        }
        add(activity, at: date, .state(state), continuation: continuation, partial: partial)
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

