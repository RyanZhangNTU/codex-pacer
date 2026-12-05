import AppKit
import PacerCore
import SwiftUI

/// Help: three ways in (the welcome guide, the user guide, an issue), then
/// one card that fits the window without scrolling. Its tabs show how to read
/// the collapsed bar and a task, the everyday actions, and how Claude calls
/// Codex. Each picture is the real components with sample data, so Help stays
/// accurate as the UI changes; troubleshooting lives in the user guide.
struct SettingsHelpPane: View {
    private static let repository = "https://github.com/RyanZhangNTU/codex-pacer"
    var onShowWelcome: (() -> Void)?
    /// Turns the window to another page, such as a step's settings.
    var openPane: ((SettingsDestination) -> Void)?
    @State private var tab: HelpTab
    /// The tallest tab seen so far, so switching never makes the card jump.
    @State private var paneHeight: CGFloat = 0

    init(onShowWelcome: (() -> Void)? = nil, openPane: ((SettingsDestination) -> Void)? = nil, tab: HelpTab = .bar) {
        self.onShowWelcome = onShowWelcome
        self.openPane = openPane
        _tab = State(initialValue: tab)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if let onShowWelcome {
                    QuickTile(symbol: "hand.wave", title: L10n.text("help.quick.welcome"),
                              detail: L10n.text("help.quick.welcome_detail"), action: onShowWelcome)
                }
                QuickTile(symbol: "book", title: L10n.text("help.link.guide"), detail: L10n.text("help.quick.guide_detail"),
                          external: true) { NSWorkspace.shared.open(Self.guide) }
                QuickTile(symbol: "exclamationmark.bubble", title: L10n.text("help.link.issues"),
                          detail: L10n.text("help.quick.issues_detail"), external: true) {
                    NSWorkspace.shared.open(URL(string: Self.repository + "/issues")!)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 14) {
                HelpTabBar(selection: $tab)
                ZStack(alignment: .topLeading) {
                    pane(tab).id(tab).transition(WelcomeMotion.page)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { paneHeight = max(paneHeight, $0) }
                }
                .frame(maxWidth: .infinity, minHeight: paneHeight, alignment: .topLeading)
            }
            .padding(EdgeInsets(top: 12, leading: 16, bottom: 16, trailing: 16))
            .frame(maxWidth: .infinity, alignment: .leading)
            .mainCardSurface(radius: 14)
        }
    }

    private static var guide: URL {
        URL(string: repository + (L10n.language == .simplifiedChinese ? "/blob/main/docs/guide.zh-CN.md" : "/blob/main/docs/guide.md"))!
    }

    @ViewBuilder private func pane(_ tab: HelpTab) -> some View {
        switch tab {
        case .kimiCode:
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.text("kimi-code.help"))
                Button(L10n.text("kimi-code.help.settings")) { openPane?(.page(SettingsPane(provider: .kimiCode))) }.buttonStyle(.link)
            }
        case .zcode:
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.text("zcode.help"))
                Button(L10n.text("zcode.help.settings")) { openPane?(.page(SettingsPane(provider: .zcode))) }.buttonStyle(.link)
            }
        case .grokBuild:
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.text("grok-build.help"))
                Button(L10n.text("grok-build.help.settings")) { openPane?(.page(SettingsPane(provider: .grokBuild))) }.buttonStyle(.link)
            }
        case .miniMax:
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.text("minimax-code.help"))
                Button(L10n.text("minimax-code.help.settings")) { openPane?(.page(SettingsPane(provider: .miniMax))) }.buttonStyle(.link)
            }
        case .bar: HelpBarGuide()
        case .task: TaskRowGuide(style: .help)
        case .everyday: HelpEverydayGuide(openPane: openPane)
        case .collaboration: CollaborationIntro(mode: .help, openSettings: { openPane?(.page(.collaboration)) })
        }
    }
}

/// Topics in the Help pane.
enum HelpTab: CaseIterable {
    case bar, task, everyday, collaboration, kimiCode, zcode, grokBuild, miniMax

    var title: String {
        switch self {
        case .kimiCode: AgentProvider.kimiCode.displayName
        case .zcode: AgentProvider.zcode.displayName
        case .grokBuild: AgentProvider.grokBuild.displayName
        case .miniMax: AgentProvider.miniMax.displayName
        case .bar: L10n.text("help.tab.bar")
        case .task: L10n.text("help.tab.task")
        case .everyday: L10n.text("help.tab.everyday")
        case .collaboration: L10n.text("help.tab.collaboration")
        }
    }
}

/// The topics as a row of tabs at the top of the card, each with its mark
/// in the accent; the chosen one sits on a soft fill.
private struct HelpTabBar: View {
    @Binding var selection: HelpTab
    @Environment(\.pacerAccent) private var accent

    var body: some View {
        HStack(spacing: 4) {
            ForEach(HelpTab.allCases, id: \.self) { tab in
                let selected = tab == selection
                Button { withAnimation(.easeInOut(duration: 0.2)) { selection = tab } } label: {
                    HStack(spacing: 7) {
                        icon(tab)
                        Text(tab.title).font(.system(size: 13, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .lineLimit(1)
                    }
                    .padding(.leading, 9).padding(.trailing, 11).frame(height: 30)
                    .background(MainPalette.fill.opacity(selected ? 1 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("settings.pane.help"))
    }

    @ViewBuilder private func icon(_ tab: HelpTab) -> some View {
        switch tab {
        case .kimiCode: ProviderAppIcon(provider: .kimiCode, size: 15)
        case .zcode: ProviderAppIcon(provider: .zcode, size: 15)
        case .grokBuild: ProviderAppIcon(provider: .grokBuild, size: 15)
        case .miniMax: ProviderAppIcon(provider: .miniMax, size: 15)
        case .bar: BarMark().frame(width: 15, height: 15).foregroundStyle(accent)
        case .task: TaskMark().frame(width: 15, height: 15).foregroundStyle(accent)
        case .everyday: Image(systemName: "cursorarrow").font(.system(size: 13, weight: .medium)).foregroundStyle(accent)
                .frame(width: 15, height: 15)
        case .collaboration:
            ZStack(alignment: .topLeading) {
                ProviderAppIcon(provider: .claude, size: 13)
                ProviderAppIcon(provider: .codex, size: 12).offset(x: 8, y: 4)
            }
            .frame(width: 21, height: 16, alignment: .topLeading)
            .accessibilityHidden(true)
        }
    }
}

/// The collapsed bar hanging from the menu bar: a badge and a value.
private struct BarMark: View {
    var body: some View {
        Canvas { context, size in
            let unit = size.width / 16
            var bar = Path(roundedRect: CGRect(x: 1.5 * unit, y: 3.5 * unit, width: 13 * unit, height: 6.5 * unit),
                           cornerRadii: .init(bottomLeading: 2.5 * unit, bottomTrailing: 2.5 * unit))
            bar.closeSubpath()
            context.stroke(bar, with: .foreground, style: StrokeStyle(lineWidth: 1.5 * unit, lineJoin: .round))
            context.fill(Path(ellipseIn: CGRect(x: 3.5 * unit, y: 5.5 * unit, width: 2.2 * unit, height: 2.2 * unit)), with: .foreground)
            var value = Path()
            value.move(to: CGPoint(x: 9 * unit, y: 6.6 * unit))
            value.addLine(to: CGPoint(x: 12 * unit, y: 6.6 * unit))
            context.stroke(value, with: .foreground, style: StrokeStyle(lineWidth: 1.4 * unit, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}

/// A task line: its round icon and two lines of text.
private struct TaskMark: View {
    var body: some View {
        Canvas { context, size in
            let unit = size.width / 16
            context.stroke(Path(ellipseIn: CGRect(x: 1.5 * unit, y: 5 * unit, width: 6 * unit, height: 6 * unit)),
                           with: .foreground, lineWidth: 1.5 * unit)
            var lines = Path()
            lines.move(to: CGPoint(x: 9.5 * unit, y: 6 * unit)); lines.addLine(to: CGPoint(x: 14.5 * unit, y: 6 * unit))
            lines.move(to: CGPoint(x: 9.5 * unit, y: 10 * unit)); lines.addLine(to: CGPoint(x: 12.9 * unit, y: 10 * unit))
            context.stroke(lines, with: .foreground, style: StrokeStyle(lineWidth: 1.5 * unit, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}

/// A way into more help: a symbol, a title and what it opens, on one low
/// tile. Links out of Pacer carry an arrow.
private struct QuickTile: View {
    let symbol: String
    let title: String
    let detail: String
    var external = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: action) {
            HStack(spacing: 10) {
                FeatureSymbol(symbol: symbol, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 52, maxHeight: .infinity, alignment: .leading)
            .overlay(alignment: .topTrailing) {
                if external {
                    Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                        .padding(.top, 8).padding(.trailing, 9)
                }
            }
            .mainCardSurface(radius: 12)
            .overlay(shape.fill(Color.primary.opacity(hovering ? 0.035 : 0)))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
        .accessibilityAddTraits(external ? .isLink : .isButton)
    }
}
