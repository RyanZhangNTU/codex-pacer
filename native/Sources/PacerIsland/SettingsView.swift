import PacerMacSupport
import AppKit
import SwiftUI
import PacerCore

struct SettingsView: View {
    @ObservedObject var model: IslandModel
    @ObservedObject var updater: AppUpdater
    @ObservedObject var notificationPreference: SystemNotificationPreference
    @ObservedObject var launchAtLogin: LaunchAtLoginPreference
    let onClose: () -> Void
    var onShowWelcome: () -> Void = {}
    /// The app delegate shows or hides the Dock icon as this changes.
    var onDockIconChange: (DockIconPreference) -> Void = { _ in }
    @State private var dockIcon = DockIconPreference.load()
    @State private var executable = UserDefaults.standard.string(forKey: "codexExecutable") ?? ""
    @State private var home = UserDefaults.standard.string(forKey: "codexHome") ?? ""
    @State private var modules = ProviderModules.load()
    @State private var claudeHome = UserDefaults.standard.string(forKey: "claudeHome") ?? ""
    @State private var deepseekHome = UserDefaults.standard.string(forKey: "deepseekHome") ?? ""
    @State private var deepseekSource = DeepSeekBalanceSource.load()
    /// Nil follows the rules shown in the empty field.
    @State private var deepseekLowBalance = IslandModel.deepseekLowLine(in: .standard)
    @State private var deepseekSpikeLimit = DeepSeekBudgetSettings.amount(IslandModel.deepseekSpikeLimitKey, in: .standard)
    @State private var deepseekBudgets = DeepSeekBudgetSettings.load()
    @AppStorage(IslandModel.deepseekTurnCostKey) private var showsDeepSeekTurnCost = true
    @AppStorage(IslandModel.deepseekSpeedSourceKey) private var deepseekSpeedSource = DeepSeekSpeedSource.local.rawValue
    @State private var taskSelection = HistoryTaskQuery()
    @State private var quotaSelection: AgentProvider?
    /// The task open over Overview.
    @State private var overviewTask: HistoryTaskLink?
    @State private var displayMode = IslandDisplayMode.load()
    /// Nil until chosen, so an unrelated change never stores the center.
    @State private var position = IslandPosition.saved()
    @State private var compactLayout = CompactBarConfiguration()
    @State private var barSize = CompactBarSize.load()
    @State private var appearance = IslandAppearance.stored
    @State private var theme = AppTheme(defaults: .standard)
    @State private var accent = PacerAccent(defaults: .standard)
    @State private var quotaStyle = ExpandedQuotaStyle.load()
    @State private var fullscreen = UserDefaults.standard.bool(forKey: "showInFullscreen")
    @State private var positionPerDisplay = IslandScreenMemory.isEnabled(in: .standard)
    @State private var displayID = UserDefaults.standard.integer(forKey: "displayID")
    @State private var completedRetention = UserDefaults.standard.object(forKey: "completedRetentionMinutes") as? Int ?? 30
    @State private var hideProjects = UserDefaults.standard.bool(forKey: "hideProjects")
    @State private var monitorSSH = UserDefaults.standard.object(forKey: "monitorSSH") == nil || UserDefaults.standard.bool(forKey: "monitorSSH")
    @State private var monitorDurable = UserDefaults.standard.bool(forKey: IslandModel.monitorsDurableKey)
    /// Shared with the update note, which can change them while this is open.
    @AppStorage(IslandModel.showsEmbeddedClaudeSessionsKey) private var showEmbeddedClaudeSessions = true
    @AppStorage(IslandModel.showsEmbeddedCodexSessionsKey) private var showEmbeddedCodexSessions = true
    @AppStorage(IslandModel.showsClaudeCloudProjectsKey) private var showClaudeCloudProjects = false
    @AppStorage(IslandModel.claudeProgressRingKey) private var claudeProgressRing = true
    @AppStorage(IslandModel.codexProgressRingKey) private var codexProgressRing = true
    @AppStorage(IslandModel.deepseekProgressRingKey) private var deepseekProgressRing = true
    @AppStorage(IslandModel.showsAppButtonsKey) private var showsAppButtons = true
    @State private var language = LanguagePreference.load()
    @State private var languageError: String?
    /// Text settings commit on Return, focus loss, a chooser or window close;
    /// an invalid value keeps the last valid one and explains why here.
    @State private var textIssues: [TextSetting: String] = [:]
    @FocusState private var focusedText: TextSetting?
    @State private var applyTask: Task<Void, Never>?
    @State private var automaticUpdateChecks = true
    @State private var cliReport: (selected: CodexExecutableResolver.Candidate?, discovery: CodexExecutableResolver.Report)?
    @State private var cliScanRevision = 0
    /// Custom locations stay folded away unless one is already set.
    @State private var expandedLocations: Set<AgentProvider> = {
        let defaults = UserDefaults.standard
        var result = Set<AgentProvider>()
        if !(defaults.string(forKey: "codexExecutable") ?? "").isEmpty || !(defaults.string(forKey: "codexHome") ?? "").isEmpty { result.insert(.codex) }
        if !(defaults.string(forKey: "claudeHome") ?? "").isEmpty { result.insert(.claude) }
        return result
    }()
    @State var navigation: SettingsSelection
    private var pane: SettingsPane {
        get { navigation.pane }
        nonmutating set { navigation.pane = newValue }
    }
    /// Shared with Windows; each switch applies at once, like Codex's ring.
    @State private var disabledHarnessProgress = Set(UserDefaults.standard.stringArray(forKey: IslandModel.disabledHarnessProgressKey) ?? [])
    @State private var hiddenTurnCredits = Set(UserDefaults.standard.stringArray(forKey: IslandModel.hiddenTurnCreditsKey) ?? [])
    @State private var harnessHomes = UserDefaults.standard.dictionary(forKey: IslandModel.harnessHomesKey) as? [String: String] ?? [:]
    /// Modules as the switches stand now, before they are applied.
    private var library: ModuleLibrary { model.moduleLibrary(modules) }
    /// A row a link elsewhere asked for, scrolled into view when its pane opens.
    @State private var scrollTarget: String?
    private static let gaugeAnchor = SettingsCollapsedBarPane.inspectorAnchor
    /// The component whose settings the Collapsed Bar editor shows.
    @State private var collapsedSelection: CompactBarConfiguration.Item?
    @State private var menuBarSelection: CompactBarConfiguration.Item?
    /// The Expanded Panel editor saves each change at once, outside the
    /// debounced settings: a saved layout exists only after an edit.
    @State private var panelLayout = ExpandedPanelLayout.load()
    @State private var panelOptions = ExpandedPanelOptions.load()
    @State private var panelSelection: ExpandedPanelSelection?
    private var activeBarLayout: Binding<CompactBarConfiguration> {
        displayMode.isMenuBar ? Binding(get: { model.menuBarLayout }, set: { model.saveMenuBarLayout($0) }) : $compactLayout
    }
    private var deepseekQuotaItem: CompactBarConfiguration.Item? {
        let layout = activeBarLayout.wrappedValue
        return layout.quotaItems.first { item in
            guard let quota = layout.quota(item), quota.show != .numberOnly else { return false }
            return quota.services.contains { $0.provider == .deepseek }
        }
    }
    private var languageChanges: Bool { language.resolved() != L10n.language }

    var body: some View {
        HStack(spacing: 0) {
            let library = library
            MainWindowSidebar(selection: navigation, open: { destination in
                if destination.pane == .tasks { taskSelection = .init() }
                if destination.pane == .quota { quotaSelection = nil }
                if destination.pane == .overview { overviewTask = nil }
                navigation.open(destination)
            }, services: library.prominent.map(\.provider), searchable: library.entries.map(\.provider),
                hiddenModules: library.collapsed.count, isDisabled: { $0.provider.map { !moduleEnabled($0) } ?? false },
                needsAttention: needsAttention, attentionHelp: { $0.provider.flatMap(moduleAttention)?.title },
                updateVersion: updater.flow.available?.version, updateCheckFailed: updater.flow.failure == .check)
                .background(SidebarMaterial())
            Rectangle().fill(Color.black.opacity(0.25)).frame(width: 1)
            detail.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 860, idealWidth: SettingsWindow.defaultContentSize.width,
               minHeight: 560, idealHeight: SettingsWindow.defaultContentSize.height)
        .environment(\.locale, L10n.locale)
        .pacerAccent(accent)
        .onAppear {
            compactLayout = model.compactLayout
            automaticUpdateChecks = updater.automaticallyChecks
            launchAtLogin.refresh()
            if let provider = pane.provider, !model.supportedModules.contains(provider) { pane = .overview }
            refreshProgressConnection()
        }
        .task(id: "\(cliScanRevision):\(executable)") {
            cliReport = nil
            let path = executable
            let report = await Task.detached(priority: .utility) {
                MacCodexHookSetup.discover(customExecutable: path, includingAlternatives: true)
            }.value
            guard !Task.isCancelled else { return }
            cliReport = report
        }
        .onChange(of: navigation) { _, value in value.save() }
        .onChange(of: pane) { _, _ in refreshProgressConnection() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshProgressConnection() }
        // Settings apply as they change, like System Settings; there is no Save.
        .onChange(of: model.compactLayout) { previous, saved in
            guard saved != compactLayout else { return }
            if compactLayout == previous {
                compactLayout = saved
                return
            }
            var draft = compactLayout
            for provider in model.enabledProviders {
                if let snapshot = model.providerQuota(provider), model.providerQuotaError(provider) == nil {
                    draft.resolveLegacyPeriods(provider: provider, snapshot: snapshot)
                }
            }
            if draft != compactLayout { compactLayout = draft }
        }
        .onChange(of: liveSettings) { _, _ in scheduleApply() }
        .onChange(of: theme) { _, value in value.apply() }
        // A drag or Return to Top Center saved the display and position itself.
        .onChange(of: model.placementRevision) { _, _ in
            displayMode = IslandDisplayMode.load()
            position = IslandPosition.saved()
            displayID = UserDefaults.standard.integer(forKey: "displayID")
        }
        .onChange(of: focusedText) { previous, _ in if let previous { commit(previous) } }
        .onChange(of: automaticUpdateChecks) { _, value in updater.setAutomaticallyChecks(value) }
        .onChange(of: language) { _, value in value.save(to: .standard); languageError = nil }
        .onChange(of: dockIcon) { _, value in value.save(); onDockIconChange(value) }
        .onChange(of: panelLayout) { _, value in
            if let value { value.save() } else { ExpandedPanelLayout.clear() }
            model.reloadPanelSettings()
        }
        .onChange(of: panelOptions) { _, value in value.save(); model.reloadPanelSettings() }
        .onDisappear {
            if let focusedText { commit(focusedText) }
            if applyTask != nil { applyNow() }
        }
    }

    private func refreshProgressConnection() {
        if let provider = pane.provider, !HarnessRegistry.legacyIDs.contains(provider) {
            model.recheckLocalHarnessProgress(provider)
        }
    }

    /// The data pages lay out their own cards; every other page is one
    /// centered column of cards under its header.
    private var detail: some View {
        Group {
            switch pane {
            case .overview:
                OverviewPane(model: model, updater: updater, attention: attentionItems, task: $overviewTask,
                             open: { if $0 == .tasks { taskSelection = .init() }; pane = $0 }, openQuota: { quotaSelection = $0; pane = .quota })
            case .tasks, .stats, .quota:
                HistoryPane(model: model, state: HistoryPageState(pane: pane, tasks: taskSelection, provider: quotaSelection),
                            openTasks: { taskSelection = $0; pane = .tasks },
                            openRecording: { scrollTarget = HistoryRecordingCard.anchor; pane = .general })
            default:
                ScrollViewReader { proxy in
                    MainPage(maxWidth: pane == .layout && navigation.layoutTab == .expandedPanel ? 760 : 640) {
                        pageHeader
                        paneContent
                    }
                    .task {
                        // A module's ring card that needs the user comes into view when its page opens.
                        guard let target = scrollTarget ?? pane.provider.flatMap(progressAttention).map({ _ in ProgressGuideRows.anchor }) else { return }
                        scrollTarget = nil
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        withAnimation { proxy.scrollTo(target, anchor: .center) }
                    }
                }
            }
        }
        .id(navigation.destination)
        .background(MainPalette.page)
    }

    @ViewBuilder private var pageHeader: some View {
        if let provider = pane.provider {
            providerHeader(provider)
        } else {
            switch pane {
            case .position: PageHeader(title: pane.title, subtitle: L10n.text("position.subtitle"))
            case .remote: PageHeader(title: pane.title, subtitle: SettingsConnectionsPane.summaryText(model))
            case .notifications: PageHeader(title: pane.title, subtitle: L10n.text("main.subtitle.notifications"))
            case .collaboration: PageHeader(title: pane.title, subtitle: L10n.text("main.subtitle.collaboration"))
            case .layout:
                VStack(alignment: .leading, spacing: 18) {
                    PageHeader(title: pane.title, subtitle: L10n.text(displayMode.isMenuBar ? "menu_bar.layout_subtitle" : "layout.subtitle"))
                    MainTabBar(options: SettingsLayoutTab.allCases.map { ($0, $0.title(menuBar: displayMode.isMenuBar), $0.symbol) },
                               selection: $navigation.layoutTab, label: pane.title)
                }
            default: PageHeader(title: pane.title)
            }
        }
    }

    private func providerHeader(_ provider: AgentProvider) -> some View {
        HStack(spacing: 14) {
            ProviderAppIcon(provider: provider, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(provider.settingsTitle).font(.system(size: 22, weight: .bold)).accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    Text(L10n.text(model.providerDetected(provider) ? "provider.detected" : "provider.not_detected") +
                        (moduleMode(provider) == .automatic ? " · " + L10n.text("provider.automatic") : ""))
                    if moduleMode(provider) != .automatic {
                        Button(L10n.text("provider.restore_automatic")) { modules.setMode(.automatic, for: provider) }
                            .buttonStyle(.link)
                    }
                }
                .font(.system(size: 12.5)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Toggle(provider.settingsTitle, isOn: moduleBinding(provider)).labelsHidden().toggleStyle(.switch)
        }
    }

    /// Codex: its CLI first, then the hooks it runs.
    private var codexMonitoring: ModuleMonitoring {
        .codex(executableFound: cliReport.map { $0.selected != nil }, executableIssue: cliReport?.discovery.issue, hooks: model.codexHookStatus,
               sessions: model.localRunningSessions(.codex), opensCodex: model.canOpenCodexSettings)
    }

    /// Task Monitoring of an enabled module, in the vocabulary every page shares.
    private func monitoring(_ provider: AgentProvider) -> ModuleMonitoring? {
        guard moduleEnabled(provider) else { return nil }
        switch provider {
        case .codex: return codexMonitoring
        case .claude: return model.claudeMonitoring
        case .deepseek: return model.deepseekMonitoring
        default: return model.localHarnessDescriptors.contains { $0.id == provider } ? model.harnessMonitoring(provider) : nil
        }
    }

    /// What a module page needs from the user, if anything: its monitoring first,
    /// then its account, then its progress ring. One line each for the sidebar
    /// and Overview.
    private func moduleAttention(_ provider: AgentProvider) -> (title: String, detail: String)? {
        guard moduleEnabled(provider) else { return nil }
        let name = provider.displayName
        if let monitoring = monitoring(provider), monitoring.needsUser {
            return (name + " · " + monitoring.text, monitoring.detail ?? "")
        }
        if provider == .codex, model.codexAccount.tone == .attention {
            return (name + " · " + model.codexAccount.text, model.codexAccount.detail ?? "")
        }
        if provider == .claude {
            if model.claudeNeedsOrganizationSelection { return (name + " · " + L10n.text("claude.account.workspace_needed"), L10n.text("main.attention.quota_waits")) }
            if model.claudeConnectionNeeded { return (name + " · " + L10n.text("claude.account.signed_out"), L10n.text("main.attention.quota_waits")) }
        }
        if let summary = progressAttention(provider), let guide = model.progressGuide(provider) {
            return (IslandModel.progressAttentionTitle(summary, provider: provider), guide.steps.first { $0.state == .current }?.title ?? guide.line ?? "")
        }
        return nil
    }

    private func needsAttention(_ pane: SettingsPane) -> Bool {
        if pane == .remote { return SettingsConnectionsPane.problemCount(model) > 0 }
        return pane.provider.flatMap(moduleAttention) != nil
    }

    /// What a module's progress ring still needs from the user, while its ring is on.
    private func progressAttention(_ provider: AgentProvider) -> String? {
        guard moduleEnabled(provider), !disabledHarnessProgress.contains(provider.rawValue),
              let guide = model.progressGuide(provider), guide.attention else { return nil }
        return guide.summary
    }

    /// One line per module that needs the user, opening its page; hosts that need it on Remote.
    private var attentionItems: [OverviewAttention] {
        var items: [OverviewAttention] = []
        for provider in library.prominent.map(\.provider) {
            guard let attention = moduleAttention(provider) else { continue }
            items.append(.init(id: provider.rawValue, title: attention.title, detail: attention.detail,
                action: L10n.text("main.overview.open"), perform: { pane = SettingsPane(provider: provider) }))
        }
        let problems = SettingsConnectionsPane.problemCount(model)
        if problems > 0 {
            items.append(.init(id: "remote", title: L10n.text("main.pane.remote"),
                detail: L10n.text(problems == 1 ? "connections.summary.retrying_one" : "connections.summary.retrying", problems),
                action: L10n.text("main.overview.open"), perform: { pane = .remote }))
        }
        return items
    }

    @ViewBuilder private var paneContent: some View {
        switch pane {
        case .general:
            MainCard(title: L10n.text("main.section.startup")) {
                CardToggle(title: L10n.text("settings.open_at_login"),
                    isOn: Binding(get: { launchAtLogin.enabled }, set: { launchAtLogin.setEnabled($0) }))
                if launchAtLogin.needsApproval {
                    CardRow(title: L10n.text("settings.login_item_approval")) {
                        Button(L10n.text("settings.login_item_open")) { launchAtLogin.openSystemSettings() }.buttonStyle(.main)
                    }
                    .foregroundStyle(MainPalette.attention)
                }
                if let failure = launchAtLogin.failure { warning(failure) }
                CardPicker(title: L10n.text("main.dock"), info: L10n.text("main.dock_info"), selection: $dockIcon,
                           options: DockIconPreference.allCases.map { ($0, $0.label) })
            }
            MainCard(title: L10n.text("main.section.language")) {
                CardPicker(title: L10n.text("language.label"), selection: $language,
                           options: LanguagePreference.allCases.map { ($0, $0.label) })
                if languageChanges {
                    CardRow(title: L10n.text("language.restart_hint")) {
                        Button(L10n.text("language.restart_now")) { relaunchForLanguage() }.buttonStyle(.mainProminent)
                    }
                }
                if let languageError { warning(languageError) }
            }
            MainCard(title: L10n.text("main.privacy")) {
                CardToggle(title: L10n.text("settings.hide_projects"), info: L10n.text("settings.hide_projects_help"), isOn: $hideProjects)
            }
            if model.historyRecorder != nil {
                HistoryPane(model: model, state: HistoryPageState(pane: .general)).id(HistoryRecordingCard.anchor)
            }
        case .appearance:
            SettingsAppearancePane(model: model, theme: $theme, appearance: $appearance, accent: $accent, barSize: $barSize, displayMode: displayMode)
        case .position:
            SettingsPositionPane(model: model, displayMode: Binding(get: { displayMode }, set: { mode in
                if mode.isMenuBar && !displayMode.isMenuBar && applyTask != nil { applyNow() }
                displayMode = mode
            }), position: $position, displayID: $displayID, fullscreen: $fullscreen, positionPerDisplay: $positionPerDisplay,
                openLayout: { navigation.open(.editor(.collapsedBar)) })
            if !displayMode.isMenuBar {
                SettingsCollapseExpandSection(model: model, attachesHere: displayMode.attaches(at: model.screenNotchSize))
            }
        case .layout:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(navigation.layoutTab.hint).font(.system(size: 12.5)).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    switch navigation.layoutTab {
                    case .collapsedBar:
                        Button(L10n.text("common.restore_defaults")) {
                            let enabled = Set(AgentProvider.allCases.filter { moduleEnabled($0) })
                            if displayMode.isMenuBar { model.restoreMenuBarLayout(enabled: enabled) }
                            else { compactLayout = .standard(enabled: enabled) }
                        }.buttonStyle(.main)
                    case .expandedPanel:
                        if panelLayout != nil { Button(L10n.text("main.panel.restore")) { panelLayout = nil }.buttonStyle(.main) }
                    }
                }
                .frame(minHeight: 24)
                VStack(alignment: .leading, spacing: 22) { layoutEditor }
            }
        case .notifications:
            SettingsNotificationsPane(model: model, notificationPreference: notificationPreference, layout: activeBarLayout,
                lowBalance: $deepseekLowBalance, spikeLimit: $deepseekSpikeLimit,
                providers: AgentProvider.allCases.filter { moduleEnabled($0) }, openDeepSeek: { pane = .deepseek },
                credits: creditBinding, retention: $completedRetention)
        case .codex, .claude, .deepseek:
            if let provider = pane.provider { providerPane(provider) }
        case .remote:
            SettingsConnectionsPane(model: model, monitorSSH: $monitorSSH,
                codexEnabled: moduleEnabled(.codex), claudeEnabled: moduleEnabled(.claude), antigravityEnabled: moduleEnabled(.antigravity))
        case .about:
            SettingsAboutPane(updater: updater, automaticallyChecks: $automaticUpdateChecks, launchAtLogin: launchAtLogin,
                onShowWelcome: onShowWelcome, openPane: { navigation.open($0) })
        case .support:
            SettingsSupportPane()
        case .collaboration:
            SettingsCollaborationPane(model: model, claudeEnabled: moduleEnabled(.claude), codexEnabled: moduleEnabled(.codex), openPane: { pane = $0 })
        case .modules:
            SettingsModuleLibraryPane(library: library, open: { pane = SettingsPane(provider: $0) },
                toggle: { provider in modules.setMode(moduleEnabled(provider) ? .disabled : .enabled, for: provider) })
        case .overview, .tasks, .stats, .quota:
            EmptyView()
        default:
            if let provider = pane.provider { providerPane(provider) }
        }
    }

    /// A service page: its state, then what it shows, with file locations
    /// folded away. The quota trend lives on Quota.
    @ViewBuilder private var layoutEditor: some View {
        switch navigation.layoutTab {
        case .collapsedBar:
            SettingsCollapsedBarPane(model: model, layout: activeBarLayout,
                selection: displayMode.isMenuBar ? $menuBarSelection : $collapsedSelection,
                providers: AgentProvider.allCases.filter { moduleEnabled($0) }, openNotifications: { pane = .notifications },
                menuBar: displayMode.isMenuBar)
        case .expandedPanel:
            SettingsExpandedPanelPane(savedLayout: $panelLayout, options: $panelOptions, selection: $panelSelection,
                quotaStyle: $quotaStyle, showsAppButtons: $showsAppButtons,
                providers: AgentProvider.allCases.filter { moduleEnabled($0) },
                deepseekDetailed: DeepSeekPanelStyle.load() == .detailed,
                openGeneral: { pane = .general }, openDeepSeek: { pane = .deepseek },
                openModule: { pane = SettingsPane(provider: $0) }, credits: creditBinding)
        }
    }

    @ViewBuilder private func providerPane(_ provider: AgentProvider) -> some View {
        if !moduleEnabled(provider) {
            MainCard { CardRow(title: L10n.text("main.module_off_hint")) }
        } else if let descriptor = model.localHarnessDescriptors.first(where: { $0.id == provider }) {
            SettingsHarnessSections(model: model, descriptor: descriptor,
                showsProgress: Binding(get: { !disabledHarnessProgress.contains(provider.rawValue) }, set: { visible in
                    if visible { disabledHarnessProgress.remove(provider.rawValue) } else { disabledHarnessProgress.insert(provider.rawValue) }
                    UserDefaults.standard.set(disabledHarnessProgress.sorted(), forKey: IslandModel.disabledHarnessProgressKey)
                    model.refreshProgressPresentation()
                }),
                showsTurnCredits: Binding(get: { !hiddenTurnCredits.contains(provider.rawValue) }, set: { visible in
                    if visible { hiddenTurnCredits.remove(provider.rawValue) } else { hiddenTurnCredits.insert(provider.rawValue) }
                    UserDefaults.standard.set(hiddenTurnCredits.sorted(), forKey: IslandModel.hiddenTurnCreditsKey)
                    model.refreshProgressPresentation()
                }),
                dataFolder: Binding(get: { harnessHomes[provider.rawValue] ?? "" }, set: { harnessHomes[provider.rawValue] = $0 }),
                commitDataFolder: { commitHarnessHome(provider) })
        } else if provider == .deepseek {
            SettingsDeepSeekSections(model: model, balanceSource: $deepseekSource, budgets: $deepseekBudgets,
                // Like Codex, the switch applies at once, so turning it off and quitting still removes the entry.
                showsTurnCost: $showsDeepSeekTurnCost, showsProgressRing: Binding(get: { deepseekProgressRing }, set: { value in
                    deepseekProgressRing = value
                    model.syncDeepSeekProgressSwitch()
                }),
                speedSource: $deepseekSpeedSource,
                hasQuotaRing: deepseekQuotaItem != nil,
                openCollapsedBar: {
                    if displayMode.isMenuBar { menuBarSelection = deepseekQuotaItem }
                    else { collapsedSelection = deepseekQuotaItem }
                    scrollTarget = Self.gaugeAnchor
                    navigation.open(.editor(.collapsedBar))
                }, openQuota: { quotaSelection = .deepseek; pane = .quota }, home: $deepseekHome, homeIssue: textIssues[.deepseekHome],
                commitHome: { commit(.deepseekHome) }, chooseHome: chooseDeepSeekHome)
        } else {
            // Task Monitoring, Account and Usage, in that order on every module page.
            MainCard(title: L10n.text("main.section.status")) {
                if provider == .codex {
                    ModuleMonitoringRow(monitoring: codexMonitoring, info: L10n.text("codex.hooks.info"), help: cliReport?.selected?.url.path,
                        openCodex: { model.openCodexHooksGuide(screen: NSApp.keyWindow?.screen) },
                        retry: { model.syncCodexHooks(.retry) }, rescan: { cliScanRevision += 1 })
                    if let hint = CodexCompactionHint(model: model, pane: pane) { hint }
                    codexAccountRow
                } else {
                    ModuleMonitoringRow(monitoring: model.claudeMonitoring, retry: { model.retryClaudeLocalSetup() })
                    claudeAccountRow
                }
                if model.enabledProviders.contains(provider) {
                    ProviderQuotaRow(model: model, provider: provider, openQuota: { quotaSelection = provider; pane = .quota })
                }
            }
            MainCard(title: L10n.text("main.section.display")) {
                if provider == .codex {
                    let setup = codexProgressRing ? model.codexProgressSetup : nil
                    ProgressRingToggle(info: L10n.text("codex.progress_ring_help"), isOn: Binding(get: { codexProgressRing }, set: { value in
                            codexProgressRing = value
                            model.syncCodexProgressSwitch()
                        }),
                        status: setup.map { L10n.text("codex.progress_setup." + $0.rawValue) },
                        canRetry: setup == .failed || setup == .missingCLI || setup == .conflict,
                        retry: { model.syncCodexProgressSwitch(force: true) })
                    CardToggle(title: L10n.text("main.embedded"), info: L10n.text("main.info.codex_embedded"), isOn: $showEmbeddedCodexSessions)
                    CardToggle(title: L10n.text("codex.dot_tasks"), info: L10n.text("settings.durable_help"), isOn: $monitorDurable)
                } else {
                    CardToggle(title: L10n.text("main.claude.ring"), info: L10n.text("main.info.claude_ring"), isOn: $claudeProgressRing)
                    CardToggle(title: L10n.text("main.embedded"), info: L10n.text("main.info.claude_embedded"), isOn: $showEmbeddedClaudeSessions)
                    CardToggle(title: L10n.text("main.claude.cloud"),
                               detail: showClaudeCloudProjects && claudeCloudSignedOut ? L10n.text("connections.state.cloud_signed_out") : nil,
                               info: L10n.text("main.info.claude_cloud"), isOn: $showClaudeCloudProjects)
                }
            }
            MainCard {
                CardDisclosure(title: L10n.text("provider.custom_locations"), summary: locationSummary(provider),
                    isExpanded: Binding(get: { expandedLocations.contains(provider) },
                        set: { if $0 { expandedLocations.insert(provider) } else { expandedLocations.remove(provider) } }))
                if expandedLocations.contains(provider) {
                    if provider == .codex { codexLocations } else { claudeLocations }
                }
            }
        }
    }

    private func locationSummary(_ provider: AgentProvider) -> String {
        if provider == .codex {
            return executable.isEmpty && home.isEmpty ? L10n.text("settings.auto_discovery") : L10n.text("main.location.custom")
        }
        return claudeHome.isEmpty ? (resolvedClaudeHome as NSString).abbreviatingWithTildeInPath : L10n.text("main.location.custom")
    }

    /// The ChatGPT account Codex uses; signing in happens in Codex itself.
    private var codexAccountRow: some View {
        let account = model.codexAccount
        return ModuleStatusRow(title: L10n.text("provider.account"), state: account.text, tone: account.tone, detail: account.detail) {
            if account == .signedOut, model.canOpenCodexSettings {
                // Task Monitoring's own Open Codex stays the card's prominent one.
                Button(L10n.text("codex.hooks.open")) { model.openCodexApplication() }.buttonStyle(.main)
            }
        }
    }

    /// Claude cloud projects are on but Claude in the browser is signed out.
    private var claudeCloudSignedOut: Bool {
        SettingsConnectionsPane.sources(model).first { $0.key == ClaudeCloudProjectState.sourceID }?.state == .paused
    }

    /// One plain line when Pacer keeps a home's own telemetry settings and
    /// its Claude speeds are estimated from transcripts.
    static func claudeTelemetryNote(_ conflict: ClaudeTelemetryConflict) -> String? {
        switch conflict {
        case .none: nil
        case .existing: L10n.text("claude.telemetry.kept_existing")
        case .managed: L10n.text("claude.telemetry.managed")
        }
    }
    /// Sign-in reads as a status. A button appears only when Claude needs the
    /// user; switching accounts otherwise waits in the row's menu.
    private var claudeAccountRow: some View {
        let workspace = model.claudeNeedsOrganizationSelection, signedOut = model.claudeConnectionNeeded && !workspace
        let signedIn = !model.claudeConnectionNeeded && model.claudeQuotaSource != nil
        let (tint, key): (Color, String) =
            workspace ? (MainPalette.attention, "claude.account.workspace_needed") :
            signedOut ? (MainPalette.attention, "claude.account.signed_out") :
            signedIn ? (MainPalette.positive, "claude.account.signed_in") :
            model.providerRefreshing(.claude) ? (.secondary, "claude.account.checking") : (.secondary, "claude.account.unavailable")
        let unavailable = model.providerRefreshing(.claude) || resolvedClaudeHome != model.claudeHome.path || !model.isModuleEnabled(.claude)
        return CardStatusRow(title: L10n.text("provider.account"), state: L10n.text(key), tint: tint,
                             help: signedIn ? model.claudeQuotaSource?.label : nil) {
            Group {
                if workspace {
                    Button(L10n.text("claude.quota.choose_workspace")) { model.chooseClaudeOrganization() }
                        .buttonStyle(.main).help(L10n.text("claude.quota.choose_workspace_help"))
                } else if signedOut {
                    Button(L10n.text("claude.quota.connect")) { model.signInClaudeQuota() }
                        .buttonStyle(.mainProminent).help(L10n.text("claude.quota.connect_help"))
                } else {
                    Menu {
                        Button(L10n.text(signedIn ? "claude.account.switch" : "claude.quota.connect")) { model.signInClaudeQuota() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(L10n.text("claude.account.options"))
                }
            }
            .disabled(unavailable)
        }
    }

    @ViewBuilder private var codexLocations: some View {
        CardPathField(title: L10n.text("settings.cli_path"), text: $executable, prompt: L10n.text("settings.auto_discovery"),
            issue: textIssues[.cli], focus: $focusedText, field: .cli, commit: { commit(.cli) }, choose: { choose(directory: false) },
            extra: cliReport.map(\.discovery).flatMap { report in
                report.candidates.count > 1 ? AnyView(Menu(L10n.text("settings.other_locations")) {
                    ForEach(report.candidates) { candidate in
                        Button(L10n.text("settings.cli_candidate", candidate.source, candidate.url.path)) {
                            executable = candidate.url.path; commit(.cli)
                        }
                    }
                }.fixedSize()) : nil
            })
        CardPathField(title: L10n.text("settings.codex_home"), text: $home, prompt: L10n.text("settings.home_placeholder"),
            issue: textIssues[.codexHome], focus: $focusedText, field: .codexHome, commit: { commit(.codexHome) },
            choose: { choose(directory: true) })
    }

    @ViewBuilder private var claudeLocations: some View {
        CardPathField(title: L10n.text("provider.claude_home"), text: $claudeHome, prompt: "~/.claude",
            issue: textIssues[.claudeHome], focus: $focusedText, field: .claudeHome, commit: { commit(.claudeHome) },
            choose: chooseClaudeHome)
    }

    /// One card per component category. Options that only matter while a
    /// component is shown sit in its row, under its title.
    private func warning(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(MainPalette.attention).fixedSize(horizontal: false, vertical: true)
    }

    /// A credits module's display and reminder choices, saved as they change.
    private func creditBinding(_ provider: AgentProvider) -> Binding<HarnessCreditsSettings> {
        Binding(get: { model.creditSettings(provider) }, set: { model.setCreditSettings(provider, $0) })
    }
    /// A data folder applies once committed; an empty field returns to the default.
    private func commitHarnessHome(_ provider: AgentProvider) {
        let trimmed = (harnessHomes[provider.rawValue] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        harnessHomes[provider.rawValue] = trimmed.isEmpty ? nil : trimmed
        var stored = UserDefaults.standard.dictionary(forKey: IslandModel.harnessHomesKey) as? [String: String] ?? [:]
        guard stored[provider.rawValue] != harnessHomes[provider.rawValue] else { return }
        stored[provider.rawValue] = harnessHomes[provider.rawValue]
        UserDefaults.standard.set(stored, forKey: IslandModel.harnessHomesKey)
        model.applySettings(sourceChanged: true)
    }

    private func moduleMode(_ provider: AgentProvider) -> ProviderModuleMode { modules.mode(for: provider) }
    private func moduleEnabled(_ provider: AgentProvider) -> Bool {
        switch moduleMode(provider) {
        case .automatic: return model.providerDetected(provider)
        case .enabled: return true
        case .disabled: return false
        }
    }
    private func moduleBinding(_ provider: AgentProvider) -> Binding<Bool> {
        Binding(get: { moduleEnabled(provider) }, set: { modules.setMode($0 ? .enabled : .disabled, for: provider) })
    }
    private var resolvedClaudeHome: String {
        let configured = claudeHome.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = configured.isEmpty
            ? (ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? NSHomeDirectory() + "/.claude") : configured
        return URL(fileURLWithPath: (value as NSString).expandingTildeInPath).standardizedFileURL.path
    }
    private func chooseClaudeHome() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false; panel.showsHiddenFiles = true
        panel.message = L10n.text("provider.choose_claude_home")
        if panel.runModal() == .OK, let path = panel.url?.path { claudeHome = path; commit(.claudeHome) }
    }
    private func chooseDeepSeekHome() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false; panel.showsHiddenFiles = true
        panel.message = L10n.text("deepseek.choose_home")
        if panel.runModal() == .OK, let path = panel.url?.path { deepseekHome = path; commit(.deepseekHome) }
    }
    private func choose(directory: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !directory
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.message = directory ? L10n.text("settings.choose_home") : L10n.text("settings.choose_cli")
        if panel.runModal() == .OK, let path = panel.url?.path {
            if directory { home = path; commit(.codexHome) } else { executable = path; commit(.cli) }
        }
    }
    /// Every non-text setting; any change is written and applied shortly
    /// after, so a slider drag or quick toggling restarts sources at most once.
    private var liveSettings: LiveSettings {
        LiveSettings(modules: modules, displayMode: displayMode, position: position, layout: activeBarLayout.wrappedValue,
            barSize: barSize, appearance: appearance, theme: theme, accent: accent,
            quotaStyle: quotaStyle, fullscreen: fullscreen, displayID: displayID, positionPerDisplay: positionPerDisplay,
            retention: completedRetention, hideProjects: hideProjects, showsAppButtons: showsAppButtons,
            monitorSSH: monitorSSH, monitorDurable: monitorDurable, showEmbeddedClaudeSessions: showEmbeddedClaudeSessions,
            showEmbeddedCodexSessions: showEmbeddedCodexSessions, showClaudeCloudProjects: showClaudeCloudProjects, claudeProgressRing: claudeProgressRing, deepseekSource: deepseekSource, deepseekLowBalance: deepseekLowBalance,
            codexProgressRing: codexProgressRing, deepseekProgressRing: deepseekProgressRing,
            showsDeepSeekTurnCost: showsDeepSeekTurnCost, deepseekSpeedSource: deepseekSpeedSource, deepseekSpikeLimit: deepseekSpikeLimit, deepseekBudgets: deepseekBudgets)
    }

    private func scheduleApply() {
        applyTask?.cancel()
        applyTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            applyNow()
        }
    }

    private func applyNow() {
        applyTask?.cancel(); applyTask = nil
        let defaults = UserDefaults.standard
        defaults.set(monitorSSH, forKey: "monitorSSH")
        defaults.set(monitorDurable, forKey: IslandModel.monitorsDurableKey)
        modules.save(to: defaults)
        displayMode.save(to: defaults)
        if !displayMode.isMenuBar {
            position?.save(to: defaults)
            if compactLayout != model.compactLayout { model.saveCompactConfiguration(compactLayout) }
            DisplayIdentity.choose(displayID, in: defaults)
            defaults.set(positionPerDisplay, forKey: IslandScreenMemory.enabledKey)
        }
        barSize.save(to: defaults)
        // Retired preferences.
        for key in ["performanceRefreshMode", "quotaDashboardPeriod", "showInMenuBar",
                    "glassStyle", "glassTint", "glassTransparency", "glassCornerRadius",
                    "islandWidthMode", "specifiedIslandWidth", "collapsedIslandWidth", "expandedIslandWidth",
                    "lowQuotaReminder", "inputReminder", "completionReminder", "claudeSSHHosts", "monitorRemoteControl"] {
            defaults.removeObject(forKey: key)
        }
        defaults.set(appearance.rawValue, forKey: "islandAppearance")
        defaults.set(theme.rawValue, forKey: AppTheme.defaultsKey)
        defaults.set(accent.rawValue, forKey: PacerAccent.defaultsKey)
        quotaStyle.save(to: defaults)
        defaults.set(fullscreen, forKey: "showInFullscreen")
        defaults.set(completedRetention, forKey: "completedRetentionMinutes")
        defaults.set(hideProjects, forKey: "hideProjects")
        defaults.set(deepseekSource.rawValue, forKey: DeepSeekBalanceSource.defaultsKey)
        for (key, value) in [(IslandModel.deepseekLowBalanceKey, deepseekLowBalance), (IslandModel.deepseekSpikeLimitKey, deepseekSpikeLimit)] {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        defaults.removeObject(forKey: IslandModel.legacyDeepSeekLowBalanceKey)
        deepseekBudgets.save(to: defaults)
        model.applySettings(sourceChanged: false)
    }

    /// Validates one text setting; a valid change is written and applied at once.
    private func commit(_ field: TextSetting) {
        let defaults = UserDefaults.standard
        func directoryExists(_ path: String) -> Bool {
            var isDirectory: ObjCBool = false
            return path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        switch field {
        case .cli:
            let cli = CodexExecutableResolver.normalize(executable)
            guard cli != (defaults.string(forKey: "codexExecutable") ?? "") else { textIssues[field] = nil; return }
            if !cli.isEmpty, let issue = CodexExecutableResolver.discover(customPath: cli).issue { textIssues[field] = issue; return }
            defaults.set(cli, forKey: "codexExecutable")
        case .codexHome:
            let directory = home.trimmingCharacters(in: .whitespacesAndNewlines)
            guard directory != (defaults.string(forKey: "codexHome") ?? "") else { textIssues[field] = nil; return }
            guard directory.isEmpty || directoryExists((directory as NSString).expandingTildeInPath) else {
                textIssues[field] = L10n.text("settings.invalid_home"); return
            }
            defaults.set(directory, forKey: "codexHome")
        case .claudeHome:
            let directory = claudeHome.trimmingCharacters(in: .whitespacesAndNewlines)
            guard directory != (defaults.string(forKey: "claudeHome") ?? "") else { textIssues[field] = nil; return }
            guard directory.isEmpty || directoryExists(resolvedClaudeHome) else {
                textIssues[field] = L10n.text("provider.invalid_claude_home"); return
            }
            defaults.set(directory, forKey: "claudeHome")
        case .deepseekHome:
            let directory = deepseekHome.trimmingCharacters(in: .whitespacesAndNewlines)
            guard directory != (defaults.string(forKey: "deepseekHome") ?? "") else { textIssues[field] = nil; return }
            guard directory.isEmpty || directoryExists((directory as NSString).expandingTildeInPath) else {
                textIssues[field] = L10n.text("deepseek.invalid_home"); return
            }
            defaults.set(directory, forKey: "deepseekHome")
        }
        textIssues[field] = nil
        applyNow()
    }

    private func relaunchForLanguage() {
        guard !updater.sessionInProgress else { languageError = L10n.text("language.update_busy"); return }
        if let focusedText { commit(focusedText) }
        applyNow()
        language.save(to: .standard)
        if let relaunch = model.onRelaunch {
            if let reason = relaunch() { languageError = L10n.text("language.restart_failed", reason) }
        } else {
            languageError = L10n.text("language.restart_failed", L10n.text("language.missing_helper"))
        }
    }
}

enum TextSetting: Hashable { case cli, codexHome, claudeHome, deepseekHome }

private struct LiveSettings: Equatable {
    var modules: ProviderModules
    var displayMode: IslandDisplayMode
    var position: IslandPosition?
    var layout: CompactBarConfiguration
    var barSize: CompactBarSize
    var appearance: IslandAppearance
    var theme: AppTheme
    var accent: PacerAccent
    var quotaStyle: ExpandedQuotaStyle
    var fullscreen: Bool
    var displayID: Int
    var positionPerDisplay: Bool
    var retention: Int
    var hideProjects: Bool
    var showsAppButtons: Bool
    var monitorSSH: Bool
    var monitorDurable: Bool
    var showEmbeddedClaudeSessions: Bool
    var showEmbeddedCodexSessions: Bool
    var showClaudeCloudProjects: Bool
    var claudeProgressRing: Bool
    var deepseekSource: DeepSeekBalanceSource
    var deepseekLowBalance: Double?
    var codexProgressRing: Bool
    var deepseekProgressRing: Bool
    var showsDeepSeekTurnCost: Bool
    var deepseekSpeedSource: String
    var deepseekSpikeLimit: Double?
    var deepseekBudgets: DeepSeekBudgetSettings
}

/// System Settings style navigation tile.
struct SettingsIconTile: View {
    let symbol: String
    let tint: Color
    var glyph: Color = .white
    var size: CGFloat = 22

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(glyph)
            .frame(width: size, height: size)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .accessibilityHidden(true)
    }
}
