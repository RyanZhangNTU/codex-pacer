import Foundation

public enum ActivitySourceMerger {
    public static func merge(logged: [SessionActivity], streamed: [SessionActivity]) -> [SessionActivity] {
        var result = initial(pairs(logged))
        overlay(streamed, on: &result)
        return visible(result)
    }

    // A fresh dictionary can enumerate the same keys in another order.
    // Cache the per-ID winners *before* origin inheritance, never a traversal.
    // Replay the original logged pairs and each non-review stream key in
    // source order. The first such key always inserts or already exists.
    // No overlay removes a key, and keys never consult each other's values.
    struct Projection: Sendable {
        private let logged: [(String, SessionActivity)]
        private let winners: [(String, SessionActivity)]

        static func prepare(logged: [SessionActivity], streamed: [SessionActivity]) -> (Projection?, [SessionActivity]) {
            let inputs = pairs(logged)
            var result = initial(inputs)
            overlay(streamed, on: &result)
            var winners: [(String, SessionActivity)] = []
            winners.reserveCapacity(streamed.count)
            for row in streamed where !row.isInternalReview {
                let id = row.canonicalID
                guard let winner = result[id] else { return (nil, visible(result)) }
                winners.append((id, winner))
            }
            return (Projection(logged: inputs, winners: winners), visible(result))
        }

        func activities() -> [SessionActivity] {
            var result = initial(logged)
            for (id, value) in winners { result[id] = value }
            return visible(result)
        }
    }

    private static func pairs(_ logged: [SessionActivity]) -> [(String, SessionActivity)] {
        logged.map { item in
            let value = item.canonicalized()
            return (value.id, value)
        }
    }

    private static func initial(_ pairs: [(String, SessionActivity)]) -> [String: SessionActivity] {
        Dictionary(pairs, uniquingKeysWith: { old, new in
            (new.lastObserved ?? .distantPast) >= (old.lastObserved ?? .distantPast) ? new : old
        })
    }

    private static func overlay(_ streamed: [SessionActivity], on result: inout [String: SessionActivity]) {
        for item in streamed {
            var value = item.canonicalized()
            guard !value.isInternalReview else { continue }
            if var previous = result[value.id] {
                // Numeric reports and a bound goal can arrive on the other
                // transport even when it does not supply the active turn.
                previous.mergeCodexRequestEvidence(from: value)
                value.mergeCodexRequestEvidence(from: previous)
                result[value.id] = previous
            }
            if value.phase == .unknown, let previous = result[value.id], previous.turnID == value.turnID,
               [.completed, .interrupted].contains(previous.phase) { continue }
            if let previous = result[value.id], value.hasLiveEvidence {
                if previous.turnID != value.turnID && (!value.liveTurnStarted ||
                    (previous.phaseChangedAt ?? .distantPast) > (value.phaseChangedAt ?? .distantPast)) { continue }
                if [.completed, .interrupted].contains(previous.phase),
                   (previous.phaseChangedAt ?? .distantPast) > (value.lastObserved ?? .distantPast) { continue }
            } else if let previous = result[value.id],
                      (previous.lastObserved ?? .distantPast) > (value.lastObserved ?? .distantPast) { continue }
            if value.title == nil, !value.titleWasExplicitlyCleared, let title = result[value.id]?.title {
                value.updateTitle(title)
            }
            if let previous = result[value.id] {
                value.mergePerformance(from: previous)
                value.mergeDisplayMetadata(from: previous)
            }
            result[value.id] = value
        }
    }

    private static func visible(_ result: [String: SessionActivity]) -> [SessionActivity] {
        // Keys here are unique canonical IDs. Without a parent there is
        // neither inheritance nor another duplicate for inheriting to fold.
        let values = Array(result.values)
        let rows = values.contains { $0.parentThreadID != nil } ? CodexSessionOrigin.inheriting(values) : values
        return rows.filter { !$0.isInternalReview && !$0.isIgnoredCodexSession }
    }
}
