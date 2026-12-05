import Foundation

/// Synthetic event/usage fixtures. Never connects to Codex or reads user data.
public enum DemoTaskStage: Int, CaseIterable {
    case thinking, tool, responding, completed, compacting
    public var label: String {
        switch self {
        case .thinking: return L10n.text("demo.thinking")
        case .tool: return L10n.text("demo.tool")
        case .responding: return L10n.text("activity.responding")
        case .completed: return L10n.text("activity.turn_finished")
        case .compacting: return L10n.text("activity.compacting_context")
        }
    }
}

public enum DemoScenario {
    /// Codex is a weekly-only Pro sample with banked resets; Claude reports
    /// both its 5-hour and 7-day windows.
    public static func quota(_ provider: AgentProvider = .codex, at now: Date, codexFiveHour: Bool = false) -> [QuotaSnapshot] {
        let reset = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0,
            of: now.addingTimeInterval(2 * 86400))!
        let start = reset.addingTimeInterval(-7 * 86400)
        // Uneven work bursts and idle plateaus, sampled across the elapsed cycle.
        let trace: [(Double, Double)] = [
            (0,100),(0.01,100),(0.06,100),(0.10,99),(0.13,97),(0.145,90),
            (0.165,87),(0.21,86),(0.27,86),(0.30,85),(0.32,82),(0.35,76),
            (0.39,73),(0.42,73),(0.47,73),(0.51,72),(0.57,72),(0.60,71),
            (0.625,66),(0.645,64),(0.66,64),(0.70,64),(0.735,64),(0.75,58),
            (0.77,51),(0.80,47),(0.83,46),(0.88,46),(0.93,46),(0.97,43),(1,43)
        ]
        return trace.map { fraction, remaining in
            let capture = start.addingTimeInterval(now.timeIntervalSince(start) * fraction)
            let weekly = provider == .codex ? remaining : min(100, remaining + 21)
            var limits: [String: Any] = ["limitId": provider.rawValue, "planType": provider == .codex ? "pro" : "max",
                "secondary": ["usedPercent": 100 - weekly, "windowDurationMins": 10080, "resetsAt": reset.timeIntervalSince1970]]
            var wire: [String: Any] = [:]
            if provider == .codex {
                limits["credits"] = ["hasCredits": true, "unlimited": false, "balance": "12500"]
                wire["rateLimitResetCredits"] = ["availableCount": 2, "credits": [
                    ["id": "demo-reset-1", "status": "available", "grantedAt": now.addingTimeInterval(-86400).timeIntervalSince1970,
                     "expiresAt": now.addingTimeInterval(12 * 3600).timeIntervalSince1970],
                    ["id": "demo-reset-2", "status": "available", "grantedAt": now.addingTimeInterval(-43200).timeIntervalSince1970,
                     "expiresAt": now.addingTimeInterval(36 * 3600).timeIntervalSince1970]]]
            }
            if provider != .codex || codexFiveHour {
                limits["primary"] = ["usedPercent": provider == .codex ? 38 : 19, "windowDurationMins": 300,
                                     "resetsAt": now.addingTimeInterval(2 * 3600 + 40 * 60).timeIntervalSince1970]
            }
            wire["rateLimits"] = limits
            var value = try! QuotaSnapshot.decode(JSONSerialization.data(withJSONObject: wire), capturedAt: capture)
            value.accountScope = "demo"
            return value
        }
    }

    public static func tasks(stage: DemoTaskStage, at now: Date) -> [SessionActivity] {
        [task(id: "00000000-0000-4000-8000-000000000001", name: L10n.text("demo.optimize"), stage: stage, at: now),
         task(id: "00000000-0000-4000-8000-000000000002", name: L10n.text("demo.verify_remote"), stage: stage == .compacting ? .completed : .tool, at: now,
              sourceID: "remote-ssh-discovered:demo", sourceName: "SSH")]
    }

    /// Three runnable sample conversations for the Mac alert capture.
    package static func alertTasks(at now: Date) -> [SessionActivity] {
        let samples: [(String, String, String?)] = [
            ("00000000-0000-4000-8000-000000000001", "demo.optimize", nil),
            ("00000000-0000-4000-8000-000000000002", "demo.verify_remote", "remote-ssh-discovered:demo"),
            ("00000000-0000-4000-8000-000000000009", "demo.review_notes", nil)
        ]
        return samples.map { thread, title, host in
            let provider = AgentProvider.codex, turn = "demo-turn"
            var activity = SessionActivity(id: provider.activityID(sessionID: thread, sourceHostID: host),
                sourceHost: host.map { _ in "SSH" }, sourceHostID: host, provider: provider, sessionID: thread)
            activity.applyObservedTitle(L10n.text(title), project: nil)
            activity.applyObservedTurn(.working(.tool), id: turn, started: now.addingTimeInterval(-192),
                at: now.addingTimeInterval(-10), live: true, model: "gpt-6.1-sol", effort: "high")
            for (id, tokens, start, end) in [("demo-response-1", 800, -192.0, -182.0), ("demo-response-2", 1120, -30.0, -15.0)] {
                let response = ResponsePerformance(responseID: id, turnID: turn, outputTokens: tokens,
                    startedAt: now.addingTimeInterval(start), completedAt: now.addingTimeInterval(end), source: .requestUsage)
                SessionPerformanceUpdate(id: activity.id, turnID: turn, response: response,
                    firstTokenLatency: nil, firstTokenReportedAt: nil)?.apply(to: &activity)
            }
            return activity
        }
    }

    package enum WelcomeTaskState: String, CaseIterable {
        case pending, estimated, background, needsYou, compacting, done
    }

    package static func welcomeTask(_ state: WelcomeTaskState, at now: Date) -> SessionActivity {
        let turn = "welcome-turn"
        let start = now.addingTimeInterval(-180)
        var activity = SessionActivity(id: "welcome-" + state.rawValue, provider: .codex)
        let observed: SessionActivity.ObservedTurnState = switch state {
        case .pending: .working(.tool)
        case .needsYou: .waiting(.approval)
        case .done: .finished
        default: .working(.thinking)
        }
        activity.applyObservedTitle(L10n.text("demo.optimize"), project: nil)
        activity.applyObservedTurn(observed, id: turn, started: start, at: now, live: true, model: "gpt-6.1-sol", effort: "high")
        let used: Int = switch state {
        case .pending: 24_000
        case .compacting: 80_000
        default: 39_000
        }
        activity.context.measure(TaskContextLevel(used: used, capacity: 100_000, at: now))
        if state != .pending { activity.reportProgress(state == .background ? 48 : 62, at: now, turnID: turn) }
        if state == .background { activity.waitForBackground(kinds: ["shell"], wakeups: 1, at: now) }
        if state == .compacting { activity.context.preCompact(turn: turn, at: now) }
        if state == .estimated {
            let response = ResponsePerformance(responseID: "welcome-response", turnID: turn, outputTokens: 607,
                startedAt: now.addingTimeInterval(-10), completedAt: now, source: .requestUsage)
            SessionPerformanceUpdate(id: activity.id, turnID: turn, response: response,
                firstTokenLatency: nil, firstTokenReportedAt: nil)?.apply(to: &activity)
        }
        return activity
    }

    package static func helpFiveHourWarning(at now: Date) -> CompactWarningPresentation.Item? {
        let window = QuotaWindow(id: "5h", usedPercent: 88, durationMinutes: 300, resetsAt: now.addingTimeInterval(3600))
        let bucket = QuotaBucket(id: "claude", name: nil, plan: nil, windows: [window], credits: nil)
        let snapshot = QuotaSnapshot(buckets: [bucket], capturedAt: now, accountScope: nil, resetCredits: nil)
        return CompactWarningPresentation.items(enabled: [.claude], warnings: [.fiveHour], snapshots: [.claude: snapshot], now: now).first
    }

    /// A Claude task that finished after twelve minutes, beside the welcome
    /// task in Help's demo of clearing ended tasks.
    package static func helpEndedTask(at now: Date) -> SessionActivity {
        let turn = "help-turn"
        var activity = SessionActivity(id: "help-ended", provider: .claude)
        activity.applyObservedTitle(L10n.text("demo.review_notes"), project: nil)
        let start = now.addingTimeInterval(-720)
        activity.applyObservedTurn(.working(.thinking), id: turn, started: start, at: now.addingTimeInterval(-10), live: true,
                                   model: "claude-opus-5-5", effort: "high")
        let response = ResponsePerformance(responseID: "help-response", turnID: turn, outputTokens: 416,
            startedAt: now.addingTimeInterval(-20), completedAt: now.addingTimeInterval(-10), source: .requestUsage)
        SessionPerformanceUpdate(id: activity.id, turnID: turn, response: response,
            firstTokenLatency: nil, firstTokenReportedAt: nil)?.apply(to: &activity)
        activity.applyObservedTurn(.finished, id: turn, started: start, at: now, live: true, model: "claude-opus-5-5", effort: "high")
        return activity
    }

    /// Both Collapse & Expand previews show the same completed task and settled response.
    package static func collapseExpandAlertTask(at now: Date) -> SessionActivity {
        var activity = helpEndedTask(at: now).canonicalized()
        if let turn = activity.turnID {
            let response = ResponsePerformance(responseID: "preview-response", turnID: turn, outputTokens: 416,
                startedAt: now.addingTimeInterval(-20), completedAt: now.addingTimeInterval(-10), source: .requestUsage)
            SessionPerformanceUpdate(id: activity.id, turnID: turn, response: response,
                firstTokenLatency: nil, firstTokenReportedAt: nil)?.apply(to: &activity)
        }
        return activity
    }

    /// A Claude task beside the Codex samples that follows the same stage, so
    /// the completion stage leaves Codex running alone and the others bring
    /// both providers back together.
    public static func claudeTask(stage: DemoTaskStage, at now: Date) -> SessionActivity {
        var state = ClaudeActivityState()
        func record(_ kind: String, _ ago: Double, _ fields: [String: Any] = [:]) -> [String: Any] {
            var value: [String: Any] = ["kind": kind, "origin": "hook", "sessionId": "00000000-0000-4000-8000-000000000003",
                                        "promptId": "demo-prompt", "at": now.addingTimeInterval(ago).timeIntervalSince1970]
            value.merge(fields) { _, new in new }; return value
        }
        var records = [record("metadata", -40, ["title": L10n.text("demo.review_notes"), "model": "claude-opus-5-5", "effort": "xhigh"]),
                       record("prompt", -40), record("thinking", -36, ["itemId": "thinking"])]
        if stage == .completed { records.append(record("stopVerified", 0)) }
        state.consume(ClaudeActivityRecord.encode(["kind": "claudeBatch", "records": records])!, now: now)
        // Its self-reported estimate is drawn only while the progress ring is on:
        // none yet while thinking (the dashed ring), then 62%, then 100%.
        var activity = state.activities[0]
        activity.context.measure(TaskContextLevel(used: 637_000, capacity: 1_000_000, at: now))
        if stage != .thinking {
            activity.reportProgress(stage == .completed ? 100 : 62, at: now.addingTimeInterval(-12), turnID: "demo-prompt")
        }
        return activity
    }

    /// A cloud Project's coordinator and threads, through the same projection as real polls.
    public static func claudeCloud(stage: DemoTaskStage, at now: Date) -> (activities: [SessionActivity], attention: [PendingAttentionRequest]) {
        let project = ClaudeCloudProject(id: "chan_demoproject", name: L10n.text("demo.cloud_project"), coordinatorSessionID: "cse_democoordinator")
        func thread(_ id: String, _ title: String, _ status: ClaudeCloudThreadStatus, decisions: Int = 0, workers: Int = 1, ended: Bool = false) -> ClaudeCloudThread {
            ClaudeCloudThread(id: id, projectID: project.id, status: status, isWorking: status == .working, hasUnread: ended,
                lastReplyAt: now.addingTimeInterval(ended ? -1 : -300), title: L10n.text(title), sessionIDs: ["cse_" + id.dropFirst(5)],
                openDecisions: decisions, workingSessions: status == .working ? workers : 0)
        }
        let first = "cmsg_demothread1", second = "cmsg_demothread2", title = "demo.cloud_announcement", other = "demo.cloud_changelog"
        var threads = [thread(first, title, .working), thread(second, other, .working, workers: 2)]
        var coordinator = ClaudeCloudSession.Worker.idle
        switch stage {
        case .thinking: coordinator = .running; threads[1] = thread(second, other, .idle)
        case .tool: coordinator = .running; threads[0] = thread(first, title, .needsInput, decisions: 1)
        case .responding, .compacting: break
        case .completed: threads[0] = thread(first, title, .resolved, ended: true)
        }
        func sessions(_ worker: ClaudeCloudSession.Worker) -> [String: ClaudeCloudSession] {
            var values = [project.coordinatorSessionID!: ClaudeCloudSession(id: project.coordinatorSessionID!, worker: worker, lastEventAt: now, modelName: "claude-opus-5-5", effort: "high")]
            for id in threads.flatMap(\.sessionIDs) { values[id] = ClaudeCloudSession(id: id, worker: .running, modelName: "claude-sonnet-5-5", effort: "medium") }
            return values
        }
        var state = ClaudeCloudProjectState()
        state.apply(ClaudeCloudSnapshot(projects: [project], threads: [project.id: [thread(first, title, .working), thread(second, other, .working)]], sessions: sessions(.idle)),
                    at: now.addingTimeInterval(-40))
        state.apply(ClaudeCloudSnapshot(projects: [project], threads: [project.id: threads], sessions: sessions(coordinator)), at: now)
        state.applyTurnResult(ClaudeCloudTurnResult(id: "demo", completedAt: now, outputTokens: 1860, streaming: 27.8, firstOutput: 2), thread: first, at: now)
        // Whichever thread is still running is writing its reply.
        let writer = stage == .tool || stage == .completed ? second : first
        for step in 0...8 {
            state.applyReplyProgress(thread: writer, block: "demo", tokens: Double(step) * 40, sentAt: now.addingTimeInterval(Double(step - 8) / 2), at: now)
        }
        return (state.activities, state.attention)
    }

    /// A DeepSeek Harness task beside the others, with a settled response so
    /// its speed, first-output time and estimated cost appear.
    static let demoDeepSeekSession = "00000000-0000-4000-8000-000000000004"
    static let demoDeepSeekSecondSession = "00000000-0000-4000-8000-000000000005"
    public static func deepseekTask(stage: DemoTaskStage, at now: Date) -> SessionActivity {
        var state = DeepSeekActivityState()
        let session = demoDeepSeekSession
        func record(_ ago: Double, _ event: DeepSeekLogEvent, seq: Int) -> DeepSeekLogRecord {
            DeepSeekLogRecord(seq: seq, at: now.addingTimeInterval(ago), event: event)
        }
        var records = [record(-50, .header(.init(session: session, createdAt: now.addingTimeInterval(-50), project: L10n.text("demo.deepseek_project"), parent: nil)), seq: 0),
            record(-50, .title(L10n.text("demo.deepseek_task")), seq: 1),
            record(-50, .model("deepseek-v4-pro", effort: "high", reported: true, provider: "deepseek-account"), seq: 2),
            record(-48, .turnStart(1), seq: 3), record(-47, .stepStart(turn: 1, step: 1), seq: 4),
            record(-20, .response(.init(turn: 1, step: 1, model: "deepseek-v4-pro", usage: DeepSeekUsage(input: 18_000, cacheRead: 96_000, output: 2_400),
                firstChunkAt: now.addingTimeInterval(-45.6), lastChunkAt: now.addingTimeInterval(-20), hasText: false, hasReasoning: true, toolCalls: 1)), seq: 5),
            record(-20, .toolCall(turn: 1, call: "demo-call", kind: .other), seq: 6)]
        if stage != .tool { records += [record(-12, .toolResult(call: "demo-call"), seq: 7), record(-12, .stepStart(turn: 1, step: 2), seq: 8)] }
        if stage == .completed {
            records += [record(-1, .response(.init(turn: 1, step: 2, model: "deepseek-v4-pro", usage: DeepSeekUsage(input: 1_200, cacheRead: 116_000, output: 900),
                firstChunkAt: now.addingTimeInterval(-10.8), lastChunkAt: now.addingTimeInterval(-1), hasText: true, hasReasoning: true, toolCalls: 0)), seq: 9),
                record(0, .turnEnd(turn: 1, outcome: .completed), seq: 10)]
        }
        for value in records { state.consume(value, session: session, attaching: false, now: now) }
        var task = state.activities[0]
        task.context.measure(TaskContextLevel(used: 118_100, capacity: 1_048_576, at: now))
        return task
    }

    package static func antigravityTasks(at now: Date, requestsProgressApproval: Bool = true) -> HarnessActivity {
        let start = now.addingTimeInterval(-65)
        func task(_ index: Int, title: String, state: SessionActivity.ObservedTurnState) -> SessionActivity {
            let session = String(format: "00000000-0000-4000-8000-%012d", 200 + index)
            var value = SessionActivity.observedSession(provider: .antigravity, session: session, stage: .starting, at: start)
            value.applyObservedTurn(state, id: "demo-turn", started: start, at: now, live: true, model: "Gemini", effort: "high")
            value.applyObservedTitle(L10n.text(title), project: nil)
            value.context.measure(TaskContextLevel(used: 61_000 * index, capacity: 512_000, at: now))
            return value
        }
        let parent = task(1, title: "demo.optimize", state: .working(.tool))
        var child = task(2, title: "demo.antigravity_reviewer", state: .working(.thinking))
        child.updateParent(parent.threadID)
        child.subagentDisplay = SubagentDisplay(role: L10n.text("demo.antigravity_reviewer"), typeName: nil)
        let waiting = task(3, title: "demo.review_notes", state: .waiting(.approval))
        var ended = task(4, title: "demo.cloud_changelog", state: .finished)
        let response = ResponsePerformance(responseID: "demo-response", turnID: "demo-turn", outputTokens: 10000,
            startedAt: start, completedAt: start.addingTimeInterval(50), source: .requestUsage)
        SessionPerformanceUpdate(id: ended.id, turnID: "demo-turn", response: response, firstTokenLatency: 3,
                                 firstTokenReportedAt: start.addingTimeInterval(3))?.apply(to: &ended)
        var approval = PendingAttentionRequest(id: "demo-progress-approval", threadID: waiting.threadID!, sourceHostID: nil,
            sourceName: nil, kind: .approval, detectedAt: now, provider: .antigravity)
        approval.requestsProgressApproval = requestsProgressApproval
        return HarnessActivity(activities: [parent, child, waiting, ended], requests: [approval], status: .ready)
    }

    package static func antigravityQuota(at now: Date) -> LocalHarnessQuotaState {
        var state = LocalHarnessQuotaState()
        for (hoursAgo, used) in [(36, 6.0), (12, 18.0), (0, 34.0)] {
            let captured = now.addingTimeInterval(-Double(hoursAgo) * 3600)
            let buckets = AntigravityQuotaGroup.allCases.map { group in
                let windows = [("5h", 300), ("weekly", 10080)].map { period, minutes in
                    QuotaWindow(id: "antigravity:" + group.rawValue + "-" + period,
                        usedPercent: group == .gemini ? (minutes == 300 ? 19 : used) : 0,
                        durationMinutes: minutes, resetsAt: group == .gemini
                            ? (minutes == 300 ? captured.addingTimeInterval(7200) : now.addingTimeInterval(2 * 86400)) : nil)
                }
                return QuotaBucket(id: group.rawValue, name: group.name, plan: nil, windows: windows, credits: nil)
            }
            let reading = QuotaSnapshot(buckets: buckets, capturedAt: captured, accountScope: "demo", resetCredits: nil)
            state.history.record(reading)
            state.snapshot = reading
        }
        return state
    }

    package static func kimiTask(stage: DemoTaskStage, at now: Date) -> HarnessActivity {
        let session = "demo-kimi", start = now.addingTimeInterval(-48)
        var task = SessionActivity.observedSession(provider: .kimiCode, session: session, stage: .thinking, at: start)
        let state: SessionActivity.ObservedTurnState = switch stage {
        case .thinking, .compacting: .working(.thinking)
        case .tool: .waiting(.approval)
        case .responding: .working(.responding)
        case .completed: .finished
        }
        task.applyObservedTurn(state, id: "0", started: start, at: now, live: true)
        task.applyObservedTitle(L10n.text("demo.review_notes"), project: nil)
        if stage == .responding || stage == .completed { task.reportProgress(stage == .completed ? 100 : 65, at: now, turnID: "0") }
        var request = PendingAttentionRequest(id: "demo-kimi-approval", threadID: session, sourceHostID: nil, sourceName: nil,
                                              kind: .approval, detectedAt: now, provider: .kimiCode)
        request.requestsProgressApproval = true
        return .init(activities: [task], requests: stage == .tool ? [request] : [], status: .ready)
    }

    package static func kimiQuota(at now: Date) -> QuotaSnapshot {
        let windows = [
            QuotaWindow(id: "kimi-code/limit5h", usedPercent: 28, durationMinutes: 300, resetsAt: now.addingTimeInterval(7200)),
            QuotaWindow(id: "kimi-code/monthTotal", usedPercent: 47, durationMinutes: nil, resetsAt: now.addingTimeInterval(12 * 86400))
        ]
        return .init(buckets: [.init(id: "kimi-code", name: nil, plan: nil, windows: windows, credits: nil)],
                     capturedAt: now, accountScope: nil, resetCredits: nil)
    }

    package static func zcodeTask(stage: DemoTaskStage, at now: Date) -> HarnessActivity {
        let session = "demo-zcode", start = now.addingTimeInterval(-48)
        var task = SessionActivity.observedSession(provider: .zcode, session: session, stage: .thinking, at: start)
        let state: SessionActivity.ObservedTurnState = switch stage {
        case .thinking, .compacting: .working(.thinking)
        case .tool: .waiting(.approval)
        case .responding: .working(.responding)
        case .completed: .finished
        }
        task.applyObservedTurn(state, id: "0", started: start, at: now, live: true)
        task.applyObservedTitle(L10n.text("demo.review_notes"), project: nil)
        if stage == .responding || stage == .completed { task.reportProgress(stage == .completed ? 100 : 65, at: now, turnID: "0") }
        var request = PendingAttentionRequest(id: "demo-zcode-approval", threadID: session, sourceHostID: nil, sourceName: nil,
                                              kind: .approval, detectedAt: now, provider: .zcode)
        request.requestsProgressApproval = true
        return .init(activities: [task], requests: stage == .tool ? [request] : [], status: .ready)
    }

    package static func zcodeQuota(at now: Date) -> QuotaSnapshot {
        let windows = [
            QuotaWindow(id: "zcode/fiveHour", usedPercent: 28, durationMinutes: 300, resetsAt: now.addingTimeInterval(7200)),
            QuotaWindow(id: "zcode/weekly", usedPercent: 32, durationMinutes: 10080, resetsAt: now.addingTimeInterval(3 * 86400)),
            QuotaWindow(id: "zcode/monthlyTools", usedPercent: 47, durationMinutes: nil, resetsAt: now.addingTimeInterval(12 * 86400))
        ]
        return .init(buckets: [.init(id: "zcode", name: nil, plan: nil, windows: windows, credits: nil)],
                     capturedAt: now, accountScope: nil, resetCredits: nil)
    }

    package static func miniMaxTask(stage: DemoTaskStage, at now: Date) -> HarnessActivity {
        let session = "demo-minimax-code", start = now.addingTimeInterval(-48)
        var task = SessionActivity.observedSession(provider: .miniMax, session: session, stage: .thinking, at: start)
        let state: SessionActivity.ObservedTurnState = switch stage {
        case .thinking, .compacting: .working(.thinking)
        case .tool: .waiting(.approval)
        case .responding: .working(.responding)
        case .completed: .finished
        }
        task.applyObservedTurn(state, id: "0", started: start, at: now, live: true)
        task.applyObservedTitle(L10n.text("demo.review_notes"), project: nil)
        if stage == .responding || stage == .completed {
            task.reportProgress(stage == .completed ? 100 : 65, at: now, turnID: "0")
            let measured = ResponsePerformance(responseID: "demo-response", turnID: "0", outputTokens: 180,
                                               startedAt: now.addingTimeInterval(-6), completedAt: now, source: .requestUsage)
            SessionPerformanceUpdate(id: task.id, turnID: "0", response: measured, firstTokenLatency: nil, firstTokenReportedAt: nil)?.apply(to: &task)
        }
        var request = PendingAttentionRequest(id: "demo-minimax-code-approval", threadID: session, sourceHostID: nil, sourceName: nil,
                                              kind: .approval, detectedAt: now, provider: .miniMax)
        request.requestsProgressApproval = true
        return .init(activities: [task], requests: stage == .tool ? [request] : [], status: .ready)
    }

    package static func miniMaxQuota(at now: Date) -> QuotaSnapshot {
        let windows = [
            QuotaWindow(id: "minimax-code/fiveHour", usedPercent: 28, durationMinutes: 300, resetsAt: now.addingTimeInterval(7200)),
            QuotaWindow(id: "minimax-code/weekly", usedPercent: 32, durationMinutes: 10080, resetsAt: now.addingTimeInterval(3 * 86400)),
        ]
        return .init(buckets: [.init(id: "minimax-code", name: nil, plan: nil, windows: windows, credits: nil)],
                     capturedAt: now, accountScope: nil, resetCredits: nil)
    }

    static let demoWorkBuddySession = "00000000-0000-4000-8000-000000000006"

    /// A WorkBuddy task with its model, rate, credits and reported progress,
    /// through the same observed-turn path as the local adapter.
    public static func workbuddyTask(stage: DemoTaskStage, at now: Date) -> SessionActivity {
        let turnID = "demo-workbuddy-turn"
        var task = SessionActivity.observedSession(provider: .workbuddy, session: demoWorkBuddySession, stage: .working,
                                                    at: now.addingTimeInterval(-6))
        task.applyObservedTurn(stage == .completed ? .finished : .working(stage == .tool ? .tool : .working), id: turnID,
            started: now.addingTimeInterval(-64), at: now.addingTimeInterval(stage == .completed ? 0 : -6), live: true,
            model: "Deepseek-V4.1-Flash", effort: "high")
        task.applyObservedTitle(L10n.text("demo.workbuddy_task"), project: "launch-plan")
        if let response = ResponsePerformance(responseID: "demo-workbuddy-response", turnID: turnID, outputTokens: 1_840,
                                              startedAt: now.addingTimeInterval(-58), completedAt: now.addingTimeInterval(-8), source: .requestUsage),
           let update = SessionPerformanceUpdate(id: task.id, turnID: turnID, response: response, firstTokenLatency: nil, firstTokenReportedAt: nil) {
            update.apply(to: &task)
        }
        task.context.measure(TaskContextLevel(used: 97_000, capacity: 256_000, at: now))
        task.setTurnCredits(stage == .completed ? 1.69 : 0.57, turnID: turnID)
        task.reportProgress(stage == .completed ? 100 : 45, at: now.addingTimeInterval(-10), turnID: turnID)
        return task
    }

    /// A week of WorkBuddy credits, oldest first with today last; one quiet day.
    public static func workbuddyDaily(at now: Date, calendar: Calendar = .current) -> [HarnessDailyAmount] {
        let today = calendar.startOfDay(for: now)
        return [42.0, 0, 118, 76, 23, 154, 37].enumerated().compactMap { index, amount in
            guard amount > 0, let day = calendar.date(byAdding: .day, value: index - 6, to: today) else { return nil }
            return HarnessDailyAmount(day: day, amount: amount)
        }
    }

    /// Plan credits partway through the month, with rewards about to lapse and a top-up.
    public static func workbuddyCredits(at now: Date) -> HarnessAccountCredits {
        let refresh = now.addingTimeInterval(14 * 86_400).timeIntervalSince1970
        let reward = now.addingTimeInterval(2 * 86_400).timeIntervalSince1970
        let topUp = now.addingTimeInterval(29 * 86_400).timeIntervalSince1970
        return HarnessAccountCredits(state: .ready, remaining: 4_620, total: 5_500, reserved: 12, plan: "Standard",
            cycle: .init(total: 2_000, remaining: 1_320, used: 680, reset: refresh),
            expiration: .init(credits: 300, at: reward),
            groups: [.init(kind: .planBase, remaining: 1_320, total: 2_000, refresh: refresh),
                     .init(kind: .planBonus, remaining: 2_000, total: 2_000, refresh: refresh),
                     .init(kind: .reward, remaining: 300, expiries: [.init(credits: 300, at: reward)]),
                     .init(kind: .topUp, remaining: 1_000, expiries: [.init(credits: 1_000, at: topUp)])])
    }

    /// A week of uneven spending with peak-hour work on weekdays.
    public static func deepseekUsage(at now: Date, calendar: Calendar = .current) -> DeepSeekLocalUsage {
        var ledger = DeepSeekSpendLedger()
        let hours: [(Int, Double)] = [(9, 0.9), (10, 2.4), (11, 1.6), (14, 1.1), (15, 2.8), (16, 1.9), (17, 0.7), (20, 1.4), (21, 2.2), (22, 0.8)]
        for offset in 0...7 {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: calendar.startOfDay(for: now)) else { continue }
            let scale = [1.0, 0.7, 1.3, 0.5, 0.9, 1.1, 0.4, 0.8][offset]
            for (hour, cost) in hours {
                guard let at = calendar.date(bySettingHour: hour, minute: 20, second: 0, of: day), at < now else { continue }
                // Today's morning belongs to the demo task, the afternoon to a second one.
                let task = offset > 0 ? nil : hour < 12 ? demoDeepSeekSession : hour < 17 ? demoDeepSeekSecondSession : nil
                ledger.record(id: "demo:\(offset):\(hour)", at: at, cost: cost * scale, task: task)
            }
        }
        for span in 0..<12 {
            let at = now.addingTimeInterval(-Double(span * 600 + 180))
            guard calendar.isDate(at, inSameDayAs: now) else { continue }
            ledger.record(id: "demo:recent:\(span)", at: at, cost: [0.32, 0.18, 0.4, 0.22][span % 4], task: demoDeepSeekSession)
        }
        return DeepSeekLocalUsage(ledger: ledger, provider: "deepseek-account",
            parents: ["00000000-0000-4000-8000-0000000000a1": demoDeepSeekSession, "00000000-0000-4000-8000-0000000000a2": demoDeepSeekSession],
            titles: [demoDeepSeekSession: L10n.text("demo.deepseek_task"), demoDeepSeekSecondSession: L10n.text("demo.deepseek_task_second")])
    }

    /// Bounded synthetic graph for native grouping/retained-rate UI acceptance.
    public static func subagentTasks(stage: DemoTaskStage, at now: Date) -> [SessionActivity] {
        let parent = "019a0000-0000-7000-8000-000000000101"
        var root = task(id: parent, name: L10n.text("demo.optimize"), stage: stage, at: now)
        root.reportProgress(60, at: now, turnID: "demo-turn")
        var result = [root]
        for index in 1...3 {
            var child = task(id: String(format: "019a0000-0000-7000-8000-%012d", 101 + index),
                name: "Demo subagent", stage: stage, at: now)
            child.updateParent(parent)
            child.context.measure(TaskContextLevel(used: 12_000 + index * 25_000, capacity: 112_000, at: now, codex: true))
            child.reportProgress(index * 25 - 10, at: now, turnID: "demo-turn")
            result.append(child)
        }
        return result
    }

    private static func task(id: String, name: String, stage: DemoTaskStage, at now: Date,
                             sourceID: String? = nil, sourceName: String? = nil) -> SessionActivity {
        var stream = RuntimeEventState(sourceID: sourceID, sourceName: sourceName)
        stream.consume(["kind": "status", "connected": true, "attached": 1])
        // Epoch conversion can round a Date a fraction of a microsecond forward.
        // Keep synthetic events just behind the clock that projects their rates.
        let eventTime = now.addingTimeInterval(-0.001)
        func event(_ method: String, _ ago: Double, _ fields: [String: Any] = [:]) -> [String: Any] {
            var value: [String: Any] = ["method": method, "threadId": id, "turnId": "demo-turn", "at": eventTime.addingTimeInterval(ago).timeIntervalSince1970]
            value.merge(fields) { _, new in new }; return value
        }
        var events = [event("metadata", -30, ["name": name, "model": "gpt-6.1-sol", "reasoningEffort": "high"]), event("turn/started", -30),
                      event("item/started", -28, ["itemId": "reasoning", "itemType": "reasoning", "hasText": true]),
                      event("thread/tokenUsage/updated", -25, ["outputTokens": 300]),
                      event("item/completed", -14, ["itemId": "reasoning", "itemType": "reasoning"]),
                      event("thread/tokenUsage/updated", -14, ["outputTokens": 965, "lastOutputTokens": 665, "lastReasoningTokens": 265])]
        if stage == .tool {
            events += [event("item/started", -10, ["itemId": "tool", "itemType": "commandExecution"])]
        } else {
            if stage == .responding {
                events += [event("item/started", -9, ["itemId": "answer", "itemType": "agentMessage"]),
                           event("item/agentMessage/delta", -1, ["hasText": true])]
            }
            events += [event("item/completed", 0, ["itemId": "answer", "itemType": "agentMessage"]),
                       event("thread/tokenUsage/updated", 0, ["outputTokens": 1815, "lastOutputTokens": 850, "lastReasoningTokens": 100])]
            if stage == .completed { events += [event("turn/completed", 0, ["status": "completed"])] }
        }
        stream.consume(["kind": "runtimeBatch", "events": events])
        var activity = stream.activities[0]
        let localUsage: Int = switch stage {
        case .thinking: 185_000
        case .tool: 265_000
        case .responding: 104_000
        case .completed: 116_000
        case .compacting: 443_000
        }
        activity.context.measure(TaskContextLevel(used: sourceID == nil ? localUsage : 320_000, capacity: 486_400, at: eventTime, codex: true))
        if stage == .compacting {
            activity.reportProgress(62, at: eventTime.addingTimeInterval(-10), turnID: "demo-turn")
            activity.context.preCompact(turn: "demo-turn", at: eventTime)
        }
        return activity
    }
}
