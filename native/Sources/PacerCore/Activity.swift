import Foundation

public enum ActivityPhase: String, Codable, Sendable {
    case running, waitingForInput, completed, interrupted, unknown
    public var label: String {
        switch self {
        case .running: return L10n.text("activity.running_long")
        case .waitingForInput: return L10n.text("activity.waiting_long")
        case .completed: return L10n.text("activity.idle")
        case .interrupted: return L10n.text("activity.interrupted")
        case .unknown: return L10n.text("activity.unknown")
        }
    }
}

public enum ActivityStage: String, Sendable {
    /// `working` and `coordinating` are all a poll of a cloud Project can tell.
    case starting, thinking, tool, responding, working, coordinating
    public var label: String {
        switch self {
        case .starting: return L10n.text("activity.starting")
        case .thinking: return L10n.text("activity.thinking")
        case .tool: return L10n.text("activity.tool")
        case .responding: return L10n.text("activity.responding")
        case .working: return L10n.text("activity.working")
        case .coordinating: return L10n.text("activity.coordinating")
        }
    }
}

/// Display-only fields from a child transcript's sidecar or spawn header.
public struct SubagentDisplay: Equatable, Sendable {
    public let typeTag: String?
    public let nameTag: String?
    public let title: String?
    /// A Codex subagent has no description of its own: its line says what it
    /// is doing now, as Codex's own list does under the task name.
    public let titleFollowsState: Bool

    private static func text(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        let words = value.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
        let text = String(words.filter { !$0.isEmpty }.joined(separator: " ").prefix(limit))
        return text.isEmpty ? nil : text
    }

    init(role: String?, typeName: String?) {
        title = Self.text(role, limit: 120)
        let type = Self.text(typeName, limit: 48)
        typeTag = type == "self" ? nil : type
        nameTag = nil
        titleFollowsState = title == nil
    }

    init(claudeType: String?, description: String?) {
        let type = Self.text(claudeType, limit: 48)
        typeTag = type == "general-purpose" ? nil : type
        nameTag = nil
        title = Self.text(description, limit: 120)
        titleFollowsState = false
    }

    init(spawn: [String: Any], header: [String: Any]) {
        func word(_ key: String) -> String? {
            guard let word = (spawn[key] ?? header[key]) as? String, word.utf8.count <= 48,
                  word.range(of: #"^[\p{L}\p{N}_-]+\z"#, options: .regularExpression) != nil else { return nil }
            return word
        }
        let role = word("agent_role").flatMap { $0 == "default" ? nil : $0 }
        let path = (spawn["agent_path"] ?? header["agent_path"]) as? String
        let leaf = path?.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init)
        // The task name, written as Codex's own list writes it: "fix_login" reads "Fix login".
        let task = leaf.flatMap { $0.range(of: #"^[a-z0-9_]{1,64}\z"#, options: .regularExpression) == nil ? nil : $0 }
            .map { $0.replacingOccurrences(of: "_", with: " ") }.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        typeTag = task ?? role
        nameTag = task == nil ? nil : role
        title = task
        titleFollowsState = true
    }
}

public struct SessionActivity: Equatable, Sendable, Identifiable {
    public private(set) var id: String
    public let provider: AgentProvider
    public let sourceHost: String?
    public let sourceHostID: String?
    public private(set) var title: String?
    public internal(set) var subagentDisplay: SubagentDisplay?
    private(set) var titleWasExplicitlyCleared = false
    public var project: String
    /// The folder it works in, without the placeholders used until it is known.
    package var folderName: String? {
        project.isEmpty || project == provider.displayName || project == "Claude Code" || project == L10n.text("activity.local_task")
            || provider == .claude && project == sourceHost ? nil : project
    }
    /// A public provider label for collectors that do not read task titles.
    public private(set) var observedSessionLabel: String?
    public private(set) var threadID: String?
    /// The name History knows the task by, where `threadID` is not the service's own.
    package var historyThread: String?
    public private(set) var navigationDirectory: URL?
    public private(set) var desktopSessionID: String?
    /// Another app launched this session through a provider SDK/ACP adapter.
    public private(set) var launchedByEmbeddingApp = false
    public private(set) var codexOrigin: CodexSessionOrigin?
    private var codexOriginAt: Date?
    private(set) var hostLaunchAt: Date?
    public private(set) var rolloutURL: URL?
    public var isIgnoredCodexSession: Bool { codexOrigin?.ignored == true }
    /// Set by `ActivityApplicationState` on a Codex thread a Codex for Claude
    /// run started: it belongs to that Claude task.
    public var codexDelegation: CodexDelegationLink? {
        didSet {
            // Not only a thread still running: one Codex never started a turn in,
            // or whose state is unknown, takes the ledger's ending too, not a moon.
            guard let link = codexDelegation, link.status.finished, [.running, .waitingForInput, .unknown].contains(phase) else { return }
            // A resume can start before the ledger cache receives its new running entry.
            if let end = link.ended, let start = turnStartedAt, start > end { return }
            phase = link.status == .ok ? .completed : .interrupted
            turnFailed = link.status == .failed
            phaseChangedAt = link.ended ?? link.started
        }
    }
    /// A Codex for Claude executor thread or one of its sub-threads, linked or not.
    public var isCodexDelegation: Bool { codexDelegation != nil || codexOrigin?.delegated == true }
    /// Claude can answer only after the run returns its final message.
    mutating func suppressDelegatedInputWait() {
        guard phase == .waitingForInput else { return }
        phase = .running; waitingForApproval = false; stage = .tool
    }
    /// Set on tasks that run in a Claude cloud Project.
    public private(set) var claudeCloud: ClaudeCloudContext?
    /// The same place on claude.ai, for when Claude Desktop cannot open it.
    public var claudeCloudWebURL: URL? { claudeCloud?.url(session: threadID, web: true) }
    public var threadURL: URL? {
        if provider == .deepseek { return nil }
        if provider == .claude {
            if let claudeCloud { return claudeCloud.url(session: threadID, web: false) }
            guard sourceHostID == nil, let desktopSessionID else { return nil }
            var url = URLComponents()
            url.scheme = "claude"; url.host = "code"; url.path = "/continue"
            url.queryItems = [URLQueryItem(name: "session", value: desktopSessionID)]
            return url.url
        }
        guard provider == .codex, let threadID else { return nil }
        var url = URLComponents()
        url.scheme = "codex"; url.host = "threads"; url.path = "/" + threadID
        if let sourceHostID {
            let validSSH = ConnectionSource.isValidSSHSourceID(sourceHostID, prefix: ConnectionSource.sshPrefix) ||
                ConnectionSource.isManagedSSHSourceID(sourceHostID)
            guard validSSH || sourceHostID == DurableActivityCatalog.hostID else { return nil }
            url.queryItems = [URLQueryItem(name: "hostId", value: sourceHostID)]
        }
        return url.url
    }
    /// A cloud thread can say more than a turn ending does.
    public var endingLabel: String {
        if claudeCloud?.status == .resolved { return L10n.text("activity.resolved") }
        return L10n.text(claudeCloud?.awaitsReply == true ? "claude.cloud.turn_can_continue" : "activity.turn_finished")
    }
    mutating func setClaudeCloud(_ context: ClaudeCloudContext) {
        guard provider == .claude, sourceHostID == ClaudeCloudProjectState.sourceID else { return }
        claudeCloud = context; project = context.projectName
        if phase == .running { stage = context.role == .coordinator ? .coordinating : .working }
    }
    /// An estimate from the reply a cloud thread is writing, shown only while it runs.
    private var cloudReplyRate: OutputEstimate?
    mutating func setCloudReplyRate(_ rate: OutputEstimate?) { cloudReplyRate = rate }
    public private(set) var phase: ActivityPhase = .unknown
    /// The speed of a Codex turn or of Claude's latest reply, if known.
    package internal(set) var speedMode: HistorySpeed = .unspecified
    // Thread settings apply to future turns. The running turn keeps its snapshot.
    var nextSpeedMode: HistorySpeed = .unspecified
    public private(set) var turnID: String?
    /// Start of a request that spans multiple physical turns.
    var continuedRequestStart: Date?
    private(set) var endedBySubagentHook = false
    var context = TaskContextState()
    public var contextLevel: TaskContextLevel? { context.level }

    /// Evaluated on the host's existing presentation clock, including while a hook is missing.
    public func compactingSince(at now: Date) -> Date? {
        guard phase == .running || ([.completed, .interrupted].contains(phase)
            && (context.start?.at ?? .distantPast) > (phaseChangedAt ?? .distantFuture)) else { return nil }
        return context.compactingSince(turn: turnID, beganAt: turnStartedAt, now: now)
    }

    public private(set) var turnStartedAt: Date?
    public private(set) var lastObserved: Date?
    public private(set) var phaseChangedAt: Date?
    public private(set) var stage: ActivityStage = .starting
    public private(set) var turnFailed = false
    public private(set) var isHistoricalCompletion = false
    /// A restored phase stays visible, but only a later transition can make a sound.
    private(set) var backfilledPhaseAt: Date?
    public private(set) var waitingForApproval = false
    public private(set) var modelName: String?
    /// The latest turn's reasoning effort as the source names it, e.g. `xhigh`.
    public private(set) var reasoningEffort: String?
    // A reported null is different from a source that never reported effort.
    private var reasoningEffortReported = false
    private var reasoningEffortReportedAt: Date?
    /// Codex's own reviewers: approval auto-reviews, and the sub-thread a
    /// `/review` works in. A Codex for Claude review run works in such a
    /// sub-thread too; there it is the run itself, so it is not one.
    public var isInternalReview: Bool { autoReviewThread || (reviewSubthread && codexOrigin?.delegated != true) }
    private(set) var autoReviewThread = false
    private(set) var reviewSubthread = false
    /// The sub-thread a Codex for Claude review run works in.
    public var isCodexReviewRun: Bool { reviewSubthread && codexOrigin?.delegated == true }
    struct CodexApprovalReviewer: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case auto, user }
        let turn: String
        let kind: Kind
        let at: Date
    }
    /// The reviewer from the last turn context survives a gap that clears `turnID`.
    private(set) var codexApprovalReviewer: CodexApprovalReviewer?
    /// Whether the current turn's context names Codex as its default reviewer.
    public var codexReviewsApprovals: Bool {
        codexApprovalReviewer?.kind == .auto && codexApprovalReviewer?.turn == turnID
    }
    enum Charge: Equatable, Sendable {
        case estimated(total: Double, peak: Double, usd: Double, peakUSD: Double)
        case credits(Double)
    }
    private struct TurnCharge: Equatable, Sendable {
        let turnID: String
        let amount: Charge
    }
    private var reportedCharge: TurnCharge?
    var turnCharge: Charge? {
        guard let reportedCharge, reportedCharge.turnID == turnID else { return nil }
        return reportedCharge.amount
    }

    /// DeepSeek's estimated cost of the current turn in CNY, from local token
    /// counts and the published price list; the platform bill is authoritative.
    public var turnCost: Double? {
        guard case .estimated(let total, _, _, _)? = turnCharge else { return nil }
        return total
    }
    /// The part of `turnCost` billed at the doubled peak price.
    public var turnPeakCost: Double? {
        guard case .estimated(_, let peak, _, _)? = turnCharge else { return nil }
        return peak
    }
    public var turnCostUSD: Double? {
        guard case .estimated(_, _, let usd, _)? = turnCharge else { return nil }
        return usd
    }
    public var turnPeakCostUSD: Double? {
        guard case .estimated(_, _, _, let peak)? = turnCharge else { return nil }
        return peak
    }
    mutating func setTurnCost(_ value: Double, peak: Double = 0, usd: Double = 0, peakUSD: Double = 0, turnID: String) {
        guard provider == .deepseek, value.isFinite, value >= 0, self.turnID == turnID else { return }
        let peakCost = peak.isFinite ? min(value, max(0, peak)) : 0
        reportedCharge = TurnCharge(turnID: turnID, amount: .estimated(total: value, peak: peakCost, usd: usd, peakUSD: peakUSD))
    }
    mutating func setTurnCredits(_ value: Double, turnID: String) {
        guard (0...1_000_000).contains(value), self.turnID == turnID else { return }
        reportedCharge = TurnCharge(turnID: turnID, amount: .credits(value))
    }
    /// A source that reports a model without its effort keeps the known effort
    /// only while the model is unchanged; an explicit null clears it.
    mutating func updateModel(in values: [String: Any], model key: String = "model", effort effortKey: String, at date: Date) {
        guard let model = ModelDisplay.sanitizedModel(values[key]) else { return }
        if values.keys.contains(effortKey), model != modelName || date >= (reasoningEffortReportedAt ?? .distantPast) {
            reasoningEffort = ModelDisplay.sanitizedEffort(values[effortKey])
            reasoningEffortReported = true
            reasoningEffortReportedAt = date
        } else if model != modelName {
            reasoningEffort = nil
            reasoningEffortReported = false
            reasoningEffortReportedAt = nil
        }
        modelName = model
    }
    public private(set) var parentThreadID: String?
    public struct SubagentEvidence: Equatable, Sendable {
        public let parentThreadID: String
        public let state: String
        public let observedAt: Date
    }
    public private(set) var subagentStates: [String: SubagentEvidence] = [:]
    private var subagentStatesObservedAt: Date?
    private var projectedRate = false
    /// The agent's latest estimate, kept with the turn it was written in.
    public private(set) var selfReportedProgress: SelfReportedProgress?
    /// The estimate for the current turn only; a new turn starts without one.
    public var currentProgress: SelfReportedProgress? {
        guard let selfReportedProgress, selfReportedProgress.turnID == turnID else { return nil }
        return selfReportedProgress
    }
    private var codexSteps = CodexTurnSteps()
    private var codexRootTurnID: String?
    private var codexGoal: CodexGoalEvidence?
    /// A physical turn ended, but the request's verified goal remains open.
    private var codexHeldEnding: Date?
    public var codexGoalPause: String? { codexHeldEnding == nil ? nil : codexGoal?.status.pauseLabel }
    var awaitsCodexGoal: Bool { codexHeldEnding != nil }
    /// A goal can hold an ended turn for a continuation. Snapshots of the same
    /// goal do not extend that window.
    var codexGoalDeadline: Date? { codexHeldEnding?.addingTimeInterval(15 * 60) }
    func codexGoalExpired(at date: Date) -> Bool { codexGoalDeadline.map { date >= $0 } ?? false }
    /// A later estimate replaces an earlier one, including a lower one.
    mutating func reportProgress(_ percent: Int, at date: Date, turnID: String) {
        guard turnID == self.turnID, let value = SelfReportedProgress(percent: percent, reportedAt: date, turnID: turnID) else { return }
        if let existing = selfReportedProgress, existing.turnID == turnID, existing.reportedAt > date { return }
        selfReportedProgress = value
    }
    /// A turn that wakes the same request, or a prompt typed while it waits,
    /// continues from the request's last estimate instead of starting over.
    mutating func carryProgress(_ previous: SelfReportedProgress, at date: Date) {
        guard let turnID, previous.turnID != turnID, currentProgress == nil else { return }
        selfReportedProgress = SelfReportedProgress(percent: previous.percent, reportedAt: date, turnID: turnID)
    }
    /// Background work a turn stopped to wait for; the request is not done.
    public struct BackgroundWait: Equatable, Sendable {
        public let turnID: String
        public let since: Date
        /// Task kinds as Claude names them, e.g. `shell` or `subagent`.
        public let kinds: [String]
        public let wakeups: Int
    }
    private var backgroundWait: BackgroundWait?
    /// Orders waiting snapshots, including clears, without hiding transcript evidence.
    private var backgroundWaitObservedAt: Date?
    /// The wait of the current turn only; a new turn clears it.
    public var currentBackgroundWait: BackgroundWait? {
        if let turnID, let since = codexHeldEnding, codexGoal?.status == .active {
            return BackgroundWait(turnID: turnID, since: since, kinds: ["codex-goal"], wakeups: 1)
        }
        if provider == .codex, let turnID, let since = codexSteps.waitingSince,
           [.running, .waitingForInput].contains(phase) {
            return BackgroundWait(turnID: turnID, since: since, kinds: ["codex-wait"], wakeups: 0)
        }
        guard [.running, .waitingForInput].contains(phase) else { return nil }
        return backgroundWait?.turnID == turnID ? backgroundWait : nil
    }
    mutating func resumeBackgroundWork(at date: Date) {
        if let wait = currentBackgroundWait, date > wait.since {
            backgroundWait = nil
            backgroundWaitObservedAt = max(backgroundWaitObservedAt ?? date, date)
        }
    }
    mutating func waitForBackground(kinds: [String], wakeups: Int, at date: Date) {
        guard let turnID, [.running, .waitingForInput].contains(phase) else { return }
        guard date >= (lastObserved ?? .distantPast) else { return }
        guard date >= (backgroundWaitObservedAt ?? .distantPast) else { return }
        backgroundWaitObservedAt = date
        if kinds.isEmpty && wakeups == 0 { backgroundWait = nil; return }
        backgroundWait = BackgroundWait(turnID: turnID, since: date, kinds: Array(kinds.prefix(16)), wakeups: min(max(wakeups, 0), 16))
    }
    /// When the oldest tool still running in this turn started.
    public private(set) var toolWaitStartedAt: Date?
    mutating func observeToolStart(_ date: Date?) {
        if phase == .running, stage == .tool { toolWaitStartedAt = date }
    }
    mutating func applySubagentEvidence(_ evidence: SubagentEvidence) {
        guard !hasLiveEvidence, !isInternalReview, threadID != evidence.parentThreadID,
              parentThreadID == nil || parentThreadID == evidence.parentThreadID else { return }
        updateParent(evidence.parentThreadID)
        if evidence.state == "completed", turnStartedAt.map({ $0 > evidence.observedAt }) != true {
            if ![.completed, .interrupted].contains(phase) { phaseChangedAt = evidence.observedAt }
            phase = .completed; projectedRate = true
        } else if evidence.state == "running" {
            // A parent's cached running hint cannot undo a newer (or equal)
            // ending read from the child's own log. New activations still can.
            if [.completed, .interrupted].contains(phase), let ended = phaseChangedAt,
               evidence.observedAt <= ended { return }
            projectedRate = lastMeasuredRate.map { $0.reportedAt < evidence.observedAt } ?? true
            if ![.running, .waitingForInput].contains(phase) {
                phase = .running; stage = .starting; phaseChangedAt = evidence.observedAt
                lastObserved = evidence.observedAt
            }
        }
    }
    private var lastMeasuredRate: OutputEstimate?
    private var lastMeasuredTurnID: String?
    private var lastMeasuredExact = false
    private var lastMeasuredPerformance: ResponsePerformance?
    private var latencyTurnID: String?
    private var latencyStart: Date?
    private var retainedLatency: TimeInterval?
    public private(set) var firstTokenReportedAt: Date?
    private var logTurnStart: Date?
    private var ignoringInheritedHistory = false
    // token_count and legacy tool results can omit identity. A child rollout can
    // contain copied ancestor turns, including when the reader attaches mid-file.
    private var ownsRolloutSegment = false
    var ownsHistorySegment: Bool {
        !ignoringInheritedHistory && !isIgnoredCodexSession &&
            (!isInternalReview || historyAccountingOnly) && (parentThreadID == nil || ownsRolloutSegment)
    }
    // An auto-review seen in the ordinary read may consume quota. It never
    // creates a task, watch or alert of its own.
    var historyAccountingOnly: Bool { isInternalReview && modelName?.lowercased().hasPrefix("codex-auto-review") == true }
    var historyContinues: Bool { continuedRequestStart != nil }
    mutating func updateParent(_ value: String?) {
        guard let value, let id = provider.validatedSessionID(value), id != threadID else { return }
        parentThreadID = id
    }
    static func parentID(in metadata: [String: Any], provider: AgentProvider = .codex) -> String? {
        let source = metadata["source"] as? [String: Any]
        let sub = (source?["subAgent"] ?? source?["subagent"]) as? [String: Any]
        let spawn = (sub?["thread_spawn"] ?? sub?["threadSpawn"]) as? [String: Any]
        let raw = (metadata["parentThreadId"] ?? metadata["parent_thread_id"] ?? spawn?["parent_thread_id"] ?? spawn?["parentThreadId"]) as? String
        return raw.flatMap { provider.validatedSessionID($0) }
    }
    private mutating func rememberRate() {
        guard !isIgnoredCodexSession else { return }
        if retainedLatency == nil, let latency = performanceMeter.firstTokenLatency, let turnID {
            latencyTurnID = turnID; retainedLatency = latency
            if firstTokenReportedAt == nil { firstTokenReportedAt = (latencyStart ?? logTurnStart ?? turnStartedAt)?.addingTimeInterval(latency) ?? lastObserved }
        }
        if let sample = responsePerformance {
            let rate = OutputEstimate(value: sample.tokensPerSecond, reportedAt: sample.completedAt, isFresh: true)
            let exact = sample.source != .observedRequest
            if shouldRemember(rate, turn: sample.turnID, performance: sample, exact: exact) {
                lastMeasuredRate = rate; lastMeasuredPerformance = sample
                lastMeasuredTurnID = sample.turnID; lastMeasuredExact = exact
            }
        } else if let at = lastObserved,
                  let sample = (phaseAwareRate ? generationRate.estimate(at: at) : outputRate.estimate(at: at)),
                  sample.value > 0, sample.value.isFinite,
                  shouldRemember(sample, turn: turnID, performance: nil, exact: false) {
            lastMeasuredRate = sample; lastMeasuredPerformance = nil; lastMeasuredTurnID = turnID; lastMeasuredExact = false
        }
    }
    private func shouldRemember(_ sample: OutputEstimate, turn: String?, performance: ResponsePerformance?, exact: Bool) -> Bool {
        guard let previous = lastMeasuredRate else { return true }
        if turn == lastMeasuredTurnID, let performance, let retained = lastMeasuredPerformance,
           performance.source == .observedRequest || retained.source == .observedRequest {
            return performance.supersedes(retained)
        }
        if turn == lastMeasuredTurnID, abs(sample.reportedAt.timeIntervalSince(previous.reportedAt)) < 2 {
            let incoming = performance?.source == .requestUsage, retained = lastMeasuredPerformance?.source == .requestUsage
            if incoming != retained { return incoming }
        }
        return sample.reportedAt > previous.reportedAt || (sample.reportedAt == previous.reportedAt && exact && !lastMeasuredExact)
    }
    /// A turn holding for background work writes nothing until the work wakes
    /// it: its own speed is 0, whatever its last reply measured.
    private func backgroundWaitRate(at now: Date) -> OutputEstimate? {
        guard let wait = currentBackgroundWait else { return nil }
        return OutputEstimate(value: 0, reportedAt: min(wait.since, now), isFresh: true)
    }
    /// Display continuity is independent of the new turn's accounting baseline.
    public func displayedOutputEstimate(at now: Date) -> OutputEstimate? {
        if let idle = backgroundWaitRate(at: now) { return idle }
        // A cloud run reports no usage, only the reply it is writing, and an earlier turn's speed would read as live.
        let measured = claudeCloud != nil && phase == .running ? cloudReplyRate : lastMeasuredRate
        guard let sample = measured, now >= sample.reportedAt else { return nil }
        let fresh = now < sample.expiresAt
        return OutputEstimate(value: sample.value, reportedAt: sample.reportedAt, isFresh: fresh)
    }
    /// A subagent's speed counts toward its task while fresh or while it is
    /// writing. Callers exclude children that have finished.
    func contributesLiveRate(_ estimate: OutputEstimate) -> Bool {
        estimate.isFresh || (phase == .running && [.thinking, .responding].contains(stage))
    }
    public func displayedRateIsEstimated(at now: Date) -> Bool {
        if currentBackgroundWait != nil { return false }
        return (claudeCloud != nil && phase == .running) ||
        !lastMeasuredExact || projectedRate || lastMeasuredTurnID != turnID || stage == .tool ||
            performanceMeter.hasPendingOutput || displayedOutputEstimate(at: now)?.isFresh != true
    }
    public mutating func mergeDisplayMetadata(from other: SessionActivity) {
        guard canonicalID == other.canonicalID else { return }
        // A socket observation can omit the review role supplied by the
        // same thread's rollout header.
        if other.isCodexReviewRun { reviewSubthread = true }
        if parentThreadID == nil { parentThreadID = other.parentThreadID }
        if subagentDisplay == nil { subagentDisplay = other.subagentDisplay }
        if continuedRequestStart == nil, turnID == other.turnID { continuedRequestStart = other.continuedRequestStart }
        if navigationDirectory == nil { navigationDirectory = other.navigationDirectory }
        if desktopSessionID == nil { desktopSessionID = other.desktopSessionID }
        if rolloutURL == nil { rolloutURL = other.rolloutURL }
        if let launch = other.hostLaunchAt { noteHostLaunch(at: launch) }
        if claudeCloud == nil { claudeCloud = other.claudeCloud }
        // Model metadata belongs to a turn. An older card or another source's
        // previous turn must not supply a model for the current one.
        let sameTurn = turnID != nil && turnID == other.turnID
        let bothUnattached = turnID == nil && other.turnID == nil && phase == .unknown && other.phase == .unknown
        if sameTurn, turnCharge == nil, other.turnCharge != nil {
            reportedCharge = other.reportedCharge
        }
        if sameTurn || bothUnattached { context.merge(other.context) }
        if sameTurn, provider == .codex {
            mergeCodexRequestEvidence(from: other)
            if codexRootTurnID == nil || codexRootTurnID == turnID { codexRootTurnID = other.codexRootTurnID ?? codexRootTurnID }
        }
        if sameTurn || bothUnattached {
            if modelName == nil { modelName = other.modelName }
            if speedMode == .unspecified { speedMode = other.speedMode }
            let ownEffortAt = reasoningEffortReportedAt ?? .distantPast
            let otherEffortAt = other.reasoningEffortReportedAt ?? .distantPast
            if modelName != nil, modelName == other.modelName, other.reasoningEffortReported,
               !reasoningEffortReported || otherEffortAt > ownEffortAt ||
                (otherEffortAt == ownEffortAt && other.reasoningEffort == nil && reasoningEffort != nil) {
                reasoningEffort = other.reasoningEffort
                reasoningEffortReported = true
                reasoningEffortReportedAt = other.reasoningEffortReportedAt
            }
        }
        if let origin = other.codexOrigin,
           codexOrigin == nil || (other.codexOriginAt ?? .distantPast) > (codexOriginAt ?? .distantPast) {
            setCodexOrigin(origin, at: other.codexOriginAt)
        }
        if let key = other.latencyTurnID, key == turnID || (turnID == nil && !liveStatusOnly) {
            if retainedLatency == nil { retainedLatency = other.retainedLatency; latencyTurnID = key }
            if latencyStart == nil { latencyStart = other.latencyStart; latencyTurnID = key }
            if firstTokenReportedAt == nil { firstTokenReportedAt = other.firstTokenReportedAt }
        }
        if turnID == other.turnID, subagentStatesObservedAt == nil {
            subagentStates = other.subagentStates
            subagentStatesObservedAt = other.subagentStatesObservedAt
        }
        if let sample = other.lastMeasuredRate,
           shouldRemember(sample, turn: other.lastMeasuredTurnID, performance: other.lastMeasuredPerformance, exact: other.lastMeasuredExact) {
            lastMeasuredRate = sample; lastMeasuredTurnID = other.lastMeasuredTurnID; lastMeasuredExact = other.lastMeasuredExact
            lastMeasuredPerformance = other.lastMeasuredPerformance
        }
    }
    private var toolCalls: Set<String> = []
    private var outputRate = OutputRate()
    private var generationRate = GenerationRate()
    private var performanceMeter = ResponsePerformanceMeter()
    public var responsePerformance: ResponsePerformance? { performanceMeter.latest }
    package var settledResponses: [ResponsePerformance] { performanceMeter.settledResponses }
    /// A released turn can receive numeric accounting without new activity.
    mutating func enrichCompletedUsage(_ event: [String: Any]) {
        guard [.completed, .interrupted].contains(phase), event["threadId"] as? String == threadID,
              event["turnId"] as? String == turnID, event["cachedUsage"] as? Bool != true,
              let seconds = event["at"] as? Double, seconds.isFinite,
              let total = event["outputTokens"] as? Int else { return }
        performanceMeter.observeRuntime(total: total, last: event["lastOutputTokens"] as? Int,
            reasoning: event["lastReasoningTokens"] as? Int, at: Date(timeIntervalSince1970: seconds), allowAfterFinish: true)
        rememberRate()
    }
    public var firstTokenLatency: TimeInterval? {
        if latencyTurnID == turnID || turnID == nil, let retainedLatency { return retainedLatency }
        return performanceMeter.firstTokenLatency
    }
    private mutating func observeFirstText(at date: Date) {
        guard retainedLatency == nil, latencyTurnID == turnID, let start = latencyStart,
              date >= start, date.timeIntervalSince(start) <= 3600 else { return }
        retainedLatency = date.timeIntervalSince(start)
        firstTokenReportedAt = date
    }
    static func loggedFirstOutput(_ payload: [String: Any]) -> Double? {
        if let value = payload["first_output_at_ms"] as? Double { return value }
        guard let item = payload["item"] as? [String: Any], let kind = item["type"] as? String,
              ["AgentMessage", "Reasoning", "agentMessage", "reasoning"].contains(kind) else { return nil }
        let hasText = ["text", "summary_text", "summary", "content"].contains { key in
            if let value = item[key] as? String { return !value.isEmpty }
            if let values = item[key] as? [Any] {
                return values.prefix(64).contains {
                    if let text = $0 as? String { return !text.isEmpty }
                    return (($0 as? [String: Any])?["text"] as? String)?.isEmpty == false
                }
            }
            return false
        }
        guard hasText else { return nil }
        return payload[kind.lowercased() == "reasoning" ? "completed_at_ms" : "started_at_ms"] as? Double
    }
    mutating func mergePerformance(from other: SessionActivity) {
        guard canonicalID == other.canonicalID, turnID == other.turnID else { return }
        performanceMeter.merge(from: other.performanceMeter)
        performanceMeter.apply(sample: nil, latency: other.firstTokenLatency)
        if firstTokenReportedAt == nil { firstTokenReportedAt = other.firstTokenReportedAt }
        rememberRate()
    }
    mutating func applyPerformance(_ update: SessionPerformanceUpdate) {
        guard canonicalID == update.id, turnID == update.turnID else { return }
        performanceMeter.apply(sample: update.response, latency: update.firstTokenLatency, responses: update.settledResponses)
        if firstTokenReportedAt == nil { firstTokenReportedAt = update.firstTokenReportedAt }
        rememberRate()
    }
    private var phaseAwareRate: Bool
    private var liveItems: Set<String> = []
    public private(set) var hasLiveEvidence = false
    public private(set) var liveTurnStarted = false
    private var liveStatusOnly = false
    private var retiredTurns: [String] = []
    private var lastIdentifiedTurn: String?
    var canonicalID: String {
        guard let threadID else { return id }
        return provider.activityID(sessionID: threadID, sourceHostID: sourceHostID)
    }
    public func canonicalized() -> SessionActivity {
        guard let threadID else { return self }
        var value = self
        value.id = provider.activityID(sessionID: threadID, sourceHostID: sourceHostID)
        return value
    }

    public init(id: String, project: String = L10n.text("activity.local_task"), sourceHost: String? = nil, sourceHostID: String? = nil, phaseAwareRate: Bool = false,
                provider: AgentProvider = .codex, sessionID: String? = nil) {
        self.id = id
        self.provider = provider
        self.phaseAwareRate = phaseAwareRate
        self.sourceHost = sourceHost
        self.sourceHostID = sourceHostID
        self.project = project
        // Canonical host IDs may contain dots (SSH aliases/IP addresses). Do
        // not strip a supposed file extension before checking their UUID tail.
        if let sessionID { threadID = provider.validatedSessionID(sessionID) }
        else { threadID = provider.sessionID(in: id) }
    }

    /// A session store can establish activity without identifying a turn.
    package static func observedSession(provider: AgentProvider, session: String, stage: ActivityStage, at date: Date,
                                        sourceHostID: String? = nil, sourceHost: String? = nil) -> Self {
        var activity = Self(id: provider.activityID(sessionID: session, sourceHostID: sourceHostID), project: provider.displayName,
            sourceHost: sourceHost, sourceHostID: sourceHostID, provider: provider, sessionID: session)
        activity.observedSessionLabel = provider.displayName
        activity.phase = .running
        activity.stage = stage
        activity.lastObserved = date
        activity.phaseChangedAt = date
        return activity
    }

    enum ObservedTurnState {
        case working(ActivityStage)
        case waiting(PendingAttentionRequest.Kind)
        case finished
        case interrupted(failed: Bool)
    }

    /// A source may attach a proven turn to a session without synthesizing
    /// provider-specific events or claiming live output measurements.
    mutating func applyObservedTurn(_ state: ObservedTurnState, id: String, started: Date, at date: Date,
                                    live: Bool, model: String? = nil, effort: String? = nil) {
        beginTurn(id, at: started, observed: false)
        if let model {
            updateModel(in: ["model": model, "effort": (effort as Any?) ?? NSNull()], effort: "effort", at: date)
        }
        lastObserved = date
        phaseChangedAt = date
        hasLiveEvidence = live
        liveTurnStarted = live
        switch state {
        case .working(let value): stage = value
        case .waiting(let kind):
            phase = .waitingForInput
            waitingForApproval = kind == .approval
            stage = .tool
        case .finished: phase = .completed
        case .interrupted(let failed):
            phase = .interrupted
            turnFailed = failed
        }
        if !live { suppressHistoricalCompletionNotifications() }
    }

    /// A session with its own title reads like other services' tasks, and Hide
    /// Project Names hides it the same way; without one, the module's name stands in.
    mutating func applyObservedTitle(_ value: String?, project: String?) {
        updateTitle(value)
        if let project, !project.isEmpty { self.project = String(project.prefix(240)) }
        if title != nil { observedSessionLabel = nil }
    }

    mutating func updateTitle(_ value: String?) {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        title = trimmed?.isEmpty == false ? String(trimmed!.prefix(240)) : nil
        titleWasExplicitlyCleared = false
    }

    mutating func updateName(_ value: String?) {
        updateTitle(value)
        titleWasExplicitlyCleared = title == nil
    }

    /// The latest launch wins: a session resumed in a terminal shows again.
    public mutating func setClaudeLaunch(embedded: Bool) {
        if provider == .claude { launchedByEmbeddingApp = embedded }
    }
    mutating func noteHostLaunch(at date: Date) {
        guard sourceHostID == nil, date > (hostLaunchAt ?? .distantPast) else { return }
        hostLaunchAt = date
    }
    public mutating func setCodexOrigin(_ origin: CodexSessionOrigin, at: Date? = nil) {
        guard provider == .codex, codexOriginAt == nil || at == nil || at! >= codexOriginAt! else { return }
        codexOrigin = origin; codexOriginAt = at; launchedByEmbeddingApp = origin.embedded
    }
    mutating func inheritCodexOrigin(_ origin: CodexSessionOrigin) {
        codexOrigin = origin; launchedByEmbeddingApp = origin.embedded
    }
    public mutating func setCodexRollout(_ url: URL) {
        if provider == .codex, sourceHostID == nil, url.isFileURL { rolloutURL = url }
    }
    /// A transcript UUID alone cannot establish a Desktop conversation route.
    /// Directories are local navigation metadata and never enter SSH frames.
    public mutating func setClaudeNavigation(directory: URL? = nil, desktopSessionID: String? = nil) {
        guard provider == .claude else { return }
        if let directory, sourceHostID == nil, directory.isFileURL,
           directory.path.hasPrefix("/"), directory.absoluteString.utf8.count <= 4096,
           directory.host == nil || directory.host == "" || directory.host == "localhost",
           directory.query == nil, directory.fragment == nil,
           !directory.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            navigationDirectory = directory.standardizedFileURL
        }
        if let desktopSessionID, sourceHostID == nil, desktopSessionID.utf8.count <= 256 {
            let suffix = String(desktopSessionID.dropFirst(6))
            if desktopSessionID.hasPrefix("local_"), suffix.utf8.count == 36, UUID(uuidString: suffix) != nil {
                self.desktopSessionID = desktopSessionID
            }
        }
    }

    var unconfirmedDisplayDeadline: Date? { lastObserved?.addingTimeInterval(15 * 60) }
    public func observedPhase(at now: Date = Date()) -> ActivityPhase {
        if [.completed, .interrupted].contains(phase) { return phase }
        guard lastObserved != nil else { return .unknown }
        // A long tool call or sparse counter reports do not end an observed turn.
        return phase
    }
    public func tokensPerSecond(at now: Date) -> Double? {
        guard observedPhase(at: now) == .running else { return nil }
        return outputEstimate(at: now).flatMap { $0.isFresh ? $0.value : nil }
    }
    public func outputEstimate(at now: Date) -> OutputEstimate? {
        guard phase == .running else { return nil }
        if let idle = backgroundWaitRate(at: now) { return idle }
        if claudeCloud != nil { return displayedOutputEstimate(at: now) }
        let legacy = phaseAwareRate ? generationRate.estimate(at: now) : outputRate.estimate(at: now)
        if legacy?.value == 0 { return legacy }
        if let sample = responsePerformance, now >= sample.completedAt {
            return OutputEstimate(value: sample.tokensPerSecond, reportedAt: sample.completedAt,
                isFresh: now.timeIntervalSince(sample.completedAt) < OutputEstimate.freshnessInterval)
        }
        return legacy
    }
    public var rateExpiresAt: Date? {
        if claudeCloud != nil, phase == .running { return cloudReplyRate?.expiresAt }
        if let sample = lastMeasuredRate { return sample.expiresAt }
        guard phase == .running else { return nil }
        if let sample = responsePerformance { return sample.completedAt.addingTimeInterval(OutputEstimate.freshnessInterval) }
        return phaseAwareRate ? generationRate.expiresAt : outputRate.expiresAt
    }
    public func detail(at now: Date) -> String {
        if compactingSince(at: now) != nil { return L10n.text("activity.compacting_context") }
        if turnFailed, phase == .interrupted { return L10n.text("activity.failed") }
        if observedPhase(at: now) == .unknown, phase == .waitingForInput { return L10n.text("activity.last_waiting") }
        if observedPhase(at: now) == .unknown, phase == .running, stage == .tool { return L10n.text("activity.last_tool") }
        // The turn stopped for its background work; its last stage is over.
        if let pause = codexGoalPause { return pause }
        if observedPhase(at: now) == .running, currentBackgroundWait != nil { return L10n.text("activity.background_wait") }
        return observedPhase(at: now) == .running ? stage.label : observedPhase(at: now).label
    }

    public mutating func consume(_ line: Data) {
        guard provider == .codex,
              let value = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        consume(value)
    }
    var acceptsLogAttention: Bool { provider == .codex && !ignoringInheritedHistory && !isInternalReview && !isIgnoredCodexSession }
    mutating func mergeCodexRequestEvidence(from other: SessionActivity) {
        guard provider == .codex, other.provider == .codex, sourceHostID == other.sourceHostID,
              threadID == other.threadID, let turnID, turnID == other.turnID else { return }
        if let estimate = other.currentProgress {
            reportProgress(estimate.percent, at: estimate.reportedAt, turnID: turnID)
        }
        if let goal = other.codexGoal, codexGoal.map({
            goal.createdAt > $0.createdAt || goal.createdAt == $0.createdAt &&
                (goal.updatedAt > $0.updatedAt || goal.updatedAt == $0.updatedAt && goal.observedAt > $0.observedAt)
        }) ?? true {
            codexGoal = goal
            if let held = codexHeldEnding, goal.status == .complete {
                settleCodexGoal(at: max(held, goal.observedAt))
            } else if goal.status != .complete, let end = phaseChangedAt,
                      phase == .completed || turnFailed || phase == .interrupted && goal.status.pauseLabel != nil {
                // The live terminal can reach us before its rollout record.
                // A goal already bound by the log still owns this attempt.
                holdCodexGoalEnding(at: end)
            }
        }
    }

    private mutating func observeCodexGoal(status raw: Any?, created: Any?, updated: Any?, turn: String?, at date: Date) {
        guard provider == .codex, acceptsLogAttention, parentThreadID == nil, let turnID, phase != .unknown,
              let raw = raw as? String, let status = CodexGoalEvidence.Status(rawValue: raw),
              let created = created as? Double, let updated = updated as? Double,
              created.isFinite, updated.isFinite, created >= 0, updated >= created,
              date >= (turnStartedAt ?? .distantPast),
              turn == turnID || turn == nil && codexGoal?.createdAt == created else { return }
        if let previous = codexGoal {
            guard date >= previous.observedAt, created >= previous.createdAt,
                  created != previous.createdAt || updated >= previous.updatedAt else { return }
        }
        // An unbound historical goal does not turn an already ended attempt
        // back into a running request.
        guard ![.completed, .interrupted].contains(phase) else { return }
        codexGoal = .init(status: status, createdAt: created, updatedAt: updated, observedAt: date)
        if let end = codexHeldEnding, status == .complete { settleCodexGoal(at: max(end, date)) }
    }

    private mutating func holdCodexGoalEnding(at date: Date) {
        guard let goal = codexGoal, goal.status != .complete else { return }
        codexHeldEnding = date
        phase = .running; turnFailed = false; stage = .working
    }

    private mutating func settleCodexGoal(at date: Date) {
        codexHeldEnding = nil
        phase = .completed; turnFailed = false; waitingForApproval = false
        phaseChangedAt = date; lastObserved = max(date, lastObserved ?? date)
    }

    private mutating func clearCodexGoal(at date: Date) {
        guard let goal = codexGoal, date >= goal.observedAt else { return }
        codexGoal = nil
        if codexHeldEnding != nil { markUnconfirmed() }
    }

    private mutating func acceptCodexProgress(_ raw: Any?, turn: String, at date: Date) {
        guard acceptsLogAttention, turnID == turn, phase != .unknown,
              date >= (turnStartedAt ?? .distantPast),
              codexHeldEnding.map({ date <= $0 }) ?? true,
              ![.completed, .interrupted].contains(phase) || date <= (phaseChangedAt ?? date),
              let percent = CodexProgressEvidence.integer(raw) else { return }
        reportProgress(percent, at: date, turnID: turn)
    }

    /// Report ordering is independent of lifecycle, including a result read
    /// after newer work from a different collector.
    private mutating func consumeCodexReport(_ outer: String?, _ payload: [String: Any], timestamp: Any?) -> Bool {
        let kind = payload["type"] as? String
        let call = outer == "response_item" && kind == "function_call" && CodexProgressEvidence.matches(
            name: payload["name"] as? String, namespace: payload["namespace"] as? String)
        let id = CodexProgressEvidence.identifier(payload["call_id"])
        let output = outer == "response_item" && kind == "function_call_output" &&
            (id.flatMap { codexSteps.reports[$0] } != nil || CodexProgressEvidence.isAcknowledgment(payload["output"]))
        let item = outer == "event_msg" && kind == "item_completed" ? payload["item"] as? [String: Any] : nil
        let reportItem = item.map(CodexProgressEvidence.isReportItem) == true
        guard call || output || reportItem || ["pacer_progress", "pacer_progress_call", "pacer_progress_result"].contains(kind ?? "") else { return false }
        guard acceptsLogAttention, let turnID, phase != .unknown,
              let text = timestamp as? String, let stamp = Self.parseDate(text), stamp >= (turnStartedAt ?? .distantPast) else { return true }
        let explicitTurn = payload["turn_id"] ?? (payload["internal_chat_message_metadata_passthrough"] as? [String: Any])?["turn_id"]
        if let explicitTurn, CodexProgressEvidence.identifier(explicitTurn) != turnID { return true }
        if let thread = payload["thread_id"] as? String, thread.lowercased() != threadID { return true }
        if parentThreadID != nil, !isCodexReviewRun, !reportItem, kind != "pacer_progress", !ownsRolloutSegment { return true }
        if reportItem || kind == "pacer_progress" {
            guard payload["turn_id"] as? String == turnID, (payload["thread_id"] as? String)?.lowercased() == threadID else { return true }
            let percent = item.flatMap(CodexProgressEvidence.itemPercent) ?? (kind == "pacer_progress" ? CodexProgressEvidence.integer(payload["percent"]) : nil)
            acceptCodexProgress(percent, turn: turnID, at: stamp)
        } else if let id, call || kind == "pacer_progress_call" {
            guard [.running, .waitingForInput].contains(phase), codexSteps.reports.count < 64,
                  let percent = call ? CodexProgressEvidence.percent(payload["arguments"]) : CodexProgressEvidence.integer(payload["percent"]) else { return true }
            if codexSteps.reports[id] == nil { codexSteps.reports[id] = .init(percent: percent, at: stamp) }
        } else if let id, let report = codexSteps.reports.removeValue(forKey: id), stamp >= report.at,
                  (kind == "pacer_progress_result" && payload["accepted"] as? Bool == true) || CodexProgressEvidence.isAcknowledgment(payload["output"]) {
            acceptCodexProgress(report.percent, turn: turnID, at: stamp)
        }
        return true
    }
    mutating func consume(_ value: [String: Any]) {
        guard provider == .codex, let payload = value["payload"] as? [String: Any] else { return }
        defer { rememberRate() }
        if value["type"] as? String == "session_meta" {
            let stamp = (value["timestamp"] as? String).flatMap(Self.parseDate)
            if let raw = payload["id"] as? String, let uuid = UUID(uuidString: raw) {
                let identity = uuid.uuidString.lowercased()
                if let threadID, identity != threadID {
                    // Forked logs embed ancestor headers/history before their
                    // own first turn. They cannot rename or meter this cursor.
                    ignoringInheritedHistory = true
                    ownsRolloutSegment = false
                    codexSteps.reports.removeAll()
                    return
                }
                threadID = identity
                ignoringInheritedHistory = false
                ownsRolloutSegment = true
                if let stamp { noteHostLaunch(at: stamp) }
            }
            if let title = payload["title"] as? String { updateTitle(title) }
            if let origin = CodexSessionOrigin.sanitized(payload) {
                setCodexOrigin(origin, at: stamp)
            }
            updateParent(Self.parentID(in: payload))
            let source = payload["source"] as? [String: Any]
            let rawSubagent = source?["subagent"] ?? source?["subAgent"]
            let subagent = rawSubagent as? [String: Any]
            let role = (subagent?["other"] as? String)?.lowercased()
            if parentThreadID != nil,
               let spawn = (subagent?["thread_spawn"] ?? subagent?["threadSpawn"]) as? [String: Any] {
                subagentDisplay = SubagentDisplay(spawn: spawn, header: payload)
            }
            let threadSource = (payload["thread_source"] as? String)?.lowercased()
            reviewSubthread = reviewSubthread || rawSubagent as? String == "review" || subagent?["review"] != nil
            autoReviewThread = autoReviewThread || ["guardian", "auto_review", "autoreview"].contains(role ?? "") ||
                ["guardian_review", "auto_review", "autoreview"].contains(threadSource ?? "")
            if let cwd = payload["cwd"] as? String, !cwd.isEmpty { project = URL(fileURLWithPath: cwd, isDirectory: true).lastPathComponent }
            else if let leaf = HistoryMetadata.project(payload["project"] as? String) { project = leaf }
            return
        }
        guard !isIgnoredCodexSession else { return }
        if parentThreadID != nil, let source = payload["thread_id"] as? String, source.lowercased() != threadID { return }
        if ignoringInheritedHistory {
            // The first owned settings/item/accounting event proves that the
            // copied prefix has ended. Its body is otherwise ignored normally.
            guard (payload["thread_id"] as? String)?.lowercased() == threadID else { return }
            ignoringInheritedHistory = false
        }
        let outer = value["type"] as? String
        let kind = payload["type"] as? String
        if parentThreadID != nil, let thread = payload["thread_id"] as? String, thread.lowercased() == threadID,
           outer == "token_usage_record" || outer == "turn_context" || outer == "event_msg" {
            ownsRolloutSegment = true
        }
        if let speed = HistorySpeed.codexSettings(outer, payload, thread: threadID) { nextSpeedMode = speed }
        // A remote reader sends the start of a running turn with its speed and the next turn's.
        defer {
            if payload["_service_tier"] != nil || payload["_next_service_tier"] != nil, let turnID, payload["turn_id"] as? String == turnID {
                speedMode = HistorySpeed(codexTier: payload["_service_tier"])
                nextSpeedMode = HistorySpeed(codexTier: payload["_next_service_tier"])
            }
        }
        if !isInternalReview, parentThreadID == nil || (turnID != nil && ownsRolloutSegment),
           let timestamp = value["timestamp"] as? String,
           (payload["turn_id"] as? String).map({ $0 == turnID }) ?? true,
           (payload["thread_id"] as? String).map({ $0.lowercased() == threadID }) ?? true {
            if outer == "event_msg", kind == "token_count", let info = payload["info"] as? [String: Any],
               let last = info["last_token_usage"] as? [String: Any], let at = Self.parseDate(timestamp) {
                context.measure(TaskContextLevel(used: TaskContextLevel.count(last["total_tokens"]),
                    capacity: TaskContextLevel.count(info["model_context_window"]), at: at, codex: true))
            } else if outer == "compacted" {
                if let at = Self.parseDate(timestamp) { context.boundary = max(at, context.boundary ?? .distantPast) }
                return
            } else if outer == "event_msg", kind == "item_completed", payload["thread_id"] as? String == threadID,
                      (payload["item"] as? [String: Any])?["type"] as? String == "ContextCompaction" {
                guard let at = Self.parseDate(timestamp) else { return }
                // Codex writes the new window's token_count before the completion record.
                let start = TaskContextLevel.count(payload["started_at_ms"]).map { Date(timeIntervalSince1970: Double($0) / 1000) }
                context.boundary = max(start ?? at, context.boundary ?? .distantPast)
                return
            }
        }
        if value["type"] as? String == "turn_context" {
            guard let timestamp = value["timestamp"] as? String, let date = Self.parseDate(timestamp),
                  date >= (lastObserved ?? .distantPast) else { return }
            // A current turn context is an explicit anchor when the start lies
            // outside the initial tail, or when the app attached mid-turn.
            if let contextTurn = payload["turn_id"] as? String, contextTurn != turnID {
                guard !retiredTurns.contains(contextTurn) else { return }
                beginCodexTurn(contextTurn, root: payload["root_turn_id"], at: date)
            }
            updateModel(in: payload, effort: "effort", at: date)
            if modelName?.lowercased().hasPrefix("codex-auto-review") == true { autoReviewThread = true }
            guard let turn = CodexProgressEvidence.identifier(payload["turn_id"]),
                  payload["thread_id"].map({ ($0 as? String)?.lowercased() == threadID }) ?? true else { return }
            let reviewer: CodexApprovalReviewer.Kind
            switch payload["approvals_reviewer"] as? String {
            case "auto_review", "guardian_subagent": reviewer = .auto
            default: reviewer = .user
            }
            codexApprovalReviewer = .init(turn: turn, kind: reviewer, at: date)
            return
        }
        if value["type"] as? String == "token_usage_record" {
            guard payload["thread_id"] as? String == threadID,
                  let turn = payload["turn_id"] as? String, turn == turnID,
                  let id = payload["response_id"] as? String, id.count <= 256,
                  let usage = payload["usage"] as? [String: Any], let output = usage["output_tokens"] as? Int,
                  let stamp = value["timestamp"] as? String, let date = Self.parseDate(stamp) else { return }
            performanceMeter.observeRequest(id: id, turn: turn, output: output,
                reasoning: usage["reasoning_output_tokens"] as? Int, at: date)
            return // Accounting cannot create activity, change state or extend retention.
        }
        if consumeCodexReport(value["type"] as? String, payload, timestamp: value["timestamp"]) { return }
        if value["type"] as? String == "event_msg", payload["type"] as? String == "thread_goal_updated" {
            if let goal = payload["goal"] as? [String: Any],
               (payload["threadId"] as? String)?.lowercased() == threadID,
               let timestamp = value["timestamp"] as? String, let date = Self.parseDate(timestamp) {
                observeCodexGoal(status: goal["status"], created: goal["createdAt"], updated: goal["updatedAt"],
                    turn: payload["turnId"] as? String, at: date)
            }
            return
        }
        if codexHeldEnding != nil, value["type"] as? String == "response_item" { return }
        if value["type"] as? String == "event_msg", payload["type"] as? String == "item_completed" {
            guard payload["thread_id"] as? String == threadID, payload["turn_id"] as? String == turnID,
                  retainedLatency == nil, let began = logTurnStart,
                  let ms = Self.loggedFirstOutput(payload), ms.isFinite,
                  let stamp = value["timestamp"] as? String, let reported = Self.parseDate(stamp) else { return }
            let first = Date(timeIntervalSince1970: ms / 1000)
            guard first >= began, first <= reported, first.timeIntervalSince(began) <= 3600 else { return }
            latencyTurnID = turnID; retainedLatency = first.timeIntervalSince(began)
            firstTokenReportedAt = first
            return // Numeric timing does not drive lifecycle or TPS accounting.
        }
        if value["type"] as? String == "event_msg", payload["type"] as? String == "task_complete",
           payload["turn_id"] as? String == turnID, retainedLatency == nil,
           let milliseconds = payload["time_to_first_token_ms"] as? Double,
           milliseconds.isFinite, milliseconds >= 0, milliseconds <= 3_600_000,
           (payload["duration_ms"] as? Double).map({ milliseconds <= $0 }) ?? true {
            latencyTurnID = turnID; retainedLatency = milliseconds / 1000
            firstTokenReportedAt = logTurnStart?.addingTimeInterval(milliseconds / 1000) ??
                (value["timestamp"] as? String).flatMap(Self.parseDate)
        }
        guard ["event_msg", "response_item"].contains(value["type"] as? String ?? ""),
              let timestamp = value["timestamp"] as? String,
              let date = Self.parseDate(timestamp),
              date >= (lastObserved ?? .distantPast) else { return }
        let eventTurn = payload["turn_id"] as? String
        if ["task_complete", "turn_aborted"].contains(kind ?? ""), value["type"] as? String == "event_msg" {
            // Without an observed start/context there is no current turn to end.
            guard let turnID, eventTurn == turnID else { return }
            if codexHeldEnding != nil { return }
            if [.completed, .interrupted].contains(phase) { return }
        }
        lastObserved = date
        if value["type"] as? String == "response_item" {
            consumeResponse(payload, kind: kind, at: date)
            return
        }
        switch kind {
        case "task_started":
            guard eventTurn.map({ !retiredTurns.contains($0) }) ?? true else { return }
            beginCodexTurn(eventTurn, root: payload["root_turn_id"] ?? (payload["turn_attribution"] as? [String: Any])?["root_turn_id"], at: date)
            if let context = payload["_model_context"] as? [String: Any] {
                updateModel(in: context, effort: "effort", at: date)
                if modelName?.lowercased().hasPrefix("codex-auto-review") == true { autoReviewThread = true }
            }
            logTurnStart = date
            if retainedLatency == nil, let ms = payload["first_output_latency_ms"] as? Double,
               ms.isFinite, ms >= 0, ms <= 3_600_000 {
                latencyTurnID = eventTurn; retainedLatency = ms / 1000
                firstTokenReportedAt = date.addingTimeInterval(ms / 1000)
            }
        case "task_complete", "turn_aborted":
            retireTurn(turnID)
            turnFailed = kind == "task_complete" && ((payload["error"] as? [String: Any])?["message"] is String || payload["hasTerminalError"] as? Bool == true)
            phase = kind == "turn_aborted" || turnFailed ? .interrupted : .completed
            waitingForApproval = false; codexSteps = CodexTurnSteps()
            toolCalls.removeAll()
            outputRate.finishTurn(); generationRate.finish(); liveItems.removeAll(); toolWaitStartedAt = nil; backgroundWait = nil; backgroundWaitObservedAt = nil
            performanceMeter.finish()
            phaseChangedAt = date
            if kind == "task_complete" || codexGoal?.status.pauseLabel != nil { holdCodexGoalEnding(at: date) }
        case "token_count":
            if let info = payload["info"] as? [String: Any],
               let total = info["total_token_usage"] as? [String: Any],
               let output = total["output_tokens"] as? Int {
                outputRate.observe(totalOutput: output, at: date)
                generationRate.observe(total: output, at: date)
                let last = info["last_token_usage"] as? [String: Any]
                performanceMeter.observeRuntime(total: output, last: last?["output_tokens"] as? Int,
                    reasoning: last?["reasoning_output_tokens"] as? Int, at: date)
            }
        default: break
        }
    }

    private mutating func beginCodexTurn(_ id: String?, root: Any?, at date: Date, observed: Bool = true) {
        guard provider == .codex else { beginTurn(id, at: date, observed: observed); return }
        let verifiedRoot = CodexProgressEvidence.identifier(root)
        let previous = currentProgress
        let goal = codexGoal
        let sameTurn = id != nil && id == turnID
        if !sameTurn { speedMode = nextSpeedMode }
        let continues = !sameTurn && id != nil && verifiedRoot != nil && verifiedRoot == codexRootTurnID && !codexGoalExpired(at: date) &&
            [.running, .waitingForInput].contains(phase)
        let root = verifiedRoot ?? (sameTurn ? codexRootTurnID : id)
        let requestStart = continuedRequestStart ?? turnStartedAt
        beginTurn(id, at: date, observed: observed)
        if continues { continuedRequestStart = requestStart }
        codexRootTurnID = root
        codexGoal = continues || sameTurn ? goal : nil
        codexHeldEnding = nil
        if continues, let previous, let id {
            // A wake does not make an old estimate fresh again.
            selfReportedProgress = SelfReportedProgress(percent: previous.percent, reportedAt: previous.reportedAt, turnID: id)
        }
    }

    private mutating func beginTurn(_ id: String?, at date: Date, observed: Bool = true) {
        rememberRate()
        backfilledPhaseAt = nil
        isHistoricalCompletion = false
        logTurnStart = nil
        if (id != nil && id != latencyTurnID) || (id == nil && [.completed, .interrupted].contains(phase)) {
            latencyTurnID = id; latencyStart = nil; retainedLatency = nil
            firstTokenReportedAt = nil
        }
        if turnID != id { continuedRequestStart = nil }
        // An unknown ID during reconnect does not prove the old turn ended.
        if let id { identifyTurn(id) }
        subagentStates = [:]; subagentStatesObservedAt = nil; projectedRate = false
        hasLiveEvidence = false; liveTurnStarted = false; liveStatusOnly = false
        endedBySubagentHook = false
        turnID = id
        turnStartedAt = date
        phase = .running
        turnFailed = false; waitingForApproval = false
        stage = .starting
        lastObserved = date
        codexSteps = CodexTurnSteps()
        toolCalls.removeAll()
        outputRate.startTurn(at: date)
        generationRate.start(); liveItems.removeAll(); toolWaitStartedAt = nil; backgroundWait = nil; backgroundWaitObservedAt = nil
        performanceMeter.start(turnID: id, at: date, observed: observed)
        phaseChangedAt = date
    }

    /// A blocked SubagentStop continues the same launch, including any parent
    /// result already bound to its turn. Only this provisional ending can reopen.
    mutating func reopenSubagentStop(at date: Date) {
        guard endedBySubagentHook, let turnID, let threadID else { return }
        retiredTurns.removeAll { $0 == turnID }
        applyRuntime(["method": "turn/attached", "threadId": threadID, "turnId": turnID, "at": date.timeIntervalSince1970])
    }

    /// The parent confirms the outcome of the run that already ended at its hook.
    mutating func confirmSubagentStop(failed: Bool, interrupted: Bool) {
        guard endedBySubagentHook else { return }
        endedBySubagentHook = false
        turnFailed = failed
        phase = failed || interrupted ? .interrupted : .completed
    }

    private mutating func retireTurn(_ id: String?) {
        guard let id, !retiredTurns.contains(id) else { return }
        retiredTurns.append(id)
        if retiredTurns.count > 64 { retiredTurns.removeFirst(retiredTurns.count - 64) }
    }

    private mutating func identifyTurn(_ id: String) {
        if let latencyTurnID, latencyTurnID != id { latencyStart = nil; retainedLatency = nil; firstTokenReportedAt = nil }
        latencyTurnID = id
        if id != lastIdentifiedTurn { retireTurn(lastIdentifiedTurn) }
        lastIdentifiedTurn = id; turnID = id
        performanceMeter.identify(id)
    }

    /// Retain provenance while rejecting lifecycle/rate assumptions across a gap.
    mutating func markDiscontinuity() {
        speedMode = .unspecified; nextSpeedMode = .unspecified
        ownsRolloutSegment = false
        logTurnStart = nil
        phase = .unknown
        turnFailed = false; waitingForApproval = false
        turnID = nil
        codexSteps = CodexTurnSteps(); codexRootTurnID = nil
        codexGoal = nil; codexHeldEnding = nil
        turnStartedAt = nil; continuedRequestStart = nil; endedBySubagentHook = false
        lastObserved = nil
        phaseChangedAt = nil
        toolCalls.removeAll()
        outputRate = OutputRate(); generationRate = GenerationRate(); liveItems.removeAll(); toolWaitStartedAt = nil; backgroundWait = nil; backgroundWaitObservedAt = nil; hasLiveEvidence = false
        performanceMeter = ResponsePerformanceMeter()
    }

    mutating func markUnconfirmed() {
        logTurnStart = nil
        phase = .unknown
        waitingForApproval = false
        codexSteps = CodexTurnSteps()
        codexGoal = nil; codexHeldEnding = nil
        outputRate.finishTurn(); generationRate.finish(); liveItems.removeAll(); toolWaitStartedAt = nil; backgroundWait = nil; backgroundWaitObservedAt = nil; hasLiveEvidence = false; liveTurnStarted = false; liveStatusOnly = false
    }

    struct CodexLogGap {
        let lastObserved: Date?
        let activeTurnID: String?
        let startedAt: Date?

        init(previous: SessionActivity?) {
            lastObserved = previous?.lastObserved
            if let previous, [.running, .waitingForInput].contains(previous.phase) {
                activeTurnID = previous.turnID
                startedAt = previous.turnStartedAt
            } else {
                activeTurnID = nil
                startedAt = nil
            }
        }
    }

    /// A Computer Use call can be many MiB beyond its turn context on attach.
    /// Bind only a fresh call on the open hook turn, without inferring a reviewer.
    mutating func recoverAppAccessTurn(_ value: [String: Any], hook: CodexHookState.Thread) {
        guard turnID == nil, phase == .running, acceptsLogAttention, parentThreadID == nil, !isCodexDelegation,
              let turn = hook.openTurn, !retiredTurns.contains(turn),
              value["type"] as? String == "response_item", let payload = value["payload"] as? [String: Any],
              CodexLogAttention.isComputerUse(payload), CodexProgressEvidence.identifier(payload["call_id"]) != nil,
              payload["turn_id"].map({ $0 as? String == turn }) ?? true,
              payload["thread_id"].map({ ($0 as? String)?.lowercased() == threadID }) ?? true,
              let stamp = value["timestamp"] as? String, let at = Self.parseDate(stamp),
              at == lastObserved, at >= hook.lastAt else { return }
        identifyTurn(turn)
    }

    /// An explicit ending can survive when the read window skips its turn anchor.
    mutating func recoverCodexEnding(_ value: [String: Any], after gap: CodexLogGap, now: Date) {
        guard acceptsLogAttention, turnID == nil, threadID != nil,
              [.unknown, .running, .waitingForInput].contains(phase),
              value["type"] as? String == "event_msg", let payload = value["payload"] as? [String: Any],
              let kind = payload["type"] as? String, ["task_complete", "turn_aborted"].contains(kind),
              let turn = CodexProgressEvidence.identifier(payload["turn_id"]), !retiredTurns.contains(turn),
              payload["thread_id"].map({ ($0 as? String)?.lowercased() == threadID }) ?? true,
              let stamp = value["timestamp"] as? String, let ended = Self.parseDate(stamp),
              ended >= (lastObserved ?? .distantPast), ended >= (hostLaunchAt ?? .distantPast),
              ended >= (gap.lastObserved ?? .distantPast),
              ended.timeIntervalSince(now) <= 1 else { return }
        let observedStart = gap.activeTurnID == turn
        turnStartedAt = observedStart ? gap.startedAt : nil
        if turnStartedAt == nil, let ms = payload["duration_ms"] as? Double, ms.isFinite, (0...604_800_000).contains(ms) {
            turnStartedAt = ended.addingTimeInterval(-ms / 1000)
        }
        identifyTurn(turn)
        consume(value)
        isHistoricalCompletion = !observedStart && [.completed, .interrupted].contains(phase)
    }

    mutating func markPartialRate() {
        ownsRolloutSegment = false
        if parentThreadID != nil { codexSteps.reports.removeAll() }
        guard phaseAwareRate else { return }
        logTurnStart = nil
        let date = lastObserved ?? Date()
        generationRate.start()
        performanceMeter.start(turnID: turnID, at: date, observed: false)
        generationRate.setWaiting(!toolCalls.isEmpty, at: date)
    }

    private mutating func observeWork(at date: Date) {
        if [.completed, .interrupted, .unknown].contains(phase) {
            // Fresh reasoning/calls prove activity, but do not identify a turn.
            beginCodexTurn(phase == .unknown ? turnID : nil, root: nil, at: date, observed: false)
        }
    }

    private mutating func consumeResponse(_ payload: [String: Any], kind: String?, at date: Date) {
        switch kind {
        case "function_call", "custom_tool_call":
            guard let callID = payload["call_id"] as? String else { return }
            observeWork(at: date)
            performanceMeter.modelOutput(at: date, textDelta: false)
            if toolCalls.count < 64 { toolCalls.insert(callID) }
            generationRate.setWaiting(true, at: date)
            performanceMeter.setWaiting(true, at: date)
            let name = payload["name"] as? String ?? ""
            let namespace = payload["namespace"] as? String
            let wait = name == "clock.sleep" || name == "sleep" && (namespace == nil || namespace == "clock")
            if toolCalls.contains(callID), CodexProgressEvidence.identifier(callID) != nil {
                codexSteps.start(callID, at: date, waiting: wait)
            }
            toolWaitStartedAt = codexSteps.tools.values.min()
            // The async input tool returns immediately and does not pause the task.
            if name == "request_user_input" || name.hasSuffix(".request_user_input") {
                if codexSteps.blockingCalls.count < 64 { codexSteps.blockingCalls.insert(callID) }
                phase = .waitingForInput
                waitingForApproval = false
                phaseChangedAt = date
            } else if phase == .running { stage = .tool }
        case "function_call_output", "custom_tool_call_output":
            guard let callID = payload["call_id"] as? String else { return }
            guard toolCalls.contains(callID) || codexSteps.blockingCalls.contains(callID) else { return }
            toolCalls.remove(callID)
            codexSteps.finish(callID); toolWaitStartedAt = codexSteps.tools.values.min()
            if toolCalls.isEmpty { generationRate.setWaiting(false, at: date); performanceMeter.inputBoundary(at: date) }
            if codexSteps.blockingCalls.remove(callID) != nil, !codexSteps.isBlocked {
                phase = .running
                waitingForApproval = false
                phaseChangedAt = date
            }
            if phase == .running { stage = toolCalls.isEmpty ? .thinking : .tool }
        case "reasoning":
            observeWork(at: date)
            performanceMeter.modelOutput(at: date, textDelta: false)
            if phase == .running && (toolCalls.isEmpty || phaseAwareRate) { stage = .thinking }
            if phaseAwareRate { generationRate.setWaiting(false, at: date) }
        case "message":
            if payload["role"] as? String == "assistant", payload["phase"] as? String == "commentary" {
                observeWork(at: date)
            }
            if phase == .running, payload["role"] as? String == "assistant" {
                performanceMeter.modelOutput(at: date, textDelta: false)
                stage = .responding
                if phaseAwareRate { generationRate.setWaiting(false, at: date) }
            }
        default: break
        }
    }

    /// Accept only the small, sanitized event envelope emitted by our probe.
    mutating func consumeLive(_ event: [String: Any]) {
        guard let method = event["method"] as? String,
              let remoteID = event["threadId"] as? String, remoteID == threadID,
              let seconds = event["at"] as? Double, seconds.isFinite else { return }
        let date = Date(timeIntervalSince1970: seconds)
        defer { rememberRate() }
        if method == "progress/reported" {
            if provider == .codex, let turn = CodexProgressEvidence.identifier(event["turnId"]) {
                // A snapshot without a report timestamp can seed a missing
                // estimate, but cannot replace one observed independently.
                if event["untimedReplay"] as? Bool != true || currentProgress == nil {
                    acceptCodexProgress(event["percent"], turn: turn, at: date)
                }
            }
            return
        }
        if method == "thread/goal/updated" {
            observeCodexGoal(status: event["goalStatus"], created: event["goalCreatedAt"], updated: event["goalUpdatedAt"],
                turn: event["turnId"] as? String, at: date)
            return
        }
        if method == "thread/goal/cleared" { clearCodexGoal(at: date); return }
        if method == "subagents/updated" {
            guard event["turnId"] as? String == turnID, let states = event["states"] as? [String: String], states.count <= 64,
                  let parent = threadID, subagentStatesObservedAt.map({ date >= $0 }) ?? true else { return }
            // A replayed snapshot cannot date its breadcrumbs. Anchor a newly
            // seen running state at this turn's start, so it cannot revive a
            // child that ended during the turn; the child's log reports new runs.
            let runningAt = event["replayed"] as? Bool == true ? min(turnStartedAt ?? date, date) : date
            var next: [String: SubagentEvidence] = [:]
            for (raw, state) in states {
                guard let id = provider.validatedSessionID(raw), id != parent,
                      ["running", "completed"].contains(state) else { continue }
                next[id] = subagentStates[id].flatMap { $0.state == state ? $0 : nil } ??
                    SubagentEvidence(parentThreadID: parent, state: state, observedAt: state == "running" ? runningAt : date)
            }
            subagentStates = next
            subagentStatesObservedAt = date
            return
        }
        if method == "thread/name/updated" {
            guard event["name"] is String || event["name"] is NSNull else { return }
            updateName(event["name"] as? String)
            return
        }
        if method == "metadata" {
            if let origin = CodexSessionOrigin.sanitized(event) { setCodexOrigin(origin, at: date) }
            if provider == .codex, sourceHostID == nil, let path = event["localRolloutPath"] as? String {
                setCodexRollout(URL(fileURLWithPath: path))
                if event["sessionLaunch"] as? Bool == true { noteHostLaunch(at: date) }
            }
            updateParent(Self.parentID(in: event, provider: provider))
            if let name = event["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updateTitle(name)
            }
            // App-server thread settings describe configuration for future
            // turns, not the model of the active one; they still mark a review.
            let configured = event["modelScope"] as? String == "threadConfiguration"
            if !configured { updateModel(in: event, effort: "reasoningEffort", at: date) }
            if let cwd = event["cwd"] as? String { project = URL(fileURLWithPath: cwd, isDirectory: true).lastPathComponent }
            else if let leaf = HistoryMetadata.project(event["project"] as? String) { project = leaf }
            let source = (event["source"] as? String ?? "").lowercased().replacingOccurrences(of: "_", with: "")
            if provider == .codex {
                let model = configured ? event["model"] as? String : modelName
                reviewSubthread = reviewSubthread || source == "subagentreview"
                autoReviewThread = autoReviewThread || ["guardianreview", "autoreview"].contains(source) ||
                    model?.lowercased().hasPrefix("codex-auto-review") == true
            }
            return
        }
        if method == "thread/observed" {
            // The remote runtime's metadata read confirms activity even during
            // a quiet tool/sleep, before this subscriber sees an item or turn ID.
            guard event["status"] as? String == "active" else { return }
            if codexHeldEnding != nil { return }
            if !hasLiveEvidence || [.completed, .interrupted, .unknown].contains(phase) {
                beginCodexTurn(nil, root: nil, at: date, observed: false); generationRate.start()
                liveStatusOnly = true
            }
            hasLiveEvidence = true; liveTurnStarted = true; lastObserved = date
            let flags = event["flags"] as? [String] ?? []
            if provider == .codex { codexSteps.blockingFlags = Set(flags.filter { ["waitingOnApproval", "waitingOnUserInput"].contains($0) }) }
            if flags.contains("waitingOnApproval") || flags.contains("waitingOnUserInput") {
                // A thread read on attach reports a wait that was already in progress.
                if provider == .codex, phase != .waitingForInput { backfilledPhaseAt = phaseChangedAt }
                phase = .waitingForInput; waitingForApproval = flags.contains("waitingOnApproval")
                generationRate.setWaiting(true, at: date)
            } else if phase == .waitingForInput, provider != .codex || !codexSteps.isBlocked {
                phase = .running; waitingForApproval = false
            }
            return
        }
        if method == "thread/status/changed" {
            let status = event["status"] as? String
            // Loading/error status cannot revoke an authoritative turn ending.
            guard ![.completed, .interrupted].contains(phase) else { return }
            if ["notLoaded", "systemError"].contains(status ?? "") {
                markUnconfirmed(); lastObserved = date; phaseChangedAt = date
            }
            if codexHeldEnding != nil { return }
            if provider == .codex, status == "active", let flags = event["flags"] as? [String] {
                codexSteps.blockingFlags = Set(flags.filter { ["waitingOnApproval", "waitingOnUserInput"].contains($0) })
            }
            // Idle status alone cannot prove that a particular turn completed.
            if status == "active", let flags = event["flags"] as? [String],
               flags.contains("waitingOnApproval") || flags.contains("waitingOnUserInput"),
               turnID != nil || (liveStatusOnly && hasLiveEvidence && liveTurnStarted) {
                phase = .waitingForInput; phaseChangedAt = date
                waitingForApproval = flags.contains("waitingOnApproval")
                generationRate.setWaiting(true, at: date)
            } else if status == "active", phase == .waitingForInput, provider != .codex || !codexSteps.isBlocked {
                phase = .running; phaseChangedAt = date
                waitingForApproval = false
                if liveItems.isEmpty { generationRate.setWaiting(false, at: date) }
            }
            return
        }
        guard ["turn/started", "turn/attached", "turn/completed", "item/started", "item/completed", "thread/tokenUsage/updated",
               "item/agentMessage/delta", "item/plan/delta", "item/reasoning/summaryTextDelta", "item/reasoning/textDelta"].contains(method),
              let eventTurn = event["turnId"] as? String, !eventTurn.isEmpty else { return }
        guard !retiredTurns.contains(eventTurn) else { return }
        if method == "turn/completed" {
            let confirmedAfterQuiet = provider == .claude && phase == .unknown && turnID == eventTurn && event["confirmedAfterQuiet"] as? Bool == true
            guard turnID == eventTurn || (turnID == nil && liveStatusOnly),
                  [.running, .waitingForInput].contains(phase) || confirmedAfterQuiet else { return }
            let status = event["status"] as? String
            isHistoricalCompletion = false
            identifyTurn(eventTurn); liveStatusOnly = false
            retireTurn(eventTurn)
            endedBySubagentHook = provider == .claude && parentThreadID != nil && event["subagentHook"] as? Bool == true
            // Older streams omit status. The owned terminal event still ends
            // the turn, with explicit failure and interruption kept distinct.
            phase = status == "failed" || status == "interrupted" ? .interrupted : .completed
            turnFailed = status == "failed"; waitingForApproval = false
            codexSteps = CodexTurnSteps()
            phaseChangedAt = date; lastObserved = date; hasLiveEvidence = true
            if event["replayed"] as? Bool == true { backfilledPhaseAt = date }
            generationRate.finish(); outputRate.finishTurn(); liveItems.removeAll(); toolWaitStartedAt = nil; backgroundWait = nil; backgroundWaitObservedAt = nil; toolCalls.removeAll()
            performanceMeter.finish()
            if status != "interrupted" || codexGoal?.status.pauseLabel != nil { holdCodexGoalEnding(at: date) }
            return
        }
        if !["turn/started", "turn/attached"].contains(method), turnID == eventTurn, [.completed, .interrupted].contains(phase) { return }
        if method == "thread/tokenUsage/updated" {
            // Delayed accounting from another turn cannot start or switch the
            // current task. A metadata-confirmed active turn may adopt its ID.
            guard [.running, .waitingForInput].contains(phase),
                  turnID == eventTurn || (turnID == nil && liveStatusOnly) else { return }
        }
        if ["turn/started", "turn/attached"].contains(method) {
            let duplicateStart = method == "turn/started" && turnID == eventTurn && hasLiveEvidence && liveTurnStarted
            let retained = turnID == eventTurn ? performanceMeter : nil
            let originalStart = retained == nil ? nil : turnStartedAt
            let start = originalStart ?? (event["startedAt"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? date
            if !duplicateStart {
                beginCodexTurn(eventTurn, root: event["rootTurnId"], at: start <= date ? start : date, observed: method == "turn/started")
                if let retained { performanceMeter.merge(from: retained) }
            }
            if method == "turn/started", latencyStart == nil {
                latencyTurnID = eventTurn; latencyStart = start <= date ? start : date
            }
            if method == "turn/attached" { generationRate.start() }
            liveTurnStarted = true; liveStatusOnly = false
        } else if turnID == nil, liveStatusOnly, hasLiveEvidence, liveTurnStarted,
                  [.running, .waitingForInput].contains(phase) {
            // Runtime metadata already confirmed this new turn. Its first
            // item only supplies the missing ID; restarting the accumulator
            // here would erase that evidence and let an older completed log
            // override every subsequent item and the ending.
            identifyTurn(eventTurn); liveStatusOnly = false
        } else if turnID != eventTurn || !hasLiveEvidence {
            // Attaching halfway through a request must not divide all of that
            // request's tokens by the short period since we attached.
            beginCodexTurn(eventTurn, root: event["rootTurnId"], at: date, observed: false)
            generationRate.start()
            liveStatusOnly = false
        } else if [.completed, .interrupted].contains(phase) { return }
        hasLiveEvidence = true; phaseAwareRate = true; lastObserved = max(date, lastObserved ?? date)
        let kind = RuntimeItemKind.normalized(event["itemType"] as? String ?? "")
        let modelItem = ["reasoning", "agentMessage", "plan"].contains(kind)
        let codex = provider == .codex
        let waitItem = codex && (kind == "sleep" || kind == "collabToolCall" && event["waitingForAgents"] as? Bool == true)
        let toolItem = RuntimeItemKind.isTool(kind) || waitItem
        let blocked = codex && codexSteps.isBlocked
        if method == "item/completed", modelItem {
            if codex, let id = CodexProgressEvidence.identifier(event["itemId"]) { codexSteps.foregroundItems.remove(id) }
            if event["hasText"] as? Bool == true { observeFirstText(at: date) }
            performanceMeter.modelOutput(at: date, textDelta: event["hasText"] as? Bool == true)
        }
        if method == "item/started", let id = event["itemId"] as? String {
            if toolItem {
                if liveItems.isEmpty || toolWaitStartedAt == nil { toolWaitStartedAt = date }
                if liveItems.count < 128 { liveItems.insert(id) }
                if codex, liveItems.contains(id) {
                    codexSteps.foregroundItems.removeAll()
                    codexSteps.start(id, at: date, waiting: waitItem)
                    toolWaitStartedAt = codexSteps.tools.values.min()
                }
                generationRate.setWaiting(true, at: date); if !blocked { phase = .running }; stage = .tool
                performanceMeter.setWaiting(true, at: date)
            } else if modelItem {
                if codex, codexSteps.foregroundItems.count < 128 { codexSteps.foregroundItems.insert(id) }
                if event["hasText"] as? Bool == true {
                    observeFirstText(at: date); performanceMeter.modelOutput(at: date, textDelta: true)
                }
                if !blocked { generationRate.setWaiting(false, at: date); phase = .running }
                stage = kind == "reasoning" ? .thinking : .responding
            }
        } else if method == "item/completed", let id = event["itemId"] as? String, liveItems.remove(id) != nil {
            if codex { codexSteps.finish(id); toolWaitStartedAt = codexSteps.tools.values.min() }
            if liveItems.isEmpty {
                toolWaitStartedAt = nil
                if !blocked { generationRate.setWaiting(false, at: date); phase = .running }; stage = .thinking
                performanceMeter.inputBoundary(at: date)
            }
        } else if method.hasSuffix("/delta") || method.contains("TextDelta") || method.contains("textDelta") {
            if codex, let id = CodexProgressEvidence.identifier(event["itemId"]), codexSteps.foregroundItems.count < 128 {
                codexSteps.foregroundItems.insert(id)
            }
            let first = (event["firstDeltaAt"] as? Double).flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil } ?? date
            if event["hasText"] as? Bool == true {
                observeFirstText(at: first)
                performanceMeter.modelOutput(at: first, textDelta: true)
                if first != date { performanceMeter.modelOutput(at: date, textDelta: false) }
            }
            if !blocked { generationRate.setWaiting(false, at: date); phase = .running }
            stage = method.contains("reasoning") ? .thinking : .responding
        } else if method == "thread/tokenUsage/updated", let total = event["outputTokens"] as? Int {
            generationRate.observe(total: total, at: date, cached: event["cachedUsage"] as? Bool == true)
            performanceMeter.observeRuntime(total: total, last: event["lastOutputTokens"] as? Int,
                reasoning: event["lastReasoningTokens"] as? Int, at: date, cached: event["cachedUsage"] as? Bool == true)
        }
    }

    /// Adapters supply lifecycle, text-presence and numeric fields only. Text bodies are never retained.
    public mutating func applyRuntime(_ event: [String: Any]) {
        guard let session = event["threadId"] as? String, let normalized = provider.validatedSessionID(session), normalized == threadID,
              (event["turnId"] as? String).map({ !$0.isEmpty && $0.utf8.count <= 256 }) ?? true,
              (event["itemId"] as? String).map({ !$0.isEmpty && $0.utf8.count <= 256 }) ?? true else { return }
        var normalizedEvent = event
        normalizedEvent["threadId"] = normalized
        consumeLive(normalizedEvent)
    }

    /// Late authoritative usage enriches the matching observed request without changing lifecycle.
    public mutating func applyRequestUsage(responseID: String, turnID: String, outputTokens: Int,
                                          reasoningTokens: Int? = nil, at date: Date) {
        guard self.turnID == turnID, outputTokens > 0, date.timeIntervalSince1970.isFinite,
              reasoningTokens.map({ $0 >= 0 && $0 <= outputTokens }) ?? true else { return }
        performanceMeter.observeRequest(id: responseID, turn: turnID, output: outputTokens, reasoning: reasoningTokens, at: date)
        rememberRate()
    }

    /// OpenCode reports cumulative generated tokens per request, including
    /// Pacer's bounded estimate from streaming text lengths. Feeds the same
    /// output-rate meter as the other local monitors.
    mutating func observeOpenCodeOutput(total: Int, at date: Date) {
        guard provider == .opencode, phase == .running, total >= 0, total <= 1_000_000_000 else { return }
        outputRate.observe(totalOutput: total, at: date)
        rememberRate()
    }

    public mutating func markSourceUnavailable() { markUnconfirmed() }

    /// An initial log/spool baseline is historical even when it contains live-shaped events.
    public mutating func suppressHistoricalCompletionNotifications() {
        markBackfilledPhase()
        guard provider != .codex else { return }
        liveTurnStarted = false
        isHistoricalCompletion = [.completed, .interrupted].contains(phase)
    }

    mutating func markBackfilledPhase() {
        if [.waitingForInput, .completed, .interrupted].contains(phase) { backfilledPhaseAt = phaseChangedAt }
    }

    private static let dates = LogDateParser()
    static func parseDate(_ string: String) -> Date? { dates.parse(string) }
}
