import AppKit
import PacerCore
import SwiftUI

enum WelcomeMotion {
    static let fade = Animation.easeInOut(duration: 0.4)
    /// A page fades out before the next fades in, so two layouts never show
    /// through each other.
    static let page = AnyTransition.asymmetric(
        insertion: .opacity.animation(.easeOut(duration: 0.24).delay(0.16)),
        removal: .opacity.animation(.easeIn(duration: 0.16)))
}

struct WelcomeView: View {
    @Environment(\.pacerAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    static let size = CGSize(width: 720, height: 580)
    enum Step: Int, CaseIterable { case welcome, readTask, mode, services, finish }

    @ObservedObject var model: IslandModel
    @ObservedObject var notificationPreference: SystemNotificationPreference
    @ObservedObject var launchAtLogin: LaunchAtLoginPreference
    let onOpenSettings: (SettingsDestination) -> Void
    let onDone: () -> Void
    var startStep = Step.welcome
    @State private var chosenStep: Step?
    private var step: Step { chosenStep ?? startStep }

    @State private var modules = ProviderModules.load()
    @State private var showsMoreModules = false
    @State private var openFinishNote: String?
    @AppStorage(IslandModel.claudeProgressRingKey) private var claudeRing = true
    @AppStorage(IslandModel.codexProgressRingKey) private var codexRing = true
    @AppStorage(IslandModel.deepseekProgressRingKey) private var deepseekRing = true
    @AppStorage("islandDisplayMode") private var displayModeValue = ""

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                page(step).id(step).transition(WelcomeMotion.page)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .clipped()
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(MainPalette.page)
        .environment(\.locale, L10n.locale)
    }

    @ViewBuilder private func page(_ step: Step) -> some View {
        switch step {
        case .welcome: WelcomeOverviewPage()
        case .readTask: WelcomeReadTaskPage()
        case .mode: modePage
        case .services: servicesPage
        case .finish: finishPage
        }
    }

    private var modePage: some View {
        ScrollView {
            VStack(spacing: 0) {
                WelcomePageTitle(key: "welcome.placement.title")
                HStack(alignment: .top, spacing: Self.modeSpacing) {
                    modeCard(mode: .notch, title: L10n.text("settings.notch"),
                             detail: L10n.text("welcome.placement.island_detail"))
                    modeCard(mode: .floating, title: L10n.text("appearance.free_move"),
                             detail: L10n.text("welcome.placement.free_detail"))
                    modeCard(mode: .menuBar, title: L10n.text("appearance.menu_bar"),
                             detail: L10n.text("welcome.placement.menu_bar_detail"))
                }
                .fixedSize(horizontal: false, vertical: true).padding(.top, 18)

                if isMenuBarNow {
                    Text(L10n.text("welcome.placement.menu_bar_layout"))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 12)
                }

                MainCard {
                    ForEach(CollapseExpandRow.shown(menuBar: isMenuBarNow, welcome: true), id: \.self) {
                        CollapseExpandControl(model: model, row: $0, canHide: canHide)
                    }
                    CardToggle(title: L10n.text("main.notify.alert_sound"), info: L10n.text("main.notify.alert_sound_info"),
                               isOn: $model.taskAlertSound)
                    if isMenuBarNow && model.menuBarItemVisible == false { MenuBarVisibilityWarning() }
                }
                .padding(.top, 14)
                .animation(WelcomeMotion.fade, value: canHide)
                .animation(WelcomeMotion.fade, value: isMenuBarNow)
                .animation(WelcomeMotion.fade, value: model.islandHideMode)
                .animation(WelcomeMotion.fade, value: model.expandMode)
            }
            .padding(.horizontal, Self.pageMargin).padding(.top, 34).padding(.bottom, 12)
        }
    }

    private static let pageMargin: CGFloat = 32
    private static let modeSpacing: CGFloat = 14
    private static let modePadding: CGFloat = 12

    /// Whether the island hangs from the top edge now: a choice of Notch, or
    /// a notched display before any choice.
    private var attachesNow: Bool {
        _ = displayModeValue
        return model.displayMode.layout(safeAreaTop: model.screenNotchSize.height,
                                        hardwareNotchWidth: model.screenNotchSize.width, size: CompactBarSize.load(from: model.defaults)).attached
    }

    private var isMenuBarNow: Bool {
        _ = displayModeValue
        return model.displayMode == .menuBar
    }

    private var currentPlacementMode: WelcomePlacementPreview.Mode {
        isMenuBarNow ? .menuBar : attachesNow ? .notch : .floating
    }

    /// As in Settings: the top centre, or a moved island resting against a screen edge.
    private var canHide: Bool { !isMenuBarNow && (attachesNow || model.dockedEdge != nil) }

    private func chooseMode(_ mode: WelcomePlacementPreview.Mode) {
        switch mode {
        case .notch:
            IslandDisplayMode.notch.save(to: model.defaults)
        case .floating:
            // Free Move starts where Appearance would: the saved spot, or a
            // corner when the island leaves the notch.
            IslandPosition.custom(saved: IslandPosition.saved(in: model.defaults), attached: attachesNow).save(to: model.defaults)
            IslandDisplayMode.floating.save(to: model.defaults)
        case .menuBar:
            model.useMenuBar()
            return
        }
        model.applySettings(sourceChanged: false)
    }

    private func modeCard(mode: WelcomePlacementPreview.Mode, title: String, detail: String) -> some View {
        let selected = currentPlacementMode == mode
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Button { withAnimation(WelcomeMotion.fade) { chooseMode(mode) } } label: {
            VStack(alignment: .leading, spacing: 0) {
                WelcomePlacementPreview(mode: mode, model: model)
                HStack(spacing: 8) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    Spacer(minLength: 4)
                    ZStack {
                        Image(systemName: "circle").foregroundStyle(Color.secondary.opacity(0.5)).opacity(selected ? 0 : 1)
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(accent).opacity(selected ? 1 : 0)
                    }
                    .font(.system(size: 17)).accessibilityHidden(true)
                }
                .padding(.top, 12)
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 3)
            }
            .padding(Self.modePadding).padding(.bottom, 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(MainPalette.card, in: shape)
            .overlay(shape.strokeBorder(selected ? accent : MainPalette.cardBorder, lineWidth: selected ? 2 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private var servicesPage: some View {
        let library = model.moduleLibrary(modules)
        let missing = library.notFound
        return ScrollView {
            VStack(spacing: 0) {
                WelcomePageTitle(key: "main.welcome.services_title")
                if !library.found.isEmpty {
                    moduleCards(library.found.map(\.provider)).padding(.top, 20)
                }
                if !missing.isEmpty {
                    Button {
                        withAnimation(WelcomeMotion.fade) { showsMoreModules.toggle() }
                    } label: {
                        HStack(spacing: 5) {
                            Text(L10n.text(showsMoreModules ? "welcome.modules.less" : "welcome.modules.more", missing.count))
                                .id(showsMoreModules).transition(.opacity)
                            ZStack {
                                if reduceMotion {
                                    Image(systemName: "chevron.down").opacity(showsMoreModules ? 0 : 1)
                                    Image(systemName: "chevron.up").opacity(showsMoreModules ? 1 : 0)
                                } else {
                                    Image(systemName: "chevron.down").rotationEffect(.degrees(showsMoreModules ? 180 : 0))
                                }
                            }
                            .font(.system(size: 10, weight: .semibold)).accessibilityHidden(true)
                        }
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(L10n.text(showsMoreModules ? "main.info_shown" : "main.info_hidden"))
                    .padding(.top, 16)
                    if showsMoreModules {
                        moduleCards(missing.map(\.provider)).padding(.top, 14).transition(.opacity)
                    }
                }
            }
            .padding(.horizontal, Self.pageMargin).padding(.top, 34).padding(.bottom, 16)
            .animation(WelcomeMotion.fade, value: library)
        }
    }

    private func moduleCards(_ providers: [AgentProvider]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 3), spacing: 12) {
            ForEach(providers, id: \.self) { moduleCard($0) }
        }
    }

    private var finishPage: some View {
        ScrollView {
            finishContent(codex: moduleEnabled(.codex)).padding(.bottom, 16)
        }
    }

    private func finishContent(codex: Bool) -> some View {
        VStack(spacing: 12) {
            WelcomePageTitle(key: "main.welcome.finish_title").padding(.bottom, 6)
            if codex {
                CodexSetupCard(model: model, welcome: true)
                    .animation(WelcomeMotion.fade, value: model.codexHookStatus)
            }
            MainCard {
                VStack(alignment: .leading, spacing: 10) {
                    WelcomeChoiceRow(symbol: "circle.dashed", tint: Color(red: 0.19, green: 0.69, blue: 0.78),
                                     titleKey: "main.claude.ring", info: L10n.text("main.welcome.ring_info"), openNote: $openFinishNote) {
                        Toggle(L10n.text("main.claude.ring"), isOn: ringsBinding).labelsHidden().toggleStyle(.switch)
                    }
                    if ringsBinding.wrappedValue { progressNote.transition(.opacity) }
                }
                WelcomeChoiceRow(symbol: SettingsPane.notifications.tileSymbol, tint: SettingsPane.notifications.tint,
                                 titleKey: "settings.system_notifications", info: L10n.text("main.welcome.notifications_info"),
                                 problem: notificationPreference.denied ? L10n.text("settings.notification_denied") : nil,
                                 openNote: $openFinishNote) {
                    Toggle(L10n.text("settings.system_notifications"), isOn: Binding(get: { notificationPreference.enabled },
                        set: { notificationPreference.setEnabled($0) })).labelsHidden().toggleStyle(.switch)
                }
                WelcomeChoiceRow(symbol: "power", tint: Color(red: 0.2, green: 0.74, blue: 0.4),
                                 titleKey: "settings.open_at_login", info: L10n.text("main.welcome.login_info"),
                                 problem: launchAtLogin.failure ?? (launchAtLogin.needsApproval ? L10n.text("settings.login_item_approval") : nil),
                                 openNote: $openFinishNote) {
                    Toggle(L10n.text("settings.open_at_login"), isOn: Binding(get: { launchAtLogin.enabled },
                        set: { launchAtLogin.setEnabled($0) })).labelsHidden().toggleStyle(.switch)
                }
                WelcomeChoiceRow(symbol: SettingsPane.layout.tileSymbol, tint: SettingsPane.layout.tint,
                                 titleKey: "welcome.layout.title", info: L10n.text("main.welcome.layout_info"), openNote: $openFinishNote) {
                    Button(L10n.text("welcome.go")) { onOpenSettings(.editor(.collapsedBar)) }.buttonStyle(MainButtonStyle(height: 26))
                }
            }
            .animation(WelcomeMotion.fade, value: ringsBinding.wrappedValue)
        }
        .frame(width: 600)
        .padding(.top, 34)
    }

    /// The apps that still need the user to trust Pacer's tool, and the way to their page.
    @ViewBuilder private var progressNote: some View {
        let modules = model.progressOnboardingModules
        if let first = modules.first, let note = HarnessProgressGuide.onboardingNote(names: modules.map(\.displayName)) {
            HStack(spacing: 10) {
                ProviderAppIcon(provider: first, size: 18)
                Text(note).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(L10n.text("progress_guide.onboarding.action")) { onOpenSettings(.page(SettingsPane(provider: first))) }
                    .buttonStyle(MainButtonStyle(height: 26))
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(MainPalette.attention.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.leading, 40)
        }
    }

    /// One switch for every service's ring; Settings keeps one per service.
    private var ringsBinding: Binding<Bool> {
        let local = model.localHarnessDescriptors.filter(\.hasTaskProgress).map(\.id)
        return Binding(get: { claudeRing || codexRing || deepseekRing || local.contains(where: model.showsHarnessProgress) }, set: { value in
            claudeRing = value; codexRing = value; deepseekRing = value
            UserDefaults.standard.set(value ? [] : local.map(\.rawValue).sorted(), forKey: IslandModel.disabledHarnessProgressKey)
            model.applySettings(sourceChanged: false)
            model.refreshProgressPresentation()
        })
    }

    // MARK: Services

    private func moduleEnabled(_ provider: AgentProvider) -> Bool {
        switch modules.mode(for: provider) {
        case .automatic: model.providerDetected(provider)
        case .enabled: true
        case .disabled: false
        }
    }

    /// The same explicit choice as the module switch in Settings.
    private func setModule(_ provider: AgentProvider, enabled: Bool) {
        modules.setMode(enabled ? .enabled : .disabled, for: provider)
        modules.save()
        model.applySettings(sourceChanged: false)
    }

    private func moduleCard(_ provider: AgentProvider) -> some View {
        let enabled = moduleEnabled(provider)
        let status = moduleStatus(provider, enabled: enabled)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                ProviderAppIcon(provider: provider, size: 40)
                    .saturation(enabled ? 1 : 0).opacity(enabled ? 1 : 0.5)
                Spacer()
                Toggle(provider.settingsTitle, isOn: Binding(get: { enabled }, set: { value in withAnimation(WelcomeMotion.fade) { setModule(provider, enabled: value) } }))
                    .labelsHidden().toggleStyle(.switch)
            }
            Text(provider.settingsTitle).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(enabled ? .primary : .secondary).padding(.top, 12)
            statusLabel(status).id(status.text).transition(.opacity).padding(.top, 4)
            Spacer(minLength: 12)
            // Every card keeps the action's place, so the buttons line up.
            statusAction(status, provider: provider).id(status.action?.title).transition(.opacity).frame(height: 26, alignment: .leading)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 168, alignment: .topLeading)
        .mainCardSurface(radius: 14)
        .animation(WelcomeMotion.fade, value: status.text)
    }

    private func statusLabel(_ status: ModuleStatus) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if status.ready {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(MainPalette.positive).accessibilityHidden(true)
            }
            Text(status.text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11.5))
    }

    /// Connecting is what the card is waiting for, so it takes the provider's
    /// color; Settings for a missing install stays an ordinary button.
    @ViewBuilder private func statusAction(_ status: ModuleStatus, provider: AgentProvider) -> some View {
        if let action = status.action {
            if action.connects {
                Button(action.title, action: action.perform)
                    .buttonStyle(MainButtonStyle(prominent: true, height: 26, fill: provider.shade(light: false), label: Color.black.opacity(0.8)))
            } else {
                Button(action.title, action: action.perform).buttonStyle(MainButtonStyle(height: 26))
            }
        }
    }

    private struct ModuleStatus {
        var text: String
        var ready = false
        var action: (title: String, connects: Bool, perform: () -> Void)?
    }

    /// Mirrors the module and Claude account states shown in Settings.
    private func moduleStatus(_ provider: AgentProvider, enabled: Bool) -> ModuleStatus {
        let settings: (title: String, connects: Bool, perform: () -> Void) = (L10n.text("welcome.module.settings"), false,
            { onOpenSettings(.page(SettingsPane(provider: provider))) })
        guard model.providerDetected(provider) else {
            return ModuleStatus(text: L10n.moduleText("welcome.module.\(provider.rawValue)_missing", fallback: provider.displayName), action: settings)
        }
        guard enabled else { return ModuleStatus(text: L10n.text("welcome.module.off", provider.displayName)) }
        let ready = ModuleStatus(text: L10n.text("welcome.module.ready") +
            (modules.mode(for: provider) == .automatic ? " · " + L10n.text("welcome.module.automatic") : ""), ready: true)
        if provider == .deepseek { return deepseekStatus(ready: ready) }
        if let connection = model.harnessAccount(provider) {
            if connection.reading != nil { return ready }
            if connection.busy { return ModuleStatus(text: L10n.text("claude.account.checking")) }
            return ModuleStatus(text: L10n.text("welcome.module.credits_sign_in_detail"),
                                action: (L10n.text("welcome.module.sign_in"), true, { connection.connect() }))
        }
        guard provider == .claude else { return ready }
        if model.claudeNeedsOrganizationSelection {
            return ModuleStatus(text: L10n.text("claude.account.workspace_needed"),
                                action: (L10n.text("claude.quota.choose_workspace"), true, { model.chooseClaudeOrganization() }))
        }
        if !model.claudeConnectionNeeded && model.claudeQuotaSource != nil { return ready }
        if !model.claudeConnectionNeeded && model.providerRefreshing(.claude) {
            return ModuleStatus(text: L10n.text("claude.account.checking"))
        }
        return ModuleStatus(text: L10n.text("welcome.module.sign_in_detail"),
                            action: (L10n.text("welcome.module.sign_in"), true, { model.signInClaudeQuota() }))
    }

    /// The card's action follows how Harness bills: sign in, or paste a key.
    private func deepseekStatus(ready: ModuleStatus) -> ModuleStatus {
        if model.deepseekBalance != nil { return ready }
        if model.deepseekRefreshing { return ModuleStatus(text: L10n.text("claude.account.checking")) }
        if model.deepseekBalanceMode == .apiKey {
            return ModuleStatus(text: L10n.text("welcome.module.balance_detail"),
                                action: (L10n.text("deepseek.paste_key_short"), true, { onOpenSettings(.page(.deepseek)) }))
        }
        return ModuleStatus(text: L10n.text("welcome.module.balance_sign_in_detail"),
                            action: (L10n.text("welcome.module.sign_in"), true, { model.connectDeepSeek() }))
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            // The current dot widens in place as the page fades.
            HStack(spacing: 6) {
                ForEach(Step.allCases, id: \.self) { index in
                    Capsule().fill(Color.primary.opacity(index == step ? 0.75 : 0.18))
                        .frame(width: index == step ? 16 : 6, height: 6)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.text("welcome.step_of", step.rawValue + 1, Step.allCases.count))
            Spacer(minLength: 8)
            if step != .welcome {
                Button(L10n.text("welcome.back")) { go(-1) }
                    .buttonStyle(MainButtonStyle(height: 32)).transition(.opacity)
            }
            Button {
                if step == .finish { onDone() } else { go(1) }
            } label: {
                Text(L10n.text(step == .finish ? "welcome.done" : "main.welcome.continue"))
                    .contentTransition(.opacity)
            }
            .buttonStyle(MainButtonStyle(prominent: true, height: 32))
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 28).padding(.bottom, 8).frame(height: 64)
    }

    private func go(_ offset: Int) {
        guard let next = Step(rawValue: step.rawValue + offset) else { return }
        withAnimation(WelcomeMotion.fade) { chosenStep = next }
    }
}

/// A row of the guide's last page: a tile, the title with ⓘ, then its
/// control. A problem shows under the title in amber; the explanation opens
/// under the row, as in the main window.
private struct WelcomeChoiceRow<Control: View>: View {
    let symbol: String
    let tint: Color
    let titleKey: String
    let info: String
    var problem: String? = nil
    @Binding var openNote: String?
    @ViewBuilder let control: Control

    var body: some View {
        let title = L10n.text(titleKey)
        let showsInfo = Binding(get: { openNote == titleKey }, set: { openNote = $0 ? titleKey : nil })
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                SettingsIconTile(symbol: symbol, tint: tint, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(title).font(.system(size: 13))
                        InfoButton(title: title, isOn: showsInfo)
                    }
                    if let problem {
                        Text(problem).font(.system(size: 11.5)).foregroundStyle(MainPalette.attention)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                control
            }
            if showsInfo.wrappedValue { InfoBox(text: info).padding(.leading, 40) }
        }
        .animation(WelcomeMotion.fade, value: problem)
    }
}

struct WelcomePageTitle: View {
    let key: String

    var body: some View {
        // The design's title line is taller than the text; the room below it
        // keeps each page's content where the design puts it.
        Text(L10n.text(key)).font(.system(size: 26, weight: .bold))
            .multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
            .padding(.bottom, 7)
    }
}

// MARK: - Mode scenes

/// The mode scenes draw a small desktop in points before scaling it.
enum WelcomeScreen {
    static let size = CGSize(width: 528, height: 352)
    static let menuBar: CGFloat = 32

    static func ease(_ value: Double) -> Double {
        let clamped = min(1, max(0, value))
        return clamped * clamped * (3 - 2 * clamped)
    }

    static var desk: some View { desk(size: size) }

    static func desk(size: CGSize) -> some View {
        ZStack(alignment: .top) {
            Wallpaper().frame(width: size.width, height: size.height)
            Rectangle().fill(Color.black.opacity(0.22)).frame(width: size.width, height: menuBar)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

/// Island mode: the island's own spring, scaled down. The pointer arrives and
/// the bar opens from the notch, then it leaves and the bar closes. Reduce
/// Motion shows it open.
struct WelcomeHoverScene: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let width: CGFloat
    private static let screen = WelcomeScreen.size
    private static let collapsed = CGRect(x: (screen.width - 300) / 2, y: screen.height - 32, width: 300, height: 32)
    private static let expanded = CGRect(x: (screen.width - 404) / 2, y: screen.height - 232, width: 404, height: 232)
    private static let period: TimeInterval = 5
    private static let opensAt: TimeInterval = 0.9, leavesAt: TimeInterval = 2.9, closesAt: TimeInterval = 3.3
    private static let opening = IslandMotion(from: .resting(at: collapsed, expanded: false), to: expanded, opening: true, start: opensAt)
    private static let closing = IslandMotion(from: .resting(at: expanded, expanded: true), to: collapsed, opening: false, start: closesAt)

    var body: some View {
        let scale = width / Self.screen.width
        TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { context in
            let time = reduceMotion ? 1.6 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period)
            scene(at: time)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: width, height: Self.screen.height * scale, alignment: .topLeading)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityHidden(true)
    }

    private func scene(at time: TimeInterval) -> some View {
        let sample = time < Self.closesAt ? Self.opening.sample(at: time) : Self.closing.sample(at: time)
        let frame = sample.frame
        return ZStack(alignment: .topLeading) {
            WelcomeScreen.desk
            WelcomePanelContent().opacity(sample.content)
                .frame(width: frame.width, height: frame.height, alignment: .top)
                .modifier(IslandSurface(appearance: .classic, attached: true, expanded: false, progress: sample.expansion))
                .offset(x: frame.minX, y: Self.screen.height - frame.maxY)
            WelcomePointer().frame(width: 26, height: 42).offset(pointerPosition(at: time))
        }
        .frame(width: Self.screen.width, height: Self.screen.height, alignment: .topLeading)
    }

    /// The pointer rests below the open panel, travels onto the bar, then leaves.
    private func pointerPosition(at time: TimeInterval) -> CGSize {
        let away = CGSize(width: Self.screen.width * 0.82, height: Self.screen.height * 0.8)
        let over = CGSize(width: Self.screen.width / 2 + 40, height: 8)
        let fraction: Double
        switch time {
        case ..<0.3: fraction = 0
        case ..<Self.opensAt: fraction = WelcomeScreen.ease((time - 0.3) / (Self.opensAt - 0.3))
        case ..<Self.leavesAt: fraction = 1
        case ..<Self.closesAt: fraction = 1 - WelcomeScreen.ease((time - Self.leavesAt) / (Self.closesAt - Self.leavesAt))
        default: fraction = 0
        }
        return CGSize(width: away.width + (over.width - away.width) * fraction, height: away.height + (over.height - away.height) * fraction)
    }
}

/// Rows and rings in the expanded panel's places, without real data.
struct WelcomePanelContent: View {
    var light: Bool? = nil

    private func tint(_ provider: AgentProvider) -> Color {
        light.map { provider.shade(light: $0) } ?? provider.tint
    }

    var body: some View {
        let palette = PacerPalette(isLight: light ?? false)
        VStack(alignment: .leading, spacing: 16) {
            ForEach([AgentProvider.codex, .claude], id: \.self) { provider in
                HStack(spacing: 16) {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(tint(provider).opacity(0.35)).frame(width: 40, height: 40)
                    VStack(alignment: .leading, spacing: 9) {
                        Capsule().fill(palette.overlay(0.7)).frame(width: 170, height: 11)
                        Capsule().fill(palette.overlay(0.3)).frame(width: 110, height: 9)
                    }
                }
            }
            HStack(spacing: 70) {
                ForEach([AgentProvider.codex, .claude], id: \.self) { provider in
                    Circle().trim(from: 0, to: provider == .codex ? 0.58 : 0.81)
                        .stroke(tint(provider), style: StrokeStyle(lineWidth: 9, lineCap: .round))
                        .rotationEffect(.degrees(-90)).frame(width: 54, height: 54)
                }
            }
            .padding(.leading, 60)
        }
        .padding(.top, 50).padding(.horizontal, 30)
    }
}

/// Free Move: the pointer grabs the floating bar and drags it toward the
/// right edge, where it snaps into a strip. Reduce Motion shows it mid-drag.
struct WelcomeDragScene: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let width: CGFloat
    private static let screen = WelcomeScreen.size
    private static let period: TimeInterval = 4.6
    private static let bar = CGSize(width: 210, height: 32)
    private static let strip = CGSize(width: 28, height: 132)
    private static let startX: CGFloat = 170, endX: CGFloat = 400, rowY: CGFloat = 150

    var body: some View {
        let scale = width / Self.screen.width
        TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { context in
            let time = reduceMotion ? 1.4 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period)
            scene(at: time)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: width, height: Self.screen.height * scale, alignment: .topLeading)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityHidden(true)
    }

    private func scene(at time: TimeInterval) -> some View {
        // 0–0.5 reach, 0.5–0.7 press, 0.7–2.0 drag, 2.0–2.4 snap, then hold and fade.
        let drag = WelcomeScreen.ease((time - 0.7) / 1.3)
        let snap = WelcomeScreen.ease((time - 2.0) / 0.4)
        let fade = 1 - WelcomeScreen.ease((time - 4.0) / 0.5)
        let centerX = Self.startX + (Self.endX - Self.startX) * drag
        let docked = CGRect(x: Self.screen.width - Self.strip.width + 10, y: Self.rowY - Self.strip.height / 2,
                            width: Self.strip.width, height: Self.strip.height)
        let floating = CGRect(x: centerX - Self.bar.width / 2, y: Self.rowY - Self.bar.height / 2,
                              width: Self.bar.width, height: Self.bar.height)
        let frame = CGRect(x: floating.minX + (docked.minX - floating.minX) * snap, y: floating.minY + (docked.minY - floating.minY) * snap,
                           width: floating.width + (docked.width - floating.width) * snap,
                           height: floating.height + (docked.height - floating.height) * snap)
        let reach = WelcomeScreen.ease(time / 0.5)
        let rest = CGPoint(x: Self.screen.width * 0.3, y: Self.screen.height * 0.86)
        let grip = CGPoint(x: centerX + 30, y: Self.rowY + 4)
        let pointer = time < 2.0
            ? CGPoint(x: rest.x + (grip.x - rest.x) * reach, y: rest.y + (grip.y - rest.y) * reach)
            : CGPoint(x: grip.x - 70 * snap, y: grip.y + 60 * snap)
        return ZStack(alignment: .topLeading) {
            WelcomeScreen.desk
            // The way the bar travels, faint so the motion reads as a drag.
            Path { path in
                path.move(to: CGPoint(x: Self.startX + Self.bar.width / 2 + 16, y: Self.rowY))
                path.addLine(to: CGPoint(x: Self.screen.width - 44, y: Self.rowY))
            }
            .stroke(Color.white.opacity(0.4 * (1 - snap)), style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [2, 12]))
            RoundedRectangle(cornerRadius: min(frame.width, frame.height) / 2, style: .continuous)
                .fill(Color.black)
                .overlay(barContent.opacity(1 - snap))
                .overlay(RoundedRectangle(cornerRadius: min(frame.width, frame.height) / 2, style: .continuous)
                    .strokeBorder(AgentProvider.codex.shade(light: false).opacity(snap), lineWidth: 3))
                .frame(width: frame.width, height: frame.height)
                .offset(x: frame.minX, y: frame.minY)
            WelcomePointer().frame(width: 26, height: 42).offset(x: pointer.x, y: pointer.y)
        }
        .opacity(time > 4.0 ? fade : 1)
        .frame(width: Self.screen.width, height: Self.screen.height, alignment: .topLeading)
    }

    /// A ring and a value, where the collapsed bar shows them.
    private var barContent: some View {
        HStack(spacing: 10) {
            Circle().trim(from: 0, to: 0.62).stroke(AgentProvider.codex.shade(light: false), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90)).frame(width: 16, height: 16)
            Capsule().fill(Color.white.opacity(0.7)).frame(width: 34, height: 9)
            Spacer(minLength: 0)
            Capsule().fill(Color.white.opacity(0.35)).frame(width: 44, height: 9)
        }
        .padding(.horizontal, 14)
    }
}

/// Menu Bar: the pointer clicks the Pacer icon in the top-right menu bar and
/// the dropdown panel opens beneath it. Reduce Motion shows it open.
struct WelcomeMenuBarScene: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: IslandModel
    @State private var itemWidth: CGFloat = 80
    let width: CGFloat
    private static let screen = WelcomeScreen.size
    private static let itemInset: CGFloat = 34
    private static let closed = CGRect(x: 414, y: screen.height - 46, width: 80, height: 8)
    private static let opened = CGRect(x: 244, y: screen.height - 252, width: 266, height: 214)
    private static let period: TimeInterval = 5
    private static let clicksAt: TimeInterval = 0.9, closesAt: TimeInterval = 3.3
    private static let opening = IslandMotion(from: .resting(at: closed, expanded: false), to: opened, opening: true, start: 1.05)
    private static let closing = IslandMotion(from: .resting(at: opened, expanded: true), to: closed, opening: false, start: closesAt)

    private var icon: CGPoint {
        let right = Self.screen.width - Self.itemInset
        return CGPoint(x: right - min(itemWidth, right) / 2, y: WelcomeScreen.menuBar / 2)
    }

    var body: some View {
        let scale = width / Self.screen.width
        let snapshot = model.compactBarSnapshot(menuBar: true)
        TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { context in
            let time = reduceMotion ? 1.8 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period)
            scene(at: time, snapshot: snapshot)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: width, height: Self.screen.height * scale, alignment: .topLeading)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityHidden(true)
    }

    private func scene(at time: TimeInterval, snapshot: CompactBarSnapshot) -> some View {
        let sample = time < Self.closesAt ? Self.opening.sample(at: time) : Self.closing.sample(at: time)
        let frame = sample.frame
        let showsPanel = time >= 1.05 && (sample.expansion > 0.02 || sample.content > 0.02)
        let pulse = (Self.clicksAt..<1.25).contains(time) ? (time - Self.clicksAt) / 0.35 : nil
        return ZStack(alignment: .topLeading) {
            WelcomeScreen.desk
            let light = model.menuBarLight ?? false
            Rectangle().fill(light ? Color(white: 0.88) : Color(white: 0.23))
                .frame(width: Self.screen.width, height: WelcomeScreen.menuBar)
                .overlay(alignment: .trailing) {
                    MenuBarMiniBar(model: model, snapshot: snapshot, light: light)
                        .environment(\.islandLayoutProbe, true)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { itemWidth = $0 }
                        .background {
                            Capsule().fill((light ? Color.black : Color.white).opacity(showsPanel ? 0.14 : 0))
                                .frame(height: 18).padding(.horizontal, -7)
                        }
                        .padding(.trailing, Self.itemInset)
                }
            if showsPanel {
                WelcomePanelContent().opacity(sample.content)
                    .offset(y: -26)
                    .frame(width: frame.width, height: frame.height, alignment: .top)
                    .modifier(IslandSurface(appearance: .classic, attached: false, expanded: false, progress: sample.expansion))
                    .offset(x: frame.minX, y: Self.screen.height - frame.maxY)
            }
            if let pulse {
                let diameter = 14 + 28 * WelcomeScreen.ease(pulse)
                Circle().strokeBorder(.white, lineWidth: 2).opacity(0.9 * (1 - pulse))
                    .frame(width: diameter, height: diameter)
                    .offset(x: icon.x - diameter / 2, y: icon.y - diameter / 2)
            }
            WelcomePointer().frame(width: 26, height: 42).offset(pointerPosition(at: time))
        }
        .frame(width: Self.screen.width, height: Self.screen.height, alignment: .topLeading)
    }

    private func pointerPosition(at time: TimeInterval) -> CGSize {
        let away = CGSize(width: Self.screen.width * 0.66, height: Self.screen.height * 0.72)
        let over = CGSize(width: icon.x, height: icon.y)
        let fraction: Double
        switch time {
        case ..<0.3: fraction = 0
        case ..<Self.clicksAt: fraction = WelcomeScreen.ease((time - 0.3) / (Self.clicksAt - 0.3))
        case ..<3.0: fraction = 1
        case ..<3.5: fraction = 1 - WelcomeScreen.ease((time - 3.0) / 0.5)
        default: fraction = 0
        }
        return CGSize(width: away.width + (over.width - away.width) * fraction, height: away.height + (over.height - away.height) * fraction)
    }
}

/// The standard pointer: white with a black outline.
struct WelcomePointer: View {
    var body: some View {
        PointerArrow().fill(Color.white).overlay(PointerArrow().stroke(Color.black, lineWidth: 2.5))
    }
}

/// The standard arrow pointer, tip at the top-left corner.
private struct PointerArrow: Shape {
    func path(in rect: CGRect) -> Path {
        let points: [CGPoint] = [.init(x: 0, y: 0), .init(x: 0, y: 17), .init(x: 4, y: 13), .init(x: 7, y: 19.5),
                                 .init(x: 9.5, y: 18.5), .init(x: 6.7, y: 12.2), .init(x: 12, y: 12.2)]
        let scale = rect.height / 19.5
        var path = Path()
        path.addLines(points.map { CGPoint(x: rect.minX + $0.x * scale, y: rect.minY + $0.y * scale) })
        path.closeSubpath()
        return path
    }
}
