import PacerCore
import SwiftUI

/// The Collapsed Bar page: the bar itself to click and drag, every component
/// by group to add or remove, and the settings of the one selected. Changes
/// reach the real bar at once; what each component is sits behind ⓘ.
struct SettingsCollapsedBarPane: View {
    @ObservedObject var model: IslandModel
    @Binding var layout: CompactBarConfiguration
    @Binding var selection: CompactBarConfiguration.Item?
    let providers: [AgentProvider]
    let openNotifications: () -> Void
    var menuBar = false
    static let inspectorAnchor = "quotaComponent"

    typealias Item = CompactBarConfiguration.Item
    private typealias Quota = CompactBarConfiguration.Quota
    private var singleIcon: Bool { menuBar && layout.icons == .single }
    private var enabled: Set<AgentProvider> { Set(providers) }
    private var supported: [AgentProvider] { model.supportedModules.filter { HarnessRegistry.descriptor(for: $0)?.balance != nil } }
    private var available: [Item] {
        CompactIslandLayout.Group.allCases.flatMap(\.components).compactMap { Item(rawValue: $0.rawValue) }
            .filter { $0.standardComponent?.isAvailable(for: enabled) == true }
    }

    private func selected(visible: [String]) -> Item? {
        if singleIcon {
            let items = layout.singleIconItems(visible: visible)
            if let selection, items.contains(selection) { return selection }
            // One Icon has one quota: a selected quota follows the one the icon draws.
            if selection?.quotaID != nil, let quota = items.first(where: { $0.quotaID != nil }) { return quota }
            return items.first
        }
        if let selection, available.contains(selection) || layout.components.contains(selection) { return selection }
        return CompactIslandLayout.Lane.allCases.lazy.flatMap { layout.editorItems(in: $0, enabled: enabled) }.first ?? available.first
    }

    var body: some View {
        let snapshot = model.compactBarSnapshot(preview: layout, menuBar: menuBar)
        let library = libraryState(visible: snapshot.output.trailing)
        CompactLayoutEditor(model: model, layout: $layout, providers: enabled, snapshot: snapshot,
                            selection: Binding(get: { library.selected }, set: { selection = $0 }))
        HStack(alignment: .top, spacing: 14) {
            componentLibrary(library).frame(maxWidth: .infinity)
            if let selected = library.selected {
                let quota = layout.quota(selected)
                ComponentInspector(component: selected, title: title(selected), placed: layout.components.contains(selected),
                    drawing: snapshot.output.item(selected.rawValue)?.quota,
                    summary: quota.map { QuotaInspectorText.summary(for: $0.displayed(enabled: enabled) ?? $0, periods: standardPeriods) },
                    options: { settings(selected) }, toggle: { toggle(selected) })
                    .frame(width: 264)
                    .id(Self.inspectorAnchor)
            }
        }
    }

    private func title(_ item: Item) -> String {
        guard !singleIcon else { return item.label }
        let quotas = layout.quotaItems
        guard quotas.count > 1, let index = quotas.firstIndex(of: item) else { return item.label }
        return L10n.text("layout.quota_component.numbered", index + 1)
    }

    // MARK: Library

    struct LibraryState {
        let selected: Item?
        let quotaTile: LibraryTile
    }

    private func componentLibrary(_ library: LibraryState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("main.collapsed.components")).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.leading, 4).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 14) {
                if singleIcon {
                    libraryGroup(L10n.text("layout.icons.when_busy")) { tile(.activity, selected: library.selected) }
                    libraryGroup(L10n.text("layout.icons.when_idle")) { library.quotaTile }
                    libraryGroup(L10n.text("layout.icons.when_warning")) { tile(.warnings, selected: library.selected) }
                } else {
                    ForEach(CompactIslandLayout.Group.allCases, id: \.self) { group in
                        libraryGroup(group.label) { tiles(in: group, library: library) }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .mainCardSurface()
        }
    }

    private func libraryGroup<Tiles: View>(_ title: String, @ViewBuilder tiles: () -> Tiles) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 11.5)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            tiles()
        }
    }

    @ViewBuilder private func tiles(in group: CompactIslandLayout.Group, library: LibraryState) -> some View {
        let items = group.components.compactMap { Item(rawValue: $0.rawValue) }.filter(available.contains)
        if items.isEmpty && group != .quota {
            Text(L10n.text("layout.no_quota_providers")).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                      alignment: .leading, spacing: 6) {
                if group == .quota { library.quotaTile }
                ForEach(items) { tile($0, selected: library.selected) }
            }
        }
    }

    /// Clicking selects; the round button adds or removes.
    private func tile(_ component: Item, selected: Item?) -> some View {
        LibraryTile(label: component.label, symbol: component.symbol, placed: layout.components.contains(component),
                    selected: selected == component,
                    addLabel: L10n.text("main.library.add_to_bar", component.label),
                    removeLabel: L10n.text("main.library.remove_from_bar", component.label),
                    select: { selection = component }, toggle: { toggle(component) })
    }

    private func toggle(_ component: Item) {
        if layout.components.contains(component) {
            layout.hide(component)
            if component.quotaID != nil {
                selection = singleIcon
                    ? layout.singleIconQuota(visible: model.compactBarSnapshot(preview: layout, menuBar: true).output.trailing)
                    : layout.nextQuota(after: nil)
            }
        } else {
            layout.move(component, to: menuBar ? .trailing : component.preferredLane)
        }
    }

    func libraryState(visible: [String]) -> LibraryState {
        let selected = selected(visible: visible)
        let label = L10n.text("layout.quota_component")
        let count = layout.quotaItems.count
        // One Icon uses one quota, so its tile works like the others: a check
        // removes the quota the icon draws, and a plus adds one.
        let slot = singleIcon ? layout.singleIconQuota(visible: visible) : nil
        let quotaTile = LibraryTile(label: label, symbol: "circle.circle", placed: count > 0,
            selected: selected?.quotaID != nil,
            locked: enabled.intersection(supported).isEmpty || (!singleIcon && count >= CompactBarConfiguration.maximumQuotas),
            count: singleIcon ? nil : count, addLabel: L10n.text("main.library.add_to_bar", label),
            removeLabel: L10n.text("main.library.remove_from_bar", label),
            select: { selection = singleIcon ? slot : layout.nextQuota(after: selected) },
            toggle: {
                if let slot { toggle(slot); return }
                guard layout.quotaItems.count < CompactBarConfiguration.maximumQuotas else { return }
                if let item = layout.addQuota(enabled: enabled) { selection = item }
            })
        return LibraryState(selected: selected, quotaTile: quotaTile)
    }

    // MARK: Settings of the selected component

    private var show: [(Bool, String)] { [(true, L10n.text("layout.option.show")), (false, L10n.text("layout.option.hide"))] }

    @ViewBuilder private func settings(_ component: Item) -> some View {
        switch component {
        case .quota:
            quotaSettings(component)
        case .activity:
            CardPicker(title: L10n.text("layout.option.single_core"), selection: $layout.singleTask,
                       options: ActivityBadgeSingleTask.allCases.map { ($0, L10n.text("layout.option.single_core." + $0.rawValue)) })
            CardPicker(title: L10n.text("layout.option.multi_ring"), selection: $layout.options.multiRing,
                       options: CompactComponentOptions.MultiRing.allCases.map { ($0, L10n.text("layout.option.multi_ring." + $0.rawValue)) })
            // The core's average needs the average ring.
            OptionSegments(title: L10n.text("layout.option.multi_core"), hint: L10n.text("layout.option.multi_core_hint"),
                           selection: $layout.options.multiCore,
                           options: CompactComponentOptions.MultiCore.allCases.map { ($0, L10n.text("layout.option.multi_core." + $0.rawValue)) })
                .disabled(layout.options.multiRing != .average)
            OptionSegments(title: L10n.text("layout.option.end_mark"), hint: L10n.text("layout.option.end_mark_hint"),
                           selection: $layout.options.endMark, options: show)
        case .status:
            CardPicker(title: L10n.text("layout.option.status_show"), selection: $layout.options.statusShow,
                       options: CompactComponentOptions.StatusShow.allCases.map { ($0, L10n.text("layout.option.status_show." + $0.rawValue)) })
            OptionSegments(title: L10n.text("layout.option.status_width"), selection: $layout.options.statusWidth,
                           options: CompactComponentOptions.StatusWidth.allCases.map { ($0, L10n.text("layout.option.points", Int($0.points))) })
        case .tps:
            OptionSegments(title: L10n.text("layout.option.rate_measure"), selection: $layout.options.rateMeasure,
                           options: CompactComponentOptions.RateMeasure.allCases.map { ($0, L10n.text("layout.option.rate_measure." + $0.rawValue)) })
        case .firstOutput:
            OptionSegments(title: L10n.text("layout.option.first_output"), selection: $layout.options.firstOutput,
                           options: CompactComponentOptions.FirstOutputValue.allCases.map { ($0, L10n.text("layout.option.first_output." + $0.rawValue)) })
        case .priceClock:
            OptionSegments(title: L10n.text("layout.option.clock_show"), selection: $layout.options.clockShow,
                           options: CompactComponentOptions.ClockShow.allCases.map { ($0, L10n.text("layout.option.clock_show." + $0.rawValue)) })
        case .warnings:
            warningKinds
            if !singleIcon {
                OptionSegments(title: L10n.text("layout.option.warning_style"), selection: $layout.options.warningStyle,
                               options: CompactComponentOptions.WarningStyle.allCases.map { ($0, L10n.text("layout.option.warning_style." + $0.rawValue)) })
                OptionSegments(title: L10n.text("layout.option.warning_limit"), selection: $layout.options.warningLimit,
                               options: [(2, L10n.text("layout.option.warning_limit.two")), (0, L10n.text("layout.option.warning_limit.all"))])
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private func quotaSettings(_ item: Item) -> some View {
        if let quota = layout.quota(item) {
            let value = Binding(get: { layout.quota(item) ?? quota }, set: { layout.quotas[item.rawValue] = $0 })
            let dual = quota.second != nil
            let showsNumber = quota.show != .ringOnly
            let balanceProviders = quota.services.map(\.provider).filter { HarnessRegistry.descriptor(for: $0)?.hasQuotaWindows != true }
            let hasWindowedService = balanceProviders.count < quota.services.count
            if quota.displayed(enabled: enabled) == nil {
                ForEach(quota.disabledServices(enabled: enabled)) { provider in
                    LibraryNote(text: L10n.text("layout.quota_component.disabled", provider.displayName, provider.displayName))
                }
            }
            OptionSegments(title: L10n.text("layout.quota_component.track"), selection: Binding(
                get: { value.wrappedValue.second != nil },
                set: { value.wrappedValue.trackTwo($0, enabled: enabled, supported: Set(supported)) }),
                options: [(false, L10n.text("layout.quota_component.one")), (true, L10n.text("layout.quota_component.two"))])
            serviceRow(value, index: 0, service: quota.first, dual: dual)
            if let second = quota.second { serviceRow(value, index: 1, service: second, dual: true) }
            OptionSegments(title: L10n.text("layout.quota_component.show"), selection: value.show,
                options: Quota.Show.allCases.map { ($0, L10n.text("layout.quota_component.show." + $0.rawValue)) })
            if showsNumber, hasWindowedService {
                OptionSegments(title: L10n.text("layout.quota_component.number"), selection: value.number,
                    options: [(.remaining, L10n.text("settings.remaining_quota")), (.pace, L10n.text("quota.pace"))])
            }
            // The figure is the number only; Ring Only leaves nothing for it to change.
            ForEach(showsNumber ? balanceProviders.filter { HarnessRegistry.descriptor(for: $0)?.reportsAccountCredits == true } : []) { provider in
                let title = provider.settingsTitle + " · " + L10n.text("credits.option.bar")
                let settings = Binding(get: { model.creditSettings(provider) }, set: { model.setCreditSettings(provider, $0) })
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.system(size: 13))
                    OutlineMenu(title: title, selection: settings.bar,
                        options: HarnessCreditsFigure.allCases.map { ($0, L10n.text("credits.figure." + $0.rawValue)) })
                }
            }
            if showsNumber, dual, !hasWindowedService {
                Text(L10n.text("layout.quota_component.number")).font(.system(size: 13))
            }
            if showsNumber, dual, !balanceProviders.isEmpty {
                ForEach(balanceProviders) { provider in
                    Text(L10n.text("layout.quota_component.balance", provider.displayName)).font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
            if showsNumber, dual || standardPeriods(quota.first.provider).count == 2 {
                let names = quota.second.map { [quota.first.provider.displayName, $0.provider.displayName] }
                    ?? [QuotaInspectorText.periodLabel(.fiveHour), QuotaInspectorText.periodLabel(.weekly)]
                OptionSegments(title: L10n.text("layout.quota_component.source"),
                    hint: quota.show == .numberOnly ? nil : L10n.text(dual ? "layout.quota_component.dim_ring" : "layout.quota_component.dim_arc"),
                    selection: Binding(get: { value.wrappedValue.numberFrom },
                        set: { value.wrappedValue.selectNumberFrom($0) }), options: [(.first, names[0]), (.second, names[1]),
                        (.alternate, L10n.text("layout.quota_component.alternate"))])
            }
            Text(L10n.text("layout.quota_component.shared")).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary).accessibilityAddTraits(.isHeader).padding(.top, 6)
            OptionSegments(title: L10n.text("layout.option.pace_tick"), selection: $layout.shared.paceTick, options: show)
            OptionSegments(title: L10n.text("layout.option.low_color"), hint: L10n.text("layout.option.low_color_hint"),
                selection: $layout.shared.lowColor,
                options: [(true, L10n.text("layout.option.low_color.on")), (false, L10n.text("layout.option.low_color.off"))])
        }
    }

    private func standardPeriods(_ provider: AgentProvider) -> [QuotaDashboardPresentation.Period] {
        Quota.periods(for: provider, snapshot: model.providerQuota(provider))
    }

    @ViewBuilder private func serviceRow(_ quota: Binding<Quota>, index: Int, service: Quota.Service, dual: Bool) -> some View {
        let configuration = quota.wrappedValue
        let labels = configuration.show == .numberOnly ? ["service1", "service2"] : ["outer", "inner"]
        let title = L10n.text("layout.quota_component." + (dual ? labels[index] : "service"))
        let services = supported.contains(service.provider) ? supported : supported + [service.provider]
        let periods = standardPeriods(service.provider)
        let heading = Text(title).font(.system(size: 13)).fixedSize()
        let controls = HStack(spacing: 6) {
            OutlineMenu(title: title, selection: Binding(
                get: { (index == 0 ? quota.wrappedValue.first : quota.wrappedValue.second ?? service).provider },
                set: { quota.wrappedValue.selectService($0, row: index) }),
                options: services.map { provider in
                    (provider, enabled.contains(provider) ? provider.displayName
                        : L10n.text("layout.quota_component.disabled_name", provider.displayName))
                })
            if dual, periods.count == 2 {
                OutlineMenu(title: title + " · " + L10n.text("layout.quota_component.period"), selection: Binding(
                    get: { index == 0 ? quota.wrappedValue.first.period : quota.wrappedValue.second?.period ?? service.period },
                    set: { quota.wrappedValue.selectPeriod($0, row: index) }),
                    options: periods.map { ($0, QuotaInspectorText.periodLabel($0)) })
            } else if dual, let content = QuotaInspectorText.serviceContent(for: service, periods: periods,
                show: configuration.show, dual: dual) {
                Text(content).font(.system(size: 12.5)).foregroundStyle(.secondary)
            }
        }.fixedSize(horizontal: true, vertical: false)

        if let detail = QuotaInspectorText.hint(for: configuration, periods: periods) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    heading
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                controls
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    heading
                    Spacer(minLength: 8)
                    controls
                }
                VStack(alignment: .leading, spacing: 6) {
                    heading
                    controls
                }
            }
        }
    }

    /// Which warnings the bar shows is chosen in Notifications, beside
    /// their system notifications.
    private var warningKinds: some View {
        Button(action: openNotifications) {
            HStack(spacing: 6) {
                Text(L10n.text("main.collapsed.warnings_choose")).font(.system(size: 13)).foregroundStyle(Color.primary)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

enum QuotaInspectorText {
    typealias Quota = CompactBarConfiguration.Quota
    typealias Period = QuotaDashboardPresentation.Period

    static func summary(for quota: Quota, periods: (AgentProvider) -> [Period], language: AppLanguage = L10n.language) -> String {
        let dual = quota.second != nil
        return quota.services.map { service in
            let name = service.provider.displayName
            guard let content = serviceContent(for: service, periods: periods(service.provider), show: quota.show,
                dual: dual, language: language) else { return name }
            return name + (dual ? " " : " · ") + content
        }.joined(separator: " · ")
    }

    static func hint(for quota: Quota, periods: [Period], language: AppLanguage = L10n.language) -> String? {
        guard quota.second == nil else { return nil }
        switch HarnessRegistry.descriptor(for: quota.first.provider)?.balance {
        case .wallet:
            return L10n.text("layout.quota_component.hint.budget", language: language)
        case .accountCredits:
            return L10n.text("layout.quota_component.hint.credits", language: language)
        case .quotaWindows:
            guard let period = periods.first else { return nil }
            if periods.count == 1 {
                return L10n.text("layout.quota_component.hint.only", periodLabel(period, language: language), language: language)
            }
            return L10n.text(quota.show == .numberOnly ? "layout.quota_component.hint.periods" : "layout.quota_component.hint.split",
                language: language)
        case nil:
            return nil
        }
    }

    static func serviceContent(for service: Quota.Service, periods: [Period], show: Quota.Show,
                               dual: Bool, language: AppLanguage = L10n.language) -> String? {
        switch HarnessRegistry.descriptor(for: service.provider)?.balance {
        case .wallet:
            return L10n.text(show == .numberOnly ? "deepseek.mode.balance" : "deepseek.mode.budget", language: language)
        case .accountCredits:
            return L10n.text("harness.credits", language: language)
        case .quotaWindows:
            guard let first = periods.first else { return nil }
            if dual {
                return periodLabel(periods.contains(service.period) ? service.period : first, language: language)
            }
            return periods.map { periodLabel($0, language: language) }.joined(separator: " + ")
        case nil:
            return nil
        }
    }

    static func periodLabel(_ period: Period, language: AppLanguage = L10n.language) -> String {
        L10n.text(period == .fiveHour ? "settings.window_five_hour" : "settings.window_weekly", language: language)
    }
}

/// A choice stacked over its segments, so three of them fit the inspector's
/// width; a hint under the title says when or why it applies.
struct OptionSegments<Value: Hashable>: View {
    let title: String
    var hint: String?
    @Binding var selection: Value
    let options: [(Value, String)]
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if let hint {
                    Text(hint).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            MainSegmented(options: options.map { (value: $0.0, title: $0.1) }, selection: $selection,
                label: title, expandsToFitLabels: true)
        }
        .opacity(enabled ? 1 : 0.5)
    }
}

/// The selected component's card: its name with ⓘ, Add or Remove, then the
/// options that change it.
private struct ComponentInspector<Options: View>: View {
    @Environment(\.pacerAccent) private var accent
    let component: CompactBarConfiguration.Item
    let title: String
    let placed: Bool
    let drawing: CompactBarPresentation.QuotaDrawing?
    let summary: String?
    @ViewBuilder let options: () -> Options
    let toggle: () -> Void
    @State private var showsInfo = false

    var body: some View {
        MainCard(title: L10n.text("main.collapsed.selected")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Group {
                        if let drawing, let glyph = QuotaRingsGlyph(drawing: drawing, size: 20, animates: false) {
                            glyph
                        } else {
                            Image(systemName: component.symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(accent)
                        }
                    }
                    .frame(width: 26, height: 26)
                    .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
                    Text(title).font(.system(size: 13.5, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.85)
                    InfoButton(title: title, isOn: $showsInfo)
                    Spacer(minLength: 4)
                    if placed {
                        Button(L10n.text("main.collapsed.remove"), action: toggle).buttonStyle(.main)
                    } else {
                        Button(L10n.text("main.collapsed.add"), action: toggle).buttonStyle(.mainProminent)
                    }
                }
                if let summary {
                    Text(summary).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }
                if showsInfo { InfoBox(text: component.detail) }
                // Options of a component not on the bar are kept for when it is added.
                if !placed { LibraryNote(text: L10n.text("main.library.not_added")) }
            }
            options()
        }
        .onChange(of: component) { _, _ in showsInfo = false }
    }
}
