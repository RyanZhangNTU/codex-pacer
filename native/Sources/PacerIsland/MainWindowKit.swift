import AppKit
import PacerCore
import SwiftUI

/// The main window's own look: a calm page, small gray section labels and
/// rounded cards of 44-point rows, the way the design drafts draw it. Colors
/// adapt to light and dark; the island's components sit on `islandSurface`,
/// which stays dark like the island itself.
enum MainPalette {
    static func dynamic(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
    static let page = dynamic(dark: NSColor(srgbRed: 0.106, green: 0.106, blue: 0.118, alpha: 1),
                              light: NSColor(srgbRed: 0.957, green: 0.957, blue: 0.965, alpha: 1))
    static let card = dynamic(dark: NSColor(srgbRed: 0.141, green: 0.141, blue: 0.157, alpha: 1), light: .white)
    static let cardBorder = dynamic(dark: NSColor(white: 1, alpha: 0.07), light: NSColor(white: 0, alpha: 0.08))
    static let separator = dynamic(dark: NSColor(white: 1, alpha: 0.06), light: NSColor(white: 0, alpha: 0.07))
    static let fill = dynamic(dark: NSColor(white: 1, alpha: 0.07), light: NSColor(white: 0, alpha: 0.05))
    static let selectedFill = dynamic(dark: NSColor(white: 1, alpha: 0.16), light: .white)
    static let button = dynamic(dark: NSColor(white: 1, alpha: 0.12), light: NSColor(white: 0, alpha: 0.07))
    static let infoFill = dynamic(dark: NSColor(white: 1, alpha: 0.05), light: NSColor(white: 0, alpha: 0.04))
    /// The island is always dark, so its components keep a dark card.
    static let islandSurface = Color(red: 0.141, green: 0.141, blue: 0.157)
    static let positive = Color(red: 0.2, green: 0.84, blue: 0.29)
    static let attention = dynamic(dark: NSColor(PacerPalette(isLight: false).attention), light: NSColor(PacerPalette(isLight: true).attention))
}

/// A scrolling page with its content in one centered column.
struct MainPage<Content: View>: View {
    var maxWidth: CGFloat = 640
    /// The page scrolls back to its top whenever this value changes.
    var resetScroll: AnyHashable? = nil
    @ViewBuilder let content: Content
    private static var top: String { "MainPage.top" }

    var body: some View {
        ScrollViewReader { proxy in
            CueScrollView(fade: .into(MainPalette.page)) {
                VStack(alignment: .leading, spacing: 22) { content }
                    .frame(maxWidth: maxWidth, alignment: .leading)
                    .padding(.horizontal, 32).padding(.top, 22).padding(.bottom, 32)
                    .frame(maxWidth: .infinity)
                    .id(Self.top)
            }
            .onChange(of: resetScroll) { _, _ in proxy.scrollTo(Self.top, anchor: .top) }
        }
        .background(MainPalette.page)
    }
}

/// A vertical scroll view that shows when more lies below, since a trackpad
/// hides the scroller and the first screen can end right between two cards.
/// While more than a point is below, its bottom 36 points fade; when it
/// appears taller than its frame, its scroll indicator flashes once. A page
/// is a new view each time it opens; the sidebar only with the window.
struct CueScrollView<Content: View>: View {
    enum Fade {
        /// Over a solid background: the bottom blends into that color, clear of the scroller.
        case into(Color)
        /// Over a translucent one: the content itself fades out.
        case clear
    }
    let fade: Fade
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var contentBottom: CGFloat = 0
    @State private var viewport: CGFloat = 0
    @State private var flashes = 0
    static var fadeHeight: CGFloat { 36 }
    private static var space: String { "CueScrollView" }

    /// More than a point of the content is still below the visible part.
    static func hasMoreBelow(contentBottom: CGFloat, viewport: CGFloat) -> Bool { contentBottom - viewport > 1 }

    var body: some View {
        let more = Self.hasMoreBelow(contentBottom: contentBottom, viewport: viewport)
        let motion: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.2)
        ScrollView {
            content
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.space)).maxY } action: { contentBottom = $0 }
                .background {
                    if #available(macOS 15, *) { EmptyView() } else { ScrollerFlash(trigger: flashes) }
                }
        }
        .coordinateSpace(.named(Self.space))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
        .scrollIndicators(.automatic)
        .modifier(IndicatorFlash(trigger: flashes))
        .overlay(alignment: .bottom) {
            if case let .into(color) = fade {
                LinearGradient(colors: [color.opacity(0), color], startPoint: .top, endPoint: .bottom)
                    .frame(height: Self.fadeHeight)
                    .padding(.trailing, 16)
                    .opacity(more ? 1 : 0)
                    .animation(motion, value: more)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .mask {
            if case .clear = fade {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(more ? 0 : 1)], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fadeHeight)
                        .animation(motion, value: more)
                }
            } else {
                Color.black
            }
        }
        .task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if Self.hasMoreBelow(contentBottom: contentBottom, viewport: viewport) { flashes += 1 }
        }
    }
}

private struct IndicatorFlash: ViewModifier {
    let trigger: Int
    func body(content: Content) -> some View {
        if #available(macOS 15, *) { content.scrollIndicatorsFlash(trigger: trigger) } else { content }
    }
}

/// macOS 14 has no SwiftUI flash; this sits inside the content and flashes
/// the scroll view around it.
private struct ScrollerFlash: NSViewRepresentable {
    let trigger: Int
    final class Coordinator { var shown = 0 }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        guard trigger != context.coordinator.shown else { return }
        context.coordinator.shown = trigger
        DispatchQueue.main.async { view.enclosingScrollView?.flashScrollers() }
    }
}

/// The page title with an optional line under it, a leading tile and a
/// trailing control.
struct PageHeader<Leading: View, Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    /// Follows the subtitle on its line.
    var note: AnyView? = nil
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            leading
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 22, weight: .bold)).accessibilityAddTraits(.isHeader)
                if let subtitle {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(subtitle)
                        if let note { note }
                    }.font(.system(size: 12.5)).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Spacer(minLength: 12)
            trailing
        }
    }
}

extension PageHeader where Leading == EmptyView, Trailing == EmptyView {
    init(title: String, subtitle: String? = nil) {
        self.init(title: title, subtitle: subtitle, leading: { EmptyView() }, trailing: { EmptyView() })
    }
}

extension PageHeader where Leading == EmptyView {
    init(title: String, subtitle: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.init(title: title, subtitle: subtitle, leading: { EmptyView() }, trailing: trailing)
    }
}

/// A part of a page: its gray name above its cards, with column names or
/// controls at the end of that line. With `open` the name leads to the page
/// that has more.
struct MainSection<Trailing: View, Content: View>: View {
    let title: String
    var note: String?
    var open: (() -> Void)?
    var help = ""
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let open {
                    Button(action: open) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            label
                            Image(systemName: "chevron.right").font(.system(size: 9.5, weight: .semibold)).accessibilityHidden(true)
                        }.foregroundStyle(hovered ? .primary : .secondary).contentShape(Rectangle())
                    }.buttonStyle(.plain).onHover { hovered = $0 }.help(help).accessibilityHint(help)
                } else { label.foregroundStyle(.secondary).help(help) }
                if let note { Text(note).font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1) }
                Spacer(minLength: 8)
                trailing
            }
            .frame(minHeight: 18).padding(.horizontal, 4)
            content
        }
    }
    private var label: some View { Text(title).font(.system(size: 12, weight: .semibold)).fixedSize().accessibilityAddTraits(.isHeader) }
}
extension MainSection where Trailing == EmptyView {
    init(title: String, note: String? = nil, open: (() -> Void)? = nil, help: String = "", @ViewBuilder content: () -> Content) {
        self.init(title: title, note: note, open: open, help: help, trailing: { EmptyView() }, content: content)
    }
}

/// A gray label, a card of rows divided by hairlines, and an optional note.
/// Each child of `content` is one row of at least 44 points.
struct MainCard<Content: View>: View {
    var title: String? = nil
    var footer: String? = nil
    var padding: CGFloat = 14
    /// Shown at the end of the title line, such as column names.
    var titleTrailing: AnyView? = nil
    /// An ⓘ beside the title that opens this explanation under it.
    var info: String? = nil
    @ViewBuilder let content: Content
    @State private var showsInfo = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if title != nil || titleTrailing != nil {
                HStack(spacing: 0) {
                    if let title {
                        Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                        if info != nil { InfoButton(title: title, isOn: $showsInfo).padding(.leading, 4) }
                    }
                    Spacer(minLength: 8)
                    if let titleTrailing { titleTrailing }
                }
                .frame(minHeight: 20)
                .padding(.leading, 4).padding(.trailing, padding + 1)
                if showsInfo, let info { InfoBox(text: info).padding(.horizontal, 4) }
            }
            _VariadicView.Tree(CardRows()) { content }
                .padding(.horizontal, padding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .mainCardSurface()
                .toggleStyle(CardSwitchStyle())
                .labeledContentStyle(CardLabeledContentStyle())
            if let footer {
                Text(footer).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
            }
        }
    }
}

private struct CardRows: _VariadicView_MultiViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        let first = children.first?.id
        VStack(alignment: .leading, spacing: 0) {
            ForEach(children) { child in
                if child.id != first { Rectangle().fill(MainPalette.separator).frame(height: 1) }
                child.padding(.vertical, 8).frame(minHeight: 44, alignment: .leading)
            }
        }
    }
}

extension View {
    /// The card surface the drafts use.
    func mainCardSurface(radius: CGFloat = 12) -> some View {
        background(MainPalette.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(MainPalette.cardBorder))
    }

    /// A card for the island's own components, in the island's tone: dark,
    /// or light under Light Liquid Glass.
    func islandSurface(radius: CGFloat = 14) -> some View {
        let light = PacerPalette.light
        return background(light ? IslandAppearance.lightFace : MainPalette.islandSurface, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(PacerPalette.overlay(light ? 0.1 : 0.07)))
            .environment(\.colorScheme, light ? .light : .dark)
    }
}

/// The label on the left and the switch at the row's end.
struct CardSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.label.font(.system(size: 13))
            Spacer(minLength: 8)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .labelsHidden().toggleStyle(.switch)
        }
    }
}

struct CardLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.label.font(.system(size: 13))
            Spacer(minLength: 8)
            configuration.content.foregroundStyle(.secondary)
        }
    }
}

/// One row: a title with an optional ⓘ that opens a short explanation under
/// it, then whatever the row holds at its end.
struct CardRow<Trailing: View>: View {
    let title: String
    var detail: String? = nil
    var info: String? = nil
    @ViewBuilder var trailing: Trailing
    @State private var showsInfo = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(title).font(.system(size: 13))
                        if info != nil { InfoButton(title: title, isOn: $showsInfo) }
                    }
                    if let detail {
                        Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                trailing
            }
            if showsInfo, let info { InfoBox(text: info) }
        }
    }
}

extension CardRow where Trailing == EmptyView {
    init(title: String, detail: String? = nil, info: String? = nil) {
        self.init(title: title, detail: detail, info: info, trailing: { EmptyView() })
    }
}

/// A switch row with an optional explanation behind ⓘ.
struct CardToggle: View {
    let title: String
    var detail: String? = nil
    var info: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        CardRow(title: title, detail: detail, info: info) {
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch)
        }
    }
}

/// The progress ring switch for a service Pacer sets up a reporting tool
/// for: what the setup did under the title, and Retry when it failed.
struct ProgressRingToggle: View {
    var info: String
    @Binding var isOn: Bool
    var status: String? = nil
    var canRetry = false
    var retry: () -> Void = {}
    var secondaryTitle: String? = nil
    var secondaryAction: () -> Void = {}

    var body: some View {
        CardRow(title: L10n.text("main.claude.ring"), detail: status, info: info) {
            HStack(spacing: 8) {
                if canRetry { Button(L10n.text("connections.retry"), action: retry).buttonStyle(.main) }
                if let secondaryTitle { Button(secondaryTitle, action: secondaryAction).buttonStyle(.main) }
                Toggle(L10n.text("main.claude.ring"), isOn: $isOn).labelsHidden().toggleStyle(.switch)
            }
        }
    }
}

/// A menu choice at the row's end.
struct CardPicker<Value: Hashable>: View {
    let title: String
    var info: String? = nil
    @Binding var selection: Value
    /// Each choice and what it shows, in menu order.
    let options: [(Value, String)]

    var body: some View {
        CardRow(title: title, info: info) {
            OutlineMenu(title: title, selection: $selection, options: options)
        }
    }
}

/// A menu drawn as a line: the current choice and a chevron in a hairline
/// frame instead of the filled pop-up button. The menu itself stays the
/// system's, with a check by the current choice.
struct OutlineMenu<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(Value, String)]
    var sections: [(String, [(Value, String)])] = []
    var selectionLabel: String? = nil
    var flexible = false
    /// A symbol before the choice, such as the arrows of a sort menu.
    var icon: String? = nil
    /// A sound menu lets the user hear the current choice again.
    var reselectsCurrent = false

    private var current: String { selectionLabel ?? options.first { $0.0 == selection }?.1 ?? "—" }

    private func items(_ choices: [(Value, String)]) -> some View {
        ForEach(choices.indices, id: \.self) { index in
            let value = choices[index].0
            Toggle(choices[index].1, isOn: Binding(get: { selection == value }, set: { if $0 || reselectsCurrent { selection = value } }))
        }
        .toggleStyle(.automatic)
    }

    var body: some View {
        OutlineMenuButton(title: title, current: current, icon: icon, fixed: sections.isEmpty && !flexible) {
            items(options)
            ForEach(sections.indices, id: \.self) { index in
                Section(sections[index].0) { items(sections[index].1) }
            }
        }
    }
}

/// A menu drawn as an outlined control.
struct OutlineMenuButton<Items: View>: View {
    /// Spoken as its name; `current` is what it shows.
    let title, current: String
    var icon: String? = nil
    var fixed = true
    @ViewBuilder let items: Items
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Menu { items } label: {
            HStack(spacing: 6) {
                if let icon { Image(systemName: icon).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary) }
                Text(current).font(.system(size: 12.5)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).frame(height: 26)
            .background(shape.fill(Color.primary.opacity(hovering ? 0.05 : 0)))
            .overlay(shape.strokeBorder(Color.primary.opacity(hovering ? 0.28 : 0.16)))
            .contentShape(shape)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize(horizontal: fixed, vertical: true)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityValue(current == title ? "" : current)
    }
}

/// A row that only reports: a colored dot and its state, then any action.
struct CardStatusRow<Action: View>: View {
    let title: String
    let state: String
    let tint: Color
    var help: String? = nil
    var detail: String? = nil
    @ViewBuilder var action: Action

    var body: some View {
        CardRow(title: title, detail: detail) {
            HStack(spacing: 7) {
                Circle().fill(tint).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(state).font(.system(size: 12.5))
                    .foregroundStyle(tint == MainPalette.attention || tint == .orange ? MainPalette.attention : Color.secondary)
                    .lineLimit(1)
                action
            }
            .help(help ?? "")
        }
    }
}

extension CardStatusRow where Action == EmptyView {
    init(title: String, state: String, tint: Color, help: String? = nil, detail: String? = nil) {
        self.init(title: title, state: state, tint: tint, help: help, detail: detail, action: { EmptyView() })
    }
}

/// A Status card row in the vocabulary every module page shares: green when it
/// works, gray while under way, orange when the user has to act; at most one
/// button, anything rarer in the row's ⋯ menu.
struct ModuleStatusRow<Action: View>: View {
    let title: String
    let state: String
    let tone: ModuleMonitoring.Tone
    var info: String? = nil
    var help: String? = nil
    var detail: String? = nil
    @ViewBuilder var action: Action

    static func tint(_ tone: ModuleMonitoring.Tone) -> Color {
        switch tone {
        case .positive: MainPalette.positive
        case .neutral: .secondary
        case .attention: MainPalette.attention
        }
    }

    var body: some View {
        CardRow(title: title, detail: detail, info: info) {
            HStack(spacing: 7) {
                Circle().fill(Self.tint(tone)).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(state).font(.system(size: 12.5))
                    .foregroundStyle(tone == .attention ? MainPalette.attention : Color.secondary)
                    .lineLimit(1)
                action
            }
            .help(help ?? "")
        }
    }
}

extension ModuleStatusRow where Action == EmptyView {
    init(title: String, state: String, tone: ModuleMonitoring.Tone, info: String? = nil, help: String? = nil, detail: String? = nil) {
        self.init(title: title, state: state, tone: tone, info: info, help: help, detail: detail, action: { EmptyView() })
    }
}

/// Task Monitoring, the first row of every module page, with its one action.
struct ModuleMonitoringRow: View {
    let monitoring: ModuleMonitoring
    var info: String? = nil
    var help: String? = nil
    var openCodex: () -> Void = {}
    var retry: () -> Void = {}
    var rescan: () -> Void = {}

    var body: some View {
        ModuleStatusRow(title: L10n.text("provider.monitoring"), state: monitoring.text, tone: monitoring.tone,
                        info: info, help: help, detail: monitoring.detail) {
            switch monitoring.action {
            case .openCodex?: Button(L10n.text("codex.hooks.open"), action: openCodex).buttonStyle(.mainProminent)
            case .retry?: Button(L10n.text("connections.retry"), action: retry).buttonStyle(.main)
            case .rescan?: Button(L10n.text("settings.rescan"), action: rescan).buttonStyle(.main)
            case nil: EmptyView()
            }
        }
    }
}

/// The ⓘ beside a title; it toggles the explanation under the row.
struct InfoButton: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { isOn.toggle() }
        } label: {
            Image(systemName: "info.circle").font(.system(size: 12.5))
                .foregroundStyle(isOn ? Color.primary : Color.secondary)
                .frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text("main.info", title))
        .accessibilityValue(L10n.text(isOn ? "main.info_shown" : "main.info_hidden"))
    }
}

struct InfoBox: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 12)).lineSpacing(2).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 11).padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MainPalette.infoFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .transition(.opacity)
    }
}

/// A folding section's header row: chevron, title and a summary at the end.
struct CardDisclosure: View {
    let title: String
    var summary: String? = nil
    @Binding var isExpanded: Bool

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { isExpanded.toggle() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(title).font(.system(size: 13))
                Spacer(minLength: 8)
                if let summary { Text(summary).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, minHeight: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(L10n.text(isExpanded ? "main.info_shown" : "main.info_hidden"))
    }
}

/// The drafts' small gray button.
struct MainButtonStyle: ButtonStyle {
    var prominent = false
    /// 24 in rows; a card's own call to action is taller, and a window's
    /// main button (32 or more) is larger still.
    var height: CGFloat = 24
    /// A prominent button in another color, such as a service's own.
    var fill: Color? = nil
    var label: Color? = nil
    func makeBody(configuration: Configuration) -> some View {
        MainButtonBody(configuration: configuration, prominent: prominent, height: height, fill: fill, label: label)
    }

    private struct MainButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let prominent: Bool
        let height: CGFloat
        let fill: Color?
        let label: Color?
        @Environment(\.isEnabled) private var enabled
        @Environment(\.pacerAccent) private var accent
        var body: some View {
            let large = height >= 32
            let shape = RoundedRectangle(cornerRadius: large ? 9 : 7, style: .continuous)
            configuration.label
                .font(.system(size: large ? 13.5 : height > 24 ? 12.5 : 12, weight: large && prominent ? .semibold : .medium)).lineLimit(1)
                .foregroundStyle(label ?? (prominent ? Color.white : Color.primary))
                .padding(.horizontal, large ? 16 : 11).frame(height: height)
                .background(fill ?? (prominent ? accent : MainPalette.button), in: shape)
                .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
                .contentShape(shape)
        }
    }
}

extension ButtonStyle where Self == MainButtonStyle {
    static var main: MainButtonStyle { MainButtonStyle() }
    static var mainProminent: MainButtonStyle { MainButtonStyle(prominent: true) }
}

/// The drafts' segmented control: a gray track with the choice raised.
struct MainSegmented<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var label: String = ""
    var expandsToFitLabels = false
    var disabledOptions: Set<Value> = []

    var body: some View {
        let layout = expandsToFitLabels ? AnyLayout(ProportionalSegments()) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let selected = option.value == selection
                Button { selection = option.value } label: {
                    Text(option.title).font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .lineLimit(1).minimumScaleFactor(expandsToFitLabels ? 0.85 : 1)
                        .padding(.horizontal, expandsToFitLabels ? 8 : 12)
                        .frame(maxWidth: expandsToFitLabels ? .infinity : nil).frame(height: 24)
                        .background(selected ? MainPalette.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .shadow(color: .black.opacity(selected ? 0.12 : 0), radius: 1, y: 0.5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(disabledOptions.contains(option.value))
                .opacity(disabledOptions.contains(option.value) ? 0.45 : 1)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(MainPalette.fill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

private struct ProportionalSegments: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let idealSizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let idealWidth = idealSizes.reduce(0) { $0 + $1.width }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? idealWidth
        return CGSize(width: width, height: idealSizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let idealWidths = subviews.map { $0.sizeThatFits(.unspecified).width }
        let total = idealWidths.reduce(0, +)
        guard total > 0 else { return }
        var x = bounds.minX
        for (subview, idealWidth) in zip(subviews, idealWidths) {
            let width = bounds.width * idealWidth / total
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }
}

/// Tabs that switch a whole page between editors: centered under the page
/// header, larger than a row's segmented control so they read as the page's
/// own sections.
struct MainTabBar<Value: Hashable>: View {
    let options: [(value: Value, title: String, symbol: String)]
    @Binding var selection: Value
    var label: String = ""
    @Environment(\.pacerAccent) private var accent

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let selected = option.value == selection
                Button { selection = option.value } label: {
                    HStack(spacing: 7) {
                        Image(systemName: option.symbol).font(.system(size: 13, weight: .medium))
                            .foregroundStyle(selected ? accent : Color.secondary)
                        Text(option.title).font(.system(size: 13.5, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity).frame(height: 32)
                    .background(selected ? MainPalette.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .shadow(color: .black.opacity(selected ? 0.14 : 0), radius: 1.5, y: 0.5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .frame(width: 380)
        .background(MainPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// A text field with a chooser, for custom locations.
struct CardPathField: View {
    let title: String
    @Binding var text: String
    let prompt: String
    var issue: String? = nil
    var focus: FocusState<TextSetting?>.Binding? = nil
    var field: TextSetting? = nil
    let commit: () -> Void
    let choose: () -> Void
    var extra: AnyView? = nil
    /// Without a page's own focus tracking, the field commits when it loses focus too.
    @FocusState private var ownFocus: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 13)).frame(width: 96, alignment: .leading)
                textField
                if let extra { extra }
                Button(L10n.text("common.choose"), action: choose).buttonStyle(.main)
            }
            if let issue { Text(issue).font(.system(size: 11.5)).foregroundStyle(MainPalette.attention) }
        }
    }

    @ViewBuilder private var textField: some View {
        let base = TextField(title, text: $text, prompt: Text(prompt)).textFieldStyle(.roundedBorder).labelsHidden()
            .font(.system(size: 12.5)).onSubmit(commit)
        if let focus, let field { base.focused(focus, equals: field) }
        else { base.focused($ownFocus).onChange(of: ownFocus) { _, focused in if !focused { commit() } } }
    }
}
