import PacerCore
import SwiftUI

/// What is left of every service, side by side: a ring around the service's
/// icon for each quota window, a wallet or the month's credits as an amount. A
/// reading opens the service's page; what can't be read says so below.
struct OverviewQuotaCard: View {
    @ObservedObject var model: IslandModel
    let open: (AgentProvider) -> Void
    private typealias Reading = OverviewQuotaReading.Value

    var body: some View {
        let providers = model.enabledProviders
        VStack(spacing: 0) {
            OverviewEvenColumns {
                ForEach(providers, id: \.self) { provider in
                    if let account = account(provider) {
                        OverviewCredits(connection: account, settings: model.creditSettings(provider), now: model.now) { open(provider) }
                    } else {
                        ForEach(provider == .deepseek ? wallet : windows(provider)) { value in OverviewQuotaReading(value: value) { open(provider) } }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            ForEach(providers, id: \.self) { provider in
                if let account = account(provider) { OverviewCreditsNote(connection: account) }
                else if provider == .deepseek { walletNote }
                else { windowsNote(provider) }
                if let problem = problem(provider) { OverviewQuotaNote(provider: provider, message: problem, attention: true) {} }
            }
        }
        .mainCardSurface(radius: 14)
    }

    private func account(_ provider: AgentProvider) -> HarnessAccountConnection? {
        HarnessRegistry.descriptor(for: provider)?.reportsAccountCredits == true ? model.harnessAccount(provider) : nil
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

    // MARK: Quota windows

    private func windows(_ provider: AgentProvider) -> [Reading] {
        let group = provider.quotaGroups.flatMap { groups in model.fullQuota(provider) == nil ? nil : groups.name(model.selectedGroup(provider, groups)) }
        return [QuotaDashboardPresentation.Period.fiveHour, .weekly].compactMap { period in
            let reading = model.dashboardQuota(provider: provider, period: period)
            guard let window = reading.window, reading.remainingPercent != nil else { return nil }
            let stale = reading.availability == .stale
            let left = QuotaDashboardPresentation.LegacyWindow(window: window, allowPace: true, now: model.now).countdown
            return Reading(id: provider.rawValue + period.rawValue, provider: provider, value: reading.valueText + "%",
                           label: [L10n.text(period == .fiveHour ? "settings.window_five_hour" : "settings.window_weekly"), group].compactMap { $0 }.joined(separator: " · "),
                           caption: stale ? L10n.text("common.not_updated") : reading.projectionWarns ? reading.projectionInline ?? left : left,
                           warns: !stale && reading.projectionWarns, dimmed: stale,
                           fraction: reading.remainingPercent.map { $0 / 100 }, even: stale ? nil : reading.remainingTimePercent.map { $0 / 100 })
        }
    }

    @ViewBuilder private func windowsNote(_ provider: AgentProvider) -> some View {
        let status = QuotaConnectionPresentation(provider: provider, snapshot: model.providerQuota(provider),
                                                 error: model.providerQuotaError(provider), refreshing: model.providerRefreshing(provider))
        if status.state != .hidden {
            OverviewQuotaNote(provider: provider, message: status.message, attention: status.state == .error) {
                if status.state == .error, provider == .claude, model.claudeConnectionNeeded {
                    Button(L10n.text(model.claudeConnectionActionTitleKey)) { model.connectClaudeQuota() }
                        .buttonStyle(.mainProminent).disabled(model.providerRefreshing(provider)).fixedSize()
                }
                ForEach(status.state == .loading ? [] : status.actions, id: \.kind) { action in
                    Button(action.title) {
                        if action.kind == .retry { model.retryQuotaConnection(for: provider) } else { model.openSettings(for: provider) }
                    }.buttonStyle(.main).disabled(!action.enabled).fixedSize()
                }
            }
        }
    }

    // MARK: DeepSeek

    private var wallet: [Reading] {
        let wallet = model.deepseekWallet, dial = DeepSeekDialPresentation(wallet: wallet, at: model.now)
        var values: [Reading] = []
        if let balance = wallet.balance {
            let old = wallet.state == .stale, short = wallet.state == .low || wallet.state == .exhausted
            values.append(Reading(id: "deepseek.balance", provider: .deepseek, value: DeepSeekDialPresentation.amount(balance.total, currency: wallet.currency),
                                  label: L10n.text("overview.balance"), caption: old ? L10n.text("common.not_updated") : short ? dial.subtitle : dial.todayText,
                                  warns: short && !old, dimmed: old))
        } else if model.deepseekBalanceError == nil {
            values.append(Reading(id: "deepseek.balance", provider: .deepseek, value: DeepSeekDialPresentation.amount(wallet.todayTotal, currency: wallet.currency), label: L10n.text("deepseek.group.today")))
        }
        for budget in [wallet.daily, wallet.weekly].compactMap({ $0 }).map({ DeepSeekSoloPresentation.budget($0, at: model.now) }) {
            values.append(Reading(id: "deepseek." + budget.kind, provider: .deepseek, value: budget.whole + budget.cents,
                                  label: budget.kind == "week" ? L10n.text("overview.week") : budget.label,
                                  caption: budget.exceeded ? L10n.text("deepseek.over") : budget.projectionWarns ? budget.projectionText
                                      : L10n.text("deepseek.resets_in", budget.countdown),
                                  warns: budget.projectionWarns || budget.exceeded, fraction: budget.fraction, even: budget.timeFraction))
        }
        return values
    }

    @ViewBuilder private var walletNote: some View {
        if let status = DeepSeekBalanceStatusPresentation(error: model.deepseekBalanceError, refreshing: model.deepseekRefreshing) {
            OverviewQuotaNote(provider: .deepseek, message: status.message, attention: status.tone == .attention) {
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

/// One number of a service: what is left, of what, and until when.
struct OverviewQuotaReading: View {
    struct Value: Identifiable {
        let id: String
        let provider: AgentProvider
        let value, label: String
        var caption: String?
        /// The caption needs the user's eye.
        var warns = false
        /// The number is an old one.
        var dimmed = false
        /// The part that is left, and where an even pace would be.
        var fraction, even: Double?
    }
    let value: Value
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 10) {
            OverviewQuotaRing(provider: value.provider, fraction: value.fraction, even: value.even).opacity(value.dimmed ? 0.55 : 1)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(value.value).font(.system(size: 16, weight: .semibold, design: .rounded)).foregroundStyle(value.dimmed ? .secondary : .primary).layoutPriority(1)
                    Text(value.label).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                if let caption = value.caption { Text(caption).font(.system(size: 11)).foregroundStyle(value.warns ? MainPalette.attention : .secondary) }
            }
            Spacer(minLength: 0)
        }
        .monospacedDigit().lineLimit(1)
        .padding(6).background(Color.primary.opacity(hovered ? 0.05 : 0), in: RoundedRectangle(cornerRadius: 10, style: .continuous)).padding(-6)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel([value.provider.displayName, value.label, value.value, value.caption].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
    }
}

/// The service's icon inside the part that is left; the tick is where an even
/// pace would be, as on the island. Without a limit there is only the icon.
struct OverviewQuotaRing: View {
    let provider: AgentProvider
    var fraction, even: Double?
    private static let side: CGFloat = 38, line: CGFloat = 3.5

    var body: some View {
        ZStack {
            if let fraction {
                Circle().inset(by: Self.line / 2).stroke(Color.primary.opacity(0.1), lineWidth: Self.line)
                Circle().inset(by: Self.line / 2).trim(from: 0, to: min(1, max(0, fraction)))
                    .stroke(HistoryPalette.service(provider), style: StrokeStyle(lineWidth: Self.line, lineCap: .round)).rotationEffect(.degrees(-90))
                if let even {
                    Capsule().fill(Color.primary.opacity(0.75)).frame(width: 2, height: 7).offset(y: -(Self.side - Self.line) / 2)
                        .rotationEffect(.degrees(360 * min(1, max(0, even))))
                }
            }
            ProviderAppIcon(provider: provider, size: fraction == nil ? 26 : 18)
        }
        .frame(width: Self.side, height: Self.side).accessibilityHidden(true)
    }
}

/// What is wrong with a service's reading, and the buttons that help.
struct OverviewQuotaNote<Buttons: View>: View {
    let provider: AgentProvider
    let message: String?
    let attention: Bool
    @ViewBuilder var buttons: Buttons

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(MainPalette.separator).frame(height: 1)
            HStack(spacing: 10) {
                ProviderAppIcon(provider: provider, size: 18).frame(width: 38)
                Text(message ?? provider.displayName).font(.system(size: 12)).foregroundStyle(attention ? MainPalette.attention : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                buttons
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct OverviewCredits: View {
    @ObservedObject var connection: HarnessAccountConnection
    let settings: HarnessCreditsSettings
    let now: Date
    let open: () -> Void

    var body: some View {
        // The month's credits; the extra ones have their place on the quota page.
        if let credits = HarnessCreditsPresentation(credits: connection.credits, settings: settings, now: now), let line = credits.lines.first {
            let old = connection.state == .unavailable
            OverviewQuotaReading(value: .init(id: connection.provider.rawValue, provider: connection.provider, value: credits.dial.center, label: line.label,
                                              caption: old ? L10n.text("common.not_updated") : credits.dial.top, warns: !old && credits.dial.topWarns, dimmed: old,
                                              fraction: credits.dial.fraction), open: open)
        }
    }
}

private struct OverviewCreditsNote: View {
    @ObservedObject var connection: HarnessAccountConnection
    var body: some View {
        if connection.credits == nil {
            OverviewQuotaNote(provider: connection.provider,
                              message: L10n.text("harness.account." + (connection.busy ? "reading" : connection.state == .unavailable ? "unavailable" : "sign_in")),
                              attention: false) {
                if !connection.signedIn {
                    Button(L10n.text("welcome.module.sign_in")) { connection.connect() }.buttonStyle(.main).disabled(connection.busy).fixedSize()
                }
            }
        }
    }
}

/// Columns of one width, as many as fit; a second line is as full as the first
/// where that is possible.
struct OverviewEvenColumns: Layout {
    var minimum: CGFloat = 148
    var spacing: CGFloat = 14
    var lineSpacing: CGFloat = 16

    static func columns(_ count: Int, width: CGFloat, minimum: CGFloat, spacing: CGFloat) -> Int {
        guard count > 0 else { return 1 }
        let fit = max(1, Int((width + spacing) / (minimum + spacing))), lines = (count + fit - 1) / fit
        return (count + lines - 1) / lines
    }
    private func grid(_ subviews: Subviews, _ width: CGFloat) -> (columns: Int, cell: CGFloat, heights: [CGFloat]) {
        let columns = Self.columns(subviews.count, width: width, minimum: minimum, spacing: spacing)
        let cell = max(0, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        let heights = stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews[start..<min(start + columns, subviews.count)].map { $0.sizeThatFits(.init(width: cell, height: nil)).height }.max() ?? 0
        }
        return (columns, cell, heights)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 600, heights = grid(subviews, width).heights
        return CGSize(width: width, height: heights.reduce(0, +) + lineSpacing * CGFloat(max(0, heights.count - 1)))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let grid = grid(subviews, bounds.width)
        var y = bounds.minY
        for (line, height) in grid.heights.enumerated() {
            for (column, i) in (line * grid.columns..<min((line + 1) * grid.columns, subviews.count)).enumerated() {
                subviews[i].place(at: CGPoint(x: bounds.minX + CGFloat(column) * (grid.cell + spacing), y: y + height / 2), anchor: .leading,
                                  proposal: .init(width: grid.cell, height: height))
            }
            y += height + lineSpacing
        }
    }
}
