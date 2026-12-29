import Foundation
import PacerCore

enum EngineGuidePages {
    struct Request: Decodable {
        let current: String
        let seen: String?
        let welcomed: Int
        let language: String
        let demo: Bool
        let settings: Bool
        let forceWelcome: Bool
        let forceWhatsNew: Bool
        /// The modules that are on, for a note that opens only with its module; nil when unknown.
        var modules: [String]? = nil
        var help: Bool? = nil
        var collapseExpand: Bool? = nil
    }
    struct Item: Encodable {
        let symbol: String, title: String, detail: String
        let control: String?
    }
    struct Release: Encodable {
        let version: String, title: String
        let items: [Item]
    }
    struct Samples: Encodable {
        struct Task: Encodable {
            let state: String
            let row: EngineTaskRow
        }
        let badge: EngineHeader
        let help: HelpSamples?
        let tasks: [Task]

        init(at now: Date, help requested: Bool) {
            let running = HeaderActivity(core: .count(2), activeCount: 2, orbit: [.codex: 2],
                tasks: [.init(provider: .codex, fraction: 0.48), .init(provider: .codex, fraction: 0.76)])
            badge = EngineHeader(running)
            help = requested ? HelpSamples(running, at: now) : nil
            tasks = DemoScenario.WelcomeTaskState.allCases.map { state in
                let row = ActivityTaskRowPresentation(activity: DemoScenario.welcomeTask(state, at: now), unread: true,
                    options: .init(progressRingProviders: [.codex]), at: now)
                return Task(state: state.rawValue, row: EngineTaskRow(row))
            }
        }
    }
    struct HelpSamples: Encodable {
        let attention, ended, beforeRead, afterRead: EngineHeader
        let endedTask: EngineTaskRow
        let warning: CompactWarningPresentation.Item?

        init(_ badge: HeaderActivity, at now: Date) {
            var needsYou = badge
            needsYou.attention = .approval
            attention = EngineHeader(needsYou)
            ended = EngineHeader(HeaderActivity(core: .symbol(EngineTaskRow.symbol(.completed)), activeCount: 0,
                orbit: [:], ending: .completed(.codex)))
            var running = HeaderActivity(core: .count(1), activeCount: 1, orbit: [.codex: 1],
                tasks: [.init(provider: .codex, fraction: 0.62)])
            afterRead = EngineHeader(running)
            running.ending = .completed(.claude)
            beforeRead = EngineHeader(running)
            endedTask = EngineTaskRow(ActivityTaskRowPresentation(activity: DemoScenario.helpEndedTask(at: now),
                unread: true, options: .init(progressRingProviders: [.codex]), at: now))
            warning = DemoScenario.helpFiveHourWarning(at: now)
        }
    }
    struct Value: Encodable {
        let schemaVersion = 1
        let page: String?
        let major: Int
        let nextSeen: String
        let recordLaunch: Bool, recordClose: Bool
        let versionTitle: String
        let samples: Samples?
        let collapseExpandAlert: EngineTaskAlert?
        let alertPalette: EngineAlertPalette?
        let steps: [String]
        let moduleOff: [String: String]
        let releases: [Release], history: [Release]
        let links: [String: String]
        let supportCode: String?
        /// The QQ group's number and code image, kept apart from the donation codes as on the Mac.
        let qqGroup: String
        let qqCode: String?
    }
    static func project(_ input: Request) -> Value? {
        guard let language = AppLanguage(rawValue: input.language), input.welcomed >= 0,
              validVersion(input.current), input.seen.map({ $0.utf8.count <= 64 }) ?? true else { return nil }
        let quiet = input.demo || input.settings
        let welcome = input.forceWelcome || (!quiet && input.welcomed < WelcomeGuide.currentMajor)
        let modules = input.modules.map { Set($0.prefix(128).compactMap(AgentProvider.init(rawValue:))) }
        let pending = WhatsNew.pending(current: input.current, seen: input.seen, enabledModules: modules)
        let history = WhatsNew.history(upTo: input.current)
        let note = !welcome && (input.forceWhatsNew || (!quiet && !pending.isEmpty))
        func release(_ value: WhatsNew.Release) -> Release {
            Release(version: value.version, title: L10n.text("whats_new.version", value.version, language: language),
                items: value.items.map { item in
                    let control: String?
                    switch item.control {
                    case .openAtLogin: control = "openAtLogin"
                    case .showEmbeddedSessions: control = "showEmbeddedSessions"
                    case .showAppButtons: control = "showAppButtons"
                    case .openExpandedPanel: control = "openExpandedPanel"
                    case .openCollapsedBar: control = "openCollapsedBar"
                    case .openAppearance: control = "openAppearance"
                    case .openModules: control = "openModules"
                    case .openCollaboration: control = "openCollaboration"
                    case .openCollapseExpand: control = "openCollapseExpand"
                    case .useMenuBar:
                        return Item(symbol: item.symbol, title: L10n.text("whats_new.menu_bar_windows", language: language),
                            detail: L10n.text("whats_new.menu_bar_windows_detail", language: language), control: "useMenuBar")
                    case .openNotifications: control = "openNotifications"
                    case .openOverview: control = "openOverview"
                    case .openStats: control = "openStats"
                    case .openQuota: control = "openQuota"
                    case .codexHooksSetup: control = "codexHooksSetup"
                    case nil: control = nil
                    }
                    return Item(symbol: item.symbol, title: L10n.text(item.titleKey, language: language),
                        detail: L10n.text(item.detailKey, language: language), control: control)
                })
        }
        let nextSeen = input.seen.flatMap { WhatsNew.newer(input.current, than: $0) ? nil : $0 } ?? input.current
        let repository = ProjectSupport.repository.absoluteString
        return Value(page: welcome ? "welcome" : note ? "whatsNew" : nil, major: WelcomeGuide.currentMajor,
            nextSeen: nextSeen, recordLaunch: !input.demo && (welcome || (!input.settings && !note)), recordClose: !input.demo,
            versionTitle: L10n.text("whats_new.version", input.current, language: language),
            samples: welcome || input.help == true ? Samples(at: Date(), help: input.help == true) : nil,
            collapseExpandAlert: input.collapseExpand == true ? collapseExpandAlert() : nil,
            alertPalette: input.collapseExpand == true ? .shared : nil,
            steps: (1...5).map { L10n.text("welcome.step_of", $0, 5, language: language) },
            moduleOff: Dictionary(uniqueKeysWithValues: HarnessRegistry.ids.map { ($0.rawValue, L10n.text("welcome.module.off", $0.displayName, language: language)) }),
            releases: (pending.isEmpty && note ? Array(history.prefix(1)) : pending).map(release),
            history: history.map(release),
            links: ["repository": repository, "star": ProjectSupport.star.absoluteString,
                "feature": ProjectSupport.featureRequest.absoluteString, "bug": ProjectSupport.bugReport.absoluteString,
                "donate": ProjectSupport.donationLinks.first?.url.absoluteString ?? repository,
                "manual": repository + (language == .simplifiedChinese ? "/blob/main/docs/guide.zh-CN.md" : "/blob/main/docs/guide.md"),
                "issues": repository + "/issues", "releaseNotes": repository + "/releases/tag/v" + input.current],
            supportCode: ProjectSupport.codes().first?.image.lastPathComponent,
            qqGroup: ProjectSupport.qqGroupNumber, qqCode: ProjectSupport.qqGroupCode()?.image.lastPathComponent)
    }
    private static func collapseExpandAlert() -> EngineTaskAlert? {
        let now = Date(timeIntervalSinceReferenceDate: 0)
        let task = DemoScenario.collapseExpandAlertTask(at: now)
        let row = ActivityTaskRowPresentation(activity: task, unread: true, at: now)
        let notice = IslandNotice(id: task.id, kind: .completed, title: "", detail: "", taskActivityID: task.id)
        guard let item = IslandAlertPresentation.Item(notice: notice, rows: [row], requests: []),
              let presentation = IslandAlertPresentation(arrivals: [item]) else { return nil }
        return EngineTaskAlert(presentation, hideProjects: false, notchWidth: 0)
    }
    private static func validVersion(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return value.utf8.count <= 32 && (1...4).contains(parts.count)
            && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }
}
