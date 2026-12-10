import SwiftUI
import PacerCore

/// The Collapsed Bar page's preview: the bar on a desktop, drawn with the
/// island's own components and live values. Clicking a component selects it
/// for the settings beside the preview; dragging moves it within its side or
/// to the other side. A component with nothing to show right now keeps its
/// place as a faint label, so it can still be found and moved.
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

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if snapshot.menuBar {
                menuStrip
                if statusWidth > 130 {
                    Text(L10n.text("menu_bar.width_hint")).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            } else {
                desk
            }
            if !snapshot.menuBar && model.sideDock != nil {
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
        return GeometryReader { geometry in
            ScrollView(.horizontal) {
                HStack(spacing: snapshot.metrics.gap) {
                    laneEditor(.leading, snapshot: snapshot)
                    Rectangle().fill(palette.overlay(0.16))
                        .frame(width: 1, height: snapshot.metrics.divider).accessibilityHidden(true)
                    laneEditor(.trailing, snapshot: snapshot)
                    if snapshot.output.leading.isEmpty && snapshot.output.trailing.isEmpty {
                        MenuBarMiniBar.fallbackMark.accessibilityHidden(true)
                    }
                }
                .fixedSize()
                .padding(.horizontal, MenuBarMiniBar.horizontalInset)
                .frame(minWidth: geometry.size.width, alignment: .trailing)
            }
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(.trailing)
        }
        .frame(height: Self.menuBarHeight)
        .background(menuBarLight ? Color(white: 0.88) : Color(white: 0.23))
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .environment(\.pacerPreviewPalette, palette)
        .environment(\.colorScheme, menuBarLight ? .light : .dark)
        .background(alignment: .trailing) {
            // Editor placeholders do not contribute to the real status item's width.
            MenuBarMiniBar(model: model, snapshot: snapshot, light: menuBarLight)
                .environment(\.islandLayoutProbe, true)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { statusWidth = $0 }
                .hidden().accessibilityHidden(true).allowsHitTesting(false)
        }
    }

    /// A strip of desktop under a menu bar, with the bar where the island
    /// shows it: hanging from the top edge, or floating below the menu bar.
    private var desk: some View {
        ZStack(alignment: .top) {
            Wallpaper()
            Rectangle().fill(Color.black.opacity(0.22)).frame(height: Self.menuBarHeight)
                .frame(maxHeight: .infinity, alignment: .top)
            bar.padding(.top, attached ? 0 : Self.menuBarHeight + 10)
        }
        .frame(maxWidth: .infinity).frame(height: 122)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(dragged == nil ? MainPalette.cardBorder : accent.opacity(0.6), lineWidth: dragged == nil ? 1 : 1.5))
    }

    private var bar: some View {
        HStack(spacing: 0) {
            laneEditor(.leading, snapshot: snapshot)
            camera
            laneEditor(.trailing, snapshot: snapshot)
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
        guard !snapshot.menuBar, model.sideDock != nil else { return lane.label }
        return L10n.text(lane == .leading ? "layout.lane.strip_top" : "layout.lane.strip_bottom")
    }

    private func laneEditor(_ lane: CompactIslandLayout.Lane, snapshot: CompactBarSnapshot) -> some View {
        let components = layout.editorItems(in: lane, enabled: providers)
        let palette = snapshot.menuBar ? PacerPalette(isLight: menuBarLight) : .current
        return HStack(spacing: snapshot.menuBar ? snapshot.metrics.gap : attached ? 4 : 6) {
            if components.isEmpty {
                Text(L10n.text("layout.drop_here")).font(.system(size: 10.5))
                    .foregroundStyle(snapshot.menuBar ? palette.secondary : palette.overlay(0.45))
                    .padding(.horizontal, 8).frame(height: snapshot.menuBar ? 18 : 24)
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.overlay(0.25), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
            } else {
                ForEach(components) { component in chip(component, snapshot: snapshot) }
            }
        }
        .frame(minWidth: snapshot.menuBar ? nil : 64, minHeight: snapshot.menuBar ? MenuBarMiniBar.height : Self.barHeight,
               alignment: lane == .leading ? .leading : .trailing)
        .contentShape(Rectangle()).background(dropRegion(lane, before: nil))
        .accessibilityElement(children: .contain).accessibilityLabel(title(lane))
    }

    private func chip(_ component: CompactBarConfiguration.Item, snapshot: CompactBarSnapshot) -> some View {
        let selected = selection.wrappedValue == component
        let enabled = layout.quota(component)?.disabledServices(enabled: providers).isEmpty ?? true
        let showsLive = enabled && (snapshot.menuBar ? snapshot.output.item(component.rawValue)?.visible == true
            : CompactIslandComponent.isVisible(component, model: model, showsStatus: layout.components.contains(.status), snapshot: snapshot))
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let palette = snapshot.menuBar ? PacerPalette(isLight: menuBarLight) : .current
        return Group {
            if showsLive {
                CompactIslandComponent(model: model, component: component, snapshot: snapshot).allowsHitTesting(false)
            } else {
                Label(component.shortLabel, systemImage: component.symbol).labelStyle(CompactChipLabelStyle())
                    .frame(height: snapshot.menuBar ? 18 : 24)
            }
        }
        .padding(.horizontal, snapshot.menuBar && showsLive ? 0 : 5)
        .background(selected ? accent.opacity(0.3) : hovered == component ? palette.overlay(0.1) : .clear, in: shape)
        .overlay(shape.strokeBorder(selected || focusedComponent == component ? accent : .clear, lineWidth: 1.5))
        .contentShape(shape)
        .opacity(dragged == component ? 0.35 : 1)
        .help(showsLive ? component.label : L10n.text("main.collapsed.nothing_now", component.label))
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
        .accessibilityAction(named: Text(L10n.text("layout.move_left"))) { layout.move(component, to: .leading) }
        .accessibilityAction(named: Text(L10n.text("layout.move_right"))) { layout.move(component, to: .trailing) }
        .accessibilityAction(named: Text(L10n.text("main.collapsed.remove"))) { layout.hide(component) }
        .contextMenu {
            Button(L10n.text("layout.move_left")) { layout.move(component, to: .leading) }
            Button(L10n.text("layout.move_right")) { layout.move(component, to: .trailing) }
            Button(L10n.text("layout.earlier")) { layout.shift(component, by: -1, enabled: providers) }
            Button(L10n.text("layout.later")) { layout.shift(component, by: 1, enabled: providers) }
            Divider()
            Button(L10n.text("main.collapsed.remove")) { layout.hide(component) }
        }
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
                let point = value.location
                let lanes = dropRegions.filter { $0.before == nil }
                guard let lane = lanes.min(by: { distance(point, $0.frame) < distance(point, $1.frame) })?.lane else { return }
                let before = dropRegions.filter { $0.lane == lane && $0.before != nil }
                    .sorted { $0.frame.midX < $1.frame.midX }
                    .first { point.x < $0.frame.midX }?.before
                layout.move(component, to: lane, before: before)
            }
    }

    private func distance(_ point: CGPoint, _ frame: CGRect) -> CGFloat {
        let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
        let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
        return dx * dx + dy * dy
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

private struct CompactEditorDropRegion: Equatable {
    let lane: CompactIslandLayout.Lane
    let before: CompactBarConfiguration.Item?
    let frame: CGRect
}
private struct CompactEditorDropRegions: PreferenceKey {
    static var defaultValue: [CompactEditorDropRegion] = []
    static func reduce(value: inout [CompactEditorDropRegion], nextValue: () -> [CompactEditorDropRegion]) { value += nextValue() }
}
