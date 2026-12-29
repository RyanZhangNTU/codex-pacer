import Foundation

/// Ephemeral views for one bounded line. Context and projection share the
/// validated document and top-level scan; only sanitized values escape it.
struct ClaudeTranscriptFields {
    let values: [String: JSONFieldView]
    let timestamp: Date?
    init?(_ bytes: Data) {
        guard let document = try? JSONFieldView.document(bytes, maximumBytes: ClaudeActivityReader.maximumLiveBacklog),
              let values = try? document.fields(["type", "subtype", "timestamp", "sessionId", "uuid", "parentUuid", "promptId", "cwd", "agentId", "isMeta", "isSynthetic", "message", "toolUseResult", "durationMs", "sessionTitle", "customTitle", "is_error", "stop_reason", "preventedContinuation", "requestId", "serverClassifierRequest", "origin", "promptSource", "turnOrigin", "hookErrors", "hookAdditionalContext", "entrypoint", "mcpMeta", "effort", "perTurnEffort", "attachment", "toolUseID", "isApiErrorMessage", "isSidechain", "compactMetadata"]) else { return nil }
        self.values = values
        timestamp = values["timestamp"]?.string(limit: 80).flatMap(ClaudeActivityRecord.date)
    }
}

/// A transcript is a fallback for explicit lifecycle evidence. Completed text
/// records are never projected as a first token or an invented stream delta.
enum ClaudeActivityRecord {
    static let maximumBytes = 1024 * 1024
    private static let dates = ClaudeActivityDateParser()
    static func date(_ value: String) -> Date? { dates.parse(value) }
    static func identifier(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 256,
              value.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*\z"#, options: .regularExpression) != nil else { return nil }
        return UUID(uuidString: value)?.uuidString.lowercased() ?? value
    }
    /// Moves a host's frame to this Mac's clock. Its times are `at` and every `…At`.
    static func shift(_ frame: inout [String: Any], by seconds: TimeInterval) {
        func move(_ row: inout [String: Any]) {
            for (key, value) in row where key == "at" || key.hasSuffix("At") {
                if let time = value as? Double { row[key] = time + seconds }
            }
        }
        move(&frame)
        guard var rows = frame["records"] as? [[String: Any]] else { return }
        for n in rows.indices { move(&rows[n]) }
        frame["records"] = rows
    }
    /// `<session>/subagents` for its transcripts, also from a Workflow run's
    /// `<session>/subagents/workflows/<run>`.
    static func subagentFolder(_ folder: URL) -> URL? {
        if folder.lastPathComponent == "subagents" { return folder }
        let runs = folder.deletingLastPathComponent()
        guard runs.lastPathComponent == "workflows", runs.deletingLastPathComponent().lastPathComponent == "subagents" else { return nil }
        return runs.deletingLastPathComponent()
    }
    static func encode(_ value: [String: Any]) -> Data? { try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
    /// Tools whose typed result can name the sub-agent they ran.
    static let agentTools: Set<String> = ["Agent", "Skill", "SendMessage"]
    /// Calls with which a subagent hands its result back, the second in a Workflow.
    static let handbackTools: Set<String> = ["SubagentHandback", "StructuredOutput"]
    /// A forked Skill such as `/code-review` runs in a sub-agent and reports
    /// `forked` (Claude Code 2.1.309). `background` marks a launch whose outcome
    /// arrives later as a task notification; otherwise the fork has ended.
    static func agentStatus(_ status: String?, background: Bool?, success: Bool?) -> String? {
        if status == "forked" { return background == true ? "async_launched" : success == true ? "completed" : nil }
        return status.flatMap { ["completed", "async_launched"].contains($0) ? $0 : nil }
    }
    /// The sub-agent a typed tool result started and how it runs. A SendMessage
    /// that revives a stopped agent has no status (Claude Code 2.1.317): it names
    /// the agent in `revivedAgentId`, usually also `resumedAgentId`. The revived
    /// run works in the background, and its task notification names this
    /// SendMessage call instead of the Agent call that first launched it.
    static func agentLaunch(_ response: [String: JSONFieldView]) -> (agent: String, status: String)? {
        if let status = agentStatus(response["status"]?.string(limit: 24), background: response["background"]?.boolean(), success: response["success"]?.boolean()) {
            return identifier(response["agentId"]?.string()).map { ($0, status) }
        }
        guard response["status"] == nil, response["success"]?.boolean() == true,
              let agent = identifier((response["revivedAgentId"] ?? response["resumedAgentId"])?.string()) else { return nil }
        return (agent, "async_launched")
    }

    static func transcript(_ bytes: Data, sessionID: String, parentID: String? = nil, promptID: String? = nil) -> [Data] {
        guard let fields = ClaudeTranscriptFields(bytes) else { return [] }
        return transcript(fields, sessionID: sessionID, parentID: parentID, promptID: promptID)
    }
    /// The Stop hook error attachment a transcript writes before its stop summary:
    /// the stop's tool-use ID, and whether the hook blocked the stop (Claude goes
    /// on working) or only failed (the turn still ends).
    static func stopHookError(_ parsed: ClaudeTranscriptFields) -> (stop: String, blocked: Bool)? {
        guard parsed.values["type"]?.matchesStringLiteral("attachment") == true,
              let attachment = parsed.values["attachment"].flatMap({ try? $0.fields(["type", "hookEvent", "toolUseID"]) }),
              attachment["hookEvent"]?.matchesStringLiteral("Stop") == true,
              let stop = identifier(attachment["toolUseID"]?.string()) else { return nil }
        if attachment["type"]?.matchesStringLiteral("hook_blocking_error") == true { return (stop, true) }
        if attachment["type"]?.matchesStringLiteral("hook_non_blocking_error") == true { return (stop, false) }
        return nil
    }
    private static let usageKeys: Set<String> = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]
    private static func contextTokens(_ usage: [String: JSONFieldView]) -> Int? {
        guard usage["input_tokens"] != nil, usage["output_tokens"] != nil else { return nil }
        var total = 0
        for key in usageKeys {
            guard let field = usage[key] else { continue }
            guard let n = field.integer(), n >= 0, n <= Int.max - total else { return nil }
            total += n
        }
        return total
    }
    /// Both shutdown and an interactive fork save this untimed checkpoint.
    static func costCheckpoint(_ parsed: ClaudeTranscriptFields, sessionID: String, parentID: String?,
                               latestTimestamp: Date?, fileEndedAt: Date? = nil, registered: Bool = false, registrationEndedAt: Double? = nil) -> [Data] {
        guard parentID == nil, parsed.values["type"]?.matchesStringLiteral("cost-state") == true,
              identifier(parsed.values["sessionId"]?.string()) == sessionID, let at = latestTimestamp else { return [] }
        var row: [String: Any] = ["origin": "transcript", "kind": "costCheckpoint", "sessionId": sessionID, "at": at.timeIntervalSince1970]
        if let fileEndedAt { row["fileEndedAt"] = fileEndedAt.timeIntervalSince1970 }
        if registered { row["registered"] = true }
        if let registrationEndedAt { row["registrationEndedAt"] = registrationEndedAt }
        return [encode(row)].compactMap { $0 }
    }
    /// - Parameter stopHookFailuresOnly: every error in this record's stop summary
    ///   is a Stop hook that failed without blocking, so the turn still ended.
    static func transcript(_ parsed: ClaudeTranscriptFields, sessionID: String, parentID: String? = nil, promptID: String? = nil,
                           stopHookFailuresOnly: Bool = false, history: Bool = false) -> [Data] {
        transcriptRows(parsed, sessionID: sessionID, parentID: parentID, promptID: promptID,
                       stopHookFailuresOnly: stopHookFailuresOnly, history: history).compactMap(encode)
    }
    static func matchesSession(_ parsed: ClaudeTranscriptFields, sessionID: String, parentID: String?) -> Bool {
        let fields = parsed.values
        guard identifier(fields["sessionId"]?.string() ?? sessionID) == (parentID ?? sessionID) else { return false }
        // Subagent files share the parent's sessionId, but have their own agent ID.
        guard parentID != nil, let agent = fields["agentId"] else { return true }
        guard let id = identifier(agent.string()) else { return false }
        return id == sessionID || id == "agent-" + sessionID
    }

    static func transcriptRows(_ parsed: ClaudeTranscriptFields, sessionID: String, parentID: String? = nil,
                               promptID: String? = nil, stopHookFailuresOnly: Bool = false,
                               history: Bool) -> [[String: Any]] {
        let fields = parsed.values
        guard let kind = fields["type"]?.string(),
              matchesSession(parsed, sessionID: sessionID, parentID: parentID) else { return [] }
        let thread = sessionID
        if kind == "custom-title", let title = fields["customTitle"]?.string(limit: 240) {
            return [["origin": "transcript", "sessionId": thread, "at": Date().timeIntervalSince1970, "kind": "metadata", "title": title]]
        }
        guard let at = parsed.timestamp else { return [] }
        guard fields["serverClassifierRequest"]?.boolean() != true else { return [] }
        var base: [String: Any] = ["origin": "transcript", "sessionId": thread, "at": at.timeIntervalSince1970]
        if let prompt = identifier(fields["promptId"]?.string()) ?? identifier(promptID) { base["promptId"] = prompt }
        else { base["unownedTurn"] = true }
        if let parentID { base["parentId"] = parentID }
        var result: [[String: Any]] = []
        var metadata = base; metadata["kind"] = "metadata"
        // Without the hint, URL looks the folder up on disk. A server's /home/… takes macOS about 9 ms each time.
        if let cwd = fields["cwd"]?.string(limit: 4096) { metadata["project"] = URL(fileURLWithPath: cwd, isDirectory: true).lastPathComponent; metadata["localDirectory"] = cwd }
        if let title = fields["sessionTitle"]?.string(limit: 240) { metadata["title"] = title }
        let message = fields["message"].flatMap { try? $0.fields(["role", "id", "model", "content", "usage", "stop_reason"]) } ?? [:]
        // `<synthetic>` marks locally generated records, not the working model.
        if let model = message["model"]?.string(limit: 256), !model.hasPrefix("<") {
            metadata["model"] = model
            if let effort = fields["perTurnEffort"]?.string(limit: 32) ?? fields["effort"]?.string(limit: 32) { metadata["effort"] = effort }
        }
        let usage = message["usage"].flatMap { try? $0.fields(history ? usageKeys.union(["cache_creation", "speed"]) : usageKeys) }
        // Copied conversation history can appear in a child's file. Only the
        // matching agent's own records can measure that child's window.
        let ownsContext = parentID == nil ? fields["isSidechain"]?.boolean() != true : fields["agentId"] != nil
        if ownsContext {
            if kind == "assistant", metadata["model"] != nil, let usage,
               let used = contextTokens(usage) { metadata["contextUsed"] = used }
            if kind == "system", fields["subtype"]?.matchesStringLiteral("compact_boundary") == true {
                var boundary = base
                boundary["kind"] = "compactBoundary"
                let counts = try? fields["compactMetadata"]?.fields(["postTokens", "preTokens", "trigger", "precomputed"])
                if let used = counts?["postTokens"]?.integer(), used >= 0 { boundary["contextUsed"] = used }
                if let used = counts?["preTokens"]?.integer(), used >= 0 { boundary["preTokens"] = used }
                if history, let trigger = counts?["trigger"]?.string(limit: 16), HistoryTrigger(trigger) != .unknown { boundary["trigger"] = trigger }
                // A precomputed summary is installed later, so only a live auto
                // compaction's count shows where Claude compacts.
                if counts?["trigger"]?.matchesStringLiteral("auto") == true, counts?["precomputed"]?.boolean() != true {
                    boundary["autoCompact"] = true
                }
                result.append(boundary)
            }
        }
        // Apps that embed Claude Code through the Agent SDK launch it as `sdk-*`.
        if let entrypoint = fields["entrypoint"]?.string(limit: 64) { metadata["embedded"] = entrypoint.hasPrefix("sdk-") }
        result.append(metadata)
        let content = message["content"]
        let originFields = fields["origin"].flatMap { try? $0.fields(["kind", "producer", "runId"]) }
        let humanOrigin = originFields?["kind"]?.matchesStringLiteral("human") == true && originFields?["producer"]?.matchesStringLiteral("session-task") != true
        let legacyHuman = fields["origin"] == nil && fields["promptSource"] == nil && fields["turnOrigin"] == nil
        // A prompt given to `claude -p` or through the Agent SDK. Wakes, task
        // notifications and system turns carry other origins.
        let sdkPrompt = fields["origin"] == nil && fields["promptSource"]?.matchesStringLiteral("sdk") == true
            && fields["turnOrigin"]?.matchesStringLiteral("sdk") == true
        if kind == "user", message["role"]?.matchesStringLiteral("user") == true,
           originFields?["kind"]?.matchesStringLiteral("task-notification") == true,
           originFields?["producer"]?.matchesStringLiteral("session-task") == true,
           originFields?["runId"].map({ identifier($0.string()) != nil }) ?? true,
           fields["turnOrigin"]?.matchesStringLiteral("human") != true, let content {
            let text: JSONFieldView?
            if content.isArray, let elements = try? content.elements(maximumCount: 2), elements.count == 1,
               let item = try? elements[0].fields(["type", "text"]), item["type"]?.matchesStringLiteral("text") == true { text = item["text"] }
            else if !content.isArray { text = content } else { text = nil }
            if let raw = text?.string(limit: 65_537), let notification = ClaudeAgentNotification(raw) {
                var value = base; value["kind"] = "agentNotification"; value["agentId"] = notification.agentID
                value["itemId"] = notification.itemID; value["agentStatus"] = notification.status
                return [value]
            }
            return []
        }
        // While its chat is mid-turn, Claude Code delivers a background agent's
        // notification as a queued attachment inside the running turn instead
        // of a user record. The notification text is the same. A subagent
        // gets the ones for the agents it launched or revived in its own file.
        if kind == "attachment",
           let attachment = fields["attachment"].flatMap({ try? $0.fields(["type", "commandMode", "origin", "prompt"]) }),
           attachment["type"]?.matchesStringLiteral("queued_command") == true,
           attachment["commandMode"]?.matchesStringLiteral("task-notification") == true {
            if let origin = attachment["origin"] {
                let source = try? origin.fields(["kind", "producer"])
                guard source?["kind"]?.matchesStringLiteral("task-notification") == true,
                      source?["producer"]?.matchesStringLiteral("session-task") == true else { return [] }
            }
            guard let raw = attachment["prompt"]?.string(limit: 65_537), let notification = ClaudeAgentNotification(raw) else { return [] }
            var value = base; value["kind"] = "agentNotification"; value["agentId"] = notification.agentID
            value["itemId"] = notification.itemID; value["agentStatus"] = notification.status
            return [value]
        }
        if kind == "user", !humanOrigin, !legacyHuman, !sdkPrompt { return [] }
        // Verified in the bundled Claude Code 2.1.293 schema and a controlled
        // Desktop Esc test. Human prompts are never matched against a marker.
        if kind == "user", fields["origin"] == nil, fields["promptSource"] == nil, fields["turnOrigin"] == nil,
           fields["isMeta"]?.boolean() != false, fields["isSynthetic"]?.boolean() != false,
           let prompt = identifier(fields["promptId"]?.string()), let content, content.isArray,
           let elements = try? content.elements(maximumCount: 2), elements.count == 1,
           let marker = try? elements[0].fields(["type", "text"]), marker["type"]?.string(limit: 16) == "text",
           (marker["text"]?.matchesStringLiteral("[Request interrupted by user]") == true ||
            marker["text"]?.matchesStringLiteral("[Request interrupted by user for tool use]") == true) {
            var value = base; value["kind"] = "interrupt"; value["promptId"] = prompt; value["engineInterrupt"] = true
            result.append(value); return result
        }
        var toolStarts: [(String, String)] = [], toolEnds: [String] = [], failedTools: Set<String> = [], modelKinds: Set<String> = []
        // A self-reported estimate (`⟦62%⟧`) opens a reply. Only the first few
        // bytes of the text are decoded and only the number leaves this scope.
        var backgroundTools: Set<String> = []
        var progress: Int?
        if let content, content.isArray, let values = try? content.elements(maximumCount: 128) {
            for item in values {
                guard let f = try? item.fields(["type", "id", "tool_use_id", "name", "text", "input", "is_error"]), let type = f["type"]?.string() else { continue }
                if type == "tool_use", let id = identifier(f["id"]?.string()) {
                    toolStarts.append((id, f["name"]?.string() ?? ""))
                    if history, (try? f["input"]?.fields(["run_in_background"])["run_in_background"]?.boolean()) == true {
                        backgroundTools.insert(id)
                    }
                }
                else if type == "tool_result", let id = identifier(f["tool_use_id"]?.string()) {
                    toolEnds.append(id)
                    if parentID != nil, f["is_error"]?.boolean() == true { failedTools.insert(id) }
                }
                else if ["thinking", "text"].contains(type) {
                    modelKinds.insert(type)
                    if type == "text", kind == "assistant", ownsContext, progress == nil,
                       let leading = f["text"]?.stringPrefix(maximumBytes: ProgressMarker.prefixBytes) {
                        progress = ProgressMarker.percent(leading: leading)
                    }
                }
            }
        }
        if kind == "user", fields["isMeta"]?.boolean() != true, fields["isSynthetic"]?.boolean() != true,
           humanOrigin || legacyHuman || sdkPrompt,
           toolEnds.isEmpty, let id = identifier(fields["promptId"]?.string() ?? fields["uuid"]?.string()) {
            var value = base; value["kind"] = "prompt"; value["promptId"] = id
            if sdkPrompt { value["sdkPrompt"] = true }
            result.append(value)
        }
        for id in toolEnds {
            var value = base; value["kind"] = "toolEnd"; value["itemId"] = id
            if failedTools.contains(id) { value["failed"] = true }
            result.append(value)
        }
        if kind == "user", toolEnds.count == 1,
           let response = fields["toolUseResult"].flatMap({ try? $0.fields(["status", "agentId", "background", "success", "revivedAgentId", "resumedAgentId"]) }),
           let launch = agentLaunch(response), launch.agent != thread {
            var value = base; value["kind"] = "agentResult"; value["itemId"] = toolEnds[0]
            value["agentId"] = launch.agent; value["agentStatus"] = launch.status; result.append(value)
        }
        // Claude Desktop's next-step box can end the turn from its tool result
        // (`claude/endTurn`, Claude Code 2.1.299); no end_turn or stop summary
        // follows. The turn is over and the box waits for the user's choice.
        // Only the engine's boolean is read, never the box's text.
        if kind == "user", toolEnds.count == 1, base["promptId"] != nil,
           let meta = fields["mcpMeta"].flatMap({ try? $0.fields(["_meta"]) })?["_meta"].flatMap({ try? $0.fields(["claude/endTurn"]) }),
           meta["claude/endTurn"]?.boolean() == true {
            var value = base; value["kind"] = "stopVerified"; value["itemId"] = toolEnds[0]; value["awaitsReply"] = true
            result.append(value)
        }
        if kind == "assistant" {
            let id = identifier(fields["uuid"]?.string() ?? message["id"]?.string()) ?? "assistant"
            if let messageID = identifier(message["id"]?.string()),
               let requestID = identifier(fields["requestId"]?.string()) ?? identifier(message["id"]?.string()),
               let output = usage?["output_tokens"]?.integer(), output > 0, output <= 1_000_000_000_000 {
                var value = base; value["kind"] = "modelBlock"; value["requestId"] = requestID
                value["messageId"] = messageID; value["outputTokens"] = output; value["toolIds"] = toolStarts.map { $0.0 }
                // Claude Code knows a response's stop reason only after it ends.
                if let stop = message["stop_reason"]?.string(limit: 64) ?? fields["stop_reason"]?.string(limit: 64), !stop.isEmpty { value["terminal"] = true }
                if history, ownsContext, let model = HistoryMetadata.identifier(metadata["model"] as? String), let usage,
                   let input = usage["input_tokens"]?.integer(), input >= 0 {
                    value["historyModel"] = model
                    value["input"] = input
                    value["read"] = usage["cache_read_input_tokens"]?.integer() ?? 0
                    value["write"] = usage["cache_creation_input_tokens"]?.integer() ?? 0
                    let creation = try? usage["cache_creation"]?.fields(["ephemeral_5m_input_tokens", "ephemeral_1h_input_tokens"])
                    value["write5m"] = creation?["ephemeral_5m_input_tokens"]?.integer()
                    value["write1h"] = creation?["ephemeral_1h_input_tokens"]?.integer()
                    if let speed = usage["speed"]?.string(limit: 12), ["fast","standard"].contains(speed) { value["speed"] = speed }
                }
                result.append(value)
            }
            for type in modelKinds.sorted() {
                var value = base; value["kind"] = type == "thinking" ? "thinking" : "response"
                if type == "text", let progress { value["progress"] = progress }
                value["itemId"] = id; result.append(value)
            }
            for (id, name) in toolStarts {
                var value = base; value["kind"] = "toolStart"; value["itemId"] = id
                if history, ownsContext, metadata["model"] != nil {
                    value["historyTool"] = HistoryMetadata.identifier(name)
                    value["isBackground"] = backgroundTools.contains(id)
                }
                value["attention"] = name == "AskUserQuestion" ? "input" : name == "ExitPlanMode" ? "approval" : "none"
                if agentTools.contains(name) { value["agentTool"] = true }
                if parentID != nil, handbackTools.contains(name) { value["handback"] = true }
                result.append(value)
            }
            if ["end_turn", "stop_sequence", "refusal"].contains(message["stop_reason"]?.string() ?? fields["stop_reason"]?.string() ?? "") {
                // Claude persists one API response per content block, and all
                // blocks can carry the same end_turn. A thinking block is not
                // an observed task ending; the post-hook summary verifies it.
                var value = base; value["kind"] = "stopRequested"
                // A request that failed for good (sign-in, quota) ends the turn
                // with a generated error reply; a hook would report StopFailure.
                if fields["isApiErrorMessage"]?.boolean() == true { value["apiError"] = true }
                result.append(value)
            }
        }
        if kind == "result", let subtype = fields["subtype"]?.string(), ["success", "error_during_execution", "error_max_turns", "interrupted"].contains(subtype) {
            var value = base; value["kind"] = subtype == "success" ? "stop" : subtype == "interrupted" ? "interrupt" : "failure"; result.append(value)
        }
        // A blocking Stop hook makes Claude go on working, so its errors keep the
        // turn open. A hook that only failed (a missing script, a crash) does not.
        if kind == "system", fields["subtype"]?.matchesStringLiteral("stop_hook_summary") == true {
            let errors = fields["hookErrors"], context = fields["hookAdditionalContext"]
            let verified = fields["preventedContinuation"]?.boolean() == false && errors?.isArray == true
                && ((try? errors?.countElements(maximumCount: 64)) == 0 || stopHookFailuresOnly)
                && context?.isArray == true && (try? context?.countElements(maximumCount: 64)) == 0
            var value = base; value["kind"] = verified ? "stopVerified" : "stopUnconfirmed"; result.append(value)
        } else if kind == "attachment", stopHookError(parsed)?.blocked == true {
            var value = base; value["kind"] = "stopUnconfirmed"; result.append(value)
        }
        return result
    }
}

private final class ClaudeActivityDateParser: @unchecked Sendable {
    private let lock = NSLock()
    private let fractional = ISO8601DateFormatter(), whole = ISO8601DateFormatter()
    init() { fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds] }
    func parse(_ value: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return fractional.date(from: value) ?? whole.date(from: value)
    }
}

/// Local and SSH collectors deliver the same allowlisted envelope here.
struct ClaudeActivityState: Sendable {
    var history: HistoryBatch?
    var historySince: Int?
    let sourceID: String?
    let sourceName: String?
    // The monitor projects these three collections in their original
    // iteration order. Status (including diagnostics) is tracked separately.
    private(set) var projectionRevision: UInt64 = 0
    private var sessions: [String: SessionActivity] = [:] { didSet { projectionRevision &+= 1 } }
    private var hooks: Set<String> = []
    private var historicalRunning: Set<String> = []
    private var unconfirmedBaseline: [String: Date] = [:]
    /// Turns that History marked with a gap for skipped bytes while their hooks still follow them.
    private var skippedTurns: [String: (turn: String, at: Date)] = [:]
    /// Turns that a replay has begun, nil while this state follows live records.
    private var replayedTurns: Set<String>?
    private var requests: [String: PendingAttentionRequest] = [:] { didSet { projectionRevision &+= 1 } }
    private var metrics: [String: SessionPerformanceUpdate] = [:] { didSet { projectionRevision &+= 1 } }
    private var observedMeters: [String: ClaudeObservedRequestMeter] = [:]
    private var typedInterruptPrompts: [String: String] = [:]
    private struct AgentTool: Sendable { let turn: String; let at: Double }
    private var agentTools: [String: AgentTool] = [:]
    private struct AgentCompletion: Sendable {
        let parent: String; let item: String; let turn: String; let toolStartedAt: Double; let launchedAt: Double
        let at: Double; let historical: Bool; let status: String
        var childTurn: String? = nil
        /// A background launch, or the ending of one.
        var background = false
    }
    /// A hook reads its clock only after its interpreter starts, so a
    /// background child's SubagentStart can be stamped after the launch result
    /// that started it. Only that run can begin this soon after its launch.
    private static let launchStartSkew = 5.0
    private var agentCompletions: [String: AgentCompletion] = [:]
    private var agentEnds: [String: AgentCompletion] = [:]
    private var agentLaunches: [String: AgentCompletion] = [:]
    /// When each child's previous run began. One call starts at most one run,
    /// so a launch can claim only the first run after its call started.
    private var previousRunStarts: [String: Double] = [:]
    /// Endings read before their launch, by child and tool item.
    private struct EarlyNotification: Sendable { let thread: String; let at: Double; let historical: Bool; let status: String }
    private var earlyNotifications: [String: EarlyNotification] = [:]
    /// When this source last delivered an exact request span.
    private var lastExactSample: Date?
    /// Live records arrived since ended requests last settled.
    private var releasePending = false
    /// When each root's latest Stop listed no agent in flight. Claude Code lists
    /// every background task of the session there, agents that subagents launched
    /// included, so every child run begun before that Stop has ended.
    private var agentsIdle: [String: Double] = [:]
    /// When each root's live turn was last interrupted or failed. Claude Code
    /// aborts that turn's foreground agents and keeps background ones running,
    /// so only a child run that no background launch claims ends with it.
    private var rootInterrupts: [String: Double] = [:]
    /// The model's own ending (`end_turn`) of each turn that nothing followed
    /// yet. A Stop hook can still continue that turn, so only its summary
    /// confirms the ending; a session that loaded no hooks never writes one.
    private struct ModelStop: Sendable { let turn: String; let at: Double; let failed: Bool }
    private var modelStops: [String: ModelStop] = [:]
    private struct PendingSubagentStop: Sendable { let turn: String; let at: Double; let thread: String; let parent: String }
    /// Subagents that stopped or handed their result back and have begun
    /// nothing since.
    private var pendingSubagentStops: [String: PendingSubagentStop] = [:]
    /// What shows a subagent working on. A tool's end does not: the hook of a
    /// run's last tool can be stamped just after its SubagentStop.
    private static let subagentWork: Set<String> = ["thinking", "response", "responseDelta", "toolStart", "approval", "input"]
    /// When each subagent last began something.
    private var subagentWorkedAt: [String: Double] = [:]
    /// Each subagent's open call that hands its result back.
    private var openHandbacks: [String: String] = [:]
    /// How long a stopped subagent must stay quiet before its stop counts: a
    /// later evidence can still show that a blocking hook continued the run.
    static let subagentStopQuiet: TimeInterval = 10
    /// When the process behind each hookless root shut down (`cost-state`).
    /// Claude Code ends every agent of a session that exits, background ones too.
    private struct RootClosure: Sendable {
        let at: Double
        let through: Double
        // Child files have independent clocks relative to the parent's last row.
        // The next root prompt starts the next process's ownership interval.
        var resumedAt: Double?
        func includes(start: Double) -> Bool { resumedAt.map { start < $0 } ?? (start <= through) }
    }
    private var rootClosures: [String: RootClosure] = [:]
    private var sdkTurns: [String: String] = [:]
    private struct PendingCheckpoint: Sendable {
        let turn: String
        let at: Double
        let historical: Bool
        var registrationEndedAt: Double?
    }
    private var pendingCheckpoints: [String: PendingCheckpoint] = [:]
    /// How long a hookless turn stays running after the model ended it with
    /// nothing following, the same age at which a baseline tail is unconfirmed.
    static let quietModelStopLimit: TimeInterval = 900
    private var excludedSessions: Set<String> = []
    private(set) var unmatchedRequests = 0
    private(set) var status = RuntimeStreamStatus()
    init(sourceID: String? = nil, sourceName: String? = nil) { self.sourceID = sourceID; self.sourceName = sourceName }
    var activities: [SessionActivity] { sessions.values.sorted { $0.id < $1.id } }
    var attention: [PendingAttentionRequest] { requests.values.sorted { $0.detectedAt < $1.detectedAt } }
    var performanceUpdates: [SessionPerformanceUpdate] { Array(metrics.values) }
    var openTranscriptIDs: Set<String> {
        Set(sessions.values.lazy.filter { [.running, .waitingForInput].contains($0.phase) }
            .flatMap { [$0.threadID, $0.parentThreadID].compactMap { $0 } })
    }
    var knownStartedSessionIDs: Set<String> { excludedSessions.union(sessions.values.filter { $0.turnID != nil }.compactMap(\.threadID)) }
    var excludedActivityIDs: Set<String> { Set(excludedSessions.map { AgentProvider.claude.activityID(sessionID: $0, sourceHostID: nil) }) }

    mutating func beginRemoteHistory(since: Int, resume: Bool = false) {
        historySince = since
        history = HistoryBatch()
        guard resume else { return }
        // A settings change or Clear can attach mid-turn without another
        // transcript read. An unfinished baseline still waits for its drain.
        for (key, value) in sessions where !historicalRunning.contains(key) {
            history?.attach(value, since: since)
        }
    }

    private func ownsHistoryFact(_ record: [String: Any], for value: SessionActivity) -> Bool {
        guard sourceID != nil else { return true }
        guard record["promptId"] as? String == value.turnID, value.turnID != nil,
              record["unownedTurn"] as? Bool != true, record["isSidechain"] as? Bool != true || value.parentThreadID != nil,
              record["sessionId"] as? String == value.threadID,
              record["parentId"] as? String == value.parentThreadID else { return false }
        if record["origin"] as? String == "hook" { return record["agentId"] == nil }
        if value.parentThreadID != nil { return record["agentId"] as? String == value.threadID }
        return record["agentId"] == nil && record["parentId"] == nil
    }

    private static func historyFlag(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, String(cString: number.objCType) == "c" else { return nil }
        return number.boolValue
    }

    private static func historyUsage(_ row: [String: Any], id: String, at: Int, capacity: Int?) -> HistoryRequest? {
        guard let model = HistoryMetadata.identifier(row["historyModel"] as? String),
              let input = TaskContextLevel.count(row["input"]), let read = TaskContextLevel.count(row["read"]),
              let write = TaskContextLevel.count(row["write"]), let output = TaskContextLevel.count(row["outputTokens"]),
              output > 0 else { return nil }
        let tokens = HistoryTokens(input: input, read: read, write: write, write5m: TaskContextLevel.count(row["write5m"]),
                                   write1h: TaskContextLevel.count(row["write1h"]), output: output)
        guard tokens.valid, row["write5m"] == nil || tokens.write5m != nil,
              row["write1h"] == nil || tokens.write1h != nil else { return nil }
        var request = HistoryRequest(id: id, at: at, model: model, tokens: tokens, speed: .init(claude: row["speed"]), context: tokens.total, capacity: capacity)
        // Only a log that is read again says when its replies were asked for.
        if let sent = row["sentAt"] as? Double, sent > 0, sent * 1000 < Double(at) {
            request.setImportWindow(from: Int(sent * 1000), after: nil, through: at)
        }
        return request
    }

    /// Applies only to default-home Desktop mirrors, not independent SSH data.
    mutating func setExcludedSessionIDs(_ ids: Set<String>) {
        guard sourceID == nil else { return }
        excludedSessions = Set(ids.compactMap { ClaudeActivityRecord.identifier($0) })
        var changed = true
        while changed {
            changed = false
            for value in sessions.values {
                if let parent = value.parentThreadID, excludedSessions.contains(parent), let thread = value.threadID {
                    changed = excludedSessions.insert(thread).inserted || changed
                }
            }
        }
        for (id, value) in sessions where value.threadID.map(excludedSessions.contains) ?? false {
            sessions.removeValue(forKey: id); hooks.remove(id); historicalRunning.remove(id); metrics.removeValue(forKey: id)
            observedMeters.removeValue(forKey: id); typedInterruptPrompts.removeValue(forKey: id)
            agentCompletions.removeValue(forKey: id); agentEnds.removeValue(forKey: id)
            agentLaunches.removeValue(forKey: id); previousRunStarts.removeValue(forKey: id); modelStops.removeValue(forKey: id)
            sdkTurns.removeValue(forKey: id); pendingCheckpoints.removeValue(forKey: id); pendingSubagentStops.removeValue(forKey: id)
            subagentWorkedAt.removeValue(forKey: id); openHandbacks.removeValue(forKey: id)
        }
        rootClosures = rootClosures.filter { !excludedSessions.contains($0.key) }
        agentCompletions = agentCompletions.filter { !excludedSessions.contains($0.value.parent) }
        agentEnds = agentEnds.filter { !excludedSessions.contains($0.value.parent) }
        agentLaunches = agentLaunches.filter { !excludedSessions.contains($0.value.parent) }
        earlyNotifications = earlyNotifications.filter { !excludedSessions.contains($0.value.thread) }
        agentsIdle = agentsIdle.filter { !excludedSessions.contains($0.key) }
        rootInterrupts = rootInterrupts.filter { !excludedSessions.contains($0.key) }
        requests = requests.filter { !excludedSessions.contains($0.value.threadID) }
        status.attachedThreads = sessions.values.filter { [.running, .waitingForInput].contains($0.phase) }.count
    }
    /// Runs after every read that caught up, the initial baseline included.
    mutating func finalizeHistoricalBaseline(now: Date = Date()) {
        for (key, checkpoint) in pendingCheckpoints {
            guard let ended = checkpoint.registrationEndedAt else { continue }
            pendingCheckpoints.removeValue(forKey: key)
            guard let value = sessions[key], value.turnID == checkpoint.turn, let thread = value.threadID, !hooks.contains(key) else { continue }
            closeSession(key, thread: thread, at: checkpoint.at, through: ended, now: now, attaching: checkpoint.historical)
        }
        confirmSubagentStops(now: now)
        // A read takes the hooks before the transcripts. Child runs that their
        // root outlived end once their records of this read applied.
        endOutlivedChildren(Array(sessions.keys), now: now, historical: true, drained: true)
        for id in historicalRunning where [.running, .waitingForInput].contains(sessions[id]?.phase ?? .unknown) {
            guard let observed = sessions[id]?.lastObserved, now.timeIntervalSince(observed) <= 900 else { sessions[id]?.markSourceUnavailable(); continue }
            if let historySince, let value = sessions[id] { history?.attach(value, since: historySince) }
            unconfirmedBaseline[id] = observed
        }
        historicalRunning.removeAll()
        // Only the skipped bytes are lost: unless the read found its ending, the turn runs on after them.
        for (id, skip) in skippedTurns {
            guard let value = sessions[id], value.turnID == skip.turn, [.running, .waitingForInput].contains(value.phase) else { continue }
            history?.state(value, at: skip.at.addingTimeInterval(0.001))
        }
        skippedTurns.removeAll()
    }
    /// A subagent's own ending counts once it has begun nothing new for
    /// `subagentStopQuiet` seconds. The run ends at its latest evidence.
    mutating func confirmSubagentStops(now: Date) {
        for (key, stop) in pendingSubagentStops {
            guard let value = sessions[key], value.turnID == stop.turn, Self.mayStop(value) else {
                pendingSubagentStops.removeValue(forKey: key); continue
            }
            guard now.timeIntervalSince1970 - stop.at >= Self.subagentStopQuiet else { continue }
            pendingSubagentStops.removeValue(forKey: key)
            consumeRecord(["kind": "subagentStop", "origin": "subagentHook", "sessionId": stop.thread, "parentId": stop.parent,
                           "promptId": stop.turn, "at": max(stop.at, value.lastObserved?.timeIntervalSince1970 ?? 0)], now: now, attaching: false)
        }
    }
    /// A run whose source was lost can still turn out to have ended.
    private static func mayStop(_ child: SessionActivity) -> Bool {
        ![.completed, .interrupted].contains(child.phase) || child.endedBySubagentHook
    }
    /// Whether a record is a subagent's own ending: its SubagentStop, or the
    /// successful result of the call that hands its work back. The second
    /// needs no hook, so it also ends a run whose stop never reached Pacer.
    private mutating func endsSubagent(_ record: [String: Any], kind: String, origin: String, key: String) -> Bool {
        if origin == "hook" { return kind == "stopRequested" }
        guard origin == "transcript", let item = ClaudeActivityRecord.identifier(record["itemId"] as? String) else { return false }
        if kind == "toolStart", record["handback"] as? Bool == true { openHandbacks[key] = item }
        guard kind == "toolEnd", openHandbacks[key] == item else { return false }
        openHandbacks.removeValue(forKey: key)
        return record["failed"] as? Bool != true
    }
    mutating func expireUnconfirmedBaseline(now: Date = Date()) {
        confirmSubagentStops(now: now)
        for (id, observed) in unconfirmedBaseline {
            guard let value = sessions[id], [.running, .waitingForInput].contains(value.phase), value.lastObserved == observed else {
                unconfirmedBaseline.removeValue(forKey: id); continue
            }
            guard now.timeIntervalSince(observed) > 900 else { continue }
            if sourceID != nil { history?.add(value, at: now, .state(.gap)) }
            sessions[id]?.markSourceUnavailable(); unconfirmedBaseline.removeValue(forKey: id)
        }
        // A live turn of a session without hooks that the model ended and that
        // stays quiet is unconfirmed like a baseline tail; its own new records
        // bring it back. A long tool call or reply is not a model ending.
        for (id, stop) in modelStops {
            guard let value = sessions[id], value.turnID == stop.turn, !hooks.contains(id) else { modelStops.removeValue(forKey: id); continue }
            guard [.running, .waitingForInput].contains(value.phase), now.timeIntervalSince1970 - stop.at > Self.quietModelStopLimit else { continue }
            history?.add(value, at: Date(timeIntervalSince1970: stop.at), .state(.gap))
            sessions[id]?.markSourceUnavailable()
        }
        status.attachedThreads = sessions.values.filter { [.running, .waitingForInput].contains($0.phase) }.count
    }
    mutating func unavailable() {
        status.connected = false; status.sourceAvailable = nil; status.watchingLogs = false
        status.attachedThreads = 0; requests.removeAll()
        for id in Array(sessions.keys) where ![.completed, .interrupted].contains(sessions[id]!.phase) {
            if let value = sessions[id], value.phase != .unknown, let at = value.lastObserved {
                history?.add(value, at: at, .state(.gap))
            }
            sessions[id]?.markSourceUnavailable()
        }
    }
    /// A missing Claude home is a source issue, not proof of SSH failure.
    /// Parking the helper also ends its live connection evidence.
    mutating func sourceMissing() {
        unavailable(); status.sourceAvailable = false
    }
    mutating func consume(_ bytes: Data, now: Date = Date(), attaching: Bool = false) {
        guard bytes.count <= 1024 * 1024, let frame = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return }
        consume(frame, byteCount: bytes.count, now: now, attaching: attaching)
    }
    mutating func consume(_ frame: [String: Any], byteCount: Int, now: Date, attaching: Bool = false) {
        guard byteCount <= 1024 * 1024 else { return }
        if frame["kind"] as? String == "status" {
            status.connected = frame["connected"] as? Bool == true
            status.sourceAvailable = frame["claudeHome"] as? Bool
            status.watchingLogs = frame["watchingLogs"] as? Bool == true
            status.fallbackScans = max(0, frame["scans"] as? Int ?? status.fallbackScans)
            status.helperLoopIterations = max(0, frame["loopIterations"] as? Int ?? status.helperLoopIterations)
            status.helperCpuSeconds = max(0, frame["cpuSeconds"] as? Double ?? status.helperCpuSeconds)
            if !status.connected { unavailable() }
            else if status.sourceAvailable == false { sourceMissing() }
            return
        }
        if frame["kind"] as? String == "claudeBatch", let rows = frame["records"] as? [[String: Any]], rows.count <= 512 {
            var live = false
            for row in rows {
                let historical = attaching || frame["attaching"] as? Bool == true || row["historical"] as? Bool == true
                consumeRecord(row, now: now, attaching: historical); live = live || !historical
            }
            if frame["baselineFinal"] as? Bool == true { finalizeHistoricalBaseline(now: now) }
            // A helper batch is one read: the hooks come first, so its child
            // records apply before the root's ending ends their runs.
            else if live { endOutlivedChildren(Array(sessions.keys), now: now, historical: false) }
            // A request's blocks can straddle a read budget. Only a batch that
            // ends a fully drained read (`baselineFinal`) has all of them; the
            // helper closes a read that ends without rows with an empty one.
            if live { releasePending = true }
            if releasePending, frame["baselineFinal"] as? Bool == true { releaseCompletedRequests(now: now); releasePending = false }
        } else { consumeRecord(frame, now: now, attaching: attaching) }
        trimSessions()
    }
    /// A frame of records that the host read again, in the order they happened.
    /// Returns the time they reach: each is judged as when it was new. Their
    /// replies carry their own times, so nothing here measures them.
    mutating func replay(_ rows: [[String: Any]], from clock: Date, until limit: Date) -> Date {
        var now = clock, checked = clock
        if replayedTurns == nil { replayedTurns = [] }
        for row in rows {
            guard let kind = row["kind"] as? String, let seconds = row["at"] as? Double, seconds.isFinite, seconds > 0,
                  seconds <= limit.timeIntervalSince1970 + 300, let thread = ClaudeActivityRecord.identifier(row["sessionId"] as? String) else { continue }
            now = max(now, Date(timeIntervalSince1970: seconds))
            if now.timeIntervalSince(checked) >= 5 { expireUnconfirmedBaseline(now: now); checked = now }
            let key = AgentProvider.claude.activityID(sessionID: thread, sourceHostID: sourceID)
            openTurn(row, kind: kind, key: key, now: now)
            consumeRecord(row, now: now, attaching: false)
        }
        endOutlivedChildren(Array(sessions.keys), now: now, historical: false)
        trimSessions()
        return now
    }
    mutating func finishReplay(now: Date) {
        endOutlivedChildren(Array(sessions.keys), now: now, historical: false, drained: true)
        finalizeHistoricalBaseline(now: now)
        expireUnconfirmedBaseline(now: now)
    }
    /// The beginning of a turn can lie before the part that was read again, or
    /// in a hook file that was replaced since.
    private mutating func openTurn(_ row: [String: Any], kind: String, key: String, now: Date) {
        guard let prompt = ClaudeActivityRecord.identifier(row["promptId"] as? String) else { return }
        if kind == "prompt" { replayedTurns?.insert(key + ":" + prompt) }
        guard ["modelBlock", "toolStart", "toolEnd"].contains(kind), row["origin"] as? String == "transcript",
              row["unownedTurn"] as? Bool != true else { return }
        let current = sessions[key]?.turnID
        guard current == nil || row["parentId"] == nil && current != prompt,
              replayedTurns?.insert(key + ":" + prompt).inserted == true else { return }
        var start = row.filter { ["sessionId", "parentId", "promptId"].contains($0.key) }
        start["kind"] = "prompt"; start["at"] = now.timeIntervalSince1970
        consumeRecord(start, now: now, attaching: true)
        historicalRunning.remove(key)
        if let value = sessions[key], value.turnID == prompt { history?.state(value, at: now) }
    }
    private mutating func trimSessions() {
        status.attachedThreads = sessions.values.filter { [.running, .waitingForInput].contains($0.phase) }.count
        let maximumSessions = 512
        if sessions.count > maximumSessions {
            let closed = sessions.filter { $0.value.phase != .running && $0.value.phase != .waitingForInput }
                .sorted { ($0.value.lastObserved ?? .distantPast) > ($1.value.lastObserved ?? .distantPast) }
            for (id, _) in closed.dropFirst(max(0, maximumSessions - status.attachedThreads)) {
                sessions.removeValue(forKey: id); hooks.remove(id); metrics.removeValue(forKey: id); historicalRunning.remove(id); observedMeters.removeValue(forKey: id); typedInterruptPrompts.removeValue(forKey: id); agentCompletions.removeValue(forKey: id); agentEnds.removeValue(forKey: id); agentLaunches.removeValue(forKey: id); previousRunStarts.removeValue(forKey: id); modelStops.removeValue(forKey: id)
                sdkTurns.removeValue(forKey: id); pendingCheckpoints.removeValue(forKey: id); pendingSubagentStops.removeValue(forKey: id)
                subagentWorkedAt.removeValue(forKey: id); openHandbacks.removeValue(forKey: id)
            }
        }
    }
    private mutating func consumeRecord(_ record: [String: Any], now: Date, attaching: Bool) {
        guard let kind = record["kind"] as? String, let session = ClaudeActivityRecord.identifier(record["sessionId"] as? String),
              let seconds = record["at"] as? Double, seconds.isFinite, seconds > 0, seconds <= now.timeIntervalSince1970 + 300 else { return }
        if sourceID == nil {
            if excludedSessions.contains(session) { return }
            if let parent = ClaudeActivityRecord.identifier(record["parentId"] as? String), excludedSessions.contains(parent) {
                if excludedSessions.count < 256 { excludedSessions.insert(session) }; return
            }
        }
        let date = Date(timeIntervalSince1970: seconds), origin = record["origin"] as? String ?? "telemetry"
        let thread = kind == "request" ? ClaudeActivityRecord.identifier(record["agentId"] as? String) ?? session : session
        let key = AgentProvider.claude.activityID(sessionID: thread, sourceHostID: sourceID)
        // Internal Claude agents also emit tool/stop hooks. A hook ID alone
        // cannot admit a child, including an unknown metadata-only orphan.
        if origin == "hook", ClaudeActivityRecord.identifier(record["parentId"] as? String) != nil,
           sessions[key]?.turnID == nil, kind != "subagentStart" { return }
        var value = sessions[key] ?? SessionActivity(id: thread, project: sourceName ?? "Claude Code", sourceHost: sourceName,
            sourceHostID: sourceID, phaseAwareRate: true, provider: .claude, sessionID: thread)
        // A live append can arrive before the baseline drains. The reader's own rows (the registry, skipped bytes)
        // say nothing about the turn, whose ending can still be in the transcript they come before.
        if !attaching, origin != "reader", let historySince, date.historyMS >= historySince, historicalRunning.remove(key) != nil {
            history?.attach(value, since: historySince)
        }
        // A child's hooks, transcript and telemetry carry its parent's current
        // prompt, which moves on while a background child keeps working. Until
        // it ends, the child's records belong to the turn its SubagentStart opened,
        // also while its source is unavailable: an SSH helper that reconnects
        // replays them.
        var record = record
        if kind != "subagentStart", kind != "prompt", value.parentThreadID != nil,
           value.endedBySubagentHook || ![.completed, .interrupted].contains(value.phase),
           let current = value.turnID, let incoming = ClaudeActivityRecord.identifier(record["promptId"] as? String), incoming != current {
            record["promptId"] = current
        }
        // The main thread's Stop counts the agents still in flight. None left
        // proves that each child run begun before it has ended, even one whose
        // own ending can no longer be matched.
        if kind == "stopRequested", origin == "hook", record["parentId"] == nil, value.parentThreadID == nil, record["agents"] as? Int == 0 {
            Self.note(&agentsIdle, thread, at: seconds)
        }
        if kind == "registrationStarted", origin == "reader" { pendingCheckpoints.removeValue(forKey: key); return }
        if kind == "registrationEnded", origin == "reader" {
            pendingCheckpoints[key]?.registrationEndedAt = seconds
            return
        }
        if kind == "discontinuity" {
            if !attaching, value.turnID != nil {
                history?.gaps.append(date.historyMS)
                // A turn that already ended keeps its ending.
                if ![.completed, .interrupted].contains(value.phase) {
                    history?.add(value, at: date, .state(.gap))
                    if history != nil, hooks.contains(key), let turn = value.turnID { skippedTurns[key] = (turn, date) }
                }
            }
            modelStops.removeValue(forKey: key); pendingCheckpoints.removeValue(forKey: key); sdkTurns.removeValue(forKey: key)
            observedMeters[key]?.markGap()
            guard !hooks.contains(key) else { return }
            value.markDiscontinuity(); sessions[key] = value; return
        }
        // An estimate can arrive after newer tool hooks: the display observer
        // runs in the background and transcripts are read after the hook
        // spool. It still belongs to the current turn, so it is applied
        // before the newest-evidence rule that lifecycle records follow.
        if let percent = record["progress"] as? Int, kind == "progress" || kind == "response" {
            if record["unownedTurn"] as? Bool != true,
               value.parentThreadID == nil || (date >= (value.turnStartedAt ?? .distantFuture) &&
                   (![.completed, .interrupted].contains(value.phase) || date <= (value.phaseChangedAt ?? date))),
               let turn = ClaudeActivityRecord.identifier(record["promptId"] as? String) ?? value.turnID, turn == value.turnID {
                value.reportProgress(percent, at: date, turnID: turn); sessions[key] = value
            }
            if kind == "progress" { return }
        }
        // The Stop hook saw background work this turn waits for: the request
        // is paused until a notification wakes it, so its ending is not shown.
        if kind == "waiting" {
            guard record["unownedTurn"] as? Bool != true, date >= (value.lastObserved ?? .distantPast) else { return }
            if let turn = ClaudeActivityRecord.identifier(record["promptId"] as? String) ?? value.turnID, turn == value.turnID {
                let kinds = (record["background"] as? [String] ?? []).map { String($0.prefix(24)) }
                value.waitForBackground(kinds: kinds, wakeups: record["wakeups"] as? Int ?? 0, at: date); sessions[key] = value
                if !attaching { history?.state(value, at: date) }
            }
            return
        }
        if ["preCompact", "postCompact", "compactBoundary"].contains(kind) {
            if kind == "compactBoundary", origin == "transcript" {
                if !attaching, record["unownedTurn"] as? Bool != true, record["promptId"] as? String == value.turnID,
                   ownsHistoryFact(record, for: value) {
                    history?.add(value, at: date, .compact(.init(at: date.historyMS,
                        trigger: HistoryTrigger(record["trigger"] as? String),
                        before: TaskContextLevel.count(record["preTokens"]), after: TaskContextLevel.count(record["contextUsed"]))))
                }
                value.context.boundary = max(date, value.context.boundary ?? .distantPast)
                if let used = TaskContextLevel.count(record["contextUsed"]) {
                    value.context.measureClaude(used: used, model: value.modelName, afterCompaction: true,
                        preTokens: TaskContextLevel.count(record["preTokens"]),
                        autoCompact: record["autoCompact"] as? Bool == true, at: date)
                }
            } else {
                guard origin == "hook", sessions[key] != nil else { return }
                // Auto-compaction runs inside a request and carries its prompt. /compact
                // runs after one under a prompt of its own and compacts the same context.
                let incoming = ClaudeActivityRecord.identifier(record["promptId"] as? String)
                if let incoming, let current = value.turnID, incoming != current,
                   date < (value.turnStartedAt ?? .distantFuture) { return }
                let turn = value.turnID ?? incoming
                if kind == "preCompact" { value.context.preCompact(turn: turn, at: date) }
                if kind == "postCompact" { value.context.postCompact(turn: turn, at: date) }
            }
            sessions[key] = value
            return
        }
        if kind == "metadata" {
            if origin == "hook", let model = ModelDisplay.sanitizedModel(record["model"]) {
                value.context.setClaudeModel(model, at: date)
            }
            if origin == "hook", record["parentId"] == nil, let window = ClaudeCompactWindow(record["compactWindow"]) {
                value.context.setCompactWindow(window, at: date)
            }
            if origin == "transcript", let used = TaskContextLevel.count(record["contextUsed"]) {
                value.context.measureClaude(used: used, model: record["model"] as? String, at: date)
            }
            var event: [String: Any] = ["method": "metadata", "threadId": thread, "at": seconds]
            if let project = record["project"] as? String, !project.isEmpty { event["cwd"] = String(project.prefix(240)) }
            if let title = record["title"] as? String { event["name"] = String(title.prefix(240)) }
            if let model = record["model"] as? String { event["model"] = String(model.prefix(256)) }
            if let effort = record["effort"] as? String { event["reasoningEffort"] = String(effort.prefix(32)) }
            if let parent = ClaudeActivityRecord.identifier(record["parentId"] as? String) { event["parentThreadId"] = parent }
            value.applyRuntime(event)
            if value.parentThreadID != nil, record["subagentMeta"] as? Bool == true {
                value.subagentDisplay = SubagentDisplay(claudeType: record["agentType"] as? String, description: record["description"] as? String)
            }
            if sourceID == nil, let path = record["localDirectory"] as? String { value.setClaudeNavigation(directory: URL(fileURLWithPath: path), desktopSessionID: nil) }
            if let embedded = record["embedded"] as? Bool { value.setClaudeLaunch(embedded: embedded) }
            if origin == "hook", record["sessionLaunch"] as? Bool == true,
               record["parentId"] == nil, value.parentThreadID == nil { value.noteHostLaunch(at: date) }
            sessions[key] = value; return
        }
        if kind == "agentResult" {
            guard let turn = ClaudeActivityRecord.identifier(record["promptId"] as? String),
                  let item = ClaudeActivityRecord.identifier(record["itemId"] as? String), let tool = agentTools[key + ":" + item], tool.turn == turn, seconds >= tool.at,
                  let child = ClaudeActivityRecord.identifier(record["agentId"] as? String), child != thread,
                  let status = record["agentStatus"] as? String, ["completed", "async_launched"].contains(status) else { return }
            let childKey = AgentProvider.claude.activityID(sessionID: child, sourceHostID: sourceID)
            var ownership = AgentCompletion(parent: thread, item: item, turn: turn, toolStartedAt: tool.at, launchedAt: seconds,
                at: seconds, historical: attaching, status: status, background: status == "async_launched")
            if let observed = sessions[childKey], [.running, .waitingForInput].contains(observed.phase),
               let bound = boundAgentCompletion(ownership, to: observed) { ownership = bound }
            if status == "async_launched" {
                // Another copy of a launch already bound to its run, from the
                // transcript or a reconnect replay, keeps that run. Read after
                // a quick revival's SubagentStart, the copy could otherwise
                // claim the newer run inside the skew allowance, and the first
                // run's notification would end it.
                let existing = agentLaunches[childKey]
                let keepsRun = existing.map { $0.item == item && $0.parent == thread && $0.childTurn != nil } ?? false
                if !keepsRun, seconds >= (existing?.at ?? 0) { agentLaunches[childKey] = ownership }
                if agentLaunches.count > 128, let oldest = agentLaunches.min(by: { $0.value.at < $1.value.at })?.key { agentLaunches.removeValue(forKey: oldest) }
                if let launch = agentLaunches[childKey], launch.item == item, let notice = earlyNotifications.removeValue(forKey: childKey + ":" + item) {
                    settle(notice, of: launch, childKey: childKey, now: now)
                }
                return
            }
            agentCompletions[childKey] = ownership
            if agentCompletions.count > 128, let oldest = agentCompletions.min(by: { $0.value.at < $1.value.at })?.key { agentCompletions.removeValue(forKey: oldest) }
            applyAgentCompletion(childKey, now: now)
            return
        }
        if kind == "agentNotification" {
            guard let child = ClaudeActivityRecord.identifier(record["agentId"] as? String),
                  let item = ClaudeActivityRecord.identifier(record["itemId"] as? String),
                  let status = record["agentStatus"] as? String, ["completed", "failed", "killed"].contains(status) else { return }
            let childKey = AgentProvider.claude.activityID(sessionID: child, sourceHostID: sourceID)
            let notice = EarlyNotification(thread: thread, at: seconds, historical: attaching, status: status)
            guard let launch = agentLaunches[childKey], launch.item == item else {
                // The ending can be read before its launch: Claude Code may keep
                // a revived agent's notification in another file than the
                // SendMessage result, and a cold replay reads files in turn. It
                // waits for that launch, which still has to claim the run.
                earlyNotifications[childKey + ":" + item] = notice
                if earlyNotifications.count > 128, let oldest = earlyNotifications.min(by: { $0.value.at < $1.value.at })?.key { earlyNotifications.removeValue(forKey: oldest) }
                return
            }
            settle(notice, of: launch, childKey: childKey, now: now); return
        }
        if kind == "request" {
            // Completed spans only enrich an observed matching turn. They
            // cannot create running activity, a completion or a notification.
            // Both clocks originate on the same host. A tolerance before the
            // turn can misattribute a short previous request after a fast switch.
            let explicit = ClaudeActivityRecord.identifier(record["promptId"] as? String)
            guard sessions[key] != nil, let turn = explicit ?? value.turnID, value.turnID == turn,
                  record["promptId"] == nil || explicit != nil,
                  explicit != nil || (record["startedAt"] as? Double).map({ start in
                      value.turnStartedAt.map { start >= $0.timeIntervalSince1970 } ?? false
                  }) == true else {
                if unmatchedRequests < Int.max { unmatchedRequests += 1 }; return
            }
            guard
                  let responseID = ClaudeActivityRecord.identifier(record["requestId"] as? String),
                  let output = record["outputTokens"] as? Int, output > 0,
                  let spanStart = record["startedAt"] as? Double, spanStart.isFinite, spanStart < seconds,
                  let durationMs = record["durationMs"] as? Double, durationMs.isFinite, durationMs >= 10, durationMs <= 3_600_000,
                  let sample = ResponsePerformance(responseID: responseID, turnID: turn, outputTokens: output,
                    startedAt: date.addingTimeInterval(-durationMs / 1000), completedAt: date, source: .requestUsage) else { return }
            let ownsSpan = sourceID == nil || (origin == "telemetry" && record["unownedTurn"] as? Bool != true &&
                TaskContextLevel.count(record["outputTokens"]) == output && output <= 1_000_000_000_000 &&
                (thread == session ? record["agentId"] == nil && value.parentThreadID == nil :
                    value.parentThreadID != nil && rootThread(thread) == session))
            if thread != session {
                let parent = ClaudeActivityRecord.identifier(record["parentAgentId"] as? String) ?? session
                value.applyRuntime(["method": "metadata", "threadId": thread, "parentThreadId": parent, "at": seconds])
            }
            let ttft = (record["ttftMs"] as? Double).flatMap { $0.isFinite && $0 >= 0 && $0 / 1000 <= sample.duration ? $0 / 1000 : nil }
            let update = SessionPerformanceUpdate(id: key, turnID: turn, response: sample, firstTokenLatency: ttft,
                firstTokenReportedAt: ttft.map { Date(timeIntervalSince1970: spanStart).addingTimeInterval($0) })
            if let update {
                update.apply(to: &value); sessions[key] = value
                metrics[key] = SessionPerformanceUpdate(value)
                lastExactSample = now; status.exactRequestSpans = true
            }
            if !attaching, ownsSpan {
                let spanDate = Date(timeIntervalSince1970: spanStart)
                if let exact = ResponsePerformance(responseID: responseID, turnID: turn, outputTokens: output,
                    startedAt: spanDate, completedAt: date, source: .requestUsage) {
                    history?.timing(exact, for: value, latency: ttft, quality: .reported)
                }
            }
            if observedMeters[key]?.turnID == turn { observedMeters[key]?.authoritative(responseID) }
            return
        }
        if kind == "modelBlock" {
            let speed = HistorySpeed(claude: record["speed"])
            if speed != .unspecified, sessions[key] != nil { value.speedMode = speed; sessions[key] = value }
            guard var meter = observedMeters[key], meter.turnID == value.turnID,
                  record["unownedTurn"] as? Bool != true,
                  (record["promptId"] as? String).map({ $0 == meter.turnID }) ?? true,
                  let requestID = ClaudeActivityRecord.identifier(record["requestId"] as? String),
                  let messageID = ClaudeActivityRecord.identifier(record["messageId"] as? String),
                  let output = record["outputTokens"] as? Int, let tools = record["toolIds"] as? [String], tools.count <= 128,
                  tools.allSatisfy({ ClaudeActivityRecord.identifier($0) != nil }) else { return }
            var recorded = false
            if history != nil, !attaching, origin == "transcript", ownsHistoryFact(record, for: value),
               let usage = Self.historyUsage(record, id: requestID, at: date.historyMS, capacity: value.contextLevel?.capacityTokens) {
                history?.add(value, at: date, .request(usage))
                recorded = true
            }
            meter.modelBlock(id: requestID, messageID: messageID, outputTokens: output, toolIDs: tools,
                             terminal: record["terminal"] as? Bool == true, at: date, historyEligible: sourceID == nil || recorded)
            observedMeters[key] = meter
            if value.phase == .completed, agentEnds[key]?.childTurn == meter.turnID, let end = value.phaseChangedAt {
                settleAgentUsage(key, at: end)
            }
            return
        }
        if kind == "toolStart", record["agentTool"] as? Bool == true,
           let item = ClaudeActivityRecord.identifier(record["itemId"] as? String),
           let turn = ClaudeActivityRecord.identifier(record["promptId"] as? String), turn == value.turnID {
            let previous = agentTools[key + ":" + item]
            agentTools[key + ":" + item] = AgentTool(turn: turn, at: previous?.turn == turn ? min(previous?.at ?? seconds, seconds) : seconds)
            if agentTools.count > 512 { agentTools.removeValue(forKey: agentTools.keys.sorted().first!) }
        }
        if let item = ClaudeActivityRecord.identifier(record["itemId"] as? String), var meter = observedMeters[key],
           meter.turnID == value.turnID, (record["promptId"] as? String).map({ $0 == value.turnID }) ?? true {
            if history != nil, !attaching, record["unownedTurn"] as? Bool != true, ownsHistoryFact(record, for: value) {
                // Hooks can establish edges. Only owned transcript projections
                // may supply a tool identifier or its background flag.
                let hook = origin == "hook"
                if kind == "toolStart" {
                    let name = hook ? nil : HistoryMetadata.identifier(record["historyTool"] as? String)
                    let background = Self.historyFlag(record["isBackground"])
                    if sourceID == nil || hook || (origin == "transcript" && name != nil && background != nil) {
                        let mode: HistoryToolMode = !hook && background == true ? .background : .foreground
                        history?.add(value, at: date, .tool(.init(id: item, name: name, start: date.historyMS, mode: mode)))
                    }
                } else if kind == "toolEnd", sourceID == nil || hook || (origin == "transcript" && Self.historyFlag(record["historyEnd"]) == true) {
                    history?.add(value, at: date, .tool(.init(id: item, end: date.historyMS)))
                }
            }
            if kind == "toolStart" { meter.toolStarted(item, at: date) }
            else if kind == "toolEnd" { meter.toolEnded(item, at: date) }
            observedMeters[key] = meter
        }
        // A child's SubagentStop fires when it has finished its reply. Another
        // hook can still block it, so it ends the child only once the child
        // stays quiet (`confirmSubagentStops`). Workflow children and finished
        // background ones otherwise read as running until the parent's typed
        // result, a background notification or the root's idle Stop arrives.
        // The ending can be older than the child's latest evidence: its last
        // tool's hook may be stamped after it, and transcripts are read after
        // the hooks. Only something begun later speaks against it.
        if let parent = value.parentThreadID, let turn = value.turnID, endsSubagent(record, kind: kind, origin: origin, key: key),
           seconds >= subagentWorkedAt[key] ?? 0, Self.mayStop(value), !value.endedBySubagentHook || date > (value.phaseChangedAt ?? date),
           seconds >= pendingSubagentStops[key]?.at ?? 0 {
            pendingSubagentStops[key] = PendingSubagentStop(turn: turn, at: seconds, thread: thread, parent: parent)
        }
        guard date >= (value.lastObserved ?? .distantPast) else { return }
        if origin == "hook" { hooks.insert(key) }
        if kind == "stopRequested" {
            if origin == "transcript", record["unownedTurn"] as? Bool != true, !hooks.contains(key),
               [.running, .waitingForInput].contains(value.phase), let turn = value.turnID,
               (ClaudeActivityRecord.identifier(record["promptId"] as? String) ?? turn) == turn {
                modelStops[key] = ModelStop(turn: turn, at: seconds, failed: record["apiError"] as? Bool == true)
            }
            return
        }
        if record["unownedTurn"] as? Bool == true, kind != "metadata" {
            return
        }
        let childToolAfterStop = (value.endedBySubagentHook || pendingSubagentStops[key] != nil) && kind == "toolStart"
        if origin == "transcript", hooks.contains(key), !childToolAfterStop,
           !["stopVerified", "failure", "interrupt", "thinking", "response"].contains(kind) { return }
        if !["prompt", "subagentStart"].contains(kind), let incoming = ClaudeActivityRecord.identifier(record["promptId"] as? String),
           let current = value.turnID, incoming != current { return }
        if kind == "costCheckpoint" {
            guard origin == "transcript", value.parentThreadID == nil, let turn = value.turnID else { return }
            let released = (record["registrationEndedAt"] as? Double).flatMap { $0 >= seconds && $0 <= now.timeIntervalSince1970 + 300 ? $0 : nil }
            if record["registered"] as? Bool == true || released != nil {
                pendingCheckpoints[key] = PendingCheckpoint(turn: turn, at: seconds, historical: attaching, registrationEndedAt: released)
            } else if sdkTurns[key] == turn {
                let through = attaching ? min(record["fileEndedAt"] as? Double ?? seconds, now.timeIntervalSince1970) : now.timeIntervalSince1970
                closeSession(key, thread: thread, at: seconds, through: through, now: now, attaching: attaching)
            }
            return
        }
        if kind == "stopUnconfirmed" {
            if modelStops[key].map({ $0.at <= seconds }) == true { modelStops.removeValue(forKey: key) }
            pendingCheckpoints.removeValue(forKey: key)
            return
        }
        var turn = ClaudeActivityRecord.identifier(record["promptId"] as? String) ?? value.turnID
        if kind == "interrupt", record["engineInterrupt"] as? Bool == true {
            guard turn == value.turnID, typedInterruptPrompts[key] != turn else { return }
            // An ended next-step box can still be dismissed. Its interrupt
            // clears the reply; SessionActivity preserves the verified ending.
            let endedReply = value.phase == .completed && requests.keys.contains { $0.hasPrefix(key + ":reply-") }
            guard [.running, .waitingForInput].contains(value.phase) || endedReply else { return }
        }
        if kind == "prompt", let prompt = ClaudeActivityRecord.identifier(record["promptId"] as? String) { turn = prompt }
        if turn == nil, ["toolStart", "response", "thinking", "subagentStart"].contains(kind) { turn = "attached-" + String(Int(seconds * 1000)) }
        // A revived child can start again inside the parent prompt that its
        // earlier run already used. An ended turn is retired, so the new run
        // gets its own; the child's records carrying that prompt then map to it.
        // SubagentStart fires only when a run begins, so a later one also opens
        // a new run while the earlier ending is still unread, as when a cold
        // replay drains the hooks before the transcript notifications. A copy
        // with the run's own start time, as a reconnecting SSH helper replays,
        // keeps that run.
        if kind == "subagentStart", let incoming = turn, value.parentThreadID != nil,
           let earlier = value.turnID, earlier == incoming || earlier.hasPrefix(incoming + ".run") {
            let started = value.turnStartedAt?.timeIntervalSince1970
            if started == seconds { turn = earlier }
            else if [.completed, .interrupted].contains(value.phase) || started.map({ seconds > $0 }) == true {
                turn = incoming + ".run" + String(Int((seconds * 1000).rounded()))
            }
        }
        guard let turn else { return }
        let observedTerminal = ["stopVerified", "stop", "interrupt", "failure", "subagentStop"].contains(kind) && value.liveTurnStarted && value.hasLiveEvidence
        let observedModel = ["thinking", "response"].contains(kind) && value.liveTurnStarted && value.hasLiveEvidence && (record["promptId"] as? String) == value.turnID
        let historical = attaching && !observedTerminal && !observedModel
        // Live display can reconcile an earlier baseline with later hooks.
        // A remote ticket still excludes the whole historical row.
        let recordHistory = sourceID == nil ? !historical : !attaching
        func event(_ method: String, _ extra: [String: Any] = [:]) -> [String: Any] {
            ["method": method, "threadId": thread, "turnId": turn, "at": seconds].merging(extra) { _, value in value }
        }
        func beginMeter() {
            let start = attaching || replayedTurns != nil ? nil : date
            if observedMeters[key]?.turnID != turn {
                observedMeters[key] = ClaudeObservedRequestMeter(turnID: turn, observedStart: start, recording: history != nil)
            } else if let start { observedMeters[key]?.confirmStart(start) }
        }
        if let parent = ClaudeActivityRecord.identifier(record["parentId"] as? String) {
            var metadata: [String: Any] = ["parentThreadId": parent]
            if let project = record["project"] as? String { metadata["cwd"] = String(project.prefix(240)) }
            value.applyRuntime(event("metadata", metadata))
        }
        let item = ClaudeActivityRecord.identifier(record["itemId"] as? String) ?? "event-" + String(Int(seconds * 1000))
        let earlierPhase = value.phase, background = value.currentBackgroundWait != nil
        let earlierTurn = value.turnID, earlierStart = value.turnStartedAt
        let parentEnding = origin == "agentResult" || origin == "rootEnded"
        if value.endedBySubagentHook, value.turnID == turn, !parentEnding {
            let laterWork = date > (value.phaseChangedAt ?? date) && Self.subagentWork.contains(kind)
            let verifiedEnd = ["failure", "interrupt", "stopVerified"].contains(kind)
            let laterStop = origin == "subagentHook" && date > (value.phaseChangedAt ?? date)
            if laterWork || verifiedEnd || laterStop { value.reopenSubagentStop(at: date) }
        }
        // Anything newer of the turn means the model's ending did not end it.
        modelStops.removeValue(forKey: key)
        if value.parentThreadID != nil, Self.subagentWork.contains(kind) || ["prompt", "subagentStart"].contains(kind) {
            subagentWorkedAt[key] = max(seconds, subagentWorkedAt[key] ?? 0)
            if let stop = pendingSubagentStops[key], seconds > stop.at { pendingSubagentStops.removeValue(forKey: key) }
        }
        pendingCheckpoints.removeValue(forKey: key)
        switch kind {
        case "prompt":
            if value.parentThreadID == nil, record["parentId"] == nil {
                sdkTurns[key] = origin == "transcript" && record["sdkPrompt"] as? Bool == true ? turn : nil
                if let closure = rootClosures[thread], closure.resumedAt == nil, seconds >= closure.at, turn != earlierTurn {
                    rootClosures[thread]?.resumedAt = seconds
                }
            }
            if value.turnID != turn { agentEnds.removeValue(forKey: key) }
            requests = requests.filter { $0.value.threadID != thread }
            if record["typedInterruptMarker"] as? Bool == true { typedInterruptPrompts[key] = turn }
            else { typedInterruptPrompts.removeValue(forKey: key) }
            let requestStart = value.continuedRequestStart ?? earlierStart
            let carried = value.currentProgress, waited = value.currentBackgroundWait != nil
            let continuesRequest = [.running, .waitingForInput].contains(value.phase) && (record["wake"] as? Bool == true || waited)
            value.applyRuntime(event(attaching ? "turn/attached" : "turn/started"))
            // A wake continues the request; so does a prompt typed while it waits.
            if continuesRequest, value.turnID == turn { value.continuedRequestStart = requestStart }
            if let carried, continuesRequest { value.carryProgress(carried, at: date) }
            beginMeter()
            noteSupersededRun(key, of: value, earlierTurn: earlierTurn, earlierStart: earlierStart)
        case "subagentStart":
            if value.turnID != turn { agentEnds.removeValue(forKey: key) }
            value.applyRuntime(event(attaching ? "turn/attached" : "turn/started"))
            beginMeter()
            noteSupersededRun(key, of: value, earlierTurn: earlierTurn, earlierStart: earlierStart)
        case "toolStart":
            value.resumeBackgroundWork(at: date)
            value.applyRuntime(event("item/started", ["itemId": item, "itemType": "commandExecution"]))
            if let kind = (record["attention"] as? String).flatMap(PendingAttentionRequest.Kind.init(rawValue:)) {
                attention(kind, thread: thread, item: item, at: date, isBackfill: historical)
                value.applyRuntime(event("thread/status/changed", ["status": "active", "flags": [kind == .approval ? "waitingOnApproval" : "waitingOnUserInput"]]))
            }
        case "toolEnd":
            value.applyRuntime(event("item/completed", ["itemId": item, "itemType": "commandExecution"]))
            let requestKey = AgentProvider.claude.activityID(sessionID: thread, sourceHostID: sourceID) + ":" + item
            requests.removeValue(forKey: requestKey)
            if let pending = requests.values.first(where: { $0.threadID == thread }) {
                value.applyRuntime(event("thread/status/changed", ["status": "active", "flags": [pending.kind == .approval ? "waitingOnApproval" : "waitingOnUserInput"]]))
            } else { value.applyRuntime(event("thread/status/changed", ["status": "active"])) }
        case "thinking", "response":
            value.resumeBackgroundWork(at: date)
            value.applyRuntime(event("item/started", ["itemId": item, "itemType": kind == "thinking" ? "reasoning" : "agentMessage", "hasText": false]))
        case "responseDelta":
            // Old adapters could copy the *current* prompt into a delayed
            // callback. Require the new adapter's verified input provenance.
            guard record["promptOwned"] as? Bool == true,
                  ClaudeActivityRecord.identifier(record["promptId"] as? String) != nil,
                  record["partial"] as? Bool == true, record["index"] as? Int == 0,
                  ClaudeActivityRecord.identifier(record["displayTurnId"] as? String) != nil, record["hasText"] as? Bool == true else { return }
            value.resumeBackgroundWork(at: date)
            value.applyRuntime(event("item/agentMessage/delta", ["itemId": item, "hasText": true]))
        case "approval", "input":
            attention(kind == "approval" ? .approval : .input, thread: thread, item: item, at: date, isBackfill: historical)
            value.applyRuntime(event("thread/status/changed", ["status": "active", "flags": [kind == "approval" ? "waitingOnApproval" : "waitingOnUserInput"]]))
        case "attentionCleared":
            let requestKey = AgentProvider.claude.activityID(sessionID: thread, sourceHostID: sourceID) + ":" + item
            requests.removeValue(forKey: requestKey)
            if let pending = requests.values.first(where: { $0.threadID == thread }) {
                value.applyRuntime(event("thread/status/changed", ["status": "active", "flags": [pending.kind == .approval ? "waitingOnApproval" : "waitingOnUserInput"]]))
            } else { value.applyRuntime(event("thread/status/changed", ["status": "active"])) }
        case "stop", "stopVerified", "failure", "interrupt", "subagentStop":
            // A turn paused for its background work keeps running until the
            // wake; an interrupt or an error still ends it.
            if ["stop", "stopVerified"].contains(kind), value.currentBackgroundWait != nil { sessions[key] = value; return }
            let wasLive = [.running, .waitingForInput].contains(value.phase)
            if value.endedBySubagentHook, parentEnding {
                value.confirmSubagentStop(failed: kind == "failure", interrupted: kind == "interrupt")
            } else {
                value.applyRuntime(event("turn/completed", ["status": kind == "failure" ? "failed" : kind == "interrupt" ? "interrupted" : "completed",
                    "subagentHook": origin == "subagentHook",
                    "confirmedAfterQuiet": ["sessionClosed", "subagentHook"].contains(origin) || origin == "rootEnded" && record["confirmedAfterQuiet"] as? Bool == true]))
            }
            // Interrupting or failing the main thread's turn aborts its
            // foreground agents; Claude Code keeps the background ones running.
            if ["interrupt", "failure"].contains(kind), wasLive, value.parentThreadID == nil, value.phase == .interrupted {
                Self.note(&rootInterrupts, thread, at: seconds)
            }
            requests = requests.filter { $0.value.threadID != thread }
            // The ended turn's question stays until the next prompt answers it;
            // a baseline replay cannot tell whether it is still open.
            if kind == "stopVerified", record["awaitsReply"] as? Bool == true, !historical, value.phase == .completed {
                attention(.input, thread: thread, item: "reply-" + item, at: date)
            }
            if ["stop", "stopVerified", "subagentStop"].contains(kind), [.completed, .interrupted].contains(value.phase),
               let meter = observedMeters[key], meter.turnID == turn {
                for sample in meter.settled(at: value.phaseChangedAt ?? date) {
                    if recordHistory, meter.canRecord(sample) { history?.timing(sample, for: value) }
                    if let update = SessionPerformanceUpdate(id: key, turnID: turn, response: sample, firstTokenLatency: nil, firstTokenReportedAt: nil) { update.apply(to: &value) }
                }
                if let update = SessionPerformanceUpdate(value) { metrics[key] = update }
            }
        case "unavailable":
            if ![.completed, .interrupted].contains(value.phase) { value.markSourceUnavailable() }
            requests = requests.filter { $0.value.threadID != thread }
        default: return
        }
        // The prompt of a long turn can lie further back than a new reader
        // reaches, or in a hook file that was replaced since.
        if let running = value.turnID, observedMeters[key]?.turnID != running, kind == "toolEnd" || Self.subagentWork.contains(kind) {
            observedMeters[key] = ClaudeObservedRequestMeter(turnID: running, observedStart: nil, recording: history != nil)
        }
        if recordHistory, earlierTurn != value.turnID || earlierPhase != value.phase || background != (value.currentBackgroundWait != nil) {
            history?.state(value, at: date, continuation: record["wake"] as? Bool == true || background && earlierTurn != value.turnID)
        }
        // A whole baseline must reach its explicit end before deciding that an
        // old running tail is unconfirmed. Per-record expiry hides old stops.
        if historical {
            value.suppressHistoricalCompletionNotifications()
            if [.running, .waitingForInput].contains(value.phase) { historicalRunning.insert(key) } else { historicalRunning.remove(key) }
        } else { historicalRunning.remove(key) }
        sessions[key] = value.canonicalized(); status.notifications += 1
        if ["prompt", "subagentStart", "toolStart", "thinking", "response"].contains(kind) {
            if let launch = agentLaunches[key] {
                if let bound = boundAgentCompletion(launch, to: value) { agentLaunches[key] = bound }
                else if value.turnStartedAt.map({ $0.timeIntervalSince1970 > launch.launchedAt + Self.launchStartSkew }) == true { agentLaunches.removeValue(forKey: key) }
            }
            applyAgentCompletion(key, now: now)
        }
    }
    /// A background ending settles the run its launch claims, once it comes
    /// from the same task and after the launch.
    private mutating func settle(_ notice: EarlyNotification, of launch: AgentCompletion, childKey: String, now: Date) {
        guard sameTask(launch.parent, notice.thread), notice.at >= launch.launchedAt else { return }
        agentCompletions[childKey] = AgentCompletion(parent: launch.parent, item: launch.item, turn: launch.turn,
            toolStartedAt: launch.toolStartedAt, launchedAt: launch.launchedAt, at: notice.at, historical: notice.historical, status: notice.status,
            childTurn: launch.childTurn, background: true)
        applyAgentCompletion(childKey, now: now)
    }
    /// The Claude Code process behind a session without hooks shut down, so its
    /// turn cannot go on. A turn the model had ended is complete, or failed when
    /// that ending was a request error; any other is unconfirmed, as after a
    /// SessionEnd hook. Its child runs end once the read that applied their
    /// records is done (`endOutlivedChildren`).
    private mutating func closeSession(_ key: String, thread: String, at seconds: Double, through: Double, now: Date, attaching: Bool) {
        guard let value = sessions[key], value.parentThreadID == nil else { return }
        if rootClosures[thread].map({ seconds > $0.at }) ?? true {
            rootClosures[thread] = RootClosure(at: seconds, through: max(seconds, through))
            if rootClosures.count > 128, let oldest = rootClosures.min(by: { $0.value.at < $1.value.at })?.key { rootClosures.removeValue(forKey: oldest) }
        }
        guard let turn = value.turnID else { return }
        let stop = modelStops[key].flatMap { $0.turn == turn ? $0 : nil }
        guard [.running, .waitingForInput].contains(value.phase) || (value.phase == .unknown && stop != nil) else { return }
        consumeRecord(["kind": stop.map { $0.failed ? "failure" : "stop" } ?? "unavailable", "origin": "sessionClosed", "sessionId": thread,
                       "promptId": turn, "at": seconds], now: now, attaching: attaching)
    }
    private static func note(_ times: inout [String: Double], _ root: String, at seconds: Double) {
        guard seconds > times[root] ?? 0 else { return }
        times[root] = seconds
        if times.count > 128, let oldest = times.min(by: { $0.value < $1.value })?.key { times.removeValue(forKey: oldest) }
    }
    /// Ends each child run that its root outlived, at the run's latest evidence:
    /// a run begun before an agent-free Stop has ended, and one begun before an
    /// interrupted or failed root turn ended with it unless a background launch
    /// claims it. Their own endings may never match: a cold replay can lose the
    /// launch to a rotated spool or an unread transcript head, and an aborted
    /// foreground agent reports no result. An ended turn is retired, so later
    /// records of that run cannot reopen it.
    private mutating func endOutlivedChildren(_ keys: [String], now: Date, historical: Bool, drained: Bool = false) {
        guard !agentsIdle.isEmpty || !rootInterrupts.isEmpty || !rootClosures.isEmpty else { return }
        for key in keys {
            guard let child = sessions[key], let parent = child.parentThreadID, let thread = child.threadID,
                  let turn = child.turnID,
                  let start = child.turnStartedAt?.timeIntervalSince1970 else { continue }
            let root = rootThread(thread), kind: String
            let closed = drained && rootClosures[root]?.includes(start: start) == true
            let quiet = child.phase == .unknown && modelStops[key]?.turn == turn && closed
            guard [.running, .waitingForInput].contains(child.phase) || quiet || child.endedBySubagentHook else { continue }
            if agentsIdle[root].map({ start <= $0 }) == true { kind = "subagentStop" }
            // The process is gone. A run whose model had ended it is complete.
            else if closed, let stop = modelStops[key], stop.turn == turn { kind = stop.failed ? "failure" : "subagentStop" }
            else if closed { kind = "unavailable" }
            else if rootInterrupts[root].map({ start <= $0 }) == true,
                    agentLaunches[key].flatMap({ boundAgentCompletion($0, to: child) }) == nil { kind = "interrupt" }
            else { continue }
            consumeRecord(["kind": child.endedBySubagentHook ? "subagentStop" : kind, "origin": "rootEnded", "confirmedAfterQuiet": quiet, "sessionId": thread, "parentId": parent, "promptId": turn,
                           "at": max(start, child.lastObserved?.timeIntervalSince1970 ?? start)], now: now, attaching: historical)
        }
    }
    /// A child's new run supersedes its previous one. Remembering when that one
    /// began keeps any launch made before it from claiming the new run.
    private mutating func noteSupersededRun(_ key: String, of child: SessionActivity, earlierTurn: String?, earlierStart: Date?) {
        guard child.parentThreadID != nil, child.turnID != earlierTurn, let earlierStart else { return }
        previousRunStarts[key] = earlierStart.timeIntervalSince1970
    }
    /// The root session of a thread, following observed parents.
    private func rootThread(_ thread: String) -> String {
        var current = thread, seen: Set<String> = []
        while seen.insert(current).inserted, seen.count <= 16,
              let parent = sessions[AgentProvider.claude.activityID(sessionID: current, sourceHostID: sourceID)]?.parentThreadID {
            current = parent
        }
        return current
    }
    /// Hooks file every subagent under the root session, while Claude Code
    /// reports an agent to whichever agent launched or revived it. Ownership
    /// therefore holds anywhere within one task.
    private func sameTask(_ first: String, _ second: String) -> Bool {
        first == second || rootThread(first) == rootThread(second)
    }
    private func boundAgentCompletion(_ completion: AgentCompletion, to child: SessionActivity) -> AgentCompletion? {
        guard let parent = child.parentThreadID, sameTask(parent, completion.parent),
              let turn = child.turnID, let start = child.turnStartedAt?.timeIntervalSince1970 else { return nil }
        // Every run of a child has its own turn, so a bound launch follows that
        // turn even when a reconnect resumes it with a later start.
        if let childTurn = completion.childTurn { return childTurn == turn ? completion : nil }
        // One call starts at most one run: the launch claims the child's first
        // run after the call began, never one that follows it, however its
        // copies' timestamps fall around the skew allowance.
        let key = AgentProvider.claude.activityID(sessionID: child.threadID ?? "", sourceHostID: sourceID)
        guard start >= completion.toolStartedAt, previousRunStarts[key].map({ $0 < completion.toolStartedAt }) ?? true,
              start <= completion.launchedAt + (completion.background ? Self.launchStartSkew : 0) else { return nil }
        var bound = completion; bound.childTurn = turn; return bound
    }
    private mutating func applyAgentCompletion(_ key: String, now: Date) {
        guard let pending = agentCompletions[key], let child = sessions[key],
              let completion = boundAgentCompletion(pending, to: child), let childTurn = completion.childTurn,
              let thread = child.threadID else { return }
        agentCompletions.removeValue(forKey: key)
        guard completion.at >= (child.lastObserved?.timeIntervalSince1970 ?? 0) else { return }
        let kind = completion.status == "failed" ? "failure" : completion.status == "killed" ? "interrupt" : "subagentStop"
        consumeRecord(["kind": kind, "origin": "agentResult", "sessionId": thread,
            "parentId": child.parentThreadID ?? completion.parent, "promptId": childTurn, "at": completion.at], now: now, attaching: completion.historical)
        if [.completed, .interrupted].contains(sessions[key]?.phase ?? .unknown), sessions[key]?.turnID == childTurn {
            if completion.status == "completed" { agentEnds[key] = completion }
            agentLaunches.removeValue(forKey: key)
            let parentKey = AgentProvider.claude.activityID(sessionID: completion.parent, sourceHostID: sourceID)
            agentTools.removeValue(forKey: parentKey + ":" + completion.item)
        }
    }
    /// Without request spans, transcript-timed responses settle as each one
    /// ends rather than at the turn's end. Call after a whole read. While this
    /// source delivers exact spans they decide instead, so an estimate cannot
    /// show ahead of the span for the same response.
    mutating func releaseCompletedRequests(now: Date) {
        let suppress = lastExactSample.map { now.timeIntervalSince($0) < 1800 } == true
        if suppress && history == nil { return }
        for key in Array(observedMeters.keys) {
            guard var meter = observedMeters[key], var value = sessions[key], value.turnID == meter.turnID,
                  [.running, .waitingForInput].contains(value.phase) else { continue }
            let samples = meter.releaseCompleted()
            if history != nil {
                for sample in samples where meter.canRecord(sample) {
                    let first = value.firstTokenReportedAt.flatMap { date in
                        date >= sample.startedAt && date <= sample.completedAt ? date.timeIntervalSince(sample.startedAt) : nil
                    }
                    history?.timing(sample, for: value, latency: first)
                }
                meter.retireSettled()
            }
            observedMeters[key] = meter
            if suppress { continue }
            guard !samples.isEmpty else { continue }
            for sample in samples {
                SessionPerformanceUpdate(id: key, turnID: meter.turnID, response: sample, firstTokenLatency: nil, firstTokenReportedAt: nil)?.apply(to: &value)
            }
            sessions[key] = value
            if let update = SessionPerformanceUpdate(value) { metrics[key] = update }
        }
    }
    private mutating func settleAgentUsage(_ key: String, at date: Date) {
        guard let meter = observedMeters[key], var value = sessions[key], value.turnID == meter.turnID else { return }
        for sample in meter.settled(at: date) {
            if let update = SessionPerformanceUpdate(id: key, turnID: meter.turnID, response: sample, firstTokenLatency: nil, firstTokenReportedAt: nil) { update.apply(to: &value) }
        }
        sessions[key] = value
        if let update = SessionPerformanceUpdate(value) { metrics[key] = update }
    }
    private mutating func attention(_ kind: PendingAttentionRequest.Kind, thread: String, item: String, at date: Date, isBackfill: Bool = false) {
        let id = AgentProvider.claude.activityID(sessionID: thread, sourceHostID: sourceID) + ":" + item
        if requests[id]?.kind != kind {
            requests[id] = PendingAttentionRequest(id: id, threadID: thread, sourceHostID: sourceID, sourceName: sourceName,
                kind: kind, detectedAt: date, provider: .claude, isBackfill: isBackfill)
        }
        if requests.count > 128, let oldest = requests.min(by: { $0.value.detectedAt < $1.value.detectedAt })?.key { requests.removeValue(forKey: oldest) }
    }
}
