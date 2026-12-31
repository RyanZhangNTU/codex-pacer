import Foundation

/// One bounded row from Pacer's OpenCode plugin journal. Rows carry only the
/// fields Pacer needs; every unknown row is ignored so a newer plugin can add
/// event kinds without breaking an older monitor.
enum OpenCodeJournalRecord: Equatable, Sendable {
    struct Tokens: Equatable, Sendable {
        let input: Int
        let output: Int
        let reasoning: Int
        let cacheRead: Int
        let cacheWrite: Int
        var used: Int { input + output + reasoning + cacheRead + cacheWrite }
    }
    case progress(id: String, session: String, percent: Int, at: Date)
    case output(id: String, session: String, tokens: Int, at: Date, final: Bool)
    case stepStarted(id: String, session: String, at: Date, limit: Int?)
    case stepEnded(id: String, session: String, at: Date, tokens: Tokens?)
    case compactionStarted(id: String, session: String, at: Date)
    case compactionEnded(id: String, session: String, at: Date, failed: Bool)
    case permissionAsked(id: String, session: String, at: Date)
    case permissionReplied(id: String, session: String, at: Date)
    case formCreated(id: String, session: String, at: Date)
    case formClosed(id: String, session: String, at: Date)
    case executionStarted(id: String, session: String, at: Date)
    case executionEnded(id: String, session: String, at: Date)
    case deleted(id: String, session: String, at: Date)

    /// The journal deduplicates by kind and id: a permission reply shares its
    /// request id with the earlier question and must still be applied.
    var identity: String? {
        switch self {
        case .progress(let id, _, _, _): return "progress:\(id)"
        case .output(let id, _, _, _, let final): return "output:\(final ? "final" : "delta"):\(id)"
        case .stepStarted(let id, _, _, _): return "step.started:\(id)"
        case .stepEnded(let id, _, _, _): return "step.ended:\(id)"
        case .compactionStarted(let id, _, _): return "compaction.started:\(id)"
        case .compactionEnded(let id, _, _, let failed): return "compaction.\(failed ? "failed" : "ended"):\(id)"
        case .permissionAsked(let id, _, _): return "permission.asked:\(id)"
        case .permissionReplied(let id, _, _): return "permission.replied:\(id)"
        case .formCreated(let id, _, _): return "form.created:\(id)"
        case .formClosed(let id, _, _): return "form.closed:\(id)"
        case .executionStarted(let id, _, _): return "execution.started:\(id)"
        case .executionEnded(let id, _, _): return "execution.ended:\(id)"
        case .deleted(let id, _, _): return "deleted:\(id)"
        }
    }
}

enum OpenCodeJournal {
    static let maximumLineBytes = 8 * 1024

    static func parse(_ data: Data) -> OpenCodeJournalRecord? {
        guard data.count <= maximumLineBytes,
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any],
              let kind = bounded(object["event"], 32), let rawAt = number(object["at"]), rawAt > 0 else { return nil }
        let at = Date(timeIntervalSince1970: rawAt / 1000)
        func id(_ key: String = "id") -> String? { bounded(object[key], 256) }
        func session(_ key: String = "session") -> String? { bounded(object[key], 256) }

        switch kind {
        case "progress":
            guard let identity = id(), let session = session(), let raw = number(object["percent"]),
                  raw.isFinite, raw >= 0, raw <= 100 else { return nil }
            return .progress(id: identity, session: session, percent: Int(raw.rounded()), at: at)
        case "output":
            guard let identity = id(), let session = session(), let raw = number(object["tokens"]), raw.isFinite, raw >= 0, raw <= 1_000_000_000 else { return nil }
            return .output(id: identity, session: session, tokens: Int(raw), at: at, final: (object["final"] as? Bool) == true)
        case "step.started":
            guard let identity = id(), let session = session() else { return nil }
            let limit = number(object["limit"]).flatMap { value -> Int? in
                guard value.isFinite, value > 0, value <= 100_000_000 else { return nil }
                return Int(value)
            }
            return .stepStarted(id: identity, session: session, at: at, limit: limit)
        case "step.ended":
            guard let identity = id(), let session = session() else { return nil }
            var tokens: OpenCodeJournalRecord.Tokens?
            if let raw = object["tokens"] as? [String: Any] {
                let cache = raw["cache"] as? [String: Any] ?? [:]
                func count(_ value: Any?) -> Int {
                    guard let value = number(value), value.isFinite, value >= 0, value <= 100_000_000 else { return 0 }
                    return Int(value)
                }
                tokens = .init(input: count(raw["input"]), output: count(raw["output"]), reasoning: count(raw["reasoning"]),
                               cacheRead: count(cache["read"]), cacheWrite: count(cache["write"]))
            }
            return .stepEnded(id: identity, session: session, at: at, tokens: tokens)
        case "compaction.started":
            guard let identity = id(), let session = session() else { return nil }
            return .compactionStarted(id: identity, session: session, at: at)
        case "compaction.ended", "compaction.failed":
            guard let identity = id(), let session = session() else { return nil }
            return .compactionEnded(id: identity, session: session, at: at, failed: kind == "compaction.failed")
        case "permission.asked":
            guard let identity = id(), let session = session() else { return nil }
            return .permissionAsked(id: identity, session: session, at: at)
        case "permission.replied":
            guard let identity = id(), let session = session() else { return nil }
            return .permissionReplied(id: identity, session: session, at: at)
        case "form.created":
            guard let identity = id(), let session = session() else { return nil }
            return .formCreated(id: identity, session: session, at: at)
        case "form.replied", "form.cancelled":
            guard let identity = id(), let session = session() else { return nil }
            return .formClosed(id: identity, session: session, at: at)
        case "execution.started":
            guard let identity = id(), let session = session() else { return nil }
            return .executionStarted(id: identity, session: session, at: at)
        case "execution.succeeded", "execution.failed", "execution.interrupted", "idle":
            guard let identity = id(), let session = session() else { return nil }
            return .executionEnded(id: identity, session: session, at: at)
        case "deleted":
            guard let identity = id(), let session = session() else { return nil }
            return .deleted(id: identity, session: session, at: at)
        default:
            return nil
        }
    }

    private static func bounded(_ value: Any?, _ limit: Int) -> String? {
        guard let value = value as? String, !value.isEmpty, value.utf8.count <= limit else { return nil }
        return value
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber else { return nil }
        let type = String(cString: number.objCType)
        guard type != "c", type != "B" else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }
}
