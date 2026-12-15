import PacerCore
import SwiftUI

/// Help's picture of the collapsed bar, larger than life on a desktop, with
/// its six parts numbered: the task badge in its three states, speed, the
/// quota ring and a warning. Two lenses enlarge the badge and the ring. The
/// parts light up in turn until one is picked, like the guide's task page.
struct HelpBarGuide: View {
    let menuBar: Bool
    enum Part: Int, CaseIterable {
        case tasks, needsYou, ended, speed, quota, warning
        var key: String { "help.bar." + ["tasks", "needs_you", "ended", "speed", "quota", "warning"][rawValue] }
    }

    /// The bar's pieces each part lights up.
    private enum Piece { case badge, speed, quota, warning }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var focus: Part?
    @State private var picked = false
    private var autoplays: Bool { !reduceMotion && !picked }

    /// The picture is drawn in these points and stays centered in the card.
    private static let canvas = CGSize(width: 607, height: 180)
    private static let barScale: CGFloat = 1.25
    private static let badgeLens = (center: CGPoint(x: 98, y: 122), size: CGFloat(84))
    private static let quotaLens = (center: CGPoint(x: 470, y: 118), size: CGFloat(92))
    /// Where each number sits, by part.
    private static let pins: [CGPoint] = [.init(x: 66, y: 90), .init(x: 66, y: 155), .init(x: 130, y: 90),
                                          .init(x: 150, y: 47), .init(x: 436, y: 84), .init(x: 434, y: 47)]

    var body: some View {
        VStack(spacing: 10) {
            if menuBar { menuBarPicture } else { picture }
            GuideLegend(items: Part.allCases.map { .init(title: L10n.text($0.key), detail: L10n.text($0.key + "_detail")) },
                        focus: focus?.rawValue, columnSpacing: 8, rowSpacing: 4, itemPadding: 6) { pick(Part(rawValue: $0)!) }
        }
        .task(id: autoplays) {
            guard autoplays else { return }
            var index = focus.map { $0.rawValue + 1 } ?? 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(2400)) } catch { return }
                guard !Task.isCancelled, !picked else { return }
                index = index % Part.allCases.count + 1
                withAnimation(.easeInOut(duration: 0.3)) { focus = Part(rawValue: index - 1) }
            }
        }
    }

    // MARK: Picture

    private var menuBarPicture: some View {
        VStack(spacing: 10) {
            Text(L10n.text("help.bar.menu_bar")).font(.system(size: 13))
            HStack(alignment: .top, spacing: 14) {
                iconExample("layout.icons.separate", detail: "menu_bar.icons.separate_detail") {
                    ActivityBadge(activity: badge, size: 32).opacity(lit(.badge))
                    WelcomeBarSample.quota(size: 30, remaining: 64, time: 0.40).opacity(lit(.quota))
                    WelcomeBarValue(number: "64", unit: "%", scale: 1.3, color: WelcomeBarSample.claude).opacity(lit(.quota))
                    FiveHourAlertGlyph(alert: .low(12), tint: WelcomeBarSample.claude).opacity(lit(.warning))
                    WelcomeBarValue(number: "102", unit: "t/s", scale: 1.3).opacity(lit(.speed))
                }
                iconExample("layout.icons.single", detail: "layout.icons.single_detail") {
                    if focus == .quota {
                        WelcomeBarSample.quota(size: 30, remaining: 64, time: 0.40)
                    } else {
                        ActivityBadge(activity: badge, size: 32)
                            .overlay(alignment: .topLeading) {
                                if focus == .warning { Circle().fill(.orange).frame(width: 9, height: 9) }
                            }
                    }
                }
            }
        }
        .frame(height: Self.canvas.height)
    }

    private func iconExample(_ title: String, detail: String, @ViewBuilder icons: () -> some View) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 9) { icons() }
                .environment(\.pacerPreviewPalette, .init(isLight: false))
                .frame(maxWidth: .infinity).frame(height: 58)
                .background(Color(white: 0.16), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            Text(L10n.text(title)).font(.system(size: 13, weight: .semibold))
            Text(L10n.text(detail)).font(.system(size: 12)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    private var picture: some View {
        WelcomeScreenPreview(menuBarHeight: 28, radius: 12, showsMenuItems: true) { size in
            ZStack(alignment: .topLeading) {
                projection(from: 85, top: 33, to: Self.badgeLens.center.x, bottom: 124, width: 76).opacity(lit(.badge))
                projection(from: 475, top: 34, to: Self.quotaLens.center.x, bottom: 118, width: 88).opacity(lit(.quota))
                bar.position(x: Self.canvas.width / 2, y: 20)
                ForEach([CGFloat(85), 475], id: \.self) { x in
                    Circle().strokeBorder(.white.opacity(0.7), lineWidth: 1).frame(width: 30, height: 30)
                        .position(x: x, y: 20).opacity(lit(x < 300 ? .badge : .quota))
                }
                lens(size: Self.badgeLens.size) { ActivityBadge(activity: badge, size: 56) }
                    .position(Self.badgeLens.center).opacity(lit(.badge))
                lens(size: Self.quotaLens.size) { WelcomeBarSample.quota(size: 78, remaining: 64, time: 0.40) }
                    .position(Self.quotaLens.center).opacity(lit(.quota))
                ForEach(Part.allCases, id: \.self) { part in
                    pin(part).position(Self.pins[part.rawValue])
                }
            }
            .frame(width: Self.canvas.width, height: Self.canvas.height, alignment: .topLeading)
            .offset(x: (size.width - Self.canvas.width) / 2)
        }
        .frame(height: Self.canvas.height)
        .environment(\.pacerPreviewPalette, .init(isLight: false))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("help.bar.picture"))
    }

    /// The bar as it sits under the menu bar: the badge and speed on the
    /// left, the quota ring on the right, a warning between when one is up.
    private var bar: some View {
        ZStack {
            ActivityBadge(activity: badge).position(x: 24, y: 16).opacity(lit(.badge))
            // The real bar leaves one gap (about 10 points) after the badge.
            WelcomeBarValue(number: "102", unit: "t/s", scale: 1).fixedSize()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).padding(.leading, 44)
                .opacity(lit(.speed))
            FiveHourAlertGlyph(alert: .low(12), tint: WelcomeBarSample.claude)
                .scaleEffect(focus == .warning ? 1 : 0.6).opacity(focus == .warning ? 1 : 0)
                .position(x: 302, y: 16)
            Group {
                WelcomeBarSample.quota(size: 20, remaining: 64, time: 0.40).position(x: 335, y: 16)
                WelcomeBarValue(number: "64", unit: "%", scale: 1, color: WelcomeBarSample.claude).position(x: 369, y: 16)
            }
            .opacity(lit(.quota))
        }
        .frame(width: 396, height: 32)
        .modifier(IslandSurface(appearance: .classic, attached: true, expanded: false, collapsedRadius: 13, notchBlack: 1))
        .scaleEffect(Self.barScale)
        .frame(width: 396 * Self.barScale, height: 32 * Self.barScale)
        .accessibilityHidden(true)
    }

    /// The badge as the picked part shows it: running tasks, a task that
    /// needs you, or every task ended.
    private var badge: HeaderActivity {
        switch focus {
        case .needsYou:
            HeaderActivity(core: .count(2), activeCount: 2, orbit: [.codex: 2], attention: .approval,
                           tasks: WelcomeBarSample.tasks.tasks)
        case .ended:
            HeaderActivity(core: .symbol(StatusSymbols.complete), activeCount: 0, orbit: [:], ending: .completed(.codex))
        default: WelcomeBarSample.tasks
        }
    }

    private func piece(_ part: Part) -> Piece {
        switch part {
        case .tasks, .needsYou, .ended: .badge
        case .speed: .speed
        case .quota: .quota
        case .warning: .warning
        }
    }

    /// Everything shows fully until a part is lit; then the rest dims.
    private func lit(_ piece: Piece) -> Double {
        guard let focus else { return 1 }
        return self.piece(focus) == piece ? 1 : 0.2
    }

    private func projection(from x: CGFloat, top: CGFloat, to center: CGFloat, bottom: CGFloat, width: CGFloat) -> some View {
        Path { path in
            path.move(to: CGPoint(x: x - 9, y: top))
            path.addLine(to: CGPoint(x: x + 9, y: top))
            path.addLine(to: CGPoint(x: center + width / 2, y: bottom))
            path.addLine(to: CGPoint(x: center - width / 2, y: bottom))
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
            .accessibilityHidden(true)
    }

    private func pin(_ part: Part) -> some View {
        Button { pick(part) } label: {
            GuideNumber(number: part.rawValue + 1, active: focus == nil || focus == part, onPicture: true)
                .overlay { Circle().strokeBorder(.black.opacity(0.55), lineWidth: 1.5) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(part.rawValue + 1). \(L10n.text(part.key))")
        .accessibilityAddTraits(focus == part ? .isSelected : [])
    }

    private func pick(_ part: Part) {
        withAnimation(.easeInOut(duration: 0.3)) {
            focus = picked && focus == part ? nil : part
            picked = true
        }
    }
}
