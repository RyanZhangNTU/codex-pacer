import Foundation

// Both arrays are live for the entire comparison. A shared immutable Swift
// buffer proves identity even for dictionaries, equivalent Unicode spellings
// and signed zero. Never save an address or infer identity from value equality.
extension Array where Element == SessionActivity {
    func sharesRows(with other: Self) -> Bool {
        guard count == other.count else { return false }
        return isEmpty || withUnsafeBufferPointer { left in
            other.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }
}

/// Codex's local rollouts can overlap with Desktop and remote observations.
/// Resolve that overlap before publishing into the shared activity state.
struct CodexActivityInput: Sendable {
    private var projection: ActivitySourceMerger.Projection?
    private var resolvedRequests: [PendingAttentionRequest]?

    var logged: [SessionActivity] = [] {
        didSet { if !logged.sharesRows(with: oldValue) { projection = nil; resolvedRequests = nil } }
    }
    var streamed: [SessionActivity] = [] {
        didSet { if !streamed.sharesRows(with: oldValue) { projection = nil; resolvedRequests = nil } }
    }
    var delegatedRollouts: [SessionActivity] = [] {
        didSet { if !delegatedRollouts.sharesRows(with: oldValue) { projection = nil; resolvedRequests = nil } }
    }
    var streamedRequests: [PendingAttentionRequest] = [] { didSet { resolvedRequests = nil } }
    var loggedRequests: [PendingAttentionRequest] = [] { didSet { resolvedRequests = nil } }
    var excludedIDs: Set<String> = []
    var attentionThreads: Set<String> = [] { didSet { resolvedRequests = nil } }
    var connected = false { didSet { resolvedRequests = nil } }
    var endings: [String: SessionActivity] = [:]

    var knownActivities: [SessionActivity] { logged + streamed + delegatedRollouts + Array(endings.values) }

    func snapshot(inbox: CompletionInbox) -> HarnessActivity {
        let ready = Array(endings.values)
        let live = ready.isEmpty ? streamed : ActivitySourceMerger.merge(logged: ready, streamed: streamed)
        let activities = ActivitySourceMerger.merge(logged: logged + delegatedRollouts, streamed: live)
        return .init(activities: activities, requests: requests)
    }

    mutating func incrementalSnapshot(inbox: CompletionInbox) -> HarnessActivity {
        // A one-shot ending changes the stream input order. It must pass
        // through both merges and be released after observation as usual.
        guard endings.isEmpty else { return snapshot(inbox: inbox) }
        let activities: [SessionActivity]
        if let projection { activities = projection.activities() }
        else {
            (projection, activities) = ActivitySourceMerger.Projection.prepare(logged: logged + delegatedRollouts, streamed: streamed)
        }
        let pending = resolvedRequests ?? requests
        resolvedRequests = pending
        return .init(activities: activities, requests: pending)
    }

    mutating func releaseVisibleEndings(inbox: CompletionInbox) {
        endings.removeAll()
    }

    private var requests: [PendingAttentionRequest] {
        let liveInputs = Set(streamedRequests.filter { $0.sourceHostID == nil && $0.kind == .input }.map(\.threadID))
        let authoritative = attentionThreads.filter { thread in
            if streamedRequests.contains(where: { $0.threadID == thread }) { return true }
            guard connected, let live = streamed.first(where: { $0.sourceHostID == nil && $0.threadID == thread && $0.hasLiveEvidence }) else { return false }
            let logged = logged.first { $0.threadID == thread }
            return logged?.turnID == nil || logged?.turnID == live.turnID
        }
        let fallback = loggedRequests.filter { request in
            guard !liveInputs.contains(request.threadID), !authoritative.contains(request.threadID) else { return false }
            if let live = streamed.first(where: { $0.sourceHostID == nil && $0.threadID == request.threadID && $0.hasLiveEvidence }) {
                if let start = live.turnStartedAt, start > request.detectedAt { return false }
                if [.completed, .interrupted].contains(live.phase), (live.phaseChangedAt ?? .distantPast) >= request.detectedAt { return false }
            }
            return true
        }
        return streamedRequests + fallback
    }
}
