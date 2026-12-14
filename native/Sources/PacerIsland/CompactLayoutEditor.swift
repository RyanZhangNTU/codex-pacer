import SwiftUI
import PacerCore

extension CompactBarConfiguration {
    /// Use the idle icon's quota even while the activity badge is live.
    /// If all services are off, keep the first placement editable.
    func singleIconQuota(visible: [String]) -> Item? {
        visible.lazy.compactMap(Item.init(rawValue:)).first { $0.quotaID != nil } ?? quotaItems.first
    }

    /// Activity and warnings can be selected before placement. A quota needs a saved instance.
    func singleIconItems(visible: [String]) -> [Item] {
        [.activity, singleIconQuota(visible: visible), .warnings].compactMap { $0 }
    }
}

/// The Collapsed Bar page's preview: the bar on a desktop, drawn with the
/// island's own components and live values. Clicking a component selects it
/// for the settings beside the preview. Dragging reorders the menu bar row
/// or moves a component between the island's two sides. An idle component
/// keeps its place as a faint label so it can still be selected and moved.
struct CompactLayoutEditor: View {
    @ObservedObject var model: IslandModel
    @Binding var layout: CompactBarConfiguration
    let providers: Set<AgentProvider>
    let snapshot: CompactBarSnapshot
    var selection: Binding<CompactBarConfiguration.Item?> = .constant(nil)
    @State private var dragged: CompactBarConfiguration.Item?
    @State private var dragLocation = CGPoint.zero
    @State private var dropRegions: [CompactEditorDropRegion] = []
    @State private var hovered: CompactBarConfiguration.Item?
    @State private var statusWidth: CGFloat = 0
    @FocusState private var focusedComponent: CompactBarConfiguration.Item?
    @Environment(\.pacerAccent) private var accent
    @Environment(\.colorScheme) private var scheme
    private static let barHeight: CGFloat = 34
    private static let menuBarHeight: CGFloat = 24
    private var hasNotch: Bool { model.screenNotchSize.width > 0 && model.screenNotchSize.height > 0 }
    private var attached: Bool { model.isAttached }
    private var menuBarLight: Bool { model.menuBarLight ?? (scheme == .light) }

    var iconPicker: MainSegmented<CompactBarConfiguration.Icons>? {
        guard snapshot.menuBar else { return nil }
        let selection = Binding(get: { layout.icons }, set: { icons in
            let edit = CompactBarPresentation.Action(kind: "icons", value: icons.rawValue)
            if let updated = CompactBarPresentation.applying(edit, to: layout, enabled: providers) {
                layout = updated
            }
        })
        return MainSegmented(options: [(.single, L10n.text("layout.icons.single")),
                                       (.separate, L10n.text("layout.icons.separate"))],
                             selection: selection, label: L10n.text("layout.icons"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let iconPicker {
                MainCard(footer: L10n.text(layout.icons == .single ? "layout.icons.single_detail" : "menu_bar.icons.separate_detail")) {
                    CardRow(title: iconPicker.label) { iconPicker }
                }
            }
            desk
            if snapshot.menuBar && statusWidth > 130 {
                Text(L10n.text("menu_bar.width_hint")).font(.system(size: 11.5)).foregroundStyle(.secondary)
            } else if !snapshot.menuBar && model.sideDock != nil {
                Text(L10n.text("layout.strip_help")).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .coordinateSpace(name: "compact-editor")
        .onPreferenceChange(CompactEditorDropRegions.self) { dropRegions = $0 }
        .overlay(alignment: .topLeading) {
            if let dragged {
                Label(dragged.shortLabel, systemImage: dragged.symbol).font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(accent, in: Capsule()).foregroundStyle(.white)
                    .position(dragLocation).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .environment(\.locale, L10n.locale)
    }

    private var menuStrip: some View {
        let palette = PacerPalette(isLight: menuBarLight)
        return HStack(spacing: 8) {
            Image(systemName: "apple.logo").font(.system(size: 12))
                .foregroundStyle(palette.overlay(0.55))
                .allowsHitTesting(false).accessibilityHidden(true)
            menuBarItem
            HStack(spacing: 10) {
                Image(systemName: "switch.2")
                TimelineView(.everyMinute) { context in
                    Text(context.date, format: .dateTime.hour().minute()).monospacedDigit()
                        .environment(\.locale, .autoupdatingCurrent)
                }
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(palette.overlay(0.85))
            .fixedSize().allowsHitTesting(false).accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .frame(height: Self.menuBarHeight)
        .background(menuBarLight ? Color.white.opacity(0.62) : Color.black.opacity(0.55))
        .environment(\.pacerPreviewPalette, palette)
        .environment(\.colorScheme, menuBarLight ? .light : .dark)
    }

    var menuBarItems: [CompactBarConfiguration.Item] {
        let items = layout.editorItems(in: .trailing, enabled: providers)
        guard layout.icons == .single else { return items }
        return items.filter(layout.singleIconItems(visible: snapshot.output.trailing).contains)
    }

    private var menuBarItem: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                HStack(spacing: MenuBarItemMetrics.gap) {
                    ForEach(menuBarItems) { component in
                        chip(component)
                    }
                    if snapshot.menuBarFace?.items.isEmpty == true {
                        MenuBarMiniBar.fallbackMark(snapshot).accessibilityHidden(true)
                    }
                }
                .fixedSize()
                .padding(.horizontal, MenuBarMiniBar.systemPadding)
                .frame(minWidth: geometry.size.width, minHeight: Self.menuBarHeight, alignment: .trailing)
                .background(dropRegion(.trailing, before: nil))
            }
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(.trailing)
        }
        .background(alignment: .trailing) {
            // Editor placeholders do not contribute to the real status item's width.
            MenuBarMiniBar(model: model, snapshot: snapshot, light: menuBarLight)
                .environment(\.islandLayoutProbe, true)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { statusWidth = $0 }
                .hidden().accessibilityHidden(true).allowsHitTesting(false)
        }
    }

    /// Both editors share the same desktop and drag feedback.
    private var desk: some View {
        ZStack(alignment: .top) {
            Wallpaper()
            if snapshot.menuBar {
                menuStrip
            } else {
                Rectangle().fill(Color.black.opacity(0.22)).frame(height: Self.menuBarHeight)
                    .frame(maxHeight: .infinity, alignment: .top)
                bar.padding(.top, attached ? 0 : Self.menuBarHeight + 10)
            }
        }
        .frame(maxWidth: .infinity).frame(height: 122)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(dragged == nil ? MainPalette.cardBorder : accent.opacity(0.6), lineWidth: dragged == nil ? 1 : 1.5))
    }

    private var bar: some View {
        HStack(spacing: 0) {
            laneEditor(.leading)
            camera
            laneEditor(.trailing)
        }
        .padding(.horizontal, 10)
        .frame(height: Self.barHeight)
        .background(face, in: barShape)
        // At a hardware notch the bar is pure black with no rim, like the island.
        .overlay(barShape.stroke(PacerPalette.overlay(PacerPalette.light ? 0.12 : 0.15), lineWidth: 0.75).opacity(notchBlack ? 0 : 1))
        .environment(\.colorScheme, PacerPalette.light ? .light : .dark)
    }

    /// Black at a hardware notch whatever the material, unless the island is
    /// open in light glass, whose light tone the preview then follows.
    private var notchBlack: Bool { attached && hasNotch && !PacerPalette.light }
    private var face: Color {
        notchBlack ? .black : PacerPalette.light ? IslandAppearance.lightFace : PacerPalette.face(model.appearance.isLight ? .classic : model.appearance)
    }

    private var barShape: AnyShape {
        attached ? AnyShape(UnevenRoundedRectangle(bottomLeadingRadius: 14, bottomTrailingRadius: 14, style: .continuous))
            : AnyShape(Capsule())
    }

    /// The camera's place on a notched screen; elsewhere a narrow gap.
    @ViewBuilder private var camera: some View {
        if attached && hasNotch {
            // The hardware notch stays black whatever the bar's material.
            UnevenRoundedRectangle(bottomLeadingRadius: 7, bottomTrailingRadius: 7, style: .continuous).fill(Color.black)
                .overlay(Circle().fill(Color(white: 0.09)).overlay(Circle().strokeBorder(Color(white: 0.16))).frame(width: 8, height: 8))
                .frame(width: 120, height: Self.menuBarHeight).frame(width: 128, height: Self.barHeight, alignment: .top)
                .accessibilityHidden(true)
        } else {
            Color.clear.frame(width: 18)
        }
    }

    /// A docked strip stacks the lanes, so they are named for where they show.
    private func title(_ lane: CompactIslandLayout.Lane) -> String {
        guard model.sideDock != nil else { return lane.label }
        return L10n.text(lane == .leading ? "layout.lane.strip_top" : "layout.lane.strip_bottom")
    }

    private func laneEditor(_ lane: CompactIslandLayout.Lane) -> some View {
        let components = layout.editorItems(in: lane, enabled: providers)
        let palette = PacerPalette.current
        return HStack(spacing: attached ? 4 : 6) {
            if components.isEmpty {
                Text(L10n.text("layout.drop_here")).font(.system(size: 10.5))
                    .foregroundStyle(palette.overlay(0.45))
                    .padding(.horizontal, 8).frame(height: 24)
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.overlay(0.25), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
            } else {
                ForEach(components) { component in chip(component) }
            }
        }
        .frame(minWidth: 64, minHeight: Self.barHeight, alignment: lane == .leading ? .leading : .trailing)
        .contentShape(Rectangle()).background(dropRegion(lane, before: nil))
        .accessibilityElement(children: .contain).accessibilityLabel(title(lane))
    }

    func liveItem(for component: CompactBarConfiguration.Item) -> CompactBarConfiguration.Item? {
        guard layout.quota(component)?.disabledServices(enabled: providers).isEmpty ?? true else { return nil }
        let visible = snapshot.menuBarFace?.items.contains(component)
            ?? CompactIslandComponent.isVisible(component, model: model, showsStatus: layout.components.contains(.status), snapshot: snapshot)
        return visible ? component : nil
    }

    private func chip(_ component: CompactBarConfiguration.Item) -> some View {
        let selected = selection.wrappedValue == component
        let live = liveItem(for: component)
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let palette = snapshot.menuBar ? PacerPalette(isLight: menuBarLight) : .current
        return Group {
            if let live {
                CompactIslandComponent(model: model, component: live, snapshot: snapshot).allowsHitTesting(false)
            } else {
                Label(component.shortLabel, systemImage: component.symbol).labelStyle(CompactChipLabelStyle())
                    .frame(height: snapshot.menuBar ? 18 : 24)
            }
        }
        .padding(.horizontal, snapshot.menuBar && live != nil ? 0 : 5)
        .background(selected ? accent.opacity(0.3) : hovered == component ? palette.overlay(0.1) : .clear, in: shape)
        .overlay(shape.strokeBorder(selected || focusedComponent == component ? accent : .clear, lineWidth: 1.5))
        .contentShape(shape)
        .opacity(dragged == component ? 0.35 : 1)
        .help(live != nil ? component.label : L10n.text("main.collapsed.nothing_now", component.label))
        .onHover { hovered = $0 ? component : (hovered == component ? nil : hovered) }
        .onTapGesture { selection.wrappedValue = component; focusedComponent = component }
        .gesture(rearrangeGesture(component))
        .focusable().focusEffectDisabled().focused($focusedComponent, equals: component)
        .onKeyPress(.leftArrow) { layout.shift(component, by: -1, enabled: providers); return .handled }
        .onKeyPress(.rightArrow) { layout.shift(component, by: 1, enabled: providers); return .handled }
        .onKeyPress(.delete) { layout.hide(component); return .handled }
        .background(dropRegion(layout.leading.contains(component) ? .leading : .trailing, before: component))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(component.label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selection.wrappedValue = component }
        .accessibilityActions {
            if snapshot.menuBar {
                Button(L10n.text("layout.earlier")) { layout.shift(component, by: -1, enabled: providers) }
                Button(L10n.text("layout.later")) { layout.shift(component, by: 1, enabled: providers) }
            } else {
                sideActions(component)
            }
        }
        .accessibilityAction(named: Text(L10n.text("main.collapsed.remove"))) { layout.hide(component) }
        .contextMenu {
            if !snapshot.menuBar { sideActions(component) }
            Button(L10n.text("layout.earlier")) { layout.shift(component, by: -1, enabled: providers) }
            Button(L10n.text("layout.later")) { layout.shift(component, by: 1, enabled: providers) }
            Divider()
            Button(L10n.text("main.collapsed.remove")) { layout.hide(component) }
        }
    }

    @ViewBuilder private func sideActions(_ component: CompactBarConfiguration.Item) -> some View {
        Button(L10n.text("layout.move_left")) { layout.move(component, to: .leading) }
        Button(L10n.text("layout.move_right")) { layout.move(component, to: .trailing) }
    }

    private func dropRegion(_ lane: CompactIslandLayout.Lane, before: CompactBarConfiguration.Item?) -> some View {
        GeometryReader { geometry in
            Color.clear.preference(key: CompactEditorDropRegions.self,
                value: [.init(lane: lane, before: before, frame: geometry.frame(in: .named("compact-editor")))])
        }
    }

    /// A drop lands in the side nearest the pointer, before the first
    /// component whose middle lies to its right, or at the end of that side.
    private func rearrangeGesture(_ component: CompactBarConfiguration.Item) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named("compact-editor"))
            .onChanged { value in
                dragged = component; dragLocation = value.location
                selection.wrappedValue = component
            }
            .onEnded { value in
                defer { dragged = nil }
                CompactEditorDropRegion.move(component, at: value.location, regions: dropRegions, layout: &layout)
            }
    }
}

/// A component with nothing to show yet: its symbol and short name, faint.
private struct CompactChipLabelStyle: LabelStyle {
    @Environment(\.pacerPreviewPalette) private var previewPalette

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 9.5, weight: .medium))
            configuration.title.font(.system(size: 11, weight: .medium)).fixedSize()
        }
        .foregroundStyle((previewPalette ?? .current).overlay(0.5))
    }
}

struct CompactEditorDropRegion: Equatable {
    let lane: CompactIslandLayout.Lane
    let before: CompactBarConfiguration.Item?
    let frame: CGRect

    static func move(_ component: CompactBarConfiguration.Item, at point: CGPoint, regions: [Self],
                     layout: inout CompactBarConfiguration) {
        func distance(_ region: Self) -> CGFloat {
            let frame = region.frame
            let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
            let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
            return dx * dx + dy * dy
        }
        let lanes = regions.filter { $0.before == nil }
        guard let lane = lanes.min(by: { distance($0) < distance($1) })?.lane else { return }
        let before = regions.filter { $0.lane == lane && $0.before != nil && point.x < $0.frame.midX }
            .min(by: { $0.frame.midX < $1.frame.midX })?.before
        layout.move(component, to: lane, before: before)
    }
}
private struct CompactEditorDropRegions: PreferenceKey {
    static var defaultValue: [CompactEditorDropRegion] = []
    static func reduce(value: inout [CompactEditorDropRegion], nextValue: () -> [CompactEditorDropRegion]) { value += nextValue() }
}
