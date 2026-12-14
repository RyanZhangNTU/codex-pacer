import AppKit
import PacerCore
import SwiftUI

/// What the badge core shows while exactly one task is active.
typealias ActivityBadgeSingleTask = CompactBarPresentation.SingleTask
extension CompactBarPresentation.SingleTask {
    static let defaultsKey = "compactSingleTask"
    init(defaults: UserDefaults = .standard) {
        self = defaults.string(forKey: Self.defaultsKey).flatMap(Self.init(rawValue:)) ?? .stage
    }
    var label: String { L10n.text("layout.single_task." + rawValue) }
}

extension HeaderActivity.Ending {
    var symbol: String { StatusSymbols.symbol(kind) }
    func tint(in palette: PacerPalette) -> Color {
        switch self {
        case .completed(let provider): provider.shade(light: palette.isLight)
        case .interrupted: palette.paused
        case .failed: palette.danger
        }
    }
}

/// The badge's component choices: what the core shows for one task and what
/// the ring shows while several run.
struct ActivityBadgeOptions: Equatable {
    var singlePercent = false
    var multiRing: CompactComponentOptions.MultiRing = .average
    var multiCore: CompactComponentOptions.MultiCore = .count
    var endMark = true
}

struct ActivityBadge: View {
    let activity: HeaderActivity
    var options = ActivityBadgeOptions()
    /// The badge's side; its drawing keeps the 20-point geometry and scales.
    var size: CGFloat = 20
    var task: ActivityTaskRowPresentation?
    var menuBar = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pacerPreviewPalette) private var previewPalette
    private var palette: PacerPalette { previewPalette ?? .current }
    @Environment(\.islandLayoutProbe) private var layoutProbe
    @State private var ripples = 0
    @State private var blooms = 0
    @State private var shakes = 0
    private static let attentionInk = Color(red: 0.26, green: 0.15, blue: 0.02)
    /// Ink on a solid ending, as in the task rows.
    private static let endingInk = Color.black.opacity(0.74)
    private var k: CGFloat { max(0.5, size / 20) }

    /// Several running tasks can show their estimates instead of the services:
    /// the average as one arc, or one arc per task. A request keeps the amber disc.
    private var several: Bool { activity.activeCount > 1 && activity.attention == nil }
    private var multiRing: HeaderActivity.MultiTaskRing? { activity.multiTaskRing(options.multiRing) }
    private var average: Double? { multiRing == .average ? activity.averageProgress : nil }
    private var segmented: Bool { multiRing == .segments }
    private var estimate: ActivityOrbit.Progress? {
        if let average { return .init(fraction: average, longStep: false, stale: activity.averageStale) }
        if segmented { return nil }
        return activity.progress.map { .init(fraction: $0.fraction, longStep: [.longStep, .waiting].contains($0.mode), stale: $0.stale) }
    }
    /// The average of several services is drawn in the neutral ink; one service keeps its color.
    private var estimateInk: NSColor? {
        guard average != nil else { return nil }
        return activity.averageProvider.map { NSColor($0.shade(light: palette.isLight)) } ?? palette.tickInk
    }
    private var percent: String? {
        func text(_ fraction: Double) -> String { String(Int((min(1, max(0, fraction)) * 100).rounded())) }
        // The core's percent is the average's choice; segments that give way to it keep the count.
        if let average, options.multiRing == .average, options.multiCore == .percent { return text(average) }
        if options.singlePercent, activity.activeCount == 1, activity.attention == nil, let progress = activity.progress { return text(progress.fraction) }
        return nil
    }
    private var solid: Bool { activity.attention != nil || activity.endingIsCore }
    private var contextTask: ActivityTaskRowPresentation? {
        guard let task, task.contextLevel != nil || task.isCompacting else { return nil }
        return task
    }

    var body: some View {
        let core: CGFloat = solid ? 17 : 15, k = k
        // The stack keeps the core's count/symbol switch inside it. In the
        // island's nesting, a switch at the root of this chain recreated the
        // orbit as well, which dropped its easing and restarted its rotation.
        ZStack { coreView }
            .frame(minWidth: core * k, minHeight: core * k)
            .padding(.horizontal, isWide ? 3.5 * k : 0)
            .background { fill }
            .overlay { ripple }
            .padding((20 - core) / 2 * k)
            .frame(minWidth: 20 * k, minHeight: 20 * k)
            .background {
                if segmented {
                    TaskSegmentsRing(tasks: activity.tasks, scale: k, animates: !reduceMotion && !layoutProbe).transition(.opacity)
                } else if !activity.orbit.isEmpty || estimate != nil {
                    // Codex for Claude runs show in Codex's color: a comet beside the
                    // services' comets, or light along the stretch an estimate has not reached.
                    let helpers = activity.delegatedRunning
                    ActivityOrbit(segments: AgentProvider.allCases.map { provider in
                        ActivityOrbit.Segment(color: NSColor(provider.shade(light: palette.isLight)),
                            weight: (activity.orbit[provider] ?? 0) + (provider == .codex && estimate == nil ? helpers : 0))
                    }, progress: estimate, helpers: estimate == nil ? 0 : helpers, ink: estimateInk, lineWidth: 2 * k,
                        light: palette.isLight, animates: !reduceMotion && !layoutProbe)
                    .transition(.opacity)
                } else if menuBar, activity.core == .idle {
                    Circle().strokeBorder(palette.overlay(0.22), lineWidth: 2 * k)
                }
            }
            .background {
                // A request keeps a faint second ring around the amber disc after its ripples.
                if activity.attention != nil {
                    Circle().stroke(palette.attention, lineWidth: 1.1 * k).frame(width: 21.8 * k, height: 21.8 * k).opacity(0.4)
                }
            }
            .overlay(alignment: .topTrailing) {
                if options.endMark, activity.showsEndingMark, let ending = activity.ending {
                    Circle().fill(ending.tint(in: palette)).frame(width: 6 * k, height: 6 * k)
                        .overlay(Circle().stroke((palette.isLight ? Color.white : .black).opacity(0.85), lineWidth: 1.5 * k))
                        .offset(x: k, y: -k)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .keyframeAnimator(initialValue: 1.0, trigger: blooms) { content, scale in
                content.scaleEffect(scale)
            } keyframes: { _ in
                KeyframeTrack {
                    SpringKeyframe(1.18, duration: 0.18, spring: .snappy)
                    SpringKeyframe(1.0, duration: 0.4, spring: .bouncy)
                }
            }
            // A failed ending shakes the badge once from side to side.
            .keyframeAnimator(initialValue: 0.0, trigger: shakes) { content, offset in
                content.offset(x: offset * k)
            } keyframes: { _ in
                KeyframeTrack {
                    LinearKeyframe(-2, duration: 0.1); LinearKeyframe(2, duration: 0.1); LinearKeyframe(-2, duration: 0.1)
                    LinearKeyframe(2, duration: 0.1); LinearKeyframe(-0.9, duration: 0.1); LinearKeyframe(0, duration: 0.1)
                }
            }
            .fixedSize()
            .animation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.2), value: activity)
            .onChange(of: activity.attention) { previous, current in
                if previous == nil, current != nil, !reduceMotion { ripples += 1 }
            }
            .onChange(of: activity.ending) { previous, current in
                if previous == nil, current != nil, !reduceMotion { blooms += 1 }
                if case .failed = current, !reduceMotion, !layoutProbe {
                    if case .failed = previous {} else { shakes += 1 }
                }
            }
    }

    private var isWide: Bool {
        if percent == nil, case .count(let count) = activity.core { return count >= 10 }
        return false
    }
    private var ink: Color {
        if activity.attention != nil { return Self.attentionInk }
        if activity.endingIsCore, activity.ending != nil { return Self.endingInk }
        return palette.primary
    }
    @ViewBuilder private var coreView: some View {
        if let task = contextTask {
            let textCore = !task.isCompacting && showsText
            let diameter = TaskStatusIconNSView.diameter
            let side = (solid ? 17 : 15) * k
            TaskStatusIconView(id: "menu-bar:" + task.activity.id, ring: nil,
                face: task.isCompacting ? .compacting : TaskRowView.face(task), contextFraction: task.contextLevel?.fraction,
                compactingSince: task.compactingSince, color: TaskRowView.color(task, palette: palette),
                animates: !reduceMotion && !layoutProbe, showsGlyph: !textCore)
                .frame(width: diameter, height: diameter)
                .scaleEffect(side / diameter)
                .frame(width: side, height: side)
                .overlay { if textCore { ordinaryCore } }
        } else {
            ordinaryCore
        }
    }
    @ViewBuilder private var ordinaryCore: some View {
        if let percent {
            Text(percent).font(.system(size: 8 * k, weight: .bold, design: .rounded)).monospacedDigit().foregroundStyle(ink)
                .contentTransition(.numericText())
        } else {
            switch activity.core {
            case .idle:
                Circle().fill(palette.tertiary).frame(width: 5 * k, height: 5 * k)
            case .symbol(let name):
                Image(systemName: StatusSymbols.enclosed(name)).font(.system(size: 9 * k, weight: .bold))
                    .foregroundStyle(ink).contentTransition(.symbolEffect(.replace))
            case .count(let count):
                Text(HeaderActivity.countText(count)).font(.system(size: 10 * k, weight: .bold, design: .rounded))
                    .monospacedDigit().foregroundStyle(ink).contentTransition(.numericText(value: Double(count)))
            }
        }
    }
    @ViewBuilder private var fill: some View {
        if activity.attention != nil {
            Capsule().fill(palette.attention)
        } else if activity.endingIsCore, let ending = activity.ending, contextTask == nil {
            // Everything ended: a solid disc in the ending's colour, lit from the top like a row's.
            let tint = ending.tint(in: palette)
            Capsule().fill(LinearGradient(colors: [Color(nsColor: NSColor(tint).blended(withFraction: 0.28, of: .white) ?? NSColor(tint)), tint], startPoint: .top, endPoint: .bottom))
                .overlay(Capsule().fill(LinearGradient(colors: [.white.opacity(0.26), .white.opacity(0)], startPoint: .top, endPoint: .center)))
        } else if several, showsText {
            // Several tasks: the count sits on a faint disc so it reads steadily over the ring.
            Capsule().fill(palette.overlay(18 / 255))
        }
    }
    private var showsText: Bool {
        if percent != nil { return true }
        if case .count = activity.core { return true }
        return false
    }
    /// Two pings when attention arrives, then a steady solid fill.
    private var ripple: some View {
        Capsule().stroke(palette.attention, lineWidth: 1.5 * k)
            .keyframeAnimator(initialValue: RippleFrame(), trigger: ripples) { content, frame in
                content.scaleEffect(frame.scale).opacity(frame.opacity)
            } keyframes: { _ in
                KeyframeTrack(\.scale) {
                    MoveKeyframe(1); CubicKeyframe(1.9, duration: 0.75)
                    MoveKeyframe(1); CubicKeyframe(1.9, duration: 0.75)
                }
                KeyframeTrack(\.opacity) {
                    MoveKeyframe(0.8); CubicKeyframe(0, duration: 0.75)
                    MoveKeyframe(0.8); CubicKeyframe(0, duration: 0.75)
                }
            }
            .allowsHitTesting(false)
    }
}

private struct RippleFrame {
    var scale = 1.0
    var opacity = 0.0
}

/// One arc per running task, in the task list's order, each filled to its
/// estimate over a track in its service's colour. An estimate that has not
/// changed for a while fades; a task without one breathes along its whole arc,
/// in step with a long step's breath, and its estimate replaces the breath.
struct TaskSegmentsRing: View {
    let tasks: [HeaderActivity.TaskShare]
    var scale: CGFloat = 1
    let animates: Bool
    @Environment(\.pacerPreviewPalette) private var previewPalette

    var body: some View {
        TaskSegmentsLayer(segments: tasks.map {
            TaskSegmentsView.Segment(color: NSColor($0.provider.shade(light: (previewPalette ?? .current).isLight)),
                                     fraction: $0.fraction, stale: $0.stale, helpers: $0.helpers)
        },
            scale: scale, animates: animates)
            .frame(width: 20 * scale, height: 20 * scale)
            .accessibilityHidden(true)
    }
}

/// Core Animation runs the breath in the render server, so the island does
/// not redraw SwiftUI every frame; it pauses while the window is occluded and
/// holds still with Reduce Motion, leaving the track.
private struct TaskSegmentsLayer: NSViewRepresentable {
    let segments: [TaskSegmentsView.Segment]
    let scale: CGFloat
    let animates: Bool
    func makeNSView(context: Context) -> TaskSegmentsView { TaskSegmentsView() }
    func updateNSView(_ view: TaskSegmentsView, context: Context) { view.update(segments: segments, scale: scale, animates: animates) }
}

final class TaskSegmentsView: NSView {
    struct Segment: Equatable {
        let color: NSColor
        /// The task's estimate; nil breathes.
        let fraction: Double?
        let stale: Bool
        /// Codex for Claude runs working for the task: Codex's light travels
        /// the stretch of its arc the estimate has not reached.
        var helpers = 0
    }
    @MainActor private struct Lane {
        let track = CAShapeLayer(), fill = CAShapeLayer(), breath = CAShapeLayer()
        let helper = HelperFlow()
        var layers: [CAShapeLayer] { [track, fill, breath] }
    }
    static let trackOpacity = 0.26, staleOpacity: Float = 0.45
    /// The gap between two arcs, as a share of the circle.
    static let gap = 18.0 / 360
    private var segments: [Segment] = []
    private var lanes: [Lane] = []
    private var scale: CGFloat = 1
    private var animates = true
    private var occlusionObserver: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }
    deinit { if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(segments: [Segment], scale: CGFloat, animates: Bool) {
        let previous = self.segments, reshaped = segments.count != lanes.count || scale != self.scale
        self.segments = segments; self.scale = scale; self.animates = animates
        CATransaction.begin(); CATransaction.setDisableActions(true)
        while lanes.count < segments.count {
            let lane = Lane()
            for shape in [lane.track, lane.fill, lane.breath] {
                shape.fillColor = nil; shape.lineCap = .butt; shape.strokeStart = 0
            }
            (lane.layers + lane.helper.layers).forEach { layer?.addSublayer($0) }
            lane.breath.opacity = 0
            lanes.append(lane)
        }
        while lanes.count > segments.count {
            let lane = lanes.removeLast()
            (lane.layers + lane.helper.layers).forEach { $0.removeFromSuperlayer() }
        }
        let span = (1 - Self.gap * Double(segments.count)) / Double(max(1, segments.count))
        for (index, (lane, segment)) in zip(lanes, segments).enumerated() {
            lane.track.strokeColor = segment.color.withAlphaComponent(Self.trackOpacity).cgColor
            lane.fill.strokeColor = segment.color.cgColor
            lane.breath.strokeColor = segment.color.cgColor
            lane.layers.forEach { $0.lineWidth = 1.8 * scale }
            let target = segment.fraction.map { min(1, max(0, $0)) } ?? 0
            let shown = index < previous.count && !reshaped ? Double((lane.fill.presentation() ?? lane.fill).strokeEnd) : target
            lane.fill.strokeEnd = target
            lane.fill.opacity = segment.stale ? Self.staleOpacity : 1
            // The arc is a share of the circle: the gap keeps its size in it, and the light turns in circle shares.
            let free = segment.helpers > 0 ? HelperFlow.freeStretch(after: target, gap: HelperFlow.gap / span) : nil
            let laneStart = Self.gap / 2 + Double(index) * (span + Self.gap)
            lane.helper.set(stretch: free, circle: free.map { .init(start: laneStart + $0.start * span, end: laneStart + $0.end * span) },
                            animates: animates)
            // A new estimate eases from the value on screen, as the badge's arc does.
            if animates, abs(target - shown) > 0.0005 {
                let sweep = CABasicAnimation(keyPath: "strokeEnd")
                sweep.fromValue = shown; sweep.toValue = target; sweep.duration = 0.3 + 0.3 * abs(target - shown)
                sweep.timingFunction = CAMediaTimingFunction(controlPoints: 0.33, 1, 0.68, 1)
                lane.fill.add(sweep, forKey: "sweep")
            }
        }
        CATransaction.commit()
        if reshaped { needsLayout = true }
        refreshBreath()
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let count = lanes.count, span = (1 - Self.gap * Double(count)) / Double(max(1, count))
        let center = CGPoint(x: bounds.midX, y: bounds.midY), radius = 8.6 * scale
        let flipped = layer?.contentsAreFlipped() == true
        for (index, lane) in lanes.enumerated() {
            // Each arc starts at its place from the top and runs clockwise on screen.
            let start = Self.gap / 2 + Double(index) * (span + Self.gap), path = CGMutablePath()
            if flipped {
                path.addArc(center: center, radius: radius, startAngle: -.pi / 2 + start * 2 * .pi,
                    endAngle: -.pi / 2 + (start + span) * 2 * .pi, clockwise: false)
            } else {
                path.addArc(center: center, radius: radius, startAngle: .pi / 2 - start * 2 * .pi,
                    endAngle: .pi / 2 - (start + span) * 2 * .pi, clockwise: true)
            }
            for shape in lane.layers { shape.frame = bounds; shape.path = path }
            lane.helper.place(frame: bounds, path: path, lineWidth: 1.8 * scale, downward: flipped, pathTerms: { ($0 - start) / span })
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = window.map { window in
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.refreshBreath() }
                }
        }
        refreshBreath()
    }

    /// The tasks without an estimate breathe on the shared long-step clock.
    private func refreshBreath() {
        let live = animates && window.map { $0.occlusionState.contains(.visible) || !$0.isVisible } == true
        let now = CACurrentMediaTime()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for (lane, segment) in zip(lanes, segments) {
            lane.helper.refresh(live: live, now: now)
            if live && segment.fraction == nil {
                if lane.breath.animation(forKey: "breath") == nil {
                    lane.breath.add(TaskStatusIconNSView.stepBreath(on: lane.breath, now: now), forKey: "breath")
                }
            } else { lane.breath.removeAnimation(forKey: "breath") }
        }
    }
    /// The lanes that breathe now, by index; read by tests.
    var breathingLanes: [Int] { lanes.indices.filter { lanes[$0].breath.animation(forKey: "breath") != nil } }
    var fillFractions: [Double] { lanes.map { Double($0.fill.strokeEnd) } }
    /// Each lane's stretch Codex's light travels, or nil; read by tests.
    var helperStretches: [ClosedRange<Double>?] { lanes.map(\.helper.shownStretch) }
    var helpersTravel: Bool { lanes.contains { $0.helper.travels } }
}

/// Codex for Claude runs: Codex's light travels the free stretch of a ring,
/// from just past the estimate's head to just before the top, on the clock of
/// the light along an estimate's arc, so the two move together. With Reduce
/// Motion the stretch keeps a faint Codex tint instead.
@MainActor final class HelperFlow {
    struct Stretch: Equatable { let start, end: Double }
    /// Kept clear past the estimate's head and before the top, as a share of the circle.
    static let gap = 0.035
    private let tint = CAShapeLayer()
    private let light = ArcLight(color: NSColor(AgentProvider.codex.tint), peak: 1)
    var layers: [CALayer] { [tint, light.layer] }
    private var stretch: Stretch?, circle: Stretch?
    private var animates = true

    init() {
        tint.fillColor = nil; tint.lineCap = .butt; tint.strokeStart = 0; tint.strokeEnd = 0
        tint.strokeColor = NSColor(AgentProvider.codex.tint).withAlphaComponent(0.4).cgColor
        tint.isHidden = true
    }

    /// The stretch after `fraction`, in the path's own terms, or nil when too short to read.
    static func freeStretch(after fraction: Double, gap: Double) -> Stretch? {
        let end = 1 - gap, start = max(0, fraction) + gap
        return end - start < 2 * gap ? nil : Stretch(start: start, end: end)
    }

    /// `stretch` in the path's terms; `circle`, the same stretch in circle shares
    /// when the path covers only part of the circle.
    func set(stretch: Stretch?, circle: Stretch? = nil, animates: Bool) {
        self.stretch = stretch; self.circle = stretch == nil ? nil : circle ?? stretch; self.animates = animates
        tint.strokeStart = stretch?.start ?? 0; tint.strokeEnd = stretch?.end ?? 0
        tint.isHidden = stretch == nil || animates
    }
    func place(frame: CGRect, path: CGPath, lineWidth: CGFloat, downward: Bool, pathTerms: @escaping (Double) -> Double = { $0 }) {
        tint.frame = frame; tint.path = path; tint.lineWidth = lineWidth
        light.place(frame: frame, path: path, lineWidth: lineWidth, downward: downward, pathTerms: pathTerms)
    }
    func refresh(live: Bool, now: CFTimeInterval = CACurrentMediaTime()) {
        light.refresh(circle.map { ($0.start, $0.end) }, live: live && animates, now: now)
    }
    var travels: Bool { light.travels }
    var shownStretch: ClosedRange<Double>? { stretch.map { $0.start...$0.end } }
    var tinted: Bool { !tint.isHidden }
    /// The light's window keyframes, in path shares; read by tests.
    var windowKeyframes: (starts: [Double], ends: [Double])? { light.windowKeyframes }
}

/// A comet that circles the badge while work runs. Core Animation drives it in
/// the render server, so the island does not re-render SwiftUI every frame; it
/// pauses while the window is occluded and stays a static ring with Reduce Motion.
struct ActivityOrbit: NSViewRepresentable {
    /// One per provider, in a fixed order, so each keeps its own slot.
    struct Segment: Equatable {
        let color: NSColor
        /// Running tasks; zero leaves the slot empty.
        let weight: Int
    }
    struct Stop: Equatable {
        let color: NSColor
        let location: Double
    }
    /// The only task's reported estimate, drawn as an arc in place of the comets.
    struct Progress: Equatable {
        let fraction: Double
        let longStep: Bool
        let stale: Bool
    }
    let segments: [Segment]
    var progress: Progress? = nil
    /// Codex for Claude runs, shown as light along the stretch the estimate has not reached.
    var helpers = 0
    /// The estimate's color when it is not the first running service's.
    var ink: NSColor? = nil
    var lineWidth: CGFloat = 2
    /// The island's tone, so overlays redraw when it changes.
    var light = PacerPalette.light
    let animates: Bool

    /// The running providers' comets start evenly spaced, in provider order:
    /// one at the top, two opposite, three a third apart; a provider starting
    /// or stopping eases the others to their new places. Comet length follows
    /// the share of running tasks. A conic gradient's location
    /// grows counterclockwise, so each opaque head is a hard edge after a
    /// transparent stop at the same location and leads the clockwise orbit;
    /// without that edge, the gap before a later comet would brighten into
    /// its head. Every slot keeps three stops, so a change can ease. Without
    /// motion the running shares fill the whole ring instead.
    static func stops(for segments: [Segment], animates: Bool) -> [Stop] {
        let running = segments.filter { $0.weight > 0 }
        let total = Double(max(1, running.reduce(0) { $0 + $1.weight }))
        guard animates else {
            var start = 0.0
            return running.flatMap { segment -> [Stop] in
                let color = segment.color.withAlphaComponent(0.75), end = start + Double(segment.weight) / total
                defer { start = end }
                return [Stop(color: color, location: start), Stop(color: color, location: end)]
            }
        }
        let span = running.count > 1 ? 0.5 : 0.34, slot = 1 / Double(max(1, running.count))
        var rank = 0, last = 0.0
        return segments.flatMap { segment -> [Stop] in
            let clear = segment.color.withAlphaComponent(0)
            // An idle provider keeps its three stops, collapsed where the last comet ended.
            guard segment.weight > 0 else { return Array(repeating: Stop(color: clear, location: last), count: 3) }
            let head = Double(rank) * slot, tail = head + min(span * Double(segment.weight) / total, slot * 0.9)
            rank += 1; last = tail
            return [Stop(color: clear, location: head), Stop(color: segment.color, location: head), Stop(color: clear, location: tail)]
        }
    }

    func makeNSView(context: Context) -> ActivityOrbitView { ActivityOrbitView() }
    func updateNSView(_ view: ActivityOrbitView, context: Context) {
        view.update(segments: segments, progress: progress, helpers: helpers, ink: ink, lineWidth: lineWidth, light: light, animates: animates)
    }
}

/// With one task reporting an estimate, the comets give way to an arc from
/// the top, clockwise, with the task rows' motion: light runs along it while
/// the task works, and the stretch past its head breathes during a long step.
final class ActivityOrbitView: NSView {
    private var lineWidth: CGFloat = 2
    private var ink: NSColor?
    private var light = PacerPalette.light
    private let track = CAShapeLayer()
    private let ring = CALayer()
    private let ringMask = CAShapeLayer()
    private let comet = CAGradientLayer()
    private let estimate = CALayer()
    private let arcGlow = CAShapeLayer(), arc = CAShapeLayer(), step = CAShapeLayer()
    private let flowLight = ArcLight(color: .white, peak: 0.6)
    /// Codex for Claude runs: Codex's light along the stretch the estimate has not reached.
    private let helper = HelperFlow()
    private var helpers = 0
    private var segments: [ActivityOrbit.Segment] = []
    private var progress: ActivityOrbit.Progress?
    private var flowFraction: Double?
    private var animates = true
    private var occlusionObserver: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        track.fillColor = nil
        track.strokeColor = PacerPalette.overlayInk(0.1).cgColor
        track.lineWidth = lineWidth
        ringMask.fillColor = nil
        ringMask.strokeColor = NSColor.black.cgColor
        ringMask.lineWidth = lineWidth
        ring.mask = ringMask
        comet.type = .conic
        comet.startPoint = CGPoint(x: 0.5, y: 0.5)
        comet.endPoint = CGPoint(x: 0.5, y: 0)
        ring.addSublayer(comet)
        for shape in [arcGlow, arc, step] {
            shape.fillColor = nil; shape.lineWidth = lineWidth; shape.strokeStart = 0; shape.strokeEnd = 0
            estimate.addSublayer(shape)
        }
        arc.lineCap = .round; arcGlow.lineCap = .round; arcGlow.lineWidth = 2 * lineWidth; arcGlow.opacity = 0.22
        estimate.addSublayer(flowLight.layer)
        step.opacity = 0
        for (index, layer) in helper.layers.enumerated() { estimate.insertSublayer(layer, at: UInt32(index)) }
        estimate.isHidden = true
        layer?.addSublayer(track)
        layer?.addSublayer(ring)
        layer?.addSublayer(estimate)
    }
    required init?(coder: NSCoder) { nil }
    deinit { if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(segments: [ActivityOrbit.Segment], progress: ActivityOrbit.Progress? = nil, helpers: Int = 0, ink: NSColor? = nil,
                lineWidth: CGFloat = 2, light: Bool = PacerPalette.light, animates: Bool) {
        let restyle = ink != self.ink || lineWidth != self.lineWidth || light != self.light
        guard segments != self.segments || progress != self.progress || helpers != self.helpers || animates != self.animates || restyle else { return }
        self.helpers = helpers
        if restyle {
            self.ink = ink; self.lineWidth = lineWidth; self.light = light
            CATransaction.begin(); CATransaction.setDisableActions(true)
            track.strokeColor = PacerPalette(isLight: light).overlayInk(0.1).cgColor
            for shape in [track, ringMask, arc, step] { shape.lineWidth = lineWidth }
            arcGlow.lineWidth = 2 * lineWidth
            CATransaction.commit()
            needsLayout = true
        }
        if segments != self.segments || animates != self.animates {
            let stops = ActivityOrbit.stops(for: segments, animates: animates)
            // A comet grows from or shrinks into its head; switching to or from
            // the static ring changes the stops entirely and snaps.
            let eases = animates && self.animates && stops.count == comet.locations?.count
            self.segments = segments; self.animates = animates
            apply(stops, easing: eases)
        }
        let previous = self.progress
        self.progress = progress
        applyProgress(from: previous)
        refreshAnimation()
    }

    /// The arc eases from the value on screen to the new estimate; it fades
    /// in over the comet and out when the estimate goes.
    private func applyProgress(from previous: ActivityOrbit.Progress?) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let ink = (self.ink ?? segments.first { $0.weight > 0 }?.color ?? PacerPalette.tickInk).cgColor
        let crossfade = animates && (previous == nil) != (progress == nil)
        ring.opacity = progress == nil ? 1 : 0
        estimate.isHidden = progress == nil && !crossfade
        if crossfade {
            fade(ring, to: progress == nil ? 1 : 0)
            fade(estimate, to: progress == nil ? 0 : 1)
        }
        estimate.opacity = progress == nil ? 0 : 1
        guard let progress else { helper.set(stretch: nil, animates: animates); return }
        arc.strokeColor = ink; arcGlow.strokeColor = ink
        step.strokeColor = ink.copy(alpha: 0.38 * ink.alpha) ?? ink
        arc.opacity = progress.stale ? 0.45 : 1; arcGlow.opacity = progress.stale ? 0 : 0.22
        let target = min(1, max(0, progress.fraction))
        let shown = previous == nil ? 0 : Double((arc.presentation() ?? arc).strokeEnd)
        for shape in [arc, arcGlow] { shape.strokeEnd = target }
        step.strokeStart = target; step.strokeEnd = min(1, target + TaskStatusIconNSView.stepLengths[0])
        // Codex's light keeps clear of a long step's breath past the head.
        let breath = progress.longStep ? TaskStatusIconNSView.stepLengths[0] : 0
        helper.set(stretch: helpers > 0 ? HelperFlow.freeStretch(after: target + breath, gap: HelperFlow.gap) : nil, animates: animates)
        guard animates, abs(target - shown) > 0.0005 else { return }
        let duration = 0.3 + 0.3 * abs(target - shown), timing = CAMediaTimingFunction(controlPoints: 0.33, 1, 0.68, 1)
        func ease(_ shape: CAShapeLayer, _ key: String, from: Double, to: Double) {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from; animation.toValue = to; animation.duration = duration; animation.timingFunction = timing
            shape.add(animation, forKey: "sweep." + key)
        }
        for shape in [arc, arcGlow] { ease(shape, "strokeEnd", from: shown, to: target) }
        ease(step, "strokeStart", from: shown, to: target)
        ease(step, "strokeEnd", from: min(1, shown + TaskStatusIconNSView.stepLengths[0]), to: min(1, target + TaskStatusIconNSView.stepLengths[0]))
    }
    private func fade(_ layer: CALayer, to target: Float) {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = (layer.presentation() ?? layer).opacity; animation.toValue = target; animation.duration = 0.3
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: "fade")
        if target == 0, layer === estimate {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
                guard let self, self.progress == nil else { return }
                self.estimate.isHidden = true
            }
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let inset = bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        let radius = min(inset.width, inset.height) / 2
        let path = CGPath(roundedRect: inset, cornerWidth: radius, cornerHeight: radius, transform: nil)
        for shape in [track, ringMask] { shape.frame = bounds; shape.path = path }
        ring.frame = bounds
        estimate.frame = bounds
        // The estimate starts at the top and runs clockwise on screen.
        let center = CGPoint(x: bounds.midX, y: bounds.midY), arcPath = CGMutablePath()
        if layer?.contentsAreFlipped() == true {
            arcPath.addArc(center: center, radius: radius, startAngle: -.pi / 2, endAngle: 3 * .pi / 2, clockwise: false)
        } else {
            arcPath.addArc(center: center, radius: radius, startAngle: .pi / 2, endAngle: .pi / 2 - 2 * .pi, clockwise: true)
        }
        for shape in [arcGlow, arc, step] { shape.frame = bounds; shape.path = arcPath }
        let downward = layer?.contentsAreFlipped() == true
        flowLight.place(frame: bounds, path: arcPath, lineWidth: lineWidth, downward: downward)
        helper.place(frame: bounds, path: arcPath, lineWidth: lineWidth, downward: downward)
        // A square covering the diagonal keeps the rotating gradient under every edge of a wide capsule.
        let side = hypot(bounds.width, bounds.height)
        comet.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        comet.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = window.map { window in
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.refreshAnimation() }
                }
        }
        refreshAnimation()
    }

    /// Eases from what is on screen, so a change during an earlier one
    /// continues from there. The orbit's rotation is a separate animation.
    private func apply(_ stops: [ActivityOrbit.Stop], easing: Bool) {
        let shown = comet.presentation() ?? comet
        let from: [String: Any?] = ["colors": shown.colors, "locations": shown.locations]
        CATransaction.begin(); CATransaction.setDisableActions(true)
        comet.colors = stops.map(\.color.cgColor)
        comet.locations = stops.map { NSNumber(value: $0.location) }
        if easing {
            for (key, value) in from {
                let transition = CABasicAnimation(keyPath: key)
                transition.fromValue = value
                transition.duration = 0.35
                transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                comet.add(transition, forKey: key)
            }
        }
        CATransaction.commit()
    }

    private func refreshAnimation() {
        // Occlusion pauses the orbit; a window whose state is not computed yet still starts it.
        let live = animates && window.map { $0.occlusionState.contains(.visible) || !$0.isVisible } == true
        refreshEstimateLoops(live: live)
        helper.refresh(live: live && progress != nil)
        guard live, progress == nil, segments.contains(where: { $0.weight > 0 }) else {
            comet.removeAnimation(forKey: "orbit")
            return
        }
        guard comet.animation(forKey: "orbit") == nil else { return }
        let orbit = CABasicAnimation(keyPath: "transform.rotation.z")
        orbit.fromValue = 0
        orbit.toValue = -2 * Double.pi
        orbit.duration = 1.8
        orbit.repeatCount = .infinity
        orbit.isRemovedOnCompletion = false
        orbit.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 30)
        comet.add(orbit, forKey: "orbit")
    }

    /// Light runs along a working estimate; a long step breathes past its head.
    private func refreshEstimateLoops(live: Bool) {
        let now = CACurrentMediaTime()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let flow = progress.flatMap { live && !$0.longStep && !$0.stale && $0.fraction > 0.04 && $0.fraction < 0.9995 ? $0.fraction : nil }
        flowFraction = flow
        flowLight.refresh(flow.map { (0, $0) }, live: flow != nil, now: now)
        let longStep = progress.map { $0.longStep && $0.fraction < 0.9995 } == true
        step.opacity = longStep ? 0.55 : 0
        if live && longStep {
            if step.animation(forKey: "breath") == nil { step.add(TaskStatusIconNSView.stepBreath(on: step, now: now), forKey: "breath") }
        } else { step.removeAnimation(forKey: "breath") }
    }
    /// The estimate's loops, as `layer.key`; read by tests.
    var estimateAnimationKeys: Set<String> {
        Set([("flow", flowLight.gradient), ("step", step), ("orbit", comet)].flatMap { name, layer in
            (layer.animationKeys() ?? []).filter { !$0.hasPrefix("sweep") }.map { name + "." + $0 }
        })
    }
    var showsEstimate: Bool { !estimate.isHidden && progress != nil }
    var estimateFraction: Double { Double(arc.strokeEnd) }
    /// The stretch Codex's light travels, or nil; read by tests.
    var helperStretch: ClosedRange<Double>? { helper.shownStretch }
    var helperTravels: Bool { helper.travels }
    var helperTinted: Bool { helper.tinted }
}
