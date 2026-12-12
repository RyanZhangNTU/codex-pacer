import Foundation

public enum ActivitySourceMerger {
    public static func merge(logged: [SessionActivity], streamed: [SessionActivity]) -> [SessionActivity] {
        var result = Dictionary(logged.map { item in
            let value = item.canonicalized()
            return (value.id, value)
        }, uniquingKeysWith: { old, new in
            (new.lastObserved ?? .distantPast) >= (old.lastObserved ?? .distantPast) ? new : old
        })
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
        return CodexSessionOrigin.inheriting(Array(result.values)).filter { !$0.isInternalReview && !$0.isIgnoredCodexSession }
    }
}
