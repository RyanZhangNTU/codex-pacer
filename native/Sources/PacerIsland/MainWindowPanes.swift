import AppKit
import PacerCore
import SwiftUI

/// The hook update is offered only on the two Settings pages that describe Codex tracking.
struct CodexCompactionHint: View {
    let model: IslandModel

    init?(model: IslandModel, pane: SettingsPane) {
        guard pane == .overview || pane == .codex, model.codexHookUpdateAvailable else { return nil }
        self.model = model
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(L10n.text("codex.hooks.update_hint"))
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(L10n.text("codex.hooks.update")) { model.updateCodexHooks() }
                .buttonStyle(.main).fixedSize()
        }
    }
}

/// Reload on source changes, without tying analytics to the presentation clock.
struct HistoryPane: View {
    @ObservedObject var model: IslandModel
    @Environment(\.appearsActive) private var windowActive
    @StateObject var state = HistoryPageState()
    var openTasks: ((HistoryTaskQuery) -> Void)?
    var openRecording: () -> Void = {}
    /// Leads back to the page that opened the task.
    var back: (() -> Void)?

    /// What History reads from; a change connects the page again.
    struct Sources: Equatable {
        let hidden: Bool
        let generations: [Int]
        let deepseekCurrency: DeepSeekCurrency
        let accounts: [String?]
        let enabled: [AgentProvider]
        @MainActor init(_ model: IslandModel) {
            let providers = HarnessRegistry.ids
            hidden = model.hideProjects
            deepseekCurrency = model.deepseekCurrency
            generations = providers.map { model.sourceGeneration(for: $0) }
            accounts = providers.map { model.fullQuota($0)?.accountScope }
            enabled = Array(model.enabledProviders)
        }
        @MainActor static func actions(_ model: IslandModel) -> HistorySourceActions? {
            model.historyRecorder.map { .local($0, lookup: model.historyLookup, sources: model.historyImportSources) }
        }
    }

    private func connect() {
        state.openTasks = openTasks
        state.returns = back
        state.consumeResetRequest(model)
        state.connect(Sources.actions(model), hidden: model.hideProjects)
    }

    var body: some View {
        HistoryScreen(state: state, model: model, openRecording: openRecording)
            .onAppear {
                if state.pane == .stats, let display = model.statsDisplay {
                    state.update { $0.metric = display.metric; $0.grouping = display.grouping; $0.axis = display.axis }
                }
                connect()
            }
            .onChange(of: Sources(model)) { connect() }
            .onChange(of: windowActive) { _, active in
                if active { state.refresh() }
            }
            .onDisappear {
                if state.pane == .stats { model.statsDisplay = (state.query.metric, state.query.grouping, state.query.axis) }
                state.leave()
            }
    }
}

/// The current cycle keeps its independent refresh and expiry state.
struct HistoryAccount: View {
    @ObservedObject var model: IslandModel
    let meter: HistoryQuotaMeter
    @Binding var showsResetExpiryDetails: Bool

    var body: some View {
        let provider = meter.provider
        let presentation = model.quotaHistoryPresentation(provider)
        MainSection(title: historyLabel("remaining"), note: presentation.sourceText) {
            HStack(spacing: 10) {
                if presentation.notUpdated {
                    Label(L10n.text("common.not_updated"), systemImage: StatusSymbols.freshness).foregroundStyle(MainPalette.attention)
                }
                Text(presentation.freshnessText)
                Button(presentation.refreshTitle) { model.retryQuotaConnection(for: provider) }
                    .buttonStyle(.main).disabled(presentation.refreshing)
            }.font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.trailing, -4)
        } content: {
            HistoryCard {
                if let error = presentation.errorText {
                    Text(error).font(.system(size: 12)).foregroundStyle(MainPalette.attention).fixedSize(horizontal: false, vertical: true)
                }
                if let snapshot = model.fullQuota(provider) {
                    let cycles = provider.quotaGroups.map { groups in
                        snapshot.windows.filter { groups.group(ofWindow: $0.id) == meter.group }
                            .compactMap { model.providerHistory(provider).currentCycle(for: $0, at: model.now) }
                    } ?? [model.providerCurrentCycle(provider)].compactMap { $0 }
                    ForEach(cycles) { cycle in
                        QuotaCycleChart(data: QuotaChartData(cycle: cycle, resetCredits: snapshot.resetCredits, now: model.now),
                            accent: provider.tint, referenceColor: .primary).equatable().padding(.vertical, 4)
                    }
                    if cycles.isEmpty, let placeholder = presentation.placeholder {
                        Text(placeholder).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    let weekly = model.dashboardQuota(provider: provider, period: .weekly)
                    if provider.quotaGroups == nil, let projection = weekly.projectionText {
                        Text(projection).font(.system(size: 12))
                            .foregroundStyle(weekly.projectionWarns ? MainPalette.attention : .secondary)
                    }
                    if presentation.account != nil {
                        Rectangle().fill(MainPalette.separator).frame(height: 1)
                        AccountUsageView(snapshot: snapshot, now: model.now, showsExpiryDetails: $showsResetExpiryDetails)
                    }
                } else {
                    Text(presentation.placeholder ?? "").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                if let warning = presentation.warning {
                    Label(L10n.text("quota.chart_warning"), systemImage: "exclamationmark.circle")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary).help(warning)
                }
                HistoryQuotaDetails(model: model, meter: meter)
            }
        }
    }
}

struct HistoryQuotaDetails: View {
    @ObservedObject var model: IslandModel
    let meter: HistoryQuotaMeter
    @State private var showsDetails = false
    var body: some View {
        let provider = meter.provider
        let buckets = model.quotaHistoryPresentation(provider).buckets.filter { meter.group == nil || $0.id == meter.group }
        if let snapshot = model.fullQuota(provider), !buckets.isEmpty {
            Rectangle().fill(MainPalette.separator).frame(height: 1)
            CardDisclosure(title: L10n.text("settings.quota_details"), isExpanded: $showsDetails)
            if showsDetails {
                ForEach(buckets, id: \.id) { bucket in
                    VStack(alignment: .leading, spacing: 12) {
                        // The page already says which quota it shows.
                        if meter.group == nil, let title = bucket.title {
                            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                        }
                        ForEach(bucket.windows, id: \.id) { window in
                            QuotaWindowView(reading: window, accent: provider.tint, secondary: .secondary, referenceColor: .primary,
                                showsTiming: snapshot.windows.first { $0.id == window.id }?.resetsAt != nil)
                        }
                    }
                }
            }
        }
    }
}

/// A service's quota in one line: what is left in each window, or the error
/// with a retry. Its trend lives on Quota.
struct ProviderQuotaRow: View {
    @ObservedObject var model: IslandModel
    let provider: AgentProvider
    let openQuota: () -> Void

    var body: some View {
        let error = model.providerQuotaError(provider)
        CardRow(title: L10n.text("provider.usage")) {
            if signedOut {
                // The Account row above says to sign in; the read's own message would repeat it.
                Text("—").font(.system(size: 12.5)).foregroundStyle(.secondary)
            } else if let error {
                Text(error).font(.system(size: 12.5)).foregroundStyle(MainPalette.attention).lineLimit(1).truncationMode(.tail).help(error)
                Button(L10n.text("connections.retry")) { model.retryQuotaConnection(for: provider) }
                    .buttonStyle(.main).disabled(model.providerRefreshing(provider))
            } else {
                Text(summary).font(.system(size: 12.5)).foregroundStyle(.secondary).monospacedDigit()
                Button(L10n.text("main.quota.trend"), action: openQuota).buttonStyle(.link).font(.system(size: 12.5))
            }
        }
    }

    private var signedOut: Bool {
        switch provider {
        case .codex: model.codexAccount == .signedOut
        case .claude: model.claudeConnectionNeeded || model.claudeNeedsOrganizationSelection
        default: false
        }
    }

    private var summary: String {
        var parts = [QuotaDashboardPresentation.Period.fiveHour, .weekly].compactMap { period -> String? in
            let reading = model.dashboardQuota(provider: provider, period: period).at(model.now)
            guard reading.fraction != nil else { return nil }
            return L10n.text(period == .fiveHour ? "main.quota.left_5h" : "main.quota.left_7d", reading.valueText)
        }
        if parts.isEmpty { return model.providerFreshnessText(provider) }
        if provider == .codex {
            parts.append(QuotaDashboardPresentation.freshness(snapshot: model.providerQuota(provider), window: nil, now: model.now))
        }
        return parts.joined(separator: " · ")
    }
}

/// Task alerts first: a task ending or needing you can pop up, sound and post
/// a system notification, each with its own switch. Below, each warning in a
/// row with where it reminds you in two columns; the collapsed bar's warnings
/// are chosen here. System notifications follow their one switch (and
/// DeepSeek's, its warning), so that column only shows the result.
struct SettingsNotificationsPane: View {
    @ObservedObject var model: IslandModel
    @ObservedObject var notificationPreference: SystemNotificationPreference
    @Binding var layout: CompactBarConfiguration
    @Binding var lowBalance: Double?
    @Binding var spikeLimit: Double?
    let providers: [AgentProvider]
    let openDeepSeek: () -> Void
    /// Each credits module's reminder choices.
    var credits: (AgentProvider) -> Binding<HarnessCreditsSettings> = { _ in .constant(.default) }
    /// How long ended tasks stay listed.
    @Binding var retention: Int
    private static let column: CGFloat = 76

    private enum Cell {
        case none
        case choice(Binding<Bool>, String)
        case follows(Bool, String)
    }

    private var system: Bool { notificationPreference.enabled }
    private var quotaModules: Bool { providers.contains { HarnessRegistry.descriptor(for: $0)?.hasQuotaWindows == true } }

    var body: some View {
        MainCard(title: L10n.text("main.notify.group.task_events")) {
            CardToggle(title: L10n.text("show_expand.popups"), info: L10n.text("show_expand.popups_info"),
                       isOn: $model.islandAlertPopups)
            CardToggle(title: L10n.text("main.notify.alert_sound"), info: L10n.text("main.notify.alert_sound_info"),
                       isOn: $model.taskAlertSound)
            if model.taskAlertSound {
                let title = L10n.text("main.notify.sound")
                CardRow(title: title) {
                    OutlineMenu(title: title, selection: Binding(get: { model.taskAlertSoundName }, set: model.selectTaskAlertSound),
                                options: MacTaskAlertSound.names.map { ($0, $0) }, reselectsCurrent: true)
                }
            }
            CardToggle(title: L10n.text("settings.system_notifications"), info: L10n.text("settings.system_notifications_detail"),
                       isOn: Binding(get: { notificationPreference.enabled }, set: { notificationPreference.setEnabled($0) }))
            if notificationPreference.denied {
                Text(L10n.text("settings.notification_denied")).font(.system(size: 12)).foregroundStyle(MainPalette.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
            CardPicker(title: L10n.text("reminders.retention"), selection: $retention, options: [
                (5, L10n.text("settings.five_minutes")), (15, L10n.text("settings.fifteen_minutes")),
                (30, L10n.text("settings.thirty_minutes")), (60, L10n.text("settings.one_hour")),
                (240, L10n.text("settings.four_hours")), (0, L10n.text("settings.until_clicked"))])
        }
        if quotaModules {
            MainCard(title: L10n.text("main.notify.group.quota"), titleTrailing: AnyView(columns)) {
                row(CompactIslandLayout.Warning.fiveHour.label, note: L10n.text("main.notify.low_quota_note"),
                    bar: choice(.fiveHour), system: .follows(system, CompactIslandLayout.Warning.fiveHour.label))
                row(CompactIslandLayout.Warning.quotaDelay.label, bar: choice(.quotaDelay), system: .none)
            }
            // Codex's banked resets: the bar warning, the notification that follows it and how many days ahead count.
            if providers.contains(.codex) {
                MainCard {
                    row(L10n.text("main.notify.reset_expiry"), note: L10n.text("main.notify.reset_expiry_note"),
                        bar: choice(.resetExpiry), system: follows(.resetExpiry))
                    CardRow(title: L10n.text("main.notify.reset_lead"), info: L10n.text("main.notify.reset_lead_info")) { resetLeadField }
                }
            }
            MainCard(title: L10n.text("main.pane.remote")) {
                row(CompactIslandLayout.Warning.ssh.label, bar: choice(.ssh), system: .none)
            }
        }
        if providers.contains(.deepseek) {
            let currency = model.deepseekCurrency
            MainCard(title: AgentProvider.deepseek.displayName, footer: L10n.text("main.notify.deepseek_one"),
                     titleTrailing: quotaModules ? nil : AnyView(columns)) {
                row(L10n.text("main.notify.low_balance"),
                    field: amountField($lowBalance, label: L10n.text("reminders.low_balance"), automatic: model.deepseekAutomaticLowLine)
                        .help(L10n.text("reminders.low_balance_detail", currency.symbol + String(Int(currency.defaultLowLine)))),
                    bar: choice(.lowBalance), system: follows(.lowBalance))
                row(L10n.text("main.notify.spike"),
                    field: amountField($spikeLimit, label: L10n.text("reminders.spike"), automatic: model.deepseekAutomaticSpikeLimit)
                        .help(L10n.text("reminders.spike_detail", currency.symbol + String(Int(currency.minimumSpikeLimit)))),
                    bar: choice(.spendSpike), system: follows(.spendSpike))
                row(L10n.text("main.notify.budget"),
                    field: Button(L10n.text("main.notify.budget_link"), action: openDeepSeek).buttonStyle(.link).font(.system(size: 12.5)),
                    bar: choice(.budget), system: follows(.budget))
            }
        }
        // One card per module that reads account credits, like DeepSeek's wallet: this
        // module's line and expiry reminder. One low-credits row after them covers them all.
        let creditModules = providers.filter { HarnessRegistry.descriptor(for: $0)?.reportsAccountCredits == true }
        ForEach(creditModules, id: \.self) { provider in
            MainCard(title: provider.settingsTitle) {
                CardRow(title: L10n.text("credits.reminder.low"), info: L10n.text("credits.reminder.low_info")) { creditsLowField(provider) }
                CardRow(title: L10n.text("credits.reminder.expiry_title"), info: L10n.text("credits.reminder.expiry_info")) {
                    creditsExpiryField(provider)
                }
            }
        }
        if !creditModules.isEmpty {
            MainCard(titleTrailing: quotaModules || providers.contains(.deepseek) ? nil : AnyView(columns)) {
                row(L10n.text("main.notify.low_credits"), note: L10n.text("main.notify.low_credits_note"),
                    bar: choice(.lowCredits), system: follows(.lowCredits))
            }
        }
    }

    private var columns: some View {
        HStack(spacing: 0) {
            Text(L10n.text("main.notify.bar")).frame(width: Self.column)
            Text(L10n.text("settings.system_notifications")).frame(width: Self.column)
        }
        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
    }

    private func row(_ title: String, note: String? = nil, bar: Cell, system: Cell) -> some View {
        row(title, note: note, field: EmptyView(), bar: bar, system: system)
    }

    private func row<Field: View>(_ title: String, note: String? = nil, field: Field, bar: Cell, system: Cell) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(title).font(.system(size: 13))
                if let note { Text(note).font(.system(size: 11.5)).foregroundStyle(.secondary) }
                field
            }
            Spacer(minLength: 8)
            cell(bar).frame(width: Self.column)
            cell(system).frame(width: Self.column)
        }
    }

    @ViewBuilder private func cell(_ cell: Cell) -> some View {
        switch cell {
        case .none:
            Text("—").foregroundStyle(.tertiary).accessibilityLabel(L10n.text("main.notify.unavailable"))
        case .choice(let binding, let label):
            Toggle(label, isOn: binding).labelsHidden().toggleStyle(.checkbox)
        case .follows(let on, let label):
            Toggle(label, isOn: .constant(on)).labelsHidden().toggleStyle(.checkbox).disabled(true)
                .help(L10n.text("main.notify.follows"))
        }
    }

    /// Which warnings the bar shows is chosen here; Collapsed Bar › Warnings
    /// keeps how they look and links back.
    private func choice(_ warning: CompactIslandLayout.Warning) -> Cell {
        .choice(warningBinding(warning), warning.label + " · " + L10n.text("main.notify.bar"))
    }

    /// DeepSeek's notifications go out only while its collapsed-bar warning is on.
    private func follows(_ warning: CompactIslandLayout.Warning) -> Cell {
        .follows(system && warningBinding(warning).wrappedValue, warning.label + " · " + L10n.text("settings.system_notifications"))
    }

    /// Turning a warning on also brings the warnings slot back if it was removed
    /// from the bar, so this checkbox alone decides what shows.
    private func warningBinding(_ warning: CompactIslandLayout.Warning) -> Binding<Bool> {
        Binding(get: { layout.warnings.contains(warning) && layout.components.contains(.warnings) },
            set: { layout.setWarning(warning, on: $0) })
    }

    /// An empty field follows the rules; its placeholder shows the amount they give now.
    /// Empty follows a tenth of the month's credits, shown as the prompt once read.
    private func creditsLowField(_ provider: AgentProvider) -> some View {
        let settings = credits(provider)
        let automatic = model.harnessAccount(provider)?.reading?.lowLine(HarnessCreditsSettings(lowCredits: nil))
        return HStack(spacing: 4) {
            TextField(L10n.text("credits.reminder.low"), value: Binding(get: { settings.wrappedValue.lowCredits }, set: { value in
                settings.wrappedValue.lowCredits = value.flatMap { $0.isFinite && (0...HarnessCreditsSettings.lowCreditsLimit).contains($0) ? $0 : nil }
            }), format: .number.precision(.fractionLength(0...1)),
                prompt: Text(automatic.map { L10n.text("reminders.amount_auto", HarnessAccountCredits.compactAmount($0)) } ?? ""))
                .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 84).labelsHidden()
            Text(L10n.text("credits.reminder.low_unit")).foregroundStyle(.secondary)
        }
        .font(.system(size: 12))
    }

    /// Days ahead, 1 to 30, and the switch; the dial turns orange that early too.
    private func creditsExpiryField(_ provider: AgentProvider) -> some View {
        let settings = credits(provider)
        let range = HarnessCreditsSettings.expiryDayRange
        return HStack(spacing: 6) {
            TextField(L10n.text("credits.reminder.expiry_title"), value: Binding(get: { settings.wrappedValue.expiryDays }, set: { value in
                settings.wrappedValue.expiryDays = min(range.upperBound, max(range.lowerBound, value))
            }), format: .number)
                .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 44).labelsHidden()
            Text(L10n.text("credits.reminder.days_within")).foregroundStyle(.secondary)
            Toggle(L10n.text("credits.reminder.expiry_title"), isOn: Binding(get: { settings.wrappedValue.expiryReminder },
                set: { settings.wrappedValue.expiryReminder = $0 })).labelsHidden().toggleStyle(.switch)
        }
        .font(.system(size: 12))
    }

    private var resetLeadField: some View {
        let range = ResetExpiryReminder.leadDayRange
        return HStack(spacing: 6) {
            TextField(L10n.text("main.notify.reset_lead"), value: Binding(get: { model.resetExpiryLeadDays }, set: { value in
                model.setResetExpiryLeadDays(min(range.upperBound, max(range.lowerBound, value)))
            }), format: .number)
                .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 44).labelsHidden()
            Text(L10n.text("credits.reminder.days_within")).foregroundStyle(.secondary)
        }
        .font(.system(size: 12))
    }

    private func amountField(_ value: Binding<Double?>, label: String, automatic: Double) -> some View {
        let shown = automatic.rounded() == automatic || automatic >= 100 ? String(Int(automatic.rounded())) : String(format: "%.1f", automatic)
        return HStack(spacing: 3) {
            Text(model.deepseekCurrency.symbol).foregroundStyle(.secondary)
            TextField(label, value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }),
                      format: .number.precision(.fractionLength(0...2)), prompt: Text(L10n.text("reminders.amount_auto", shown)))
                .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 76).labelsHidden().id(model.deepseekCurrency)
        }
        .font(.system(size: 12))
    }
}

/// About Pacer: What's New under the version card with updates, or Help.
/// A check under way, an update to install or a check that failed opens What's New.
struct SettingsAboutPane: View {
    @ObservedObject var updater: AppUpdater
    @Binding var automaticallyChecks: Bool
    @ObservedObject var launchAtLogin: LaunchAtLoginPreference
    let onShowWelcome: () -> Void
    /// Turns the window to the page a highlight introduces.
    let openPane: (SettingsDestination) -> Void
    @State private var tab = AboutTab.load()

    var body: some View {
        MainSegmented(options: AboutTab.allCases.map { ($0, $0.title) }, selection: $tab, label: L10n.text("main.pane.about"))
            .onChange(of: tab) { _, value in UserDefaults.standard.set(value.rawValue, forKey: AboutTab.defaultsKey) }
            .onAppear { if AboutTab.showsUpdate(updater.flow) { tab = .whatsNew } }
            .onChange(of: updater.flow) { old, new in if AboutTab.turnsToWhatsNew(from: old, to: new) { tab = .whatsNew } }
        switch tab {
        case .whatsNew:
            // The version and its update check sit with the release notes, so Help fits without scrolling.
            UpdateSettingsView(updater: updater, automaticallyChecks: $automaticallyChecks)
            SettingsWhatsNewPane(launchAtLogin: launchAtLogin, openPane: openPane)
        case .help: SettingsHelpPane(onShowWelcome: onShowWelcome, openPane: openPane)
        }
    }
}
