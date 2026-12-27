import Foundation
import CryptoKit

/// Local async questions and Computer Use waits. Keeps only hashed call IDs,
/// acceptance and timestamps, never the question text or JavaScript.
struct CodexLogAttention: Sendable {
    /// Namespace for request IDs emitted by the log fallback.
    static let requestPrefix = "codex-log-question:"
    private static let questionTools: Set<String> = ["request_user_input_async", "functions.request_user_input_async"]
    private static let hexDigits = Array("0123456789abcdef".utf8)
    private struct Call: Sendable {
        let at: Date
        var accepted = false
    }
    private var turn: String?
    private var calls: [String: Call] = [:]
    private var appAccessDeadlines: [String: Date] = [:]
    private(set) var keyedRecords = 0

    mutating func reset() { turn = nil; calls.removeAll(); appAccessDeadlines.removeAll() }

    /// Only the two bundled REPLs can ask for app access this way. An explicit
    /// namespace takes precedence over the older flat tool spelling.
    static func isComputerUse(_ payload: [String: Any]) -> Bool {
        guard payload["type"] as? String == "function_call", let name = payload["name"] as? String else { return false }
        if let namespace = payload["namespace"] as? String {
            guard name == "js" else { return false }
            switch namespace {
            case "mcp__cua_repl", "cua_repl", "mcp__node_repl", "node_repl",
                 "mcp__cua_repl__", "cua_repl__", "mcp__node_repl__", "node_repl__": return true
            default: return false
            }
        }
        return ["mcp__cua_repl__js", "cua_repl__js", "mcp__node_repl__js", "node_repl__js"].contains(name)
    }

    /// The REPL's execution clock stops for elicitations. Allow another five
    /// seconds for dispatch and output, even when the caller extends the timeout.
    private static func appAccessDelay(_ arguments: String?) -> TimeInterval {
        guard let arguments, arguments.utf8.count <= 128 * 1024,
              let document = try? JSONFieldView.document(Data(arguments.utf8)),
              let timeout = try? document.fields(["timeout_ms"])["timeout_ms"]?.integer(), timeout > 0 else { return 35 }
        return max(15, Double(timeout) / 1000 + 5)
    }

    mutating func consume(_ value: [String: Any], activity: SessionActivity, now: Date) {
        guard activity.acceptsLogAttention, let current = activity.turnID,
              [.running, .waitingForInput].contains(activity.phase) else { reset(); return }
        if turn != current { reset(); turn = current }
        guard value["type"] as? String == "response_item", let payload = value["payload"] as? [String: Any] else { return }
        // Skip unrelated tools before parsing a timestamp or hashing a call ID.
        let type = payload["type"] as? String
        let question = type == "function_call" && Self.questionTools.contains(payload["name"] as? String ?? "")
        let computerUse = Self.isComputerUse(payload)
        let reply = type == "message" && payload["role"] as? String == "user"
        guard question || computerUse || (reply && !calls.isEmpty) ||
                (type == "function_call_output" && (!calls.isEmpty || !appAccessDeadlines.isEmpty)) else { return }
        guard payload["turn_id"].map({ $0 as? String == current }) ?? true,
              payload["thread_id"].map({ ($0 as? String)?.lowercased() == activity.threadID }) ?? true else { return }
        guard let stamp = value["timestamp"] as? String, let at = SessionActivity.parseDate(stamp),
              at <= now.addingTimeInterval(300), activity.turnStartedAt.map({ at >= $0 }) == true else { return }
        if reply {
            calls = calls.filter { $0.value.at > at }
            return
        }
        keyedRecords += 1
        guard let id = payload["call_id"] as? String,
              let key = Self.key(thread: activity.threadID ?? activity.id, turn: current, call: id) else { return }
        if computerUse {
            guard appAccessDeadlines.count < 64, appAccessDeadlines[key] == nil else { return }
            appAccessDeadlines[key] = at.addingTimeInterval(Self.appAccessDelay(payload["arguments"] as? String))
        } else if question {
            guard let arguments = payload["arguments"] as? String,
                  let document = try? JSONFieldView.document(Data(arguments.utf8), maximumBytes: 64 * 1024),
                  let questions = try? document.fields(["questions"])["questions"],
                  let count = try? questions.countElements(maximumCount: 64), count > 0, calls[key] == nil else { return }
            if calls.count >= 64, let oldest = calls.min(by: { $0.value.at < $1.value.at })?.key { calls.removeValue(forKey: oldest) }
            calls[key] = Call(at: at)
        } else {
            if appAccessDeadlines.removeValue(forKey: key) != nil { return }
            guard let call = calls[key], at >= call.at else { return }
            guard let output = payload["output"] as? String,
                  let document = try? JSONFieldView.document(Data(output.utf8), maximumBytes: 16 * 1024),
                  (try? document.fields(["accepted"])["accepted"]?.boolean()) == true else {
                calls.removeValue(forKey: key); return
            }
            calls[key]?.accepted = true
        }
    }

    /// A future detection time is the reader's next wake, even at unchanged EOF.
    func nextAppAccess(for activity: SessionActivity) -> PendingAttentionRequest? {
        guard !appAccessDeadlines.isEmpty, activity.acceptsLogAttention, activity.turnID == turn,
              [.running, .waitingForInput].contains(activity.phase), !activity.awaitsCodexGoal,
              activity.parentThreadID == nil, !activity.isCodexDelegation, let thread = activity.threadID,
              let first = appAccessDeadlines.min(by: { ($0.value, $0.key) < ($1.value, $1.key) }) else { return nil }
        return PendingAttentionRequest(id: "codex-app-access:" + first.key, threadID: thread, sourceHostID: nil,
                                       sourceName: nil, kind: .approval, detectedAt: first.value)
    }

    func requests(for activity: SessionActivity) -> [PendingAttentionRequest] {
        guard activity.acceptsLogAttention, activity.turnID == turn,
              [.running, .waitingForInput].contains(activity.phase), let thread = activity.threadID else { return [] }
        return calls.filter { $0.value.accepted }.map { key, call in
            PendingAttentionRequest(id: Self.requestPrefix + key, threadID: thread, sourceHostID: nil,
                sourceName: nil, kind: .input, detectedAt: call.at, questionKey: key)
        }.sorted { $0.id < $1.id }
    }

    /// Thread, turn and call in one opaque key; the call ID itself is not kept.
    static func key(thread: String, turn: String, call: String) -> String? {
        guard !call.isEmpty, call.utf8.count <= 256,
              call.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:-]*\z"#, options: .regularExpression) != nil else { return nil }
        var hex: [UInt8] = []
        hex.reserveCapacity(64)
        for byte in SHA256.hash(data: Data((thread + "\0" + turn + "\0" + call).utf8)) {
            hex.append(hexDigits[Int(byte >> 4)]); hex.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: hex, as: UTF8.self)
    }
}
