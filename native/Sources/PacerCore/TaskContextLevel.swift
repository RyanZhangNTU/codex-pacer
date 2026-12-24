import Foundation

/// One measurement of the parent's conversation window. Counts are the raw provider values.
public struct TaskContextLevel: Equatable, Sendable {
    public let usedTokens: Int
    public let capacityTokens: Int
    public let fraction: Double
    public let measuredAt: Date

    init?(used: Int?, capacity: Int?, at date: Date, codex: Bool = false) {
        guard let used, used >= 0, let capacity, capacity > 0 else { return nil }
        usedTokens = used; capacityTokens = capacity; measuredAt = date
        if codex {
            // Codex TUI rounds the percentage remaining before taking its complement.
            let baseline = 12_000
            let remaining = capacity > baseline
                ? Double(max(0, capacity - max(baseline, used))) / Double(capacity - baseline) : 0
            fraction = (100 - (remaining * 100).rounded()) / 100
        } else {
            fraction = min(1, Double(used) / Double(capacity))
        }
    }

    public var accessibilityValue: String {
        L10n.text("activity.context_used", Int((fraction * 100).rounded()))
    }

    static func count(_ raw: Any?) -> Int? {
        guard let n = raw as? NSNumber, !["f", "d"].contains(String(cString: n.objCType)),
              let encoded = try? JSONSerialization.data(withJSONObject: n, options: .fragmentsAllowed),
              let value = Int(String(decoding: encoded, as: UTF8.self)), value >= 0 else { return nil }
        return value
    }

    /// The model's own window. The ring fills toward where Claude auto-compacts; see `TaskContextState`.
    static func claudeCapacity(model: String?, extended: Bool) -> Int {
        guard !extended else { return 1_000_000 }
        let name = model?.lowercased() ?? ""
        if name.hasSuffix("[1m]") { return 1_000_000 }
        let parts = name.split(whereSeparator: { $0 == "-" || $0 == "." })
        if parts.contains("fable") { return 1_000_000 }
        let version = parts.compactMap { $0.count <= 2 ? Int($0) : nil }
        let major = version.first ?? 0, minor = version.dropFirst().first ?? 0
        if parts.contains("opus") && (major > 4 || major == 4 && minor >= 7)
            || parts.contains("sonnet") && major >= 5
            || parts.contains("haiku") && (major > 5 || major == 5 && minor >= 5) { return 1_000_000 }
        return 200_000
    }
}

/// Where Claude Code auto-compacts the main conversation, as Pacer's hook read it
/// from Claude's environment and settings files. Only switches and sizes.
struct ClaudeCompactWindow: Equatable, Sendable {
    enum Size: Equatable, Sendable { case auto, tokens(Int) }
    /// Auto-compaction is switched off: the conversation fills the model's window.
    var off = false
    var no1M = false
    /// CLAUDE_AUTOCOMPACT_PCT_OVERRIDE moves the trigger, so compactions say nothing about the window.
    var lowered = false
    var env: Int?
    var fallback: Size?
    var models: [String: Size] = [:]

    /// Claude Code's own auto size: 400K on a 1M model, otherwise the model's window.
    static func auto(limit: Int) -> Int { limit >= 1_000_000 ? 400_000 : limit }

    /// Per-model settings use the canonical model name, which also matches the
    /// dated, [1m], Bedrock and Vertex spellings of it.
    static func key(_ model: String) -> String {
        var name = model.lowercased()
        if name.hasSuffix("[1m]") { name.removeLast(4) }
        if let prefix = name.range(of: "anthropic.") { name = String(name[prefix.upperBound...]) }
        if let at = name.firstIndex(of: "@") { name = String(name[..<at]) }
        for pattern in [#"-v\d+(:\d+)?$"#, #"-\d{8}$"#] {
            if let suffix = name.range(of: pattern, options: .regularExpression) { name.removeSubrange(suffix) }
        }
        return name
    }

    /// The window in tokens, never above the model's own; nil while auto-compaction is off.
    func window(model: String?, limit: Int) -> Int? {
        guard !off else { return nil }
        if case .tokens(let tokens)? = env.map(Size.tokens) ?? model.flatMap({ models[Self.key($0)] }) ?? fallback {
            return min(limit, tokens)
        }
        return Self.auto(limit: limit)
    }
}

extension ClaudeCompactWindow {
    init?(_ raw: Any?) {
        guard let raw = raw as? [String: Any] else { return nil }
        func size(_ value: Any?) -> Size? {
            if let text = value as? String { return text == "auto" ? .auto : nil }
            guard let tokens = TaskContextLevel.count(value), (100_000...100_000_000).contains(tokens) else { return nil }
            return .tokens(tokens)
        }
        self.init(off: raw["off"] as? Bool == true, no1M: raw["no1m"] as? Bool == true, lowered: raw["pct"] as? Bool == true)
        if case .tokens(let tokens)? = size(raw["env"]) { env = tokens }
        fallback = size(raw["default"])
        for (key, value) in (raw["models"] as? [String: Any] ?? [:]).prefix(32) where key.count <= 128 {
            if let parsed = size(value) { models[Self.key(key)] = parsed }
        }
    }
}

/// Spool and transcript can replay in either order. Keep the sample and the compaction
/// evidence independently so an older snapshot cannot restore a pre-compaction level.
struct TaskContextState: Equatable, Sendable {
    static let timeout: TimeInterval = 600
    private var sample: TaskContextLevel?
    struct Start: Equatable, Sendable {
        let at: Date
        let turn: String?
    }
    private struct End: Equatable, Sendable {
        let at: Date
        let startedAt: Date?
    }
    private(set) var start: Start?
    private var postHook: End?
    var boundary: Date?
    /// A Claude reading's full mark follows the window evidence below, so it is worked out when read.
    private var claudeReading = false
    private var claudeModel: String?
    private var claudeExceededDefault = false
    private var extendedSetting = false
    private var settingAt: Date?
    private var compactWindow = ClaudeCompactWindow()
    private var windowAt: Date?
    /// Where a live auto-compaction showed Claude compacts, when that differs from the settings.
    private var learnedWindow: Int?
    private var learnedModel: String?
    private var learnedAt: Date?
    /// The conversation grew past the expected window without compacting there.
    private var pastWindow = false

    mutating func setClaudeModel(_ model: String, at date: Date) {
        guard date >= (settingAt ?? .distantPast) else { return }
        extendedSetting = model.lowercased().hasSuffix("[1m]")
        settingAt = date
    }

    mutating func setCompactWindow(_ window: ClaudeCompactWindow, at date: Date) {
        guard date >= (windowAt ?? .distantPast) else { return }
        if window != compactWindow { learnedWindow = nil; learnedModel = nil; learnedAt = nil; pastWindow = false }
        compactWindow = window; windowAt = date
    }

    mutating func preCompact(turn: String?, at date: Date) {
        if date > (start?.at ?? .distantPast) { start = Start(at: date, turn: turn) }
    }

    mutating func postCompact(turn: String?, at date: Date) {
        guard date > (postHook?.at ?? .distantPast) else { return }
        postHook = End(at: date, startedAt: start.flatMap { $0.at <= date && $0.turn == turn ? $0.at : nil })
    }

    func compactingSince(turn: String?, beganAt: Date?, now: Date) -> Date? {
        guard let start, start.turn == nil || start.turn == turn, start.at >= (beganAt ?? .distantPast),
              start.at > (postHook?.at ?? .distantPast), start.at > (boundary ?? .distantPast),
              start.at <= now, now.timeIntervalSince(start.at) < Self.timeout else { return nil }
        return start.at
    }

    var level: TaskContextLevel? {
        guard let sample else { return nil }
        var cutoff = boundary ?? .distantPast
        if let end = postHook, end.at > cutoff {
            // A hook can arrive after the transcript has already measured the new
            // window. Keep that boundary's reading even when the next compaction begins.
            if let start = end.startedAt {
                if cutoff < start { cutoff = end.at }
            } else if end.at.timeIntervalSince(cutoff) >= Self.timeout { cutoff = end.at }
        }
        guard sample.measuredAt >= cutoff else { return nil }
        guard claudeReading else { return sample }
        return TaskContextLevel(used: sample.usedTokens, capacity: claudeCapacity(model: claudeModel), at: sample.measuredAt)
    }

    mutating func measure(_ value: TaskContextLevel?) {
        if let value, value.measuredAt >= (sample?.measuredAt ?? .distantPast) { sample = value }
    }

    private func claudeLimit(model: String?) -> Int {
        if claudeExceededDefault { return 1_000_000 }
        if compactWindow.no1M { return 200_000 }
        return TaskContextLevel.claudeCapacity(model: model, extended: extendedSetting)
    }

    private func expectedWindow(model: String?, limit: Int) -> Int? {
        if let learnedWindow, learnedModel == model.map(ClaudeCompactWindow.key), !compactWindow.off {
            return min(limit, learnedWindow)
        }
        return compactWindow.window(model: model, limit: limit)
    }

    /// The ring's full mark: where Claude auto-compacts, or the model's window
    /// when auto-compaction is off or the conversation has already grown past it.
    func claudeCapacity(model: String?) -> Int {
        let limit = claudeLimit(model: model)
        guard !pastWindow, let window = expectedWindow(model: model, limit: limit) else { return limit }
        return window
    }

    mutating func measureClaude(used: Int, model: String?, afterCompaction: Bool = false, preTokens: Int? = nil,
                                autoCompact: Bool = false, at date: Date) {
        // A boundary has no model. Keep the last main-thread reading's model even
        // if unrelated transcript metadata (for example a sidechain) arrived later.
        let current = date >= (sample?.measuredAt ?? .distantPast)
        if current, let model, !afterCompaction || claudeModel == nil { claudeModel = model }
        let model = afterCompaction ? claudeModel ?? model : model
        let peak = max(used, preTokens ?? 0)
        if peak > claudeLimit(model: model) { claudeExceededDefault = true }
        let limit = claudeLimit(model: model)
        // Claude compacts automatically about 33K tokens before the window. A live
        // auto-compaction far from that point shows the window Claude really uses.
        if afterCompaction, autoCompact, current, let preTokens, let model, !compactWindow.lowered,
           let expected = expectedWindow(model: model, limit: limit) {
            if preTokens > expected || preTokens < expected - 48_000 {
                learnedWindow = min(limit, max(100_000, (preTokens + 58_000) / 50_000 * 50_000))
                learnedModel = ClaudeCompactWindow.key(model); learnedAt = date
            }
            pastWindow = false
        } else if let expected = expectedWindow(model: model, limit: limit), peak > expected {
            pastWindow = true
        }
        claudeReading = true
        measure(TaskContextLevel(used: used, capacity: claudeCapacity(model: model), at: date))
    }

    mutating func merge(_ other: Self) {
        let hadClaudeReading = claudeReading
        let selfSampleAt = sample?.measuredAt ?? .distantPast
        let otherSampleAt = other.sample?.measuredAt ?? .distantPast
        let tookOtherSample = otherSampleAt > selfSampleAt
        if let sample = other.sample, tookOtherSample {
            measure(sample)
            claudeReading = claudeReading || other.claudeReading
            claudeModel = other.claudeModel ?? claudeModel
        }
        if let next = other.start, next.at > (start?.at ?? .distantPast) { start = next }
        if let next = other.postHook, next.at > (postHook?.at ?? .distantPast) { postHook = next }
        if let next = other.boundary, next > (boundary ?? .distantPast) { boundary = next }
        claudeExceededDefault = claudeExceededDefault || other.claudeExceededDefault
        if let at = other.settingAt, at > (settingAt ?? .distantPast) {
            extendedSetting = other.extendedSetting; settingAt = at
        }
        let selfWindowAt = windowAt ?? .distantPast
        let otherWindowAt = other.windowAt ?? .distantPast
        if otherWindowAt > selfWindowAt {
            let changed = other.compactWindow != compactWindow
            compactWindow = other.compactWindow; windowAt = other.windowAt
            if changed {
                learnedWindow = other.learnedWindow; learnedModel = other.learnedModel; learnedAt = other.learnedAt
                pastWindow = other.pastWindow
            } else {
                mergeWindowObservations(from: other, tookOtherSample: tookOtherSample,
                                        hadClaudeReading: hadClaudeReading, sameSampleTime: otherSampleAt == selfSampleAt)
            }
        } else if other.compactWindow == compactWindow {
            mergeWindowObservations(from: other, tookOtherSample: tookOtherSample,
                                    hadClaudeReading: hadClaudeReading, sameSampleTime: otherSampleAt == selfSampleAt)
        }
    }

    private mutating func mergeWindowObservations(from other: Self, tookOtherSample: Bool,
                                                  hadClaudeReading: Bool, sameSampleTime: Bool) {
        if let at = other.learnedAt, at > (learnedAt ?? .distantPast) {
            learnedWindow = other.learnedWindow; learnedModel = other.learnedModel; learnedAt = at
        }
        if other.claudeReading, tookOtherSample || (sameSampleTime && !hadClaudeReading) {
            pastWindow = other.pastWindow
        }
    }
}
