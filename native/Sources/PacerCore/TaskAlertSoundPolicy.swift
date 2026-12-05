import Foundation

public enum TaskAlertSoundPreferences {
    public static let enabledKey = "taskAlertSound"
    public static let nameKey = "taskAlertSoundName"
    public static let defaultEnabled = false
    public static let defaultName = "Glass"

    public static func enabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) == nil ? defaultEnabled : defaults.bool(forKey: enabledKey)
    }

    public static func resolvedName(_ saved: String?, available: [String]) -> String {
        guard let saved, available.contains(saved) else { return defaultName }
        return saved
    }
}

/// Consumes incoming notices once, before either host decides whether to show a pop-up.
public struct TaskAlertSoundPolicy: Sendable {
    public enum EventID: Hashable, Sendable {
        case request(activity: String, key: String, occurrence: Date?)
        case waiting(activity: String, turn: String?, since: Date)
        case ending(activity: String, turn: String)
    }

    private var consumed = Set<EventID>()
    private var unidentifiedWaits = Set<EventID>()
    private var lastSound: TimeInterval?

    public init() {}

    /// Consume even muted and coalesced events so later deliveries cannot replay them.
    public mutating func consume(_ arrivals: [IslandAlertPresentation.Item], enabled: Bool,
                                 uptime: TimeInterval) -> EventID? {
        let requestPhases = Set(arrivals.compactMap(\.requestPhaseID))
        let fresh = arrivals.filter { item in
            let isNew = consumed.insert(item.eventID).inserted
            // A phase can reach us before its request. Only the first matching
            // request claims it, so a second call in the same turn can still sound.
            if let phase = item.requestPhaseID {
                if unidentifiedWaits.remove(phase) != nil { return false }
            } else if case .waiting = item.eventID, isNew {
                if requestPhases.contains(item.eventID) { return false }
                unidentifiedWaits.insert(item.eventID)
            }
            return isNew && !item.isBackfill
        }
        consumed.formUnion(requestPhases)
        guard enabled, let lead = IslandAlertPresentation(arrivals: fresh)?.latest,
              lastSound.map({ uptime - $0 >= 2 }) ?? true else { return nil }
        lastSound = uptime
        return lead.eventID
    }
}

extension ActivityApplicationState {
    /// A request-only row can lack the family metadata its source has already observed.
    public func alertItems(for notices: [IslandNotice], tasks: ActivityTaskPresentation) -> [IslandAlertPresentation.Item] {
        let items = notices.compactMap { IslandAlertPresentation.Item(notice: $0, rows: tasks.rows, requests: tasks.requests) }
        guard !items.isEmpty, !tasks.requests.isEmpty else { return items }
        let roots = Set(tasks.groups.map(\.primary.id))
        let providers = Set(items.filter { !roots.contains($0.activity.id) }.map(\.activity.provider))
        let nonRoots = Set(providers.flatMap { knownActivities(for: $0) }
            .filter { !IslandAlertPresentation.isTopLevel($0) }.map(\.id))
        return items.filter { !nonRoots.contains($0.activity.id) }
    }
}
