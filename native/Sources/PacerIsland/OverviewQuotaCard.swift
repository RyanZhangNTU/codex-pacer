import PacerCore
import SwiftUI

/// What is left of every service, a row each: its quota windows against an
/// even pace, a wallet or the month's credits. A row opens the service's page.
struct OverviewQuotaCard: View {
    @ObservedObject var model: IslandModel
    /// How much of each weekly quota today has used.
    var today: [AgentProvider: Double] = [:]
    let open: (AgentProvider) -> Void

    var body: some View {
        let providers = model.enabledProviders
        // A service with only a weekly window keeps it below the others' weekly ones.
        let short = providers.contains { model.dashboardQuota(provider: $0, period: .fiveHour).remainingPercent != nil }
        VStack(spacing: 0) {
            ForEach(providers, id: \.self) { provider in
                if provider != providers.first { Rectangle().fill(MainPalette.separator).frame(height: 1).padding(.leading, 16) }
                row(provider, short: short)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .mainCardSurface(radius: 14)
    }

    @ViewBuilder private func row(_ provider: AgentProvider, short: Bool) -> some View {
        if provider == .deepseek {
            OverviewWalletRow(model: model) { open(provider) }
        } else if HarnessRegistry.descriptor(for: provider)?.reportsAccountCredits == true, let account = model.harnessAccount(provider) {
            OverviewCreditsRow(connection: account, settings: model.creditSettings(provider), now: model.now, problem: problem(provider)) { open(provider) }
        } else {
            OverviewWindowsRow(model: model, provider: provider, short: short, today: today[provider], problem: problem(provider)) { open(provider) }
        }
    }

    private func problem(_ provider: AgentProvider) -> String? {
        guard model.localHarnessDescriptors.contains(where: { $0.id == provider }) else { return nil }
        return switch model.localHarnessStatus(provider) {
        case .incompatible: L10n.text("harness.incompatible")
        case .unavailable: L10n.text("harness.unavailable")
        case .missing where !model.providerDetected(provider): L10n.text("harness.missing")
        default: nil
        }
    }
}

/// One service: its name, then its readings in equal columns.
struct OverviewQuotaRow<Content: View>: View {
    let provider: AgentProvider
    var note: String?
    var noteWarns = false
    var stale = false
    var problem: String?
    let open: () -> Void
    @ViewBuilder var content: Content
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 20) {
            HStack(spacing: 9) {
                ProviderAppIcon(provider: provider, size: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.displayName).font(.system(size: 13, weight: .semibold))
                    if let note { Text(note).foregroundStyle(noteWarns ? MainPalette.attention : .secondary) }
                    if stale { Text(L10n.text("common.not_updated")).foregroundStyle(MainPalette.attention) }
                }
            }.frame(width: 112, alignment: .leading)
            VStack(alignment: .leading, spacing: 8) {
                content
                if let problem {
                    Text(problem).foregroundStyle(MainPalette.attention).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary).padding(.leading, -8)
        }
        .font(.system(size: 11)).monospacedDigit().lineLimit(1)
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(Color.primary.opacity(hovered ? 0.03 : 0))
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(provider.displayName)
        .accessibilityAction(named: L10n.text("main.overview.details"), open)
    }
}

/// A name, a number and how much of it is left, with a tick where an even
/// pace would be.
struct OverviewMeter: View {
    let label, value: String
    var fraction: Double?
    var even: Double?
    var tint: Color = .secondary
    var caption: String?
    var trailing: String?
    /// Takes the trailing text's place.
    var warning: String?
    var tone: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(value).font(.system(size: 15, weight: .semibold, design: .rounded)).foregroundStyle(tone)
            }
            if let fraction {
                GeometryReader { geo in
                    Capsule().fill(Color.primary.opacity(0.08)).overlay(alignment: .leading) {
                        Capsule().fill(tint).frame(width: geo.size.width * min(1, max(0, fraction)))
                    }.overlay(alignment: .leading) {
                        if let even {
                            Capsule().fill(Color.primary.opacity(0.65)).frame(width: 2, height: 11)
                                .offset(x: max(0, min(geo.size.width - 2, geo.size.width * even - 1)))
                        }
                    }
                }.frame(height: 6).padding(.vertical, 1).accessibilityHidden(true)
            }
            if caption != nil || trailing != nil || warning != nil {
                HStack(spacing: 8) {
                    if let caption { Text(caption) }
                    Spacer(minLength: 0)
                    if let warning { Text(warning).foregroundStyle(MainPalette.attention) } else if let trailing { Text(trailing) }
                }.foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }
}

/// What is wrong with a reading, and the buttons that help.
struct OverviewQuotaProblem<Buttons: View>: View {
    let message: String?
    let attention: Bool
    @ViewBuilder var buttons: Buttons

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                if let message { text(message).fixedSize(); Spacer(minLength: 8) }
                buttons
            }
            VStack(alignment: .leading, spacing: 8) {
                if let message { text(message).lineLimit(nil).fixedSize(horizontal: false, vertical: true) }
                HStack(spacing: 6) { buttons }
            }
        }
    }
    private func text(_ message: String) -> some View {
        Text(message).font(.system(size: 12)).foregroundStyle(attention ? MainPalette.attention : .secondary)
    }
}

private struct OverviewWindowsRow: View {
    @ObservedObject var model: IslandModel
    let provider: AgentProvider
    let short: Bool
    let today: Double?
    let problem: String?
    let open: () -> Void

    var body: some View {
        let readings = [QuotaDashboardPresentation.Period.fiveHour, .weekly].map { model.dashboardQuota(provider: provider, period: $0) }
            .filter { $0.window != nil && $0.remainingPercent != nil }
        let status = QuotaConnectionPresentation(provider: provider, snapshot: model.providerQuota(provider),
                                                 error: model.providerQuotaError(provider), refreshing: model.providerRefreshing(provider))
        let group = provider.quotaGroups.flatMap { groups in model.fullQuota(provider) == nil ? nil : groups.name(model.selectedGroup(provider, groups)) }
        OverviewQuotaRow(provider: provider, note: group, stale: status.state == .hidden && readings.contains { $0.availability == .stale },
                         problem: problem, open: open) {
            if !readings.isEmpty {
                HStack(alignment: .top, spacing: 20) {
                    if short, readings.first?.period == .weekly { Color.clear.frame(maxWidth: .infinity, maxHeight: 0) }
                    ForEach(readings, id: \.period) { reading($0) }
                    if short, readings.last?.period == .fiveHour { Color.clear.frame(maxWidth: .infinity, maxHeight: 0) }
                }
            }
            if status.state != .hidden {
                OverviewQuotaProblem(message: status.message, attention: status.state == .error) {
                    if status.state != .loading { buttons(status) }
                }
            }
        }
    }

    private func reading(_ reading: QuotaDashboardPresentation.Reading) -> some View {
        let plain = reading.window.map { QuotaDashboardPresentation.LegacyWindow(window: $0, allowPace: true, now: model.now) }
        let used = reading.period == .weekly ? today.flatMap { $0 >= 0.5 ? L10n.text("overview.used_today", HistoryFormat.percent($0.rounded())) : nil } : nil
        return OverviewMeter(label: reading.period.accessibilityLabel, value: reading.valueText + "%",
                             fraction: reading.remainingPercent.map { $0 / 100 }, even: reading.remainingTimePercent.map { $0 / 100 },
                             tint: HistoryPalette.service(provider), caption: plain?.countdown, trailing: used,
                             warning: reading.projectionWarns ? reading.projectionInline : nil,
                             tone: reading.availability == .stale ? .secondary : .primary)
    }

    @ViewBuilder private func buttons(_ status: QuotaConnectionPresentation) -> some View {
        if status.state == .error, provider == .claude, model.claudeConnectionNeeded {
            Button(L10n.text(model.claudeConnectionActionTitleKey)) { model.connectClaudeQuota() }
                .buttonStyle(.mainProminent).disabled(model.providerRefreshing(provider)).fixedSize()
        }
        ForEach(status.actions, id: \.kind) { action in
            Button(action.title) {
                if action.kind == .retry { model.retryQuotaConnection(for: provider) } else { model.openSettings(for: provider) }
            }.buttonStyle(.main).disabled(!action.enabled).fixedSize()
        }
    }
}

private struct OverviewWalletRow: View {
    @ObservedObject var model: IslandModel
    let open: () -> Void

    var body: some View {
        let wallet = model.deepseekWallet, dial = DeepSeekDialPresentation(wallet: wallet, at: model.now)
        let status = DeepSeekBalanceStatusPresentation(error: model.deepseekBalanceError, refreshing: model.deepseekRefreshing)
        let budgets = [wallet.daily, wallet.weekly].compactMap { $0 }.map { DeepSeekSoloPresentation.budget($0, at: model.now) }
        let balance = wallet.balance.map { DeepSeekDialPresentation.amount($0.total) }
        // Two budgets take both columns, below the other services' windows.
        let full = budgets.count > 1
        OverviewQuotaRow(provider: .deepseek, note: full ? balance.map { L10n.text("overview.balance_note", $0) } : nil,
                         noteWarns: wallet.state == .low || wallet.state == .exhausted, stale: status == nil && dial.staleCaption, open: open) {
            HStack(alignment: .top, spacing: 20) {
                if let balance, !full {
                    OverviewMeter(label: L10n.text("overview.balance"), value: balance, caption: caption(wallet, dial), tone: tone(wallet.state))
                }
                if budgets.isEmpty {
                    OverviewMeter(label: L10n.text("deepseek.group.today"), value: DeepSeekDialPresentation.amount(wallet.todayTotal))
                }
                ForEach(budgets, id: \.kind) { budget in
                    OverviewMeter(label: L10n.text(budget.kind == DeepSeekBudgetPeriod.Kind.day.rawValue ? "deepseek.budget.daily" : "deepseek.budget.weekly"),
                                  value: budget.whole + budget.cents, fraction: budget.fraction, even: budget.timeFraction,
                                  tint: HistoryPalette.service(.deepseek), caption: budget.spentText,
                                  trailing: L10n.text("deepseek.resets_in", budget.countdown),
                                  warning: budget.projectionWarns ? budget.projectionText : nil,
                                  tone: budget.exceeded ? MainPalette.attention : .primary)
                }
            }
            if let status {
                OverviewQuotaProblem(message: status.message, attention: status.tone == .attention) {
                    if status.actions.isEmpty {
                        Button(L10n.text("common.open_settings")) { model.openSettings(for: .deepseek) }.buttonStyle(.main).fixedSize()
                    }
                    ForEach(status.actions, id: \.kind) { action in
                        Button(action.title) {
                            if action.kind == .retry { model.refreshDeepSeekBalance(force: true) } else { model.openSettings(for: .deepseek) }
                        }.buttonStyle(.main).disabled(!action.enabled).fixedSize()
                    }
                }
            }
        }
    }
    /// How long it lasts, unless the balance is used up or old.
    private func caption(_ wallet: DeepSeekWallet, _ dial: DeepSeekDialPresentation) -> String? {
        switch wallet.state {
        case .exhausted, .stale: dial.subtitle
        default: wallet.runwayDays == nil ? nil : L10n.text("overview.runway", dial.subtitle)
        }
    }
    private func tone(_ state: DeepSeekWallet.State) -> Color {
        switch state {
        case .low, .exhausted: MainPalette.attention
        case .stale, .disconnected: .secondary
        case .normal: .primary
        }
    }
}

private struct OverviewCreditsRow: View {
    @ObservedObject var connection: HarnessAccountConnection
    let settings: HarnessCreditsSettings
    let now: Date
    let problem: String?
    let open: () -> Void

    var body: some View {
        let credits = HarnessCreditsPresentation(credits: connection.credits, settings: settings, now: now)
        OverviewQuotaRow(provider: connection.provider, stale: credits != nil && connection.state == .unavailable, problem: problem, open: open) {
            if let credits {
                // The month's and the extra ones; the total that follows has its place on the quota page.
                let lines = credits.lines.count > 1 ? Array(credits.lines.dropLast()) : credits.lines
                HStack(alignment: .top, spacing: 20) {
                    ForEach(lines.indices, id: \.self) { i in
                        OverviewMeter(label: lines[i].label, value: lines[i].value, fraction: i == 0 ? credits.dial.fraction : nil,
                                      tint: HistoryPalette.service(connection.provider), caption: lines[i].warns ? nil : lines[i].detail,
                                      warning: lines[i].warns ? lines[i].detail : nil)
                    }
                }
            } else {
                OverviewQuotaProblem(message: L10n.text("harness.account." + (connection.busy ? "reading" : connection.state == .unavailable ? "unavailable" : "sign_in")),
                                     attention: false) {
                    if !connection.signedIn {
                        Button(L10n.text("welcome.module.sign_in")) { connection.connect() }.buttonStyle(.main).disabled(connection.busy).fixedSize()
                    }
                }
            }
        }
    }
}
