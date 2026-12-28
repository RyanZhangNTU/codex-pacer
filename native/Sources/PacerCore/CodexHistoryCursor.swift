import Foundation

/// Observes the dictionary already consumed by SessionActivity. The live meter owns
/// window timing. Accounting can still be useful when no window was measurable.
struct CodexHistoryCursor {
    // Imports resume within a turn. Only keyed response IDs and numeric
    // accounting state can leave the cursor.
    struct Resume: Codable {
        var cumulative: Int?
        var seen = false
        var partial = false
        var id: String?
        var at: Int?
        var output: Int?
        var exact = false
        var lastBoundary: Int?
        var recent: [String]?
        var called: Bool?
    }
    var resume: Resume {
        .init(cumulative: previous, seen: seenOutput, partial: partial, id: pending?.request.id,
              at: pending?.request.at, output: pending?.request.tokens.output, exact: pending?.exact ?? false,
              lastBoundary: lastBoundary, recent: recent, called: called)
    }
    mutating func restore(_ state: Resume, turn: String?) {
        self.turn = turn
        previous = state.cumulative; seenOutput = state.seen; partial = state.partial
        lastBoundary = state.lastBoundary; called = state.called ?? false
        recent = Array((state.recent ?? []).suffix(64))
        if let id = state.id, let at = state.at {
            pending = (HistoryRequest(id: id, at: at, tokens: .init(output: state.output)), state.exact)
        }
    }
    var partial = false
    /// Another read records what this one leaves out, so nothing of a turn is
    /// missing before `since`.
    var covered = false
    var pendingHooks: [CodexHookEvent] = []
    private var turn: String?
    private var previous: Int?
    private var firstOutput: Int?
    /// The read holds the current turn from its start.
    private var opened = false
    private var first: HistoryRequest?
    private var pending: (request: HistoryRequest, exact: Bool)?
    private var trigger: HistoryTrigger = .unknown
    private var lastBoundary: Int?
    private var waiting = false
    private var permissionAt: Int?
    private var appAccessStart: Date?
    var waitingForApp: Bool { appAccessStart != nil }
    private var background = false
    private var seenOutput = false
    /// Whether the current turn has called a tool.
    private var called = false
    private var recent = [String]()

    // The display can recover a turn from a prelude or a terminal duration.
    // History needs an owned anchor in the contiguous read, even on attach.
    private var needsOwner = true
    private var ownedTurn: String?
    private var skippedAt: Int?
    /// When the turn was followed again after a skip.
    private var resumedAt: Int?

    /// `at` is when the read skipped bytes; `settle` marks the turn again once
    /// it is followed after them.
    mutating func skip(at date: Date? = nil) {
        needsOwner = true
        ownedTurn = nil
        resumedAt = nil
        partial = true
        if let date { skippedAt = max(skippedAt ?? 0, date.historyMS) }
    }

    func owns(_ activity: SessionActivity) -> Bool {
        !needsOwner && ownedTurn != nil && ownedTurn == activity.turnID && activity.ownsHistorySegment
    }

    mutating func live(_ value: [String: Any], activity: SessionActivity, since: Int, into batch: inout HistoryBatch) {
        guard let thread = activity.threadID, let outer = value["type"] as? String,
              let payload = value["payload"] as? [String: Any] else { return }
        if outer == "session_meta" {
            if (payload["id"] as? String)?.lowercased() == thread { needsOwner = false }
            else { skip() }
            return
        }
        guard let current = activity.turnID,
              payload["thread_id"].map({ ($0 as? String)?.lowercased() == thread }) ?? true,
              payload["turn_id"].map({ $0 as? String == current }) ?? true else { return }
        if payload["turn_id"] != nil {
            let anchor = outer == "turn_context" || outer == "event_msg" && payload["type"] as? String == "task_started"
            if payload["thread_id"] != nil || !needsOwner && anchor {
                // A turn's start marks its own state.
                let resumed = needsOwner && !anchor ? skippedAt : nil
                needsOwner = false
                ownedTurn = current
                skippedAt = nil
                if let resumed, let stamp = value["timestamp"] as? String, let date = SessionActivity.parseDate(stamp) {
                    resumedAt = max(date.historyMS, resumed + 1)
                }
            }
        }
        guard owns(activity) else { return }
        consume(value, activity: activity, since: since, into: &batch)
    }

    /// Marks the state of a turn followed again after a skip. Call it after each read: what was already
    /// written can hold the turn's ending.
    mutating func settle(_ activity: SessionActivity, since: Int, into batch: inout HistoryBatch) {
        guard let at = resumedAt else { return }
        resumedAt = nil
        guard at >= since, owns(activity), [.running, .waitingForInput].contains(activity.phase) else { return }
        batch.state(activity, at: Date(timeIntervalSince1970: Double(at) / 1000))
    }

    mutating func hooks(_ events: [CodexHookEvent], activity: SessionActivity, into batch: inout HistoryBatch) {
        for e in events where (e.agent ?? e.thread) == activity.threadID && e.turn != nil && e.turn == activity.turnID {
            if e.kind.isCompaction, e.compactTrigger != .unknown { trigger = e.compactTrigger }
            if e.kind == .permissionRequest, activity.codexApprovalReviewer?.kind == .user,
               activity.codexApprovalReviewer?.turn == e.turn, activity.phase == .running {
                batch.add(activity, at: e.at, .state(.waitingForUser)); waiting = true; permissionAt = e.at.historyMS
            }
        }
    }

    /// A Computer Use wait begins on a timer. Only the end of the open call
    /// or its turn clears it, even if another tool writes to the same rollout.
    mutating func appAccess(_ request: PendingAttentionRequest?, activity: SessionActivity, since: Int,
                            now: Date, into batch: inout HistoryBatch) {
        guard activity.phase == .running else { appAccessStart = nil; return }
        if let request {
            let start = max(request.detectedAt, Date(timeIntervalSince1970: Double(since) / 1000))
            appAccessStart = start
            batch.add(activity, at: start, .state(.waitingForUser))
        } else if let start = appAccessStart {
            appAccessStart = nil
            // Use the rollout time for a reply, the read time for a hook-only close.
            let end = activity.lastObserved.flatMap { $0 >= start ? $0 : nil }
            batch.state(activity, at: end ?? now)
        }
    }

    mutating func consume(_ value: [String: Any], activity a: SessionActivity, since: Int, into batch: inout HistoryBatch,
                          importKey: HistoryKey? = nil, parsedDate: Date? = nil) {
        guard a.ownsHistorySegment, let current = a.turnID, let p = value["payload"] as? [String: Any],
              let outer = value["type"] as? String, let stamp = value["timestamp"] as? String,
              let date = parsedDate ?? SessionActivity.parseDate(stamp),
              (p["turn_id"] as? String).map({ $0 == current }) ?? true,
              (p["thread_id"] as? String).map({ $0.lowercased() == a.threadID }) ?? true else { return }
        guard date.historyMS >= since else {
            guard covered else { return }
            // The record can begin between the two accounting records of one reply.
            var earlier = HistoryBatch()
            consume(value, activity: a, since: 0, into: &earlier, parsedDate: date)
            // A seed stands apart from what follows it.
            if since == .max { opened = false }
            return
        }
        let kind = p["type"] as? String, ms = date.historyMS
        if current != turn {
            turn = current; first = nil; pending = nil; firstOutput = nil; recent.removeAll()
            appAccessStart = nil
            waiting = false; permissionAt = nil; background = false; seenOutput = false; called = false; trigger = .unknown; lastBoundary = nil
            partial = !covered; opened = false
        }
        if !pendingHooks.isEmpty { hooks(pendingHooks, activity: a, into: &batch); pendingHooks.removeAll() }
        if waiting && a.phase != .waitingForInput && outer != "token_usage_record" && ms > (permissionAt ?? 0) {
            batch.state(a, at: date); waiting = false; permissionAt = nil
        }
        if outer == "event_msg", kind == "task_started" {
            // The attach prelude can already have established this turn before
            // the cursor reaches its actual start in the contiguous tail.
            partial = false; opened = true
            batch.state(a, at: date, continuation: a.historyContinues)
        }
        if outer == "response_item" {
            if kind == "reasoning" || kind == "message" && p["role"] as? String == "assistant" {
                seenOutput = true
            }
            if let call = CodexProgressEvidence.identifier(p["call_id"]) {
                if kind == "function_call" || kind == "custom_tool_call" || kind == "pacer_progress_call" {
                    seenOutput = true; called = true
                    let name = HistoryMetadata.identifier(p["name"] as? String)
                    batch.add(a, at: date, .tool(.init(id: call, name: name, start: ms, mode: .foreground)))
                    if a.phase == .waitingForInput { batch.state(a, at: date); waiting = true }
                } else if kind == "function_call_output" || kind == "custom_tool_call_output" || kind == "pacer_progress_result" {
                    batch.add(a, at: date, .tool(.init(id: call, end: ms)))
                }
            }
        }
        if background != (a.currentBackgroundWait != nil) {
            background = a.currentBackgroundWait != nil; batch.state(a, at: date)
        }
        if outer == "compacted" || (outer == "event_msg" && kind == "item_completed" &&
            (p["item"] as? [String: Any])?["type"] as? String == "ContextCompaction") {
            if lastBoundary.map({ abs(ms - $0) > 10_000 }) ?? true {
                // Rollouts don't say what started a compaction. /compact runs as a turn of its own and calls no tool.
                batch.add(a, at: date, .compact(.init(at: ms, trigger: trigger == .unknown && called ? .automatic : trigger)))
                lastBoundary = ms; trigger = .unknown
            }
        }
        if outer == "event_msg", kind == "item_completed", let n = SessionActivity.loggedFirstOutput(p),
           n.isFinite, n > 0, n <= Double(ms), firstOutput == nil { firstOutput = Int(n) }
        if outer == "event_msg", kind == "task_complete" || kind == "turn_aborted" {
            // An import parses the stamp with another parser, which can differ
            // in the last bits: compare at the stored millisecond.
            guard a.phaseChangedAt?.historyMS == ms || a.awaitsCodexGoal else { return }
            batch.state(a, at: date)
            let reported = ClaudeQuotaDecoder.number(p["time_to_first_token_ms"]).map { $0 / 1000 }
            if importKey == nil, var r = first, !r.partial, r.ttft == nil || reported != nil,
               let latency = reported ?? a.firstTokenLatency, latency.isFinite, latency >= 0, latency <= 3600,
               let duration = r.duration, Int(latency * 1000) <= duration {
                r.ttft = Int(latency * 1000); r.firstOutput = reported != nil ? .reported : .observed
                batch.add(a, at: date, .request(r))
            }
        }
        let exact = outer == "token_usage_record"
        guard exact || outer == "event_msg" && kind == "token_count" else { return }
        if !exact, importKey == nil {
            for fact in Self.quota(p) { batch.add(a, at: date, fact) }
        }
        let info = p["info"] as? [String: Any]
        guard let usage = (exact ? p["usage"] : info?["last_token_usage"]) as? [String: Any],
              let output = TaskContextLevel.count(usage["output_tokens"]), output > 0 else { return }
        let rawID: String
        let requestID: String
        if exact {
            guard let id = p["response_id"] as? String, !id.isEmpty, id.utf8.count <= 256,
                  p["thread_id"] as? String == a.threadID, p["turn_id"] as? String == current else { return }
            requestID = importKey?.digest("request", current, id) ?? id
            guard !recent.contains(requestID) else { return }
            recent.append(requestID); if recent.count > 64 { recent.removeFirst() }
            rawID = id
        } else {
            let total = info?["total_token_usage"] as? [String: Any]
            guard let cumulative = TaskContextLevel.count(total?["output_tokens"]), cumulative != previous else { return }
            let before = previous; previous = cumulative
            let reconciled = before.map { cumulative >= $0 && cumulative - $0 == output } ?? false
            guard seenOutput || pending?.exact == true || reconciled || a.historyAccountingOnly else { return }
            if let before, cumulative < before || cumulative - before < output { partial = true; return }
            rawID = "count-\(cumulative)"
            requestID = importKey?.digest("request", current, rawID) ?? rawID
        }
        // The same response may have both accounting records in either order.
        // Codex can hold the counter back until the response's tools are done.
        let pair = pending.flatMap { prev -> HistoryRequest? in
            let wait = ms - prev.request.at
            guard prev.exact != exact, !seenOutput, wait >= 0, prev.exact || wait <= 30_000,
                  prev.request.tokens.output == output || a.responsePerformance?.responseID == rawID else { return nil }
            return prev.request
        }
        var r = pair ?? HistoryRequest(id: requestID, at: ms, tokens: .init(), partial: partial)
        if r.speed == .unspecified { r.speed = a.speedMode }
        if exact || pair == nil { r.tokens.output = output }
        r.tokens.reasoning = TaskContextLevel.count(usage["reasoning_output_tokens"]) ?? r.tokens.reasoning
        if let input = TaskContextLevel.count(usage["input_tokens"]), let read = TaskContextLevel.count(usage["cached_input_tokens"]),
           input >= read, r.tokens.input == nil {
            let write = TaskContextLevel.count(usage["cache_write_input_tokens"]) ?? 0
            if write <= input - read {
                r.tokens.input = input - read - write; r.tokens.read = read; r.tokens.write = write
            } else { r.partial = true }
        }
        r.context = TaskContextLevel.count(usage["total_tokens"]) ?? r.context
        r.capacity = TaskContextLevel.count(info?["model_context_window"]) ?? r.capacity
        if importKey == nil, let sample = a.responsePerformance, sample.turnID == current,
           sample.responseID == rawID || (!exact && sample.responseID == nil && sample.outputTokens == output &&
              (0...30_000).contains(ms - sample.completedAt.historyMS)) {
            r.start = sample.startedAt.historyMS; r.end = sample.completedAt.historyMS; r.timing = .observed
            if let firstOutput, firstOutput >= sample.startedAt.historyMS, firstOutput <= sample.completedAt.historyMS {
                r.ttft = firstOutput - sample.startedAt.historyMS; r.firstOutput = .observed
            }
        }
        if opened, first == nil || first?.id == r.id { first = r }
        pending = pair == nil ? (r, exact) : nil
        firstOutput = nil; seenOutput = false
        batch.add(a, at: date, .request(r))
    }

    static func quota(_ payload: [String: Any]) -> [HistoryObservation.Fact] {
        guard let limits = payload["rate_limits"] as? [String: Any] else { return [] }
        var result: [HistoryObservation.Fact] = []
        for lane in ["primary", "secondary"] {
            guard let w = limits[lane] as? [String: Any], let minutes = TaskContextLevel.count(w["window_minutes"]),
                  let reset = TaskContextLevel.count(w["resets_at"]), reset < 253_402_300_800,
                  let used = ClaudeQuotaDecoder.number(w["used_percent"]), (0...100).contains(used) else { continue }
            guard let bucket = HistoryMetadata.identifier(limits["limit_id"] as? String ?? "codex") else { continue }
            result.append(.rollout(window: bucket + "/" + lane, minutes: minutes, reset: reset * 1000, used: used))
        }
        return result
    }
}
