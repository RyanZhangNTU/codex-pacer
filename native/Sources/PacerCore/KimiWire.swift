import Foundation

/// A single agent's current turn. Kimi writes the same journal for both clients.
struct KimiWire {
    static let progressTool = CodexProgressEvidence.qualified
    private(set) var turn: Int?
    private(set) var start = Date.distantPast
    private(set) var last = Date.distantPast
    private var stage: ActivityStage = .thinking
    private(set) var ending: String?
    private var model: String?
    private var effort: String?
    private var stepIDs = Set<String>()
    private var openSteps = Set<String>()
    private var tokens = 0
    private var generationMS = 0.0
    private var completeMeasurement = true
    private var lastMeasurement: Date?
    private var estimates: [String: Int] = [:]
    private struct Interaction {
        let call: String
        let kind: PendingAttentionRequest.Kind
        let at: Date
        let progress: Bool
    }
    private var interactions: [String: Interaction] = [:]
    private var resolved = Set<String>()
    private var progress: (Int, Date)?

    mutating func consume(_ line: Data) {
        guard let fields = try? JSONFieldView.document(line, maximumBytes: 4 << 20)
            .fields(["type", "time", "turnId", "reason", "durationMs", "event", "toolCallId", "modelAlias", "thinkingEffort", "id", "kind", "request", "replyModel"]),
              let type = fields["type"]?.string(), let ms = fields["time"]?.number(), (1...253402300799999).contains(ms) else { return }
        let at = Date(timeIntervalSince1970: ms / 1000)
        let id = fields["turnId"]?.integer()
        switch type {
        case "profile.bind", "config.update":
            if let name = fields["modelAlias"]?.string(limit: 128) { model = name }
            if let value = fields["thinkingEffort"]?.string(limit: 32) { effort = value }
        case "turn.prompt":
            guard let id, id >= 0 else { return }
            if turn != id {
                let previous = (model, effort)
                self = Self()
                (model, effort) = previous
                turn = id; start = at; last = at
            }
        case "turn.ended":
            guard let id, let reason = fields["reason"]?.string(), ["completed", "cancelled", "failed", "blocked"].contains(reason),
                  turn == id || turn == nil else { return }
            if let duration = fields["durationMs"]?.number(), (0...ms).contains(duration) {
                start = at.addingTimeInterval(-duration / 1000)
            }
            guard start != .distantPast else { return }
            if let name = try? fields["replyModel"]?.fields(["model"])["model"]?.string(limit: 128) { model = name }
            turn = id; ending = reason; last = at
        case "interaction.request":
            guard let turn, ending == nil, let key = fields["id"]?.string(limit: 256),
                  let kind = fields["kind"]?.string(), kind == "approval" || kind == "question" else { return }
            let request = try? fields["request"]?.fields(["turnId", "toolName"])
            if let id = request?["turnId"]?.integer(), id != turn { return }
            let call = fields["toolCallId"]?.string(limit: 256) ?? key
            interactions[key] = .init(call: call, kind: kind == "approval" ? .approval : .input, at: at,
                                      progress: request?["toolName"]?.matchesStringLiteral(Self.progressTool) == true)
            last = at
        case "interaction.resolved":
            guard let key = fields["id"]?.string(limit: 256), let pending = interactions.removeValue(forKey: key) else { return }
            resolved.insert(pending.call); last = at
        case "permission.record_approval_result":
            guard turn == id, let call = fields["toolCallId"]?.string(limit: 256) else { return }
            resolved.insert(call)
        case "context.append_loop_event":
            guard turn != nil, ending == nil, let event = try? fields["event"]?.fields([
                "type", "turnId", "uuid", "name", "part", "args", "toolCallId", "result", "usage",
                "llmStreamDurationMs"
            ]), event["turnId"]?.string().map({ $0 == turn.map(String.init) }) != false else { return }
            switch event["type"]?.string() {
            case "step.begin":
                stage = .thinking
                if let uuid = event["uuid"]?.string(), !stepIDs.contains(uuid) { openSteps.insert(uuid) }
            case "content.part":
                if (try? event["part"]?.fields(["type"])["type"]?.string()) == "text" { stage = .responding }
            case "tool.call":
                guard let call = event["toolCallId"]?.string(limit: 256) else { return }
                stage = .tool
                let name = event["name"]?.string()
                if name == Self.progressTool, let percent = CodexProgressEvidence.percent(event["args"]) { estimates[call] = percent }
            case "tool.result":
                guard let call = event["toolCallId"]?.string(limit: 256),
                      let result = try? event["result"]?.fields(["isError", "output"]) else { return }
                resolved.insert(call)
                if let percent = estimates.removeValue(forKey: call), result["isError"] == nil || result["isError"]?.boolean() == false,
                   Self.acknowledged(result["output"]) {
                    progress = (percent, at)
                }
            case "step.end":
                guard let uuid = event["uuid"]?.string(), stepIDs.insert(uuid).inserted else { return }
                openSteps.remove(uuid)
                if let output = try? event["usage"]?.fields(["output"])["output"]?.integer(),
                   (0...1_000_000_000).contains(output), let duration = event["llmStreamDurationMs"]?.number(),
                   duration.isFinite, duration > 0, stepIDs.count <= 8192 {
                    tokens += output; generationMS += duration; lastMeasurement = at
                } else { completeMeasurement = false }
            default: return
            }
            last = at
        default: break
        }
    }

    private static func acknowledged(_ output: JSONFieldView?) -> Bool {
        if CodexProgressEvidence.textReceiptAccepted(output) { return true }
        guard let parts = try? output?.elements(maximumCount: 1), parts.count == 1 else { return false }
        return CodexProgressEvidence.textReceiptAccepted(parts[0])
    }

    func project(session: String, agent: String, permissions: [KimiPermission], baseline: Date,
                 title: String? = nil, project: String? = nil, parent: String? = nil, role: String? = nil) -> (SessionActivity, [PendingAttentionRequest])? {
        guard let turn else { return nil }
        let thread = agent == "main" ? session : session + "." + agent
        let id = String(turn)
        func request(_ call: String, _ date: Date, _ kind: PendingAttentionRequest.Kind, progress: Bool = false) -> PendingAttentionRequest {
            var value = PendingAttentionRequest(id: CompletionDismissalStore.digest(["kimi-code", session, agent, id, call, kind.rawValue]),
                threadID: thread, sourceHostID: nil, sourceName: nil, kind: kind, detectedAt: date, provider: .kimiCode,
                suppressesNotice: date <= baseline)
            value.requestsProgressApproval = progress
            return value
        }
        var requests: [PendingAttentionRequest] = []
        let state: SessionActivity.ObservedTurnState
        if let ending {
            state = ending == "completed" ? .finished : .interrupted(failed: ending != "cancelled")
        } else {
            // The wire event and the asynchronous hook name the same call.
            // Prefer the journal's original timestamp, stable across replays.
            var pending: [String: PendingAttentionRequest] = [:]
            for item in permissions where item.session == session && item.agent == agent && item.turn == turn && !resolved.contains(item.call) {
                pending[item.call] = request(item.call, item.at, .approval, progress: item.progress)
            }
            for item in interactions.values where !resolved.contains(item.call) {
                pending[item.call] = request(item.call, item.at, item.kind, progress: item.progress)
            }
            requests = pending.values.sorted { $0.id < $1.id }
            state = requests.first.map { .waiting($0.kind) } ?? .working(stage)
        }
        var value = SessionActivity.observedSession(provider: .kimiCode, session: thread, stage: stage, at: start)
        value.applyObservedTurn(state, id: id, started: start, at: last, live: last > baseline, model: model, effort: effort)
        value.applyObservedTitle(title, project: project)
        if let parent, parent != agent {
            value.updateParent(parent == "main" ? session : session + "." + parent)
            value.subagentDisplay = .init(role: role, typeName: nil)
        }
        if let (percent, reported) = progress { value.reportProgress(percent, at: reported, turnID: id) }
        if completeMeasurement, (ending == nil || openSteps.isEmpty), let end = lastMeasurement,
           let response = ResponsePerformance(responseID: id, turnID: id, outputTokens: tokens,
                startedAt: end.addingTimeInterval(-generationMS / 1000), completedAt: end, source: .requestUsage) {
            SessionPerformanceUpdate(id: value.id, turnID: id, response: response, firstTokenLatency: nil, firstTokenReportedAt: nil)?.apply(to: &value)
        }
        return (value, requests)
    }
}

struct KimiPermission: Codable {
    let session: String
    let agent: String
    let turn: Int
    let call: String
    let at: Date
    let progress: Bool

    var filename: String { CompletionDismissalStore.digest([session, agent, String(turn), call]) + ".json" }

    static func parse(_ data: Data, at: Date) -> (Self, resolved: Bool)? {
        guard let f = try? JSONFieldView.document(data, maximumBytes: 2 << 20)
            .fields(["hook_event_name", "session_id", "agent_id", "turn_id", "tool_call_id", "tool_name"]),
              let event = f["hook_event_name"]?.string(), ["PermissionRequest", "PermissionResult"].contains(event),
              let session = f["session_id"]?.string(limit: 129), KimiHarness.validID(session),
              let agent = f["agent_id"]?.string(limit: 129), KimiHarness.validID(agent),
              let turn = f["turn_id"]?.integer(), turn >= 0,
              let call = CodexProgressEvidence.identifier(f["tool_call_id"]?.string(limit: 257)) else { return nil }
        return (.init(session: session, agent: agent, turn: turn, call: call, at: at, progress: f["tool_name"]?.matchesStringLiteral(KimiWire.progressTool) == true),
                event == "PermissionResult")
    }
}
