import Foundation

/// Resume state contains only public metadata, measurements and keyed IDs.
/// A partial line is never written to the journal.
struct HistoryImportCursor: Codable {
    // Claude writes several blocks per response. Hold one keyed request
    // across checkpoints so only its final block closes the window.
    struct Response: Codable {
        let id: String
        var model: String?
        var tokens: HistoryTokens
        var speed: HistorySpeed
        var begin: Int?
        var end: Int
    }
    var response: Response?
    var boundary, previousEnd: Int?
    // A response may have begun without a known input. An input arriving
    // during that response must still wait for the next one.
    struct RolloutWindow: Codable { let begin: Int? }
    var codexWindow: RolloutWindow?
    // A prompt to Claude that has no answer yet.
    struct Prompt: Codable {
        let id: String
        let at: Int
        /// A background task's report, with which the turn before goes on.
        let wakes: Bool
        /// The record says who sent it. That of a local command doesn't.
        let sent: Bool
    }
    var prompt: Prompt?
    var continuation: Bool?
    // When Claude's last words ended the turn, with nothing after them, and
    // the call with which a subagent hands its work back.
    var closing: Int?
    var handback: String?
    var segment, parent, project, model: String?
    var start: Int?
    var last: Int?
    var ended = false
    var delegated = false, ignored = false, inherited = false
    // Optional for journals written before segment provenance.
    var owned, partial, review, guardian: Bool?
    var speedMode, nextSpeedMode: HistorySpeed?
    var usage: CodexHistoryCursor.Resume?
    var deepTurn: Int?
    var deepSearches: DeepSeekPricing.Searches?
    var workBuddy: WorkBuddyHistory?
    /// The turn waits for the user, so nothing is missing from a long silence.
    var waiting: Bool?
    /// Keyed question or approval to its enclosing DeepSeek program, if any.
    var questions: [String: String]?
    var programs: [String: Int]?
    var official = true
    var harnessHeader = false
    var failed = false
}

/// What the live readers have of the turns in the logs of a read-back.
struct HistoryFollowed {
    /// They stopped here and went on there.
    let loss, bind: Int
    /// The turns that they had recorded whole until the loss, and those that
    /// they have seen again since.
    var known = Set<String>(), again = Set<String>()
}

final class HistoryImportParser {
    let file: HistoryImportFile
    private let key: HistoryKey
    private let session: String
    private let floor, until: Int
    /// Facts count from here on. A read-back reads on from what came before.
    let since: Int
    private let followed: HistoryFollowed?
    private var state: HistoryImportCursor
    private var activity: SessionActivity
    private var codex = CodexHistoryCursor()
    private var claude = ClaudeTranscriptContext()
    private(set) var days: [Int: HistoryDay] = [:]
    private(set) var count = 0
    var skipped = [String: Int]()
    var resume: HistoryImportCursor {
        var result = state
        if file.provider == .codex {
            result.usage = codex.resume
            result.speedMode = activity.speedMode
            result.nextSpeedMode = activity.nextSpeedMode
        }
        return result
    }
    init(file: HistoryImportFile, key: HistoryKey, floor: Int, until: Int, since: Int? = nil, followed: HistoryFollowed? = nil) {
        self.file = file; self.key = key; self.floor = floor; self.until = until
        self.since = since ?? floor; self.followed = followed
        session = key.session(file.provider, home: file.home, thread: file.thread)
        state = file.checkpoint.cursor ?? .init()
        if let parent = file.parent { state.parent = key.session(file.provider, home: file.home, thread: parent) }
        activity = SessionActivity(id: file.thread, sessionID: file.thread)
        if let saved = state.usage {
            if state.owned == nil {
                state.owned = !state.inherited && (state.segment != nil || state.delegated || state.parent != nil || state.project != nil)
                state.partial = state.delegated && state.segment != nil
            }
            if state.inherited { discardTurn() }
            else { codex.restore(saved, turn: state.segment) }
            var meta: [String: Any] = ["id": file.thread, "embedded": state.delegated,
                                       "delegated": state.delegated, "ignoredSession": state.ignored]
            if state.review == true { meta["source"] = ["subagent": "review"] }
            if state.guardian == true { meta["thread_source"] = "guardian_review" }
            activity.consume(["type": "session_meta", "payload": meta])
            if let id = state.segment, let start = state.start {
                let stamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(start) / 1000))
                activity.consume(["type": "event_msg", "timestamp": stamp, "payload": ["type": "task_started", "turn_id": id]])
                if let model = state.model {
                    activity.consume(["type": "turn_context", "timestamp": stamp, "payload": ["turn_id": id, "model": model]])
                }
            }
            activity.speedMode = state.speedMode ?? .unspecified
            activity.nextSpeedMode = state.nextSpeedMode ?? .unspecified
        }
    }
    func drain() { days.removeAll(); skipped.removeAll(); count = 0 }
    func consume(_ data: Data) {
        switch file.provider {
        case .claude: transcript(data)
        case .codex: rollout(data)
        case .deepseek: harness(data)
        case .workbuddy, .workbuddyAI: workBuddy(data)
        default: break
        }
    }
    /// Rows that a service's own translator made, as the live reader gets them.
    func consume(_ rows: [HistoryObservation]) {
        for row in rows where row.at < until {
            if let parent = row.parent { state.parent = key.session(file.provider, home: file.home, thread: parent) }
            state.project = row.project ?? state.project; state.model = row.model ?? state.model
            let id = key.digest("segment", session, row.turn)
            begin(id, at: row.started ?? row.at, continuation: row.continuation)
            if case .state(.running) = row.fact, state.ended { state.ended = false }
            let began: Int? = switch row.fact {
            case .tool(let tool): tool.start
            case .request(let request): request.start
            default: nil
            }
            evidence(row.at, toolStart: began)
            emit(row.fact, at: row.at)
            if case .state(let mark) = row.fact { state.waiting = mark == .waitingForUser ? true : nil }
            if row.ends { state.ended = true }
        }
    }

    var owner: HistoryImportOwner? {
        guard file.provider == .codex else { return nil }
        return .init(session: session, parent: state.parent, delegated: state.delegated,
                     ignored: state.ignored, review: state.review == true, guardian: state.guardian == true)
    }
    private var accounting: Bool { state.guardian == true || state.model?.lowercased().hasPrefix("codex-auto-review") == true }
    private var origin: HistoryOrigin { state.delegated ? .delegated : .direct }

    private func discardTurn() {
        state.segment = nil; state.start = nil; state.last = nil; state.model = nil
        state.boundary = nil; state.codexWindow = nil
        codex = CodexHistoryCursor()
        activity.markDiscontinuity()
    }

    /// Whether the live readers have this turn from its start to the loss.
    private func known(_ id: String) -> Bool { followed?.known.contains(id) == true }
    /// From where on this log tells how a turn went.
    private func first(_ id: String) -> Int { followed.flatMap { known(id) ? $0.loss : nil } ?? since }

    private func change(_ at: Int, _ body: (inout HistorySegment) -> Void) {
        guard let id = state.segment, at >= since, at < until else { return }
        let day = HistoryStore.day(at)
        if days[day]?.segments[id] == nil {
            days[day, default: .init()].segments[id] = HistorySegment(id: id, session: session, provider: file.provider,
                parent: state.parent, project: accounting ? nil : state.project, model: state.model,
                start: max(day, since, min(at, state.start ?? at)), last: at,
                partial: (state.start ?? 0) < since && !known(id) || state.partial == true,
                continuation: state.continuation == true, origin: origin)
        }
        body(&days[day]!.segments[id]!)
        count += 1
    }
    private func emit(_ fact: HistoryObservation.Fact, at: Int) {
        if accounting {
            guard case .request = fact, state.model?.lowercased().hasPrefix("codex-auto-review") == true else { return }
        }
        let observation = HistoryObservation(thread: file.thread, turn: "", parent: nil, project: accounting ? nil : state.project,
            model: state.model, started: state.start, continuation: false, at: at, fact: fact, origin: origin)
        change(at) { segment in
            segment.apply(observation, key: key, floor: floor, scope: nil, requestKeyed: file.provider == .codex || file.provider == .claude)
        }
    }
    private func begin(_ id: String, at: Int, continuation: Bool = false) {
        guard state.segment != id else { return }
        finishResponse()
        close()
        state.boundary = nil; state.codexWindow = nil; state.prompt = nil; state.handback = nil
        state.waiting = nil; state.questions = nil; state.programs = nil
        state.partial = false; state.continuation = continuation ? true : nil
        state.segment = id; state.start = at; state.last = nil; state.ended = false; state.failed = false
        evidence(at)
    }
    /// Not every turn's end is on record: no hook ran, or its last request failed for good.
    private func close() {
        guard !state.ended, let at = state.closing else { return }
        emit(.state(state.failed ? .failed : .completed), at: at)
        state.ended = true; state.closing = nil
    }
    /// Claude's turn begins at its prompt, but not before something came of
    /// it: /model leaves the same record, and often nobody goes on from there.
    private func ask(_ raw: String, at: Int, wakes: Bool, sent: Bool) {
        let id = key.digest("segment", session, raw)
        guard id != state.segment, state.prompt?.id != id || state.prompt?.sent != true else { return }
        state.prompt = .init(id: id, at: at, wakes: wakes, sent: sent)
    }
    private func answer(_ owner: String?) {
        guard let prompt = state.prompt, owner.map({ key.digest("segment", session, $0) == prompt.id }) ?? true else { return }
        let boundary = state.boundary
        begin(prompt.id, at: prompt.at, continuation: prompt.wakes)
        state.boundary = boundary
    }
    private func question(_ item: String, opening: Bool, at: Int, program: String = "") {
        guard state.segment != nil, !state.ended else { return }
        let id = key.digest("import-item", session, item)
        if opening {
            guard state.questions?[id] == nil, (state.questions?.count ?? 0) < 256 else { return }
            if state.questions == nil {
                state.questions = [:]
                emit(.state(.waitingForUser), at: at)
                state.waiting = true
            }
            state.questions?[id] = program
        } else if state.questions?[id] == program {
            state.questions?[id] = nil
            resumeIfAnswered(at)
        }
    }
    private func resumeIfAnswered(_ at: Int) {
        guard state.questions?.isEmpty == true else { return }
        state.questions = nil; state.waiting = nil
        emit(.state(.running), at: at)
    }
    private func stopEvidence(_ last: Int) {
        guard !accounting else { return }
        change(last) { segment in
            if followed == nil { segment.partial = true }
            segment.marks.append(.init(at: last, state: .gap, evidenceEnd: true))
        }
    }
    private func evidence(_ at: Int, toolStart: Int? = nil) {
        guard !state.ended, let id = state.segment, at >= floor, at < until, at >= (state.last ?? 0) else { return }
        state.closing = nil
        let first = first(id), last = state.last.flatMap { $0 >= first ? $0 : nil }
        if let last {
            if state.waiting != true, (toolStart ?? at) - last > 600_000 {
                stopEvidence(last)
                emit(.state(.running), at: max(last, toolStart ?? at))
            }
        } else if at >= first, followed.map({ at < $0.bind || (state.start ?? 0) >= $0.bind }) ?? true {
            // What runs on after the readers are back is theirs to say.
            emit(.state(state.waiting == true ? .waitingForUser : .running), at: at)
        }
        state.last = at
        if !accounting { change(at) { $0.last = max(at, $0.last) } }
    }
    // Freeze the start before the first block, even if usage arrives
    // later. The last block with this request ID sets the end.
    private func claudeBlock(_ fields: ClaudeTranscriptFields, at: Int) {
        guard at >= floor, let segment = state.segment else { return }
        let raw = ClaudeActivityRecord.identifier(fields.values["requestId"]?.string()) ??
            ClaudeActivityRecord.identifier(try? fields.values["message"]?.fields(["id"])["id"]?.string())
        guard let raw else { return }
        let id = key.digest("request", segment, raw)
        if state.response?.id != id {
            finishResponse()
            let start = state.boundary.flatMap { $0 <= at && at >= (state.previousEnd ?? 0) ? $0 : nil }
            state.response = .init(id: id, tokens: .init(), speed: .unspecified, begin: start, end: at)
        } else if let end = state.response?.end, at < end {
            state.response?.begin = nil
        } else {
            state.response?.end = at
            evidence(at)
        }
    }

    private func finishResponse() {
        guard let response = state.response else { return }
        state.response = nil
        defer { state.previousEnd = max(state.previousEnd ?? 0, response.end) }
        guard let model = response.model else { return }
        let capacity = TaskContextLevel.claudeCapacity(model: model, extended: (response.tokens.total ?? 0) > 200000)
        var request = HistoryRequest(id: response.id, at: response.end, model: model,
                                     tokens: response.tokens, speed: response.speed, context: response.tokens.total, capacity: capacity)
        request.setImportWindow(from: response.begin, after: state.previousEnd, through: response.end)
        emit(.request(request), at: response.end)
    }

    func finish() {
        // The reader that has begun since records the reply that is being written.
        if let response = state.response, let followed, response.end >= followed.bind { state.response = nil }
        finishResponse()
        // Claude can still be thinking about its first words.
        if let prompt = state.prompt, prompt.sent, until - prompt.at <= 600_000 { answer(nil) }
        if let at = state.closing, followed.map({ at < $0.bind }) ?? true { close() }
        guard !state.ended, state.waiting != true, let id = state.segment, let last = state.last, last >= first(id), until - last > 600_000,
              followed?.again.contains(id) != true else { return }
        stopEvidence(last)
    }

    private func transcript(_ data: Data) {
        guard let fields = ClaudeTranscriptFields(data) else { skipped["malformed", default: 0] += 1; return }
        guard let date = fields.timestamp, date.historyMS < until else { return }
        let at = date.historyMS
        if file.parent != nil && fields.values["agentId"] == nil { return }
        if file.parent == nil && fields.values["isSidechain"]?.boolean() == true { return }
        claude.noteStopHookError(fields)
        let owner = claude.promptID(for: fields, sessionID: file.thread, parentID: file.parent)
        let rows = ClaudeActivityRecord.transcriptRows(fields, sessionID: file.thread, parentID: file.parent,
            promptID: owner, stopHookFailuresOnly: claude.stopHookFailuresOnly(fields), history: true)
        let type = fields.values["type"]?.string()
        // Notifications and injected messages can have no activity rows.
        // They still supply input to the next response in their own transcript.
        // Other records, like a tool call's start, can appear during a response.
        if let type, ["user", "attachment", "system"].contains(type), fields.values["serverClassifierRequest"]?.boolean() != true,
           !rows.isEmpty || ClaudeActivityRecord.matchesSession(fields, sessionID: file.thread, parentID: file.parent) {
            state.boundary = at >= floor ? at : nil
            // Reports from the background and other conversations' messages
            // open turns, too. They have no row of their own.
            if type == "user", !rows.contains(where: { ["toolEnd", "interrupt"].contains($0["kind"] as? String) }),
               let prompt = rows.first(where: { $0["kind"] as? String == "prompt" })?["promptId"] as? String ??
                   ClaudeActivityRecord.identifier(fields.values["promptId"]?.string()) {
                let sender = try? fields.values["origin"]?.fields(["kind"])["kind"]?.string(limit: 24)
                ask(prompt, at: at, wakes: sender == "task-notification", sent: sender != nil || fields.values["promptSource"] != nil)
            }
        }
        for row in rows {
            guard let kind = row["kind"] as? String else { continue }
            if kind == "metadata" {
                if let project = HistoryMetadata.project(row["project"] as? String) { state.project = project }
                if let model = HistoryMetadata.identifier(row["model"] as? String) { state.model = model }
                if type == "assistant" {
                    answer(owner)
                    if state.segment == nil, let prompt = row["promptId"] as? String {
                        state.segment = key.digest("segment", session, prompt)
                    }
                    claudeBlock(fields, at: at)
                }
                continue
            }
            // Before its first words, Claude can compact its context or be stopped.
            if let owner, ["interrupt", "failure", "stop", "stopVerified"].contains(kind) ||
                kind == "compactBoundary" && row["trigger"] as? String != "manual" { answer(owner) }
            guard at >= floor, state.segment != nil else { continue }
            switch kind {
            case "modelBlock":
                guard state.response?.end == at, let model = row["historyModel"] as? String,
                      let output = row["outputTokens"] as? Int else { continue }
                evidence(at)
                let tokens = HistoryTokens(input: row["input"] as? Int, read: row["read"] as? Int, write: row["write"] as? Int,
                    write5m: row["write5m"] as? Int, write1h: row["write1h"] as? Int, output: output)
                guard tokens.valid else { continue }
                state.response?.tokens = tokens
                state.response?.speed = .init(claude: row["speed"])
                state.response?.model = model
            case "thinking", "response": evidence(at)
            case "toolStart", "toolEnd":
                guard let id = row["itemId"] as? String else { continue }
                evidence(at)
                if kind == "toolEnd" {
                    emit(.tool(.init(id: id, end: at)), at: at)
                    if state.waiting == true { question(id, opening: false, at: at) }
                    if id == state.handback, row["failed"] as? Bool != true { state.closing = at; close() }
                } else {
                    let mode: HistoryToolMode = row["isBackground"] as? Bool == true ? .background : .foreground
                    emit(.tool(.init(id: id, name: row["historyTool"] as? String, start: at, mode: mode)), at: at)
                    if let attention = row["attention"] as? String, PendingAttentionRequest.Kind(rawValue: attention) != nil {
                        question(id, opening: true, at: at)
                    }
                    if row["handback"] as? Bool == true { state.handback = id }
                }
            case "compactBoundary":
                let trigger = HistoryTrigger(row["trigger"] as? String)
                // /compact is a prompt of its own, often typed long after the turn before it.
                guard trigger != .manual else { continue }
                evidence(at)
                emit(.compact(.init(at: at, trigger: trigger,
                    before: TaskContextLevel.count(row["preTokens"]), after: TaskContextLevel.count(row["contextUsed"]))), at: at)
            case "stopRequested":
                state.failed = row["apiError"] as? Bool == true
                if at >= state.last ?? 0 { state.closing = at }
            case "stop", "stopVerified", "interrupt", "failure":
                evidence(at)
                let result: HistoryState = kind == "interrupt" ? .interrupted : kind == "failure" || state.failed ? .failed : .completed
                emit(.state(result), at: at); state.ended = true
            default: break
            }
        }
    }

    private static let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private func rollout(_ data: Data) {
        guard var value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let outer = value["type"] as? String, var payload = value["payload"] as? [String: Any],
              let stamp = value["timestamp"] as? String, let date = (try? Self.iso.parse(stamp)) ?? SessionActivity.parseDate(stamp) else {
            skipped["malformed", default: 0] += 1; return
        }
        let at = date.historyMS
        guard at < until else { return }
        if outer == "session_meta" {
            state.inherited = (payload["id"] as? String)?.lowercased() != file.thread
            state.owned = !state.inherited
            if state.inherited {
                discardTurn()
                return
            }
            activity.consume(value)
            state.ignored = activity.isIgnoredCodexSession
            state.delegated = activity.isCodexDelegation
            state.review = activity.reviewSubthread
            state.guardian = activity.autoReviewThread
            if let parent = activity.parentThreadID { state.parent = key.session(.codex, home: file.home, thread: parent) }
            if let cwd = payload["cwd"] as? String, !cwd.isEmpty { state.project = HistoryMetadata.project(activity.project) }
            return
        }
        guard !state.ignored else { return }
        let kind = payload["type"] as? String
        let anchor = outer == "turn_context" || outer == "event_msg" && kind == "task_started"
        if let source = payload["thread_id"] {
            guard (source as? String)?.lowercased() == file.thread else { return }
            state.inherited = false
            state.owned = true
        }
        guard state.owned == true, !state.inherited else { return }
        if let raw = payload["turn_id"] {
            guard let raw = raw as? String, (1...256).contains(raw.utf8.count) else { return }
            // Substitute the final digest before giving the live cursor its
            // transient turn, so resuming never requires an original ID.
            payload["turn_id"] = key.digest("segment", session, raw)
            value["payload"] = payload
        }
        let turn = payload["turn_id"] as? String
        let terminal = outer == "event_msg" && (kind == "task_complete" || kind == "turn_aborted")
        if !anchor, let turn, turn != state.segment { return }
        if terminal, turn == nil || state.ended { return }
        if anchor || terminal || outer == "event_msg" && kind == "thread_settings_applied" { activity.consume(value) }
        // A review child may precede its runner parent. Keep its owned facts
        // private in staging until linking proves the parent's origin.
        var owner = activity
        if state.review == true, state.parent != nil, !state.delegated {
            owner.inheritCodexOrigin(.init(embedded: true, ignored: false, delegated: true))
        }
        if anchor {
            state.model = HistoryMetadata.identifier(activity.modelName) ?? state.model
            state.guardian = activity.autoReviewThread
        }
        guard owner.ownsHistorySegment else { return }
        if anchor, let turn {
            guard owner.turnID == turn else { return }
            begin(turn, at: at)
        }
        // A standalone quota update can precede the first visible turn.
        if !accounting, followed == nil, at >= floor, outer == "event_msg", kind == "token_count" {
            for case let .rollout(window, minutes, reset, used) in CodexHistoryCursor.quota(payload) {
                guard [300, 10080].contains(minutes), reset > at, reset - at <= 31 * HistoryShard.span else { continue }
                let limits = payload["rate_limits"] as? [String: Any]
                let plan = HistoryMetadata.identifier(limits?["plan_type"] as? String).map { key.digest("plan", $0) }
                days[HistoryStore.day(at), default: .init()].quota.append(.init(provider: .codex,
                    scope: file.id, window: key.digest("window", window), minutes: minutes, reset: reset, at: at,
                    used: used, serviceWide: window.hasPrefix("codex/"), rollout: true, plan: plan))
                count += 1
            }
        }
        guard at >= floor, let id = state.segment, owner.turnID == id, turn == nil || turn == id else { return }
        if terminal, owner.phaseChangedAt?.historyMS != at && !owner.awaitsCodexGoal { return }
        // Only model inputs advance the clock. A rollout also contains
        // telemetry and lifecycle events throughout the response.
        let role = payload["role"] as? String
        if outer == "compacted" || outer == "event_msg" && (kind == "user_message" || kind == "context_compacted") ||
            outer == "response_item" && (kind == "message" && role != nil && role != "assistant" ||
                                         kind == "function_call_output" || kind == "custom_tool_call_output" ||
                                         kind == "tool_search_output") {
            state.boundary = at
        }
        var batch = HistoryBatch()
        codex.consume(value, activity: owner, since: floor, into: &batch, importKey: key, parsedDate: date)
        // Inputs can arrive between the first output and its token_count.
        // Preserve them for the next request, including across a checkpoint.
        if state.codexWindow == nil, codex.resume.seen || outer == "token_usage_record" && codex.resume.exact {
            state.codexWindow = .init(begin: state.boundary.flatMap { $0 <= at ? $0 : nil })
            state.boundary = nil
        }
        var toolStart: Int?
        if outer == "event_msg", kind == "exec_command_end", let call = CodexProgressEvidence.identifier(payload["call_id"]) {
            let duration = payload["duration"] as? [String: Any]
            let seconds = ClaudeQuotaDecoder.number(duration?["secs"]) ?? 0
            let nanos = ClaudeQuotaDecoder.number(duration?["nanos"]) ?? 0
            let ms = ClaudeQuotaDecoder.number(payload["duration_ms"]) ?? (seconds * 1000 + nanos / 1_000_000)
            if ms > 0 && ms <= Double(HistoryShard.span) {
                toolStart = max(floor, state.start ?? 0, at - Int(ms.rounded()))
            }
            emit(.tool(.init(id: call, name: "exec_command", start: toolStart, end: at, mode: .foreground)), at: at)
        }
        if outer == "event_msg" || outer == "response_item" || outer == "compacted" || outer == "token_usage_record" {
            evidence(at, toolStart: toolStart)
        }
        if outer == "response_item", let call = CodexProgressEvidence.identifier(payload["call_id"]) {
            if kind == "function_call" || kind == "custom_tool_call", let name = payload["name"] as? String,
               name == "request_user_input" || name.hasSuffix(".request_user_input") {
                question(call, opening: true, at: at)
            } else if state.waiting == true, kind == "function_call_output" || kind == "custom_tool_call_output" {
                question(call, opening: false, at: at)
            }
        }
        // A quota-only token_count may follow the exact usage record without
        // repeating its counters. Close only the pending response from this
        // input, paired as the accounting cursor pairs them.
        if outer == "event_msg", kind == "token_count", let start = state.codexWindow?.begin,
           (payload["info"] as? [String: Any])?["last_token_usage"] == nil {
            let pending = codex.resume
            if pending.exact, !pending.seen, let response = pending.id, let sent = pending.at,
               sent >= start, at >= sent {
                let request = HistoryRequest(id: response, at: sent, tokens: .init(output: pending.output), speed: owner.speedMode)
                batch.add(owner, at: date, .request(request))
            }
        }
        for row in batch.rows {
            switch row.fact {
            case .state(let ending):
                if ending.terminal {
                    emit(row.fact, at: at); state.ended = true
                }
            case .request(var request):
                request.imported = true
                if outer == "event_msg", kind == "token_count" {
                    // A counter update alone does not establish a response
                    // after compaction or a gap in the rollout.
                    let start = state.codexWindow?.begin.flatMap { $0 <= request.at ? $0 : nil }
                    // The update can follow the response's tools, the usage record cannot.
                    request.setImportWindow(from: start, after: state.previousEnd, through: request.at)
                    state.previousEnd = max(state.previousEnd ?? 0, request.at)
                    if state.codexWindow == nil { state.boundary = nil }
                    state.codexWindow = nil
                }
                // A paired token_usage_record can belong to the preceding UTC day.
                emit(.request(request), at: request.at)
            default: emit(row.fact, at: at)
            }
        }
    }

    private func workBuddy(_ data: Data) {
        guard let record = try? WorkBuddyRecord(data, session: file.thread, maximumBytes: 256 << 10) else { return }
        var history = state.workBuddy ?? .init()
        // The journal keeps no raw IDs.
        consume(history.consume(record, thread: file.thread) { key.digest("import-item", session, $0) })
        state.workBuddy = history
    }

    private func harness(_ data: Data) {
        guard let record = DeepSeekSessionLog.parse(data, light: true) else { return }
        let at = record.at.historyMS
        guard at < until else { return }
        switch record.event {
        case .header(let header):
            state.harnessHeader = header.session == file.thread
            state.parent = header.parent.map { key.session(.deepseek, home: file.home, thread: $0) }
            if let path = header.project { state.project = HistoryMetadata.project(URL(fileURLWithPath: path, isDirectory: true).lastPathComponent) }
        case .model(let model, _, _, let provider):
            state.model = HistoryMetadata.identifier(model)
            if let provider { state.official = DeepSeekPricing.isOfficial(provider: provider) }
        case .turnStart(let turn) where state.harnessHeader:
            state.deepTurn = turn
            state.deepSearches = nil
            let id = String(turn) + "." + String(record.seq ?? Int(record.at.timeIntervalSince1970 * 1000))
            begin(key.digest("segment", session, id), at: at)
        case .response(let r) where state.deepTurn == r.turn:
            guard let usage = r.usage else { return }
            evidence(at)
            let model = HistoryMetadata.identifier(r.model) ?? state.model
            let cost = state.official ? DeepSeekPricing.cost(model: model, usage: usage, at: record.at) : nil
            let id = file.thread + ":" + String(record.seq ?? Int(record.at.timeIntervalSince1970 * 1000))
            emit(.request(.init(id: id, at: at, model: model, tokens: .init(input: usage.input, read: usage.cacheRead,
                write: usage.cacheWrite, output: usage.output), costNanoCNY: cost.flatMap { Int(exactly: ($0 * 1e9).rounded()) })), at: at)
        case .toolCall(let turn, let call, let kind) where turn == state.deepTurn:
            evidence(at)
            if case .search(let queries) = kind, state.official {
                if state.deepSearches == nil { state.deepSearches = .init() }
                state.deepSearches?.start(key.digest("import-item", session, call), queries: queries)
            }
            emit(.tool(.init(id: call, name: record.toolName, start: at, mode: .foreground)), at: at)
            if kind == .question { question(call, opening: true, at: at) }
            if kind == .program, (state.programs?.count ?? 0) < 128 {
                if state.programs == nil { state.programs = [:] }
                state.programs?[key.digest("import-item", session, call)] = record.seq ?? -1
            }
        case .nestedQuestion(let root, let call, let opening):
            let id = key.digest("import-item", session, root)
            guard let start = state.programs?[id], let seq = record.seq, seq > start else { return }
            evidence(at)
            question(call, opening: opening, at: at, program: id)
        case .approvalAsked(let id, _):
            evidence(at)
            question("approval-" + id, opening: true, at: at)
        case .approvalDecided(let id):
            evidence(at)
            question("approval-" + id, opening: false, at: at)
        case .serverSearch:
            state.deepSearches?.serverRequest()
        case .toolResult(let call, let isError):
            evidence(at)
            var tool = HistoryTool(id: call, end: at)
            if let cost = state.deepSearches?.finish(key.digest("import-item", session, call), isError: isError, at: record.at) {
                tool.costNanoCNY = Int((cost.cny * 1e9).rounded())
            }
            emit(.tool(tool), at: at)
            if state.waiting == true { question(call, opening: false, at: at) }
            if state.programs != nil {
                let id = key.digest("import-item", session, call)
                if state.programs?.removeValue(forKey: id) != nil {
                    state.questions = state.questions?.filter { $0.value != id }
                    resumeIfAnswered(at)
                }
            }
        case .stepStart: evidence(at)
        case .turnEnd(let turn, let outcome) where turn == state.deepTurn:
            state.deepSearches = nil
            evidence(at)
            emit(.state(outcome == .completed ? .completed : outcome == .failed ? .failed : .interrupted), at: at)
            state.ended = true
        default: break
        }
    }
}
