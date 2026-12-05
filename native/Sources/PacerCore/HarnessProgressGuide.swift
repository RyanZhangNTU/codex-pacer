import Foundation

/// Antigravity's docked MCP approval card. Both guides quote its English labels.
public struct AntigravityApprovalCard: Codable, Equatable, Sendable {
    // The Windows in-stream illustration still consumes these two wire fields.
    public let permission: String
    public let deny: String
    public let title: String
    public let resource: String
    public let once: String
    public let conversation: String
    public let always: String
    public let no: String
    public let noHint: String
    public let skip: String
    public let submit: String

    public var choices: [String] { [once, conversation, always, no] }

    static let current = Self(permission: "Permission", deny: "Deny", title: "Allow using this MCP tool?",
                              resource: AntigravityProgressPlugin.toolTarget,
                              once: "Yes, allow this time", conversation: "Yes, and always allow in this conversation",
                              always: "Yes, and always allow", no: "No", noHint: "(tell the agent what to do instead)",
                              skip: "Skip", submit: "Submit")
}

/// The shared Settings and floating guide for apps that need the user's
/// approval before they can report progress.
public struct HarnessProgressGuide: Codable, Equatable, Sendable {
    public enum Stage: String, Codable, Sendable {
        /// `opening`: the card opened the connectors and the app hasn't shown
        /// them yet; it takes a few seconds as the app starts.
        case adding, reopen, launch, openConnectors, opening, customConnector, trust, firstTask, ready
        case newConversation, conversationMissedTool, allowTool, restartForPlugin, removalPending
        case turnedOff, toolOff, openApp, conflict, failed, missing, unknown, cleanupFailed
    }
    public enum Tone: String, Codable, Sendable { case neutral, attention, info, success, error }
    public enum StepState: String, Codable, Sendable { case done, current, pending }
    public enum Action: String, Codable, Sendable { case openConnectors, openApp, retry, restartApp }
    /// What the current step's picture shows.
    public enum Picture: String, Codable, Sendable { case customConnector, trust, antigravityApproval }

    /// Whether the app runs, and since when, as the host sees it.
    public enum AppPresence: Equatable, Sendable {
        case notRunning
        case running(since: Date)
    }
    /// Which page the app shows, when the host can tell.
    public enum AppView: String, Codable, Sendable { case connectors, customConnectors }

    public struct Step: Codable, Equatable, Sendable {
        public let title: String
        public let state: StepState
        public var detail: String? = nil
    }

    public let stage: Stage
    public let chip: String
    public let tone: Tone
    /// The user’s steps while setting up; empty once ready or for a problem.
    public let steps: [Step]
    /// The prompt to display and copy during the current step, in the guide's language.
    public private(set) var example: String?
    /// A standalone status or recovery instruction.
    public let line: String?
    public let action: Action?
    public let actionTitle: String?
    /// The user has something to do: the sidebar dot, the Overview line, the
    /// onboarding note and the panel hint show `summary`.
    public let attention: Bool
    public let summary: String?
    /// The card is waiting on the app: hosts check again while it's on screen.
    public let waiting: Bool
    /// What the card says while it waits on the user in the app.
    public let waitingText: String?
    public let picture: Picture?
    /// Settings can preview a future approval while the float follows the card actually on screen.
    public let floatPicture: Picture?
    public private(set) var approvalCard: AntigravityApprovalCard?
    /// The floating guide over the app, opened from the card's action: this
    /// click, shown with `picture`, and the one after it. Nil once there is
    /// nothing left to do in the app, which closes the guide.
    public let floatTitle: String?
    public let floatNext: String?
    /// The ⓘ text.
    public let info: String

    /// - Parameters:
    ///   - ringOn: the module and its ring are both on.
    ///   - name: the app's own name, such as "WorkBuddy AI".
    ///   - addedAt: when Pacer last wrote its entry; nil when unknown.
    ///   - app: whether the app runs and since when; nil when the host can't tell.
    ///   - view: the page the app shows; nil when the host can't tell.
    ///   - openedConnectors: the user opened the connectors from the card.
    package init?(setup: LocalHarnessProgressStatus?, connection: LocalHarnessProgressConnection?, reported: Bool,
                  ringOn: Bool, name: String, provider: AgentProvider? = nil, addedAt: Date? = nil, removedAt: Date? = nil, app: AppPresence? = nil,
                  view: AppView? = nil, openedConnectors: Bool = false, pluginPlatform: HarnessPlatform? = nil,
                  requestsApproval: Bool = false, missedConversation: MissedProgressConversation? = nil, language: AppLanguage? = nil) {
        if let pluginPlatform {
            guard let guide = Self(pluginSetup: setup, connection: connection, reported: reported, ringOn: ringOn, name: name,
                                   platform: pluginPlatform, addedAt: addedAt, app: app, requestsApproval: requestsApproval,
                                   missedConversation: missedConversation, language: language)
            else { return nil }
            self = guide
            return
        }
        func text(_ key: String, _ arguments: CVarArg...) -> String { L10n.text("progress_guide." + key, arguments: arguments, language: language) }
        let taskPermissionProvider = provider.flatMap { $0 == .kimiCode || $0 == .zcode || $0 == .grokBuild || $0 == .miniMax ? $0 : nil }
        func taskPermissionText(_ key: String) -> String? {
            taskPermissionProvider.map { L10n.text($0.rawValue + "." + key, language: language) }
        }
        info = taskPermissionText("progress_ring_help") ?? text("info", name, name, name)
        let stage: Stage
        if !ringOn {
            guard setup == .failed else { return nil }
            stage = .cleanupFailed
        } else {
            switch setup {
            case nil: return nil
            case .settingUp: stage = .adding
            case .missingHome: stage = .openApp
            case .conflict: stage = .conflict
            case .failed, .removalPending: stage = .failed
            case .configured:
                if taskPermissionProvider != nil {
                    stage = requestsApproval ? .allowTool : reported ? .ready : .newConversation
                    break
                }
                // An app running since before Pacer last wrote its entry hasn't
                // read it, whatever its approvals still say: the user may have
                // turned the tool off or removed it there, then the ring off and
                // on. After a Pacer update changed the command, the running app
                // still uses the one the user trusted, and shows nothing to trust
                // until it starts again.
                // Nor does an app started while the ring had the entry out, or one
                // still asked to trust a tool it can't list (11/16 review).
                if case .running(let since)? = app, let addedAt, since < addedAt,
                   !reported || connection == .retrust || connection == .needsTrust || removedAt.map({ since > $0 }) == true {
                    stage = .reopen; break
                }
                switch connection {
                case .needsTrust, .retrust:
                    switch app {
                    case .notRunning?: stage = .launch
                    default:
                        stage = view == .customConnectors ? .trust : view == .connectors ? .customConnector : openedConnectors ? .opening : .openConnectors
                    }
                case .trusted: stage = reported ? .ready : .firstTask
                case .disabled: stage = .turnedOff
                case .toolDisabled: stage = .toolOff
                case .missing: stage = .missing
                case .unknown, nil: stage = reported ? .ready : .unknown
                }
            }
        }
        self.stage = stage
        let again = connection == .retrust
        // Starting a new task is no chore: once trusted, the steps give way to one line.
        let flow: [Stage] = [.adding, .reopen, .launch, .openConnectors, .opening, .customConnector, .trust]
        let position = flow.firstIndex(of: stage) ?? 0
        // Each step's index in `flow` once it is the current one.
        func state(_ current: [Stage], doneFrom: Int) -> StepState {
            current.contains(stage) ? .current : position >= doneFrom ? .done : .pending
        }
        let load: String = switch stage {
        case .reopen: text("step.reopen", name)
        case .launch, .adding: text("step.launch", name)
        default: text("step.loaded", name)
        }
        steps = flow.contains(stage) ? [
            Step(title: text("step.added"), state: stage == .adding ? .current : .done),
            Step(title: load, state: state([.reopen, .launch], doneFrom: 3)),
            Step(title: text("step.open_connectors", name), state: state([.openConnectors, .opening], doneFrom: 5)),
            Step(title: text("step.custom_connector"), state: state([.customConnector], doneFrom: 6)),
            Step(title: text(again ? "step.retrust" : "step.trust"), state: state([.trust], doneFrom: 7))
        ] : []
        let left = steps.filter { $0.state != .done }.count
        let flowChip = again ? text("chip.retrust") : left == 1 ? text("chip.trust") : text("chip.steps_left", left)
        switch stage {
        case .adding: chip = text("chip.adding"); tone = .neutral
        case .newConversation, .allowTool: chip = taskPermissionText("progress.pending") ?? flowChip; tone = .attention
        case .conversationMissedTool, .restartForPlugin, .removalPending, .reopen, .launch, .openConnectors, .opening, .customConnector, .trust: chip = flowChip; tone = .attention
        case .firstTask, .ready: chip = text("chip.ready"); tone = .success
        case .turnedOff, .toolOff: chip = text("chip.turned_off", name); tone = .attention
        case .openApp: chip = text("chip.open_app", name); tone = .attention
        case .conflict, .failed, .missing, .cleanupFailed: chip = text("chip.failed"); tone = .error
        case .unknown: chip = text("chip.unknown"); tone = .neutral
        }
        switch stage {
        case .newConversation: line = taskPermissionText("progress.start")
        case .allowTool: line = taskPermissionText("progress.allow")
        case .firstTask: line = text("line.new_tasks", name)
        case .turnedOff: line = text("line.turned_off", name)
        case .toolOff: line = text("line.tool_off", name)
        case .conflict: line = text("line.conflict", name)
        case .failed: line = text("line.failed", name)
        case .missing: line = text("line.missing", name)
        case .unknown: line = text("line.unknown", name)
        case .cleanupFailed: line = text("line.cleanup_failed")
        default: line = nil
        }
        switch stage {
        case .launch: action = .openConnectors; actionTitle = text("action.open_app", name)
        case .openConnectors: action = .openConnectors; actionTitle = text("action.open")
        case .turnedOff, .toolOff, .unknown: action = .openConnectors; actionTitle = text("action.open_connectors", name)
        case .openApp: action = .openApp; actionTitle = text("action.open_app", name)
        case .conflict, .failed, .missing, .cleanupFailed: action = .retry; actionTitle = text("action.retry")
        // One click: the host asks the app to quit, then opens it at its connectors.
        case .reopen: action = .restartApp; actionTitle = text("action.restart", name)
        default: action = nil; actionTitle = nil
        }
        attention = [.newConversation, .allowTool, .reopen, .launch, .openConnectors, .opening, .customConnector, .trust, .turnedOff, .toolOff, .openApp, .conflict, .failed, .missing].contains(stage)
        switch stage {
        case .reopen, .launch, .openConnectors, .opening, .customConnector, .trust:
            summary = again ? text("summary.retrust") : left == 1 ? text("summary.trust") : text("summary.steps_left", left)
        case .newConversation, .allowTool: summary = line
        case .turnedOff, .toolOff: summary = text("summary.turned_off", name)
        case .openApp: summary = text("summary.open_app", name)
        case .conflict, .failed, .missing: summary = text("summary.failed")
        default: summary = nil
        }
        waiting = [.reopen, .launch, .openConnectors, .opening, .customConnector, .trust, .turnedOff, .toolOff, .openApp, .unknown].contains(stage)
        waitingText = switch stage {
        case .reopen: text("waiting.reopen", name)
        case .opening: text("waiting.opening", name)
        case .customConnector, .trust, .turnedOff, .toolOff, .openApp: text("waiting")
        default: nil
        }
        picture = stage == .customConnector ? .customConnector : stage == .trust ? .trust : nil
        floatPicture = picture
        switch stage {
        case .opening: floatTitle = text("float.opening", name); floatNext = text("float.then_custom")
        case .customConnector: floatTitle = text("float.custom_connector", name); floatNext = text(again ? "float.next_retrust" : "float.next_trust")
        case .trust: floatTitle = text(again ? "step.retrust" : "step.trust"); floatNext = nil
        case .firstTask: floatTitle = text("float.done", name); floatNext = nil
        default: floatTitle = nil; floatNext = nil
        }
    }

    private init?(pluginSetup setup: LocalHarnessProgressStatus?, connection: LocalHarnessProgressConnection?,
                  reported: Bool, ringOn: Bool, name: String, platform: HarnessPlatform, addedAt: Date?,
                  app: AppPresence?, requestsApproval: Bool, missedConversation: MissedProgressConversation?, language: AppLanguage?) {
        func text(_ key: String, _ args: CVarArg...) -> String { L10n.text("progress_guide." + key, arguments: args, language: language) }
        guard let setup else { return nil }
        let stage: Stage
        if !ringOn {
            switch setup {
            case .removalPending: stage = .removalPending
            case .conflict, .failed: stage = .cleanupFailed
            default: return nil
            }
        } else {
            switch setup {
            case .settingUp: stage = .adding
            case .conflict: stage = .conflict
            case .failed, .missingHome, .removalPending: stage = .failed
            case .configured:
                if connection == .disabled { stage = .turnedOff }
                else if connection == .trusted || (reported && connection != .needsTrust) { stage = .ready }
                else if requestsApproval { stage = .allowTool }
                else {
                    let conversation: Stage
                    if !reported, let addedAt, let missedConversation, missedConversation.firstInputAt > addedAt { conversation = .conversationMissedTool }
                    else { conversation = .newConversation }
                    if platform == .macOS { stage = conversation }
                    else if case .running(let since) = app, let addedAt, since >= addedAt { stage = conversation }
                    else { stage = .restartForPlugin }
                }
            }
        }
        self.stage = stage
        info = L10n.text("antigravity.progress_ring_help", language: language)
        let card = AntigravityApprovalCard.current
        let conversation = text(stage == .conversationMissedTool ? "plugin.conversation_missed_tool" : "plugin.conversation")
        let conversationStep: Stage = stage == .conversationMissedTool ? .conversationMissedTool : .newConversation
        example = stage == conversationStep ? text("plugin.example") : nil
        let allow = text("plugin.allow", card.title, card.always, card.submit)
        let reason = text("plugin.reason") + "\n" + text("plugin.scopes")
        let done = text("plugin.report")
        let flow: [Stage] = platform == .windows ? [.restartForPlugin, conversationStep, .allowTool, .ready] : [conversationStep, .allowTool, .ready]
        if stage != .ready, let current = flow.firstIndex(of: stage) {
            steps = flow.enumerated().map { index, step in
                let state: StepState = index == current ? .current : index < current ? .done : .pending
                switch step {
                case .restartForPlugin: return Step(title: text("plugin.restart"), state: state)
                case .newConversation, .conversationMissedTool: return Step(title: state == .current ? conversation : text("plugin.conversation_hint"), state: state)
                case .allowTool: return Step(title: allow, state: state, detail: reason)
                default: return Step(title: done, state: state)
                }
            }
        } else { steps = [] }
        waitingText = nil
        picture = ringOn && stage != .ready ? .antigravityApproval : nil
        approvalCard = picture == nil ? nil : card
        floatPicture = requestsApproval ? picture : nil
        if floatPicture == .antigravityApproval {
            floatTitle = text("plugin.choose", card.always, card.submit)
            floatNext = reason
        } else {
            switch stage {
            case .newConversation, .conversationMissedTool: floatTitle = conversation; floatNext = nil
            case .ready: floatTitle = done; floatNext = nil
            case .turnedOff: floatTitle = text("plugin.off"); floatNext = nil
            default: floatTitle = nil; floatNext = nil
            }
        }
        switch stage {
        case .adding:
            chip = text("chip.adding"); tone = .neutral; line = nil; action = nil
        case .ready:
            chip = text("chip.ready"); tone = .success; line = done; action = nil
        case .turnedOff:
            chip = text("chip.turned_off", name); tone = .attention; line = text("plugin.off"); action = .openApp
        case .newConversation, .conversationMissedTool, .restartForPlugin, .allowTool:
            chip = text("plugin.setup"); tone = .attention; line = nil
            action = stage == .restartForPlugin && app != .notRunning ? .restartApp : .openApp
        case .removalPending:
            chip = text("plugin.removing"); tone = .attention; line = text("plugin.quit"); action = .retry
        default:
            chip = text("plugin.needs_attention"); tone = .error
            line = text(stage == .conflict || setup == .conflict ? "plugin.conflict" : stage == .cleanupFailed ? "line.cleanup_failed" : "plugin.failed")
            action = .retry
        }
        switch action {
        case .openApp: actionTitle = text("action.open_app", name)
        case .restartApp: actionTitle = text("action.restart", name)
        case .retry: actionTitle = text("action.retry")
        default: actionTitle = nil
        }
        attention = tone == .attention || tone == .error
        switch stage {
        case .allowTool: summary = text("plugin.allow_hint")
        case .conversationMissedTool: summary = text("plugin.retry_hint")
        case .newConversation: summary = text("plugin.conversation_hint")
        case .restartForPlugin: summary = text("plugin.restart")
        case .conflict, .failed, .cleanupFailed: summary = text("summary.failed")
        default: summary = attention ? line : nil
        }
        waiting = [.newConversation, .conversationMissedTool, .restartForPlugin, .allowTool, .turnedOff, .removalPending].contains(stage)
    }

    /// What the floating guide says before the card's click reaches the app:
    /// Pacer restarts it, or opens it at its connectors.
    public static func pendingFloat(stage: Stage, name: String, language: AppLanguage? = nil) -> (title: String, next: String)? {
        func text(_ key: String, _ arguments: CVarArg...) -> String { L10n.text("progress_guide." + key, arguments: arguments, language: language) }
        switch stage {
        case .restartForPlugin: return (text("plugin.restarting", name), text("plugin.conversation_hint"))
        case .reopen: return (text("float.restarting", name), text("float.then_custom"))
        case .launch, .openConnectors: return (text("float.opening", name), text("float.then_custom"))
        default: return nil
        }
    }

    /// The note under the onboarding ring switch, for the apps that still
    /// need a step; nil when none do.
    public static func onboardingNote(names: [String], language: AppLanguage? = nil) -> String? {
        guard let first = names.first else { return nil }
        if names.count == 1 { return L10n.text("progress_guide.onboarding.one", first, language: language) }
        let joined = names.joined(separator: L10n.text("progress_guide.onboarding.separator", language: language))
        return L10n.text("progress_guide.onboarding.many", joined, language: language)
    }
}
