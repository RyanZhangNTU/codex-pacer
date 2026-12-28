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
    private enum AppAccess: Sendable {
        case lookup(started: Date)
        case deadline(Date)
    }
    private struct AppCall: Sendable {
        var access: AppAccess
        /// Hashes of the apps it looks up, `unnamedApp` for one held in a variable.
        var apps: Set<String> = []
    }
    private static let appAccessWait: TimeInterval = 5
    private static let unnamedApp = ""
    private static let appLookup = try! NSRegularExpression(pattern:
        #"\b(?:getApp|get_app_state)\s*\((?:\s*(?:\{[^{}]*?\b(?:app|windowId)\s*:\s*)?(?:(["'`])([^"'`$\n]{1,160})\1|([0-9]{1,18})))?"#)
    private var turn: String?
    private var calls: [String: Call] = [:]
    private var appCalls: [String: AppCall] = [:]
    /// Codex grants an app for the conversation or for good, never for one call.
    private var openedApps: Set<String> = []
    private(set) var keyedRecords = 0

    var hasAppCalls: Bool { !appCalls.isEmpty }

    mutating func reset() { turn = nil; calls.removeAll(); appCalls.removeAll() }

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

    /// The first lookup of an app can prompt as soon as review finishes. Calls that
    /// only use apps already opened here, and browser, audio and other calls, get the
    /// REPL's own timeout plus dispatch and output.
    private func appCall(_ arguments: String?, at: Date) -> AppCall {
        let limit = 128 * 1024
        var timeout: TimeInterval = 30, apps: Set<String> = []
        if let arguments, arguments.utf8.count <= limit,
           let document = try? JSONFieldView.document(Data(arguments.utf8)),
           let fields = try? document.fields(["code", "timeout_ms"]) {
            if let code = fields["code"]?.string(limit: limit) {
                let lookups = Self.appLookup.matches(in: code, range: NSRange(code.startIndex..., in: code))
                apps = Set(lookups.map { match in
                    (Range(match.range(at: 2), in: code) ?? Range(match.range(at: 3), in: code)).map { Self.hash(code[$0].lowercased()) } ?? Self.unnamedApp
                })
                // An app held in a variable is most likely one opened before.
                if !apps.isSubset(of: openedApps.isEmpty ? [] : openedApps.union([Self.unnamedApp])) {
                    return AppCall(access: .lookup(started: at), apps: apps)
                }
            }
            if let ms = fields["timeout_ms"]?.integer(), ms > 0 { timeout = Double(ms) / 1000 }
        }
        return AppCall(access: .deadline(at.addingTimeInterval(max(15, timeout + 5))), apps: apps)
    }

    /// The first review in this turn after a lookup starts its wait; a call that
    /// ended without an error opened its apps.
    private mutating func consumeAppEvent(_ value: [String: Any], _ payload: [String: Any], turn current: String,
                                          activity: SessionActivity, now: Date) {
        if let guardian = payload["guardian"] as? [String: Any] {
            guard guardian["parent_turn_id"] as? String == current,
                  let stamp = value["timestamp"] as? String, let at = SessionActivity.parseDate(stamp),
                  at <= now.addingTimeInterval(300) else { return }
            for (key, call) in appCalls {
                if case .lookup(let start) = call.access, at >= start {
                    appCalls[key]?.access = .deadline(at.addingTimeInterval(Self.appAccessWait))
                }
            }
        } else if payload["type"] as? String == "item_completed", let item = payload["item"] as? [String: Any],
                  item["type"] as? String == "McpToolCall", item["status"] as? String == "completed",
                  (item["result"] as? [String: Any])?["isError"] as? Bool != true, let id = item["id"] as? String,
                  let key = Self.key(thread: activity.threadID ?? activity.id, turn: current, call: id),
                  let apps = appCalls[key]?.apps, openedApps.count + apps.count <= 256 {
            openedApps.formUnion(apps)
        }
    }

    mutating func consume(_ value: [String: Any], activity: SessionActivity, now: Date) {
        guard activity.acceptsLogAttention, let current = activity.turnID,
              [.running, .waitingForInput].contains(activity.phase) else { reset(); return }
        if turn != current { reset(); turn = current }
        let outer = value["type"] as? String
        guard outer == "response_item" || (outer == "event_msg" && !appCalls.isEmpty),
              let payload = value["payload"] as? [String: Any] else { return }
        if outer == "event_msg" {
            consumeAppEvent(value, payload, turn: current, activity: activity, now: now)
            return
        }
        // Skip unrelated tools before parsing a timestamp or hashing a call ID.
        let type = payload["type"] as? String
        let question = type == "function_call" && Self.questionTools.contains(payload["name"] as? String ?? "")
        let computerUse = Self.isComputerUse(payload)
        let reply = type == "message" && payload["role"] as? String == "user"
        guard question || computerUse || (reply && !calls.isEmpty) ||
                (type == "function_call_output" && (!calls.isEmpty || !appCalls.isEmpty)) else { return }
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
            guard appCalls.count < 64, appCalls[key] == nil else { return }
            appCalls[key] = appCall(payload["arguments"] as? String, at: at)
        } else if question {
            guard let arguments = payload["arguments"] as? String,
                  let document = try? JSONFieldView.document(Data(arguments.utf8), maximumBytes: 64 * 1024),
                  let questions = try? document.fields(["questions"])["questions"],
                  let count = try? questions.countElements(maximumCount: 64), count > 0, calls[key] == nil else { return }
            if calls.count >= 64, let oldest = calls.min(by: { $0.value.at < $1.value.at })?.key { calls.removeValue(forKey: oldest) }
            calls[key] = Call(at: at)
        } else {
            if appCalls.removeValue(forKey: key) != nil { return }
            guard let call = calls[key], at >= call.at else { return }
            guard let output = payload["output"] as? String,
                  let document = try? JSONFieldView.document(Data(output.utf8), maximumBytes: 16 * 1024),
                  (try? document.fields(["accepted"])["accepted"]?.boolean()) == true else {
                calls.removeValue(forKey: key); return
            }
            calls[key]?.accepted = true
        }
    }

    /// A future deadline is the reader's next wake. Passing the read time
    /// also fixes the deadline of a request the reader is about to show.
    mutating func nextAppAccess(for activity: SessionActivity, now: Date? = nil) -> PendingAttentionRequest? {
        guard !appCalls.isEmpty, activity.acceptsLogAttention, activity.turnID == turn,
              [.running, .waitingForInput].contains(activity.phase), !activity.awaitsCodexGoal,
              activity.parentThreadID == nil, !activity.isCodexDelegation, let thread = activity.threadID else { return nil }
        // Until the review arrives, allow 15 seconds unless the user reviews this turn.
        let userReviews = activity.codexApprovalReviewer?.turn == turn && activity.codexApprovalReviewer?.kind == .user
        let deadlines = appCalls.lazy.map { key, call in
            switch call.access {
            case .lookup(let start): return (start.addingTimeInterval(userReviews ? Self.appAccessWait : 15), key)
            case .deadline(let at): return (at, key)
            }
        }
        guard let (deadline, key) = deadlines.min(by: <) else { return nil }
        // Once shown, a late review must not clear and replay the same reminder.
        if let now, deadline <= now { appCalls[key]?.access = .deadline(deadline) }
        return PendingAttentionRequest(id: PendingAttentionRequest.codexAppAccessPrefix + key, threadID: thread, sourceHostID: nil,
                                       sourceName: nil, kind: .approval, detectedAt: deadline)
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
        return hash(thread + "\0" + turn + "\0" + call)
    }

    private static func hash(_ text: String) -> String {
        var hex: [UInt8] = []
        hex.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(text.utf8)) {
            hex.append(hexDigits[Int(byte >> 4)]); hex.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: hex, as: UTF8.self)
    }
}
