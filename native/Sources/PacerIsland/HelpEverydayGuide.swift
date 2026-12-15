import PacerCore
import SwiftUI

/// Help's everyday actions, laid out like the collaboration guide: a looping
/// demo beside four steps. The pointer opens the panel, clicks a task, marks
/// everything read and drags the bar away or switches to One Icon. The current step is ringed;
/// clicking a step or a dot shows that part. The demo moves only while shown,
/// and holds one frame per step with Reduce Motion. Opening follows the
/// Expand setting: hover, or a click on the bar.
struct HelpEverydayGuide: View {
    let openPane: ((SettingsDestination) -> Void)?
    let menuBar: Bool
    @AppStorage(IslandExpandMode.defaultsKey) private var expandMode = IslandExpandMode.hover.rawValue
    @Environment(\.pacerAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var beat = 0
    @State private var beatStart = Date()
    @State private var shown = false
    private var moving: Bool { !reduceMotion && shown }

    static let beats = 4
    private var clicks: Bool { menuBar || expandMode == IslandExpandMode.click.rawValue }

    /// The caption under the demo for a part, matching how the bar opens.
    static func caption(_ index: Int, clicks: Bool, menuBar: Bool = false) -> String {
        if menuBar && index == 3 { return L10n.text("help.use.caption.icons") }
        return L10n.text("help.use.caption.\(index + 1)" + (index == 0 && clicks ? ".click" : ""))
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: CollaborationIntro.gap) {
                demo
                steps.frame(minWidth: CollaborationIntro.stepsWidth, idealWidth: CollaborationIntro.stepsWidth, maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 16) {
                demo
                steps
            }
        }
        .onAppear { beatStart = Date(); shown = true }
        .onDisappear { shown = false }
        .task(id: "\(beat) \(moving) \(beatStart.timeIntervalSinceReferenceDate)") {
            guard moving else { return }
            let left = HelpEverydayDemo.beatLength - Date().timeIntervalSince(beatStart)
            do { try await Task.sleep(for: .seconds(max(0, left))) } catch { return }
            guard !Task.isCancelled else { return }
            beat = (beat + 1) % Self.beats
            beatStart = Date()
        }
    }

    private var demo: some View {
        HelpEverydayDemo(beat: beat, beatStart: beatStart, moving: moving, clicks: clicks, menuBar: menuBar, show: show)
    }

    private func show(_ step: Int) {
        beat = step
        beatStart = Date()
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 16) {
            if menuBar {
                step(0, key: "help.use.menu_bar") { EmptyView() }
            } else {
                step(0, key: "help.use.open", detail: clicks ? "help.use.open_detail.click" : nil) {
                    if let openPane {
                        Button(L10n.text("help.use.open.button")) { openPane(.page(.collapseExpand)) }.buttonStyle(.main)
                    }
                }
            }
            step(1, key: "help.use.back") { EmptyView() }
            step(2, key: "help.use.clear") { EmptyView() }
            step(3, key: menuBar ? "help.use.icons" : "help.use.move") {
                if menuBar, let openPane {
                    Button(L10n.text("whats_new.customize_menu_bar")) { openPane(.editor(.collapsedBar)) }.buttonStyle(.main)
                } else if let openPane {
                    Button(L10n.text("help.use.move.button")) { openPane(.page(.position)) }.buttonStyle(.main)
                }
            }
        }
        .padding(.top, 4)
    }

    /// One step: its number, ringed in the accent while the demo shows it,
    /// then its title, what to do, and a way to its settings.
    private func step<Extra: View>(_ index: Int, key: String, detail: String? = nil, @ViewBuilder extra: () -> Extra) -> some View {
        let current = index == beat
        return HStack(alignment: .top, spacing: 12) {
            Button { show(index) } label: {
                ZStack {
                    Circle().fill(MainPalette.fill).opacity(current ? 0 : 1)
                    Circle().strokeBorder(accent, lineWidth: 1.5).opacity(current ? 1 : 0)
                    Text("\(index + 1)").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(current ? accent : Color.secondary)
                }
                .frame(width: 22, height: 22).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.top, 1)
            .accessibilityLabel(L10n.text("help.use.show_step", index + 1))
            .accessibilityAddTraits(current ? .isSelected : [])
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text(key)).font(.system(size: 13.5, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true).frame(minHeight: 24)
                    .accessibilityAddTraits(.isHeader)
                Text(L10n.text(detail ?? key + "_detail")).font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                extra()
            }
        }
        .animation(.easeInOut(duration: 0.2), value: current)
    }
}

/// The everyday demo: a small desktop with the island on it, in four parts
/// of `beatLength` seconds. Everything in it is computed from where the loop
/// stands, so a jump to another part starts that part cleanly.
struct HelpEverydayDemo: View {
    let beat: Int
    let beatStart: Date
    let moving: Bool
    /// The pointer clicks the bar to open it instead of resting on it.
    var clicks = false
    let menuBar: Bool
    let show: (Int) -> Void
    @Environment(\.pacerAccent) private var accent
    @State private var now = Date()

    static let size = CollaborationDemo.size
    static let beatLength = 2.6
    /// The moment each part shows when nothing moves.
    static let stills: [Double] = [1.8, 4.2, 6.9, 9.7]
    private static let screen = CGSize(width: 272, height: 192)
    /// The panel is drawn at the island's own size and scaled to the demo.
    private static let panelWidth: CGFloat = 392
    private static let scale: CGFloat = 244 / panelWidth
    private static let topRow: CGFloat = 34, header: CGFloat = 26, row = TaskRowView.height(.twoLine), bottom: CGFloat = 6

    var body: some View {
        VStack(spacing: 0) {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !moving)) { context in
                let local = moving ? min(Self.beatLength, max(0, context.date.timeIntervalSince(beatStart))) : Self.stills[beat] - Double(beat) * Self.beatLength
                scene(Moment(t: Double(beat) * Self.beatLength + local, moving: moving, clicks: clicks, menuBar: menuBar))
            }
            .frame(width: Self.screen.width, height: Self.screen.height)
            .accessibilityHidden(true)
            Spacer(minLength: 0)
            footer
        }
        .padding(14)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(MainPalette.page, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("help.use.demo"))
    }

    // MARK: Timing

    /// One moment of the loop and what it shows.
    private struct Moment {
        let t: Double
        let moving: Bool
        let clicks: Bool
        let menuBar: Bool

        /// 0 before `start`, 1 after `end`, eased between.
        func ease(_ start: Double, _ end: Double) -> Double {
            let x = min(1, max(0, (t - start) / (end - start)))
            return x * x * (3 - 2 * x)
        }
        /// The panel opens, then the ended task is cleared away.
        var expansion: Double { ease(0.7, 1.3) * (1 - ease(8.2, 8.7)) }
        var cleared: Double { ease(5.9, 6.35) }
        var drag: Double { menuBar ? 0 : ease(8.8, 9.6) }
        var contentOpacity: Double { ease(1.0, 1.3) * (1 - ease(8.2, 8.45)) }
        /// The scene fades in as the loop starts and out as it ends.
        var opacity: Double { moving ? ease(0, 0.3) * (1 - ease(10.0, 10.4)) : 1 }
        var rowHighlight: Double { ease(3.2, 3.4) * (1 - ease(4.7, 4.9)) }
        var readHighlight: Double { ease(5.6, 5.75) * (1 - ease(6.3, 6.5)) }
        var trail: Double { menuBar ? 0 : ease(8.9, 9.2) }

        /// The pointer's tip.
        var pointer: CGPoint {
            let rest = CGPoint(x: 150, y: 165), bar = CGPoint(x: 132, y: 12), task = CGPoint(x: 100, y: 52)
            let read = CGPoint(x: 190, y: 29), grab = CGPoint(x: 134, y: 11)
            func mix(_ a: CGPoint, _ b: CGPoint, _ f: Double) -> CGPoint {
                CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
            }
            switch t {
            case ..<2.6: return mix(rest, bar, ease(0.1, 0.7))
            case ..<5.2: return mix(bar, task, ease(2.6, 3.1))
            case ..<7.8: return mix(task, read, ease(5.2, 5.7))
            case ..<8.8: return mix(read, grab, ease(7.8, 8.2))
            default: return CGPoint(x: grab.x, y: grab.y + 116 * drag)
            }
        }

        /// A click's ring: where it is and how far it has spread, or nil.
        var ripple: (point: CGPoint, progress: Double)? {
            if menuBar, t >= 8.2, t < 8.9 { return (CGPoint(x: 134, y: 11), (t - 8.2) / 0.7) }
            if clicks, t >= 0.7, t < 1.4 { return (CGPoint(x: 132, y: 12), (t - 0.7) / 0.7) }
            if t >= 3.2, t < 3.9 { return (CGPoint(x: 100, y: 52), (t - 3.2) / 0.7) }
            if t >= 5.75, t < 6.45 { return (CGPoint(x: 190, y: 29), (t - 5.75) / 0.7) }
            return nil
        }
    }

    // MARK: Scene

    private func scene(_ moment: Moment) -> some View {
        let rows = 2 - moment.cleared
        let expanded = CGSize(width: 244, height: (Self.topRow + Self.header + Self.row * rows + Self.bottom) * Self.scale)
        let bar = CGSize(width: menuBar ? expanded.width : 188, height: 22)
        let size = CGSize(width: bar.width + (expanded.width - bar.width) * moment.expansion,
                          height: bar.height + (expanded.height - bar.height) * moment.expansion)
        let menuInset = menuBar ? Self.topRow * Self.scale : 0
        let origin = CGPoint(x: (Self.screen.width - size.width) / 2, y: menuInset + 116 * moment.drag)
        let attached = !menuBar && moment.drag == 0
        return ZStack(alignment: .topLeading) {
            WelcomeScreenPreview(menuBarHeight: menuBar ? 20 : 12, radius: 10) { _ in
                if menuBar {
                    let single = moment.ease(8.9, 9.5)
                    HStack(spacing: 5) {
                        ActivityBadge(activity: moment.cleared >= 1 ? Self.running : Self.runningAndEnded, size: 15)
                        HStack(spacing: 4) {
                            WelcomeBarSample.quota(size: 14, remaining: 64, time: 0.40)
                            WelcomeBarValue(number: "64", unit: "%", scale: 0.72, color: WelcomeBarSample.claude)
                            WelcomeBarValue(number: "102", unit: "t/s", scale: 0.72)
                        }
                        .fixedSize().opacity(1 - single)
                    }
                    .frame(height: 20).offset(x: 44)
                }
            }
            // The way the bar travels while it is dragged.
            Path { path in
                path.move(to: CGPoint(x: Self.screen.width / 2, y: 26))
                path.addLine(to: CGPoint(x: Self.screen.width / 2, y: 114))
            }
            .stroke(.white.opacity(0.55 * moment.trail), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0.5, 4]))
            Group {
                panel(moment, width: size.width / Self.scale)
                    .scaleEffect(Self.scale, anchor: .topLeading)
                    .frame(width: size.width, height: size.height - menuInset, alignment: .topLeading)
                    .clipped()
                    .modifier(IslandSurface(appearance: .classic, attached: attached, expanded: false,
                                            collapsedRadius: 11 + 5 * moment.expansion, notchBlack: attached ? 1 : 0))
                    .opacity(menuBar ? moment.expansion : 1)
                    .offset(x: origin.x, y: origin.y)
                if let ripple = moment.ripple {
                    Circle().strokeBorder(.white.opacity(0.95 * (1 - ripple.progress)), lineWidth: 1.5)
                        .frame(width: 18, height: 18).scaleEffect(0.3 + 1.3 * ripple.progress)
                        .position(ripple.point)
                }
                WelcomePointer().frame(width: 11, height: 18)
                    .offset(x: moment.pointer.x, y: moment.pointer.y)
            }
            .opacity(moment.opacity)
        }
        .frame(width: Self.screen.width, height: Self.screen.height, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .environment(\.pacerPreviewPalette, .init(isLight: false))
    }

    /// The panel at the island's own size: the bar's line, the task header
    /// with its buttons, then the two tasks.
    private func panel(_ moment: Moment, width: CGFloat) -> some View {
        let ink = PacerPalette(isLight: false)
        let cleared = moment.cleared >= 1
        return VStack(alignment: .leading, spacing: 0) {
            if !menuBar {
                HStack(spacing: 0) {
                    ActivityBadge(activity: cleared ? Self.running : Self.runningAndEnded)
                    WelcomeBarValue(number: "102", unit: "t/s", scale: 1).fixedSize().padding(.leading, 10)
                    Spacer(minLength: 8)
                    WelcomeBarSample.quota(size: 20, remaining: 64, time: 0.40)
                    WelcomeBarValue(number: "64", unit: "%", scale: 1, color: WelcomeBarSample.claude).fixedSize().padding(.leading, 6)
                }
                .padding(.horizontal, 14)
                .frame(width: width, height: Self.topRow)
            }
            Group {
                HStack(spacing: 6) {
                    Text(L10n.text("layout.group.tasks")).font(.system(size: 11, weight: .semibold)).foregroundStyle(ink.secondary)
                    Text(cleared ? "1" : "2").font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(ink.tertiary)
                    Spacer(minLength: 8)
                    ForEach(["checkmark.rectangle.stack", "pin", "gearshape", "ellipsis"], id: \.self) { symbol in
                        Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(ink.secondary)
                            .frame(width: 28, height: 26)
                            .background(Circle().fill(Color.white.opacity(0.08)).opacity(symbol == "checkmark.rectangle.stack" ? moment.readHighlight : 0))
                    }
                }
                .padding(.leading, 12).padding(.trailing, 4)
                .frame(height: Self.header)
                row(DemoScenario.welcomeTask(.estimated, at: now))
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.08)).opacity(moment.rowHighlight).padding(.horizontal, 6))
                row(DemoScenario.helpEndedTask(at: now))
                    .frame(height: Self.row * (1 - moment.cleared), alignment: .top).clipped()
                    .opacity(1 - moment.ease(5.9, 6.2))
            }
            .frame(width: Self.panelWidth)
            .opacity(moment.contentOpacity)
        }
        .frame(width: max(width, Self.panelWidth), alignment: .topLeading)
    }

    private func row(_ activity: SessionActivity) -> some View {
        TaskRowView(presentation: ActivityTaskRowPresentation(activity: activity, unread: true,
                        options: .init(progressRingProviders: [.codex]), at: now),
                    group: nil, now: now, enabled: false, accent: accent, previewPalette: PacerPalette(isLight: false), action: {})
            .frame(width: Self.panelWidth, height: Self.row)
    }

    private static let running = HeaderActivity(core: .count(1), activeCount: 1, orbit: [.codex: 1],
        tasks: [.init(provider: .codex, fraction: 0.62)])
    /// One task running, one ended and unread: the badge's corner dot.
    private static let runningAndEnded = HeaderActivity(core: .count(1), activeCount: 1, orbit: [.codex: 1],
        ending: .completed(.claude), tasks: [.init(provider: .codex, fraction: 0.62)])

    // MARK: Dots

    /// Four dots, the current one long in the accent, and what it shows.
    private var footer: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(0..<HelpEverydayGuide.beats, id: \.self) { index in
                    Button { show(index) } label: {
                        Capsule().fill(index == beat ? accent : Color.secondary)
                            .frame(width: index == beat ? 18 : 6, height: 6)
                            .opacity(index == beat ? 1 : 0.45)
                            .padding(.horizontal, 4).frame(height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.text("collab.intro.demo.step", index + 1, HelpEverydayGuide.caption(index, clicks: clicks, menuBar: menuBar)))
                }
            }
            .padding(.trailing, 6)
            Text(HelpEverydayGuide.caption(beat, clicks: clicks, menuBar: menuBar)).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.tail)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
        }
        .frame(height: 20).padding(.top, 8)
        .animation(.easeInOut(duration: 0.25), value: beat)
    }
}
