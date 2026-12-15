import AppKit
import PacerCore
import SwiftUI

struct WelcomeOverviewPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cycle = 0

    private static let materials: [IslandAppearance] = [.classic, .graphite, .liquidGlass, .liquidGlassLight]
    private var showsFastPace: Bool { cycle / 2 % 2 == 1 }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
                    .frame(width: 40, height: 40).accessibilityHidden(true)
                WelcomePageTitle(key: "main.welcome.title")
            }
            screen.padding(.top, 14)
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.text("welcome.customize.title"))
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.leading, 4).accessibilityAddTraits(.isHeader)
                HStack(spacing: 12) {
                    customizationCard("settings.pane.appearance", detail: "welcome.customize.appearance") {
                        WelcomeScreenPreview(menuBarHeight: 14) { size in
                            ZStack {
                                WelcomeMiniBar(appearance: Self.materials[cycle % Self.materials.count])
                                    .id(cycle % Self.materials.count).transition(.opacity)
                            }
                            .position(x: size.width / 2, y: 9)
                        }
                    }
                    customizationCard("main.pane.position_expand", detail: "welcome.customize.position") {
                        WelcomeScreenPreview(menuBarHeight: 14) { size in
                            ZStack(alignment: .topLeading) {
                                positionPreview(cycle % 4, size: size)
                                    .id(cycle % 4).transition(.opacity)
                            }
                        }
                    }
                    customizationCard("welcome.customize.content", detail: "layout.subtitle") {
                        WelcomeScreenPreview(menuBarHeight: 14) { size in
                            ZStack {
                                WelcomeMiniBar(content: cycle % 4, width: 145)
                                    .id(cycle % 4).transition(.opacity)
                            }
                            .position(x: size.width / 2, y: 9)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 640).padding(.top, 14)
        }
        .padding(.top, 26)
        .task(id: reduceMotion) {
            guard !reduceMotion else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(2200)) } catch { return }
                guard !Task.isCancelled else { return }
                withAnimation(WelcomeMotion.fade) { cycle = (cycle + 1) % 12 }
            }
        }
    }

    private var screen: some View {
        WelcomeScreenPreview(menuBarHeight: 32, radius: 14, showsMenuItems: true) { _ in
            projection(from: CGPoint(x: 146, y: 16), to: CGPoint(x: 146, y: 112), width: 76)
            projection(from: CGPoint(x: 457, y: 16), to: CGPoint(x: 440, y: 108), width: 92)
            collapsedBar.position(x: 320, y: 16)
            ForEach([146.0, 457.0], id: \.self) { x in
                Circle().strokeBorder(.white.opacity(0.7), lineWidth: 1)
                    .frame(width: 26, height: 26).position(x: x, y: 16).accessibilityHidden(true)
            }
            Path { path in
                path.move(to: CGPoint(x: 192, y: 30))
                path.addLine(to: CGPoint(x: 207, y: 46))
            }
            .stroke(.white.opacity(0.6), lineWidth: 1).accessibilityHidden(true)
            Circle().fill(.white).frame(width: 4, height: 4).position(x: 192, y: 30).accessibilityHidden(true)
            tag("welcome.bar.speed").position(x: 252, y: 58)
            lens(size: 76) { ActivityBadge(activity: WelcomeBarSample.tasks, size: 52) }
                .accessibilityHidden(true).position(x: 146, y: 112)
            tag("welcome.bar.tasks", width: 250).position(x: 146, y: 172)
            lens(size: 92) {
                ZStack {
                    WelcomeBarSample.quota(size: 78, remaining: 64, time: 0.40).opacity(showsFastPace ? 0 : 1)
                    WelcomeBarSample.quota(size: 78, remaining: 30, time: 0.58).opacity(showsFastPace ? 1 : 0)
                }
            }
            .accessibilityHidden(true).position(x: 440, y: 108)
            quotaLegend.position(x: 563, y: 105)
            verdict.position(x: 440, y: 174)
        }
        .frame(width: 640, height: 200)
        .environment(\.pacerPreviewPalette, .init(isLight: false))
    }

    private var collapsedBar: some View {
        ZStack {
            ActivityBadge(activity: WelcomeBarSample.tasks).position(x: 24, y: 16)
            // The real bar leaves one gap (about 10 points) after the badge.
            WelcomeBarValue(number: "102", unit: "t/s", scale: 1).fixedSize()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).padding(.leading, 44)
            WelcomeBarSample.quota(size: 20, remaining: 64, time: 0.40).position(x: 335, y: 16)
            WelcomeBarValue(number: "64", unit: "%", scale: 1, color: WelcomeBarSample.claude).position(x: 369, y: 16)
        }
        .frame(width: 396, height: 32)
        .modifier(IslandSurface(appearance: .classic, attached: true, expanded: false, collapsedRadius: 13, notchBlack: 1))
        .accessibilityHidden(true)
    }

    private func projection(from: CGPoint, to: CGPoint, width: CGFloat) -> some View {
        Path { path in
            path.move(to: CGPoint(x: from.x - 11, y: from.y + 10))
            path.addLine(to: CGPoint(x: from.x + 11, y: from.y + 10))
            path.addLine(to: CGPoint(x: to.x + width / 2, y: to.y))
            path.addLine(to: CGPoint(x: to.x - width / 2, y: to.y))
            path.closeSubpath()
        }
        .fill(.white.opacity(0.08)).accessibilityHidden(true)
    }

    private func lens<Content: View>(size: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(width: size, height: size)
            .background(.black.opacity(0.86), in: Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.22)))
            .shadow(color: .black.opacity(0.35), radius: 10, y: 6)
    }

    /// A caption over the wallpaper: one line at its own width, or wrapped
    /// within `width`.
    private func tag(_ key: String, width: CGFloat? = nil) -> some View {
        Text(L10n.text(key)).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
            .multilineTextAlignment(.center).fixedSize(horizontal: width == nil, vertical: true)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 8))
            .frame(width: width)
    }

    private var quotaLegend: some View {
        VStack(alignment: .leading, spacing: 9) {
            quotaLegendItem("welcome.quota.arc", detail: "welcome.quota.arc_detail") {
                Circle().trim(from: 0, to: 0.45)
                    .stroke(WelcomeBarSample.claude, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(143)).frame(width: 15, height: 15)
            }
            quotaLegendItem("welcome.quota.tick", detail: "welcome.quota.tick_detail") {
                Capsule().fill(WelcomeBarSample.claude.opacity(0.45)).frame(width: 17, height: 3.4)
                    .overlay { Capsule().fill(.white).frame(width: 2.6, height: 13) }
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 8)
        .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 10))
        .frame(width: 130)
    }

    private func quotaLegendItem<Mark: View>(_ key: String, detail: String, @ViewBuilder mark: () -> Mark) -> some View {
        HStack(spacing: 7) {
            mark().frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(L10n.text(key)).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                Text(L10n.text(detail)).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.82))
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var verdict: some View {
        ZStack {
            HStack(spacing: 6) {
                Image(systemName: showsFastPace ? "exclamationmark" : "checkmark")
                    .font(.system(size: 9, weight: .heavy)).foregroundStyle(.black.opacity(0.8))
                    .frame(width: 14, height: 14)
                    .background(showsFastPace ? PacerPalette(isLight: false).attention : MainPalette.positive, in: Circle())
                    .accessibilityHidden(true)
                Text(L10n.text(showsFastPace ? "welcome.quota.fast" : "welcome.quota.on_track"))
                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white)
            }
            .padding(.leading, 6).padding(.trailing, 10).frame(height: 22)
            .background(.black.opacity(0.56), in: Capsule())
            .id(showsFastPace).transition(.opacity)
        }
    }

    private func customizationCard<Art: View>(_ key: String, detail: String, @ViewBuilder art: () -> Art) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            art().frame(height: 70).accessibilityHidden(true)
            Text(L10n.text(key)).font(.system(size: 13, weight: .semibold)).padding(.top, 9)
            Text(L10n.text(detail)).font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 3)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .mainCardSurface(radius: 14)
    }

    @ViewBuilder private func positionPreview(_ position: Int, size: CGSize) -> some View {
        switch position {
        case 0: WelcomeMiniBar().position(x: size.width / 2, y: 9)
        case 1: WelcomeDockedStrip().frame(width: 12, height: 40).position(x: size.width - 5, y: 42)
        case 2: WelcomeMiniBar(attached: false, width: 112).position(x: size.width * 0.42, y: 47)
        default:
            WelcomeMenuBarItems().frame(width: size.width - 12, height: 14, alignment: .trailing)
                .position(x: (size.width - 12) / 2, y: 7)
        }
    }
}

enum WelcomeBarSample {
    static let tasks = HeaderActivity(core: .count(2), activeCount: 2, orbit: [.codex: 2],
        tasks: [.init(provider: .codex, fraction: 0.48), .init(provider: .codex, fraction: 0.76)])
    static let oneTask = HeaderActivity(core: .count(1), activeCount: 1, orbit: [.codex: 1])
    static var claude: Color { AgentProvider.claude.shade(light: false) }
    static var dockInk: Color { AgentProvider.codex.shade(light: false) }

    static func ring(_ provider: AgentProvider, remaining: Double, time: Double? = nil, light: Bool = false) -> QuotaRingsGlyph.Ring {
        .init(tint: provider.shade(light: light), remaining: remaining, stale: false, time: time)
    }

    static func quota(size: CGFloat, remaining: Double, time: Double) -> some View {
        QuotaRingsGlyph(rings: [ring(.claude, remaining: remaining, time: time)], size: size)
            .frame(width: size, height: size)
    }
}

struct WelcomeBarValue: View {
    let number: String
    var unit: String?
    let scale: Double
    var color: Color?
    @Environment(\.pacerPreviewPalette) private var previewPalette

    var body: some View {
        CompactValueText(number: number, unit: unit, metrics: .init(scale: scale),
            color: color ?? (previewPalette ?? .current).primary)
    }
}

private struct WelcomeMiniBar: View {
    var appearance: IslandAppearance = .classic
    var content = 0
    var attached = true
    var width: CGFloat = 121
    private let scale = 0.66

    var body: some View {
        HStack(spacing: 4) {
            switch content {
            case 1:
                ActivityBadge(activity: WelcomeBarSample.tasks, size: 12)
                Spacer(minLength: 0)
                WelcomeBarValue(number: "¥86", scale: scale, color: AgentProvider.deepseek.shade(light: appearance.isLight))
            case 2:
                WelcomeBarValue(number: "42", unit: "t/s", scale: scale)
                Spacer(minLength: 0)
                rings([WelcomeBarSample.ring(.codex, remaining: 58), WelcomeBarSample.ring(.claude, remaining: 81)])
                WelcomeBarValue(number: "81", unit: "%", scale: scale, color: AgentProvider.claude.shade(light: appearance.isLight))
            case 3:
                ActivityBadge(activity: WelcomeBarSample.oneTask, size: 12)
                Text(L10n.text("activity.thinking")).font(.system(size: 8.5, weight: .semibold))
                Spacer(minLength: 0)
                WelcomeBarValue(number: "42", unit: "t/s", scale: scale)
            default:
                ActivityBadge(activity: WelcomeBarSample.tasks, size: 12)
                WelcomeBarValue(number: "42", unit: "t/s", scale: scale)
                Spacer(minLength: 0)
                rings([WelcomeBarSample.ring(.codex, remaining: 58, light: appearance.isLight)])
                WelcomeBarValue(number: "58", unit: "%", scale: scale, color: AgentProvider.codex.shade(light: appearance.isLight))
            }
        }
        .foregroundStyle(PacerPalette(isLight: appearance.isLight).primary)
        .padding(.horizontal, 8).frame(width: width, height: 18)
        .environment(\.pacerPreviewPalette, .init(isLight: appearance.isLight))
        .modifier(IslandSurface(appearance: appearance, attached: attached, expanded: false, collapsedRadius: 8))
    }

    private func rings(_ rings: [QuotaRingsGlyph.Ring]) -> some View {
        let glyph = QuotaRingsGlyph(rings: rings, layout: .sideBySide, size: 10)
        return glyph.frame(width: glyph.frameSize.width, height: glyph.frameSize.height)
    }
}

/// Separate menu bar icons: the task badge and one quota, with no island around them.
private struct WelcomeMenuBarItems: View {
    var body: some View {
        let glyph = QuotaRingsGlyph(rings: [WelcomeBarSample.ring(.codex, remaining: 58)], layout: .sideBySide, size: 9)
        HStack(spacing: 7) {
            ActivityBadge(activity: WelcomeBarSample.tasks, size: 10)
            HStack(spacing: 3) {
                glyph.frame(width: glyph.frameSize.width, height: glyph.frameSize.height)
                WelcomeBarValue(number: "58", unit: "%", scale: 0.6, color: AgentProvider.codex.shade(light: false))
            }
        }
        .foregroundStyle(PacerPalette(isLight: false).primary)
        .environment(\.pacerPreviewPalette, .init(isLight: false))
    }
}

private struct WelcomeDockedStrip: View {
    var body: some View {
        Color.clear
            .modifier(IslandSurface(appearance: .classic, attached: false, flatEdge: .right, expanded: false, collapsedRadius: 7))
            .overlay { Capsule().strokeBorder(WelcomeBarSample.dockInk.opacity(0.8), lineWidth: 1.5) }
    }
}

struct WelcomePlacementPreview: View {
    enum Mode { case notch, floating, menuBar }
    let mode: Mode
    var model: IslandModel? = nil

    init(attached: Bool) { self.mode = attached ? .notch : .floating }
    init(mode: Mode, model: IslandModel) { self.mode = mode; self.model = model }

    var body: some View {
        WelcomeScreenPreview(menuBarHeight: 14) { size in
            switch mode {
            case .notch:
                Color.clear.frame(width: 92, height: 14)
                    .modifier(IslandSurface(appearance: .classic, attached: true, expanded: false, collapsedRadius: 7, notchBlack: 1))
                    .position(x: size.width / 2, y: 7)
                WelcomePointer().frame(width: 11, height: 18).position(x: size.width * 0.68, y: 79)
            case .floating:
                WelcomeMiniBar(attached: false, width: 124).position(x: 112, y: 65)
                Path { path in
                    path.move(to: CGPoint(x: 184, y: 64))
                    path.addLine(to: CGPoint(x: size.width - 18, y: 64))
                }
                .stroke(.white.opacity(0.45), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0.5, 5]))
                WelcomeDockedStrip().frame(width: 16, height: 52).position(x: size.width - 2, y: 66)
                WelcomePointer().frame(width: 11, height: 18).position(x: 138, y: 75)
            case .menuBar:
                if let model {
                    let light = model.menuBarLight ?? false
                    Rectangle().fill(light ? Color(white: 0.88) : Color(white: 0.23))
                        .frame(width: size.width, height: 14)
                        .overlay(alignment: .trailing) {
                            MenuBarMiniBar(model: model, snapshot: model.compactBarSnapshot(menuBar: true), light: light)
                                .environment(\.islandLayoutProbe, true)
                                .scaleEffect(14 / MenuBarMiniBar.height, anchor: .trailing)
                                .padding(.trailing, 6)
                        }
                        .position(x: size.width / 2, y: 7)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(AgentProvider.codex.shade(light: false).opacity(0.45)).frame(width: 12, height: 12)
                        Capsule().fill(.white.opacity(0.7)).frame(width: 44, height: 4)
                    }
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(AgentProvider.claude.shade(light: false).opacity(0.45)).frame(width: 12, height: 12)
                        Capsule().fill(.white.opacity(0.5)).frame(width: 32, height: 4)
                    }
                    HStack(spacing: 12) {
                        Circle().trim(from: 0, to: 0.6).stroke(AgentProvider.codex.shade(light: false), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90)).frame(width: 14, height: 14)
                        Circle().trim(from: 0, to: 0.8).stroke(AgentProvider.claude.shade(light: false), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90)).frame(width: 14, height: 14)
                    }
                    .padding(.leading, 18)
                }
                .padding(10)
                .frame(width: 96, height: 68, alignment: .topLeading)
                .modifier(IslandSurface(appearance: .classic, attached: false, expanded: true, collapsedRadius: 10))
                .position(x: size.width - 56, y: 52)
                WelcomePointer().frame(width: 11, height: 18).position(x: size.width - 14, y: 16)
            }
        }
        .frame(height: 124)
        .accessibilityHidden(true)
    }
}

/// Desktop backdrop for the collapsed bar and the smaller placement examples.
struct WelcomeScreenPreview<Content: View>: View {
    let menuBarHeight: CGFloat
    var radius: CGFloat = 8
    var showsMenuItems = false
    @ViewBuilder let content: (CGSize) -> Content

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                WelcomeWallpaper()
                HStack(spacing: 10) {
                    if showsMenuItems {
                        Image(systemName: "apple.logo").font(.system(size: 12))
                        menuItems([26, 22])
                        Spacer()
                        menuItems([14, 34])
                    }
                }
                .foregroundStyle(.white.opacity(0.8)).padding(.horizontal, 14)
                .frame(maxWidth: .infinity).frame(height: menuBarHeight)
                .background(.black.opacity(0.22)).accessibilityHidden(true)
                content(geometry.size)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: radius))
        .overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(.white.opacity(0.14), lineWidth: 0.5) }
    }

    private func menuItems(_ widths: [CGFloat]) -> some View {
        ForEach(widths, id: \.self) { width in
            Capsule().frame(width: width, height: 6).opacity(0.55)
        }
    }
}

/// The guide's desktop, drawn as the design's soft glows. Gradients instead of
/// blurred circles keep the glows the same at every size.
struct WelcomeWallpaper: View {
    private static let blue = Color(red: 77 / 255, green: 140 / 255, blue: 191 / 255).opacity(0.85)
    private static let peach = Color(red: 250 / 255, green: 199 / 255, blue: 140 / 255).opacity(0.9)

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                LinearGradient(stops: [
                    .init(color: Color(red: 0x3D / 255, green: 0x4D / 255, blue: 0x78 / 255), location: 0),
                    .init(color: Color(red: 0x73 / 255, green: 0x5F / 255, blue: 0x8F / 255), location: 0.52),
                    .init(color: Color(red: 0xDB / 255, green: 0x94 / 255, blue: 0x78 / 255), location: 1),
                ], startPoint: diagonal(size, from: true), endPoint: diagonal(size, from: false))
                glow(Self.blue, at: UnitPoint(x: 0.2, y: 0.52), reach: 0.36, in: size)
                glow(Self.peach, at: UnitPoint(x: 0.76, y: 0.62), reach: 0.34, in: size)
            }
        }
    }

    /// The ends of a 45° gradient line that reaches both corners, whatever
    /// the shape.
    private func diagonal(_ size: CGSize, from: Bool) -> UnitPoint {
        guard size.width > 0, size.height > 0 else { return from ? .topLeading : .bottomTrailing }
        let half = (size.width + size.height) / 4, sign: CGFloat = from ? -1 : 1
        return UnitPoint(x: 0.5 + sign * half / size.width, y: 0.5 + sign * half / size.height)
    }

    /// A glow that fades out at `reach` of the way to the farthest corner.
    private func glow(_ color: Color, at center: UnitPoint, reach: CGFloat, in size: CGSize) -> some View {
        let dx = max(center.x, 1 - center.x) * size.width, dy = max(center.y, 1 - center.y) * size.height
        return RadialGradient(colors: [color, color.opacity(0)], center: center, startRadius: 0,
                              endRadius: max(1, reach * (dx * dx + dy * dy).squareRoot()))
    }
}
