import Foundation
import PacerCore

struct CompactBarSnapshot {
    struct PriceClock {
        let hourly: [Double]
        let peaks: [ClosedRange<Double>]
        let angle: Double
        let dimmed: Bool
        let peakNow: Bool

        init(wallet: DeepSeekWallet, now: Date) {
            hourly = wallet.hourly
            peaks = wallet.peakToday.map { wallet.angle(of: $0.start)...wallet.angle(of: $0.end) }
            angle = wallet.angle(of: now)
            dimmed = [.stale, .disconnected].contains(wallet.state)
            peakNow = wallet.peakNow
        }
    }

    let output: CompactBarPresentation.Output
    let context: CompactBarContext
    let activity: HeaderActivity
    let hasPendingAttention: Bool
    let clock: PriceClock?
    let stripWidth: CGFloat
    let choices: CompactComponentOptions
    let menuBarFace: MenuBarFace?
    var menuBar: Bool { menuBarFace != nil }
    var badgeTask: ActivityTaskRowPresentation?

    var metrics: CompactBarMetrics {
        output.metrics ?? .standard
    }
}

extension IslandModel {
    var compactTaskContext: CompactBarContext {
        CompactBarContext(activities: activities, requests: pendingInputRequests, completions: pendingCompletions,
            sources: [], firstOutput: latestFirstOutputLatency, groups: taskGroups, overview: overview, now: now)
    }
    var compactWarningItems: [CompactWarningPresentation.Item] { warningItems() }
    func warningItems(warnings supplied: Set<CompactIslandLayout.Warning>? = nil) -> [CompactWarningPresentation.Item] {
        warningItems(warnings: supplied ?? activeCompactLayout.warnings, layout: activeCompactLayout, wallet: compactWallet)
    }

    private var compactWallet: DeepSeekWallet? { enabledProviders.contains(.deepseek) ? deepseekWallet : nil }

    private func warningItems(warnings: Set<CompactIslandLayout.Warning>, layout: CompactBarConfiguration,
                              wallet: DeepSeekWallet?) -> [CompactWarningPresentation.Item] {
        let enabled = Set(enabledProviders)
        let snapshots = Dictionary(uniqueKeysWithValues: enabledProviders.compactMap { provider in
            fullQuota(provider).map { (provider, $0) }
        })
        let failed = Set(enabledProviders.filter { providerQuotaError($0) != nil })
        let windows = Set(HarnessRegistry.ids(where: \.hasQuotaWindows))
        let services = layout.quotaItems.compactMap(layout.quota).flatMap(\.services)
        let selections = Dictionary(uniqueKeysWithValues: enabledProviders.filter(windows.contains).map { provider in
            let period = services.first { $0.provider == provider }?.period
            return (provider, period == .fiveHour ? QuotaWindowSelection.fiveHour : .weekly)
        })
        let alert = wallet.flatMap { DeepSeekAlertPresentation(wallet: $0,
            lowBalance: warnings.contains(.lowBalance), spike: warnings.contains(.spendSpike), budget: warnings.contains(.budget)) }
        return CompactWarningPresentation.items(enabled: enabled, warnings: warnings, snapshots: snapshots,
            failed: failed, selections: selections, sshIssue: hasSSHConnectionIssue, codexHooksNeedUser: codexHooksNeedUser, wallet: alert, credits: harnessCredits,
            creditSettings: creditSettings, resetLeadDays: resetExpiryLeadDays, now: now)
    }

    /// Each enabled module's account credits, dimmed while a refresh fails.
    var compactCredits: [CompactBarContext.Credits] {
        HarnessRegistry.ids(where: \.reportsAccountCredits).filter(isModuleEnabled).compactMap { provider in
            harnessAccounts[provider].map {
                .init(provider: provider, credits: $0.credits, stale: $0.state == .unavailable, now: now, figure: creditSettings(provider).bar,
                      settings: creditSettings(provider))
            }
        }
    }

    private func compactInputs(layout: CompactBarConfiguration) -> (context: CompactBarContext, tasks: ActivityTaskPresentation, wallet: DeepSeekWallet?) {
        let tasks = taskPresentation
        let wallet = compactWallet
        let context = CompactBarContext(activities: activities, requests: pendingInputRequests, completions: tasks.pendingCompletions,
            sources: quotaProviders.filter { HarnessRegistry.descriptor(for: $0)?.hasQuotaWindows == true }.map { provider in
                .init(provider: provider, snapshot: fullQuota(provider), failed: providerQuotaError(provider) != nil,
                      selectedBucketID: provider.quotaGroups.map { selectedGroup(provider, $0) })
            }, wallet: wallet.map { .init($0, preferred: deepseekRingPeriod, failed: deepseekBalanceError != nil) },
            credits: compactCredits,
            firstOutput: latestFirstOutputLatency, warnings: warningItems(warnings: layout.warnings, layout: layout, wallet: wallet),
            groups: tasks.groups, overview: tasks.overview, firstOutputs: activityState.firstOutputHistory.values, now: now)
        return (context, tasks, wallet)
    }

    /// The bar size the island draws at: the saved one, or standard while
    /// attached to a hardware notch, whose height the bar keeps.
    var compactBarSize: CompactBarSize {
        CompactBarSize.load(from: defaults).effective(attached: isAttached, hardwareNotch: screenNotchSize.height > 0)
    }
    var barMetrics: CompactBarMetrics { compactBarSize.metrics }

    /// The visible bar and its ideal-size copy draw from the same inputs.
    func compactBarSnapshot(showsStatus: Bool = true, preview: CompactBarConfiguration? = nil, menuBar: Bool = false) -> CompactBarSnapshot {
        let layout = preview ?? (menuBar ? menuBarLayout : compactLayout)
        let (context, tasks, wallet) = compactInputs(layout: layout)
        let output = compactPresentation(showsStatus: showsStatus, context: context, configuration: layout,
            strip: !menuBar && preview == nil && sideDock != nil, menuBar: menuBar)
        let activity = tasks.header(singleTask: layout.singleTask, symbol: StatusSymbols.symbol)
        let badgeID = activity.endingIsCore ? tasks.pendingCompletions.first?.id
            : activity.activeCount == 1 && activity.attention == nil ? tasks.overview.running.first?.id : nil
        return CompactBarSnapshot(output: output, context: context,
            activity: activity,
            hasPendingAttention: !pendingInputRequests.isEmpty || !tasks.pendingCompletions.isEmpty,
            clock: wallet.map { .init(wallet: $0, now: context.now) }, stripWidth: stripWidth, choices: layout.options,
            menuBarFace: menuBar ? MenuBarFace(layout: layout, visible: output.trailing, activity: activity) : nil,
            badgeTask: menuBar ? tasks.rows.first { $0.activity.id == badgeID } : nil)
    }

    func compactPresentation(showsStatus: Bool = true) -> CompactBarPresentation.Output {
        compactPresentation(showsStatus: showsStatus, context: compactInputs(layout: compactLayout).context,
            configuration: compactLayout, strip: sideDock != nil)
    }

    private func compactPresentation(showsStatus: Bool, context: CompactBarContext,
                                     configuration: CompactBarConfiguration, strip: Bool, menuBar: Bool = false) -> CompactBarPresentation.Output {
        var layout = configuration
        if !showsStatus { layout.hide(.status) }
        let request = CompactBarPresentation.Request(providers: enabledProviders,
            context: context, attached: !menuBar && isAttached, strip: strip,
            size: menuBar ? CompactBarSize.standard.rawValue : compactBarSize.rawValue)
        if let cached = compactPresentationCache[showsStatus], cached.layout == layout, cached.request == request { return cached.output }
        guard let output = CompactBarPresentation.project(request, configuration: layout) else { return .empty }
        compactPresentationCache[showsStatus] = (layout, request, output)
        return output
    }

    func compactComponent(_ component: CompactIslandLayout.Component, showsStatus: Bool = true) -> CompactBarPresentation.Component {
        compactPresentation(showsStatus: showsStatus).component(component)
    }

    func loadCompactConfiguration() -> CompactBarConfiguration {
        let enabled = Set(enabledProviders)
        let fallback = CompactBarConfiguration.standard(enabled: enabled)
        if let value = defaults.object(forKey: CompactBarConfiguration.defaultsKey) {
            return (value as? Data).flatMap { CompactBarConfiguration.decode(String(decoding: $0, as: UTF8.self)) } ?? fallback
        }
        // Read these once. Keeping the released keys intact lets a downgrade
        // reopen the exact layout and preferences it previously stored.
        let windows = Dictionary(uniqueKeysWithValues: HarnessRegistry.ids(where: \.hasQuotaWindows).compactMap { provider in
            defaults.string(forKey: QuotaWindowSelection.defaultsKey(for: provider)).map { (provider.rawValue, $0) }
        })
        let legacyKeys = [CompactIslandLayout.defaultsKey, CompactComponentOptions.defaultsKey, "compactMetric",
            "quotaRingOuter", "quotaRingInner", ActivityBadgeSingleTask.defaultsKey]
        // Before the first edit the default follows module choices, including the welcome guide.
        guard legacyKeys.contains(where: { defaults.object(forKey: $0) != nil }) || !windows.isEmpty else { return fallback }
        let options = CompactBarPresentation.Options(singleTask: ActivityBadgeSingleTask(defaults: defaults),
            metric: defaults.string(forKey: "compactMetric").flatMap(CompactBarPresentation.Metric.init(rawValue:)) ?? .remaining,
            codexWindow: windows[AgentProvider.codex.rawValue] ?? "auto",
            claudeWindow: windows[AgentProvider.claude.rawValue] ?? "auto", moduleWindows: windows,
            rings: ["quotaRingOuter", "quotaRingInner"].map { key in
                guard let saved = defaults.string(forKey: key) else { return .automatic }
                if saved == "automatic" { return .automatic }
                return AgentProvider(rawValue: saved).map(CompactBarPresentation.RingChoice.init(provider:)) ?? .none
            })
        let result = CompactBarConfiguration.migrate(layout: .load(from: defaults), options: options, choices: .load(from: defaults),
            enabled: enabled, context: compactInputs(layout: fallback).context)
        if canMigrateCompactLayout { saveCompactConfiguration(result) }
        return result
    }

    func saveCompactConfiguration(_ configuration: CompactBarConfiguration) {
        defaults.set(Data(configuration.json.utf8), forKey: CompactBarConfiguration.defaultsKey)
    }

    var deepseekSoloPresentation: DeepSeekSoloPresentation {
        DeepSeekSoloPresentation(wallet: deepseekWallet, at: now, hideProjects: hideProjects, panel: panelOptions, taskTitle: deepseekTaskTitle)
    }

    /// The panel's blocks: the saved ones, or the services' as before blocks.
    var panelLayout: ExpandedPanelLayout {
        .resolved(saved: savedPanelLayout, providers: Set(enabledProviders), deepseekDetailed: deepseekPanelStyle == .detailed)
    }

    /// What the expanded panel draws, top to bottom.
    var panelSections: [ExpandedPanelPresentation.Section] {
        var layout = panelLayout
        if alertTaskID != nil, !layout.blocks.contains(.tasks) { layout.blocks.insert(.tasks, at: 0) }
        return ExpandedPanelPresentation.sections(layout: layout, providers: Set(enabledProviders), options: panelOptions,
            budgetDial: deepseekShowsBudgetDial)
    }

    /// The History pane draws the cycle chart itself; it reads only the text here. Labeling
    /// every chart point on each redraw only decided whether the placeholder shows, which
    /// the pane shows only without a cycle.
    func quotaHistoryPresentation(_ provider: AgentProvider) -> QuotaHistoryPresentation {
        .init(provider: provider, snapshot: fullQuota(provider), weekly: dashboardQuota(provider: provider, period: .weekly),
            chart: nil, error: providerQuotaError(provider), warning: providerHistoryWarning(provider),
            refreshing: providerRefreshing(provider), accountContext: "", now: now)
    }
}
