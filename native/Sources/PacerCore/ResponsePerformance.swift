import Foundation

/// Settled output throughput for one model response, not a decoder benchmark.
public struct ResponsePerformance: Equatable, Sendable {
    public enum Source: String, Sendable { case requestUsage, runtimeUsage, observedRequest }
    public let responseID: String?
    public let turnID: String
    public let outputTokens: Int
    public let reasoningTokens: Int?
    public let startedAt: Date
    public let completedAt: Date
    public let source: Source
    public var duration: TimeInterval { completedAt.timeIntervalSince(startedAt) }
    public var tokensPerSecond: Double { Double(outputTokens) / duration }

    func supersedes(_ other: Self) -> Bool {
        if turnID == other.turnID, source != other.source,
           source == .observedRequest || other.source == .observedRequest {
            // The same response's authoritative request span outranks a
            // transcript-timed estimate even when delivered much later.
            if let responseID, responseID == other.responseID,
               source == .requestUsage || other.source == .requestUsage {
                return source == .requestUsage
            }
            // Separate requests keep their own chronology; a nearby older
            // exact request cannot suppress a newer observed response.
            return completedAt > other.completedAt
        }
        if turnID == other.turnID, source != other.source,
           abs(completedAt.timeIntervalSince(other.completedAt)) < 2 {
            return source == .requestUsage
        }
        return completedAt > other.completedAt
    }

    public init?(responseID: String?, turnID: String, outputTokens: Int, reasoningTokens: Int? = nil,
                 startedAt: Date, completedAt: Date, source: Source) {
        let seconds = completedAt.timeIntervalSince(startedAt)
        guard !turnID.isEmpty, turnID.count <= 256, outputTokens > 0,
              seconds.isFinite, seconds >= 0.01, seconds <= 3600,
              startedAt.timeIntervalSince1970.isFinite, completedAt.timeIntervalSince1970.isFinite,
              responseID == nil || (responseID!.count <= 256 && !responseID!.isEmpty),
              reasoningTokens == nil || (reasoningTokens! >= 0 && reasoningTokens! <= outputTokens) else { return nil }
        self.responseID = responseID; self.turnID = turnID; self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens; self.startedAt = startedAt; self.completedAt = completedAt; self.source = source
    }
}

/// Keeps only numeric timing/counter metadata. No text or tool output is stored.
struct ResponsePerformanceMeter: Equatable, Sendable {
    // Short replays are cheaper to scan. Identical named histories need
    // only a uniqueness check. Mixed histories need extra window lookups.
    static let indexedReplayMinimumResponses = 112
    private static let identicalReplayMinimum = 24
    private static let windowReplayMinimum = 224

    private struct Window: Hashable, Sendable { let start: Date; let end: Date }
    private(set) var latest: ResponsePerformance?
    private(set) var settledResponses: [ResponsePerformance] = []
    private(set) var firstTokenLatency: TimeInterval?
    private var turnID: String?
    private var turnStart: Date?
    private var responseStart: Date?
    private var generatedEnd: Date?
    private var pendingWindow: Window?
    private var ambiguousWindow = false
    private var observedStart = false
    private var cumulative: Int?
    private var seenResponses: [String] = []
    private var waiting = false
    private var finished = false
    private var hasRequestUsage = false
    var hasPendingOutput: Bool { !finished && (pendingWindow != nil || generatedEnd.map { end in latest.map { end > $0.completedAt } ?? true } == true) }

    mutating func start(turnID: String?, at date: Date, observed: Bool) {
        self = Self(); self.turnID = turnID; turnStart = observed ? date : nil
        responseStart = observed ? date : nil; observedStart = observed
    }
    mutating func identify(_ id: String) { if turnID == nil { turnID = id } }
    mutating func finish() { finished = true }
    mutating func modelOutput(at date: Date, textDelta: Bool) {
        guard !finished else { return }
        if textDelta, firstTokenLatency == nil, observedStart, let start = turnStart, date >= start {
            firstTokenLatency = date.timeIntervalSince(start)
        }
        // Model output before a background tool returns continues the known
        // generation window; that tool's later result must not reset it.
        if waiting, responseStart == nil, let pendingWindow {
            responseStart = pendingWindow.start; generatedEnd = pendingWindow.end
            self.pendingWindow = nil
        }
        waiting = false
        if responseStart != nil { generatedEnd = max(generatedEnd ?? date, date) }
    }
    mutating func setWaiting(_ value: Bool, at date: Date) {
        guard !finished else { return }
        if value {
            if let start = responseStart, let end = generatedEnd, date >= end, end >= start {
                // Preserve the outgoing model response until its usage arrives.
                // A later inner tool has no new model evidence and cannot
                // manufacture another response from a tiny execution gap.
                if pendingWindow != nil { pendingWindow = nil; ambiguousWindow = true }
                else if !ambiguousWindow { pendingWindow = Window(start: start, end: date) }
                responseStart = nil; generatedEnd = nil
            }
            waiting = true
        }
        else if waiting {
            waiting = false; responseStart = date; generatedEnd = nil
        }
    }
    mutating func inputBoundary(at date: Date) {
        guard !finished else { return }
        guard waiting || generatedEnd == nil else { return } // A background tool finishing mid-response is not a new model request.
        responseStart = date; generatedEnd = nil; waiting = false
    }
    mutating func observeRuntime(total: Int, last: Int?, reasoning: Int?, at date: Date, cached: Bool = false, allowAfterFinish: Bool = false) {
        guard total >= 0 else { return }
        let previous = cumulative
        cumulative = total
        if cached {
            if previous != nil, previous != total {
                responseStart = nil; generatedEnd = nil; pendingWindow = nil; ambiguousWindow = false
                if let latest, latest.source == .runtimeUsage {
                    settledResponses.removeAll { $0 == latest }
                    self.latest = nil
                }
            }
            return
        }
        guard !hasRequestUsage, previous != total, !finished || allowAfterFinish, let last, last > 0, let turnID else { return }
        if ambiguousWindow {
            ambiguousWindow = false; pendingWindow = nil; responseStart = nil; generatedEnd = nil
            return // Multiple unsettled requests cannot be paired with one `last` counter.
        }
        guard let window = window, window.end >= window.start,
              date >= window.end, date.timeIntervalSince(window.end) <= 30 else { return }
        // An unchanged/replayed `last` cannot create a second response. A known
        // output item must precede usage; a startup snapshot alone is not work.
        if let previous, total < previous || last > total - previous { return }
        if let sample = ResponsePerformance(responseID: nil, turnID: turnID, outputTokens: last, reasoningTokens: reasoning,
            startedAt: window.start, completedAt: window.end, source: .runtimeUsage) {
            latest = sample
            record(sample)
        }
        consumeWindow(at: date)
    }
    mutating func observeRequest(id: String, turn: String, output: Int, reasoning: Int?, at date: Date) {
        guard turn == turnID, !id.isEmpty, id.count <= 256, !seenResponses.contains(id) else { return }
        hasRequestUsage = true
        if window == nil, let old = latest, old.source == .runtimeUsage, date >= old.completedAt,
           date.timeIntervalSince(old.completedAt) <= 30,
           let exact = ResponsePerformance(responseID: id, turnID: turn, outputTokens: output, reasoningTokens: reasoning,
               startedAt: old.startedAt, completedAt: old.completedAt, source: .requestUsage) {
            latest = exact; record(exact); seenResponses.append(id)
            return
        }
        guard let window = window, date >= window.end, date.timeIntervalSince(window.end) <= 30 else { return }
        seenResponses.append(id); if seenResponses.count > 64 { seenResponses.removeFirst(seenResponses.count - 64) }
        if let sample = ResponsePerformance(responseID: id, turnID: turn, outputTokens: output, reasoningTokens: reasoning,
            startedAt: window.start, completedAt: window.end, source: .requestUsage) {
            latest = sample
            record(sample)
        }
        consumeWindow(at: date)
    }
    private var window: Window? {
        if let pendingWindow { return pendingWindow }
        if let start = responseStart, let end = generatedEnd { return Window(start: start, end: end) }
        return nil
    }
    private mutating func consumeWindow(at date: Date) {
        if pendingWindow != nil { pendingWindow = nil }
        else { responseStart = date; generatedEnd = nil }
    }
    mutating func merge(from other: Self) {
        guard turnID == other.turnID else { return }
        apply(sample: other.latest, latency: other.firstTokenLatency, responses: other.settledResponses)
    }
    mutating func apply(sample: ResponsePerformance?, latency: TimeInterval?, responses: [ResponsePerformance] = []) {
        if firstTokenLatency == nil, let latency, latency.isFinite, latency >= 0 { firstTokenLatency = latency }
        if !responses.isEmpty { replay(responses) }
        guard let sample, sample.turnID == turnID else { return }
        record(sample)
        if latest == nil || sample.supersedes(latest!) {
            latest = sample
        }
    }

    private mutating func replay(_ responses: [ResponsePerformance]) {
        let identical = responses.count >= Self.identicalReplayMinimum && responses == settledResponses
        if identical || responses.count >= Self.indexedReplayMinimumResponses {
            let needsWindows = responses.contains { $0.responseID == nil }
            let minimum = identical ? Self.indexedReplayMinimumResponses : Self.windowReplayMinimum
            if !needsWindows || responses.count >= minimum {
                replayIndexed(responses, identical: identical, needsWindows: needsWindows)
                return
            }
        }
        for response in responses where response.turnID == turnID { record(response) }
    }

    private mutating func replayIndexed(_ responses: [ResponsePerformance], identical: Bool, needsWindows: Bool) {
        // A named sample can match an earlier anonymous window before its ID.
        // An anonymous sample can match any response in its window. Reverse
        // insertion preserves the first position even after ID collisions.
        var ids: [String: Int] = [:]
        var anonymous: [Window: Int] = [:]
        var windows: [Window: Int] = [:]
        let needsIDs = !needsWindows || responses.contains { $0.responseID != nil }
        if needsIDs { ids.reserveCapacity(max(settledResponses.count, responses.count)) }
        if needsWindows { windows.reserveCapacity(max(settledResponses.count, responses.count)) }
        for i in settledResponses.indices.reversed() {
            let old = settledResponses[i]
            if needsIDs {
                if let id = old.responseID { ids[id] = i }
                else { anonymous[Window(start: old.startedAt, end: old.completedAt)] = i }
            }
            if needsWindows { windows[Window(start: old.startedAt, end: old.completedAt)] = i }
        }
        // Replaying even an identical array can correct a duplicate ID.
        if identical {
            if !needsWindows, ids.count == responses.count { return }
            if windows.count == responses.count, !needsIDs || ids.count + anonymous.count == responses.count { return }
        }
        for (offset, sample) in responses.enumerated() where sample.turnID == turnID {
            let window = Window(start: sample.startedAt, end: sample.completedAt)
            let index: Int?
            if let id = sample.responseID {
                let named = ids[id]
                if let earlier = anonymous[window] { index = min(earlier, named ?? earlier) }
                else { index = named }
            } else { index = windows[window] }
            if let index {
                let old = settledResponses[index]
                guard sample.supersedes(old) else { continue }
                settledResponses[index] = sample
                // A changed key can expose a later match. Discard the index
                // and replay just the remaining suffix against the new order.
                if old.responseID != sample.responseID ||
                    (needsWindows && (old.startedAt != sample.startedAt || old.completedAt != sample.completedAt)) {
                    for rest in responses.dropFirst(offset + 1) where rest.turnID == turnID { record(rest) }
                    return
                }
            } else {
                let next = settledResponses.count
                if let id = sample.responseID { ids[id] = next }
                else if needsIDs { anonymous[window] = next }
                if needsWindows, windows[window] == nil { windows[window] = next }
                settledResponses.append(sample)
            }
        }
    }

    private mutating func record(_ sample: ResponsePerformance) {
        // Usage can replay, or a precise request measurement can replace a
        // previously settled estimate for that response.
        if let index = settledResponses.firstIndex(where: { old in
            if let id = sample.responseID, let oldID = old.responseID { return id == oldID }
            return sample.startedAt == old.startedAt && sample.completedAt == old.completedAt
        }) {
            if sample.supersedes(settledResponses[index]) { settledResponses[index] = sample }
        } else {
            settledResponses.append(sample)
        }
    }
}
