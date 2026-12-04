import PacerCore
import SwiftUI

/// Samples the same island springs at fixed times so a skipped frame cannot change the scene.
enum CollapseExpandTimeline {
    static let size = CGSize(width: 640, height: 190)
    static let period: TimeInterval = 8
    static let bar = centered(CGSize(width: 300, height: 32))
    private static let panel = centered(CGSize(width: 404, height: 174))
    private static let alert = centered(IslandAlertMotion.size())

    struct Settings {
        let hideMode: IslandHideMode
        let canHide: Bool
        let notch: CGSize
        let alerts: Bool
        let expandMode: IslandExpandMode

        var housing: CGSize {
            guard notch.height > 0 else { return .zero }
            return CGSize(width: notch.width > 0 ? notch.width : 180, height: min(notch.height, bar.height))
        }
    }

    struct Frame {
        let island: IslandTransition.Sample
        var pointer: CGPoint? = nil
        var clickPulse: Double? = nil
    }

    static func centered(_ size: CGSize) -> CGRect {
        CGRect(x: (Self.size.width - size.width) / 2, y: Self.size.height - size.height, width: size.width, height: size.height)
    }

    static func frame(at elapsed: TimeInterval, settings: Settings, reduceMotion: Bool = false) -> Frame {
        let time = elapsed.truncatingRemainder(dividingBy: period)
        let housing = settings.housing
        let cameraFrame = housing == .zero ? nil : centered(housing)
        let camera = cameraFrame != nil
        let hidden = settings.canHide && settings.hideMode != .never
        let rest: IslandMotion.Rest = hidden ? .hidden : .bar
        let hiddenFrame = hidden ? IslandHiddenGeometry.frame(bar: bar, edge: nil, camera: cameraFrame, feedback: false) : nil
        let restFrame = hiddenFrame ?? bar
        let resting = IslandTransition.Sample.resting(at: restFrame, rest: rest, hasBlackHeader: camera)
        let alerting = IslandTransition.Sample.resting(at: alert, rest: .alert, hasBlackHeader: camera, reduceMotion: reduceMotion)
        if reduceMotion { return Frame(island: settings.alerts ? alerting : resting) }

        var island = resting
        switch time {
        case 1.2..<3.6 where settings.alerts:
            var motion = IslandTransition(from: resting, to: alert, rest: .alert, hasBlackHeader: camera, start: 1.2)
            island = motion.sample(at: time)
        case 3.6..<4.0 where settings.alerts:
            var motion = IslandTransition(from: alerting, to: restFrame, rest: rest, hasBlackHeader: camera, start: 3.6)
            island = motion.sample(at: time)
        case 4.8..<7.0:
            var motion = IslandTransition(from: resting, to: panel, rest: .panel, hasBlackHeader: camera, start: 4.8)
            island = motion.sample(at: time)
        case 7.0..<7.4:
            let open = IslandTransition.Sample.resting(at: panel, rest: .panel, hasBlackHeader: camera)
            var motion = IslandTransition(from: open, to: restFrame, rest: rest, hasBlackHeader: camera, start: 7.0)
            // Allow the black backing to return inside the close window and seed its fade at a fixed frame.
            let springTime = 7.0 + (time - 7.0) * 1.25
            if camera && !hidden && springTime >= 7.33 { _ = motion.sample(at: 7.33) }
            island = motion.sample(at: springTime)
        default: break
        }

        guard (4.0..<7.0).contains(time) else { return Frame(island: island) }
        let away = CGPoint(x: size.width * 0.82, y: size.height)
        let over = hidden && !camera ? CGPoint(x: size.width / 2 + 12, y: restFrame.height / 2)
            : CGPoint(x: size.width / 2 + 40, y: 8)
        let reach = WelcomeScreen.ease((time - 4.0) / 0.6) * (1 - WelcomeScreen.ease((time - 6.6) / 0.4))
        let pointer = CGPoint(x: away.x + (over.x - away.x) * reach, y: away.y + (over.y - away.y) * reach)
        let pulse = settings.expandMode == .click && (4.7..<5.0).contains(time) ? (time - 4.7) / 0.3 : nil
        return Frame(island: island, pointer: pointer, clickPulse: pulse)
    }
}

struct CollapseExpandPreview: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date.now
    @State private var loopSettings: CollapseExpandTimeline.Settings?
    let settings: CollapseExpandTimeline.Settings
    let appearance: IslandAppearance
    private static let size = CollapseExpandTimeline.size

    var body: some View {
        Color.clear.aspectRatio(Self.size.width / Self.size.height, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    let scale = proxy.size.width / Self.size.width
                    TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { context in
                        let elapsed = max(0, context.date.timeIntervalSince(start))
                        let current = reduceMotion ? settings : loopSettings ?? settings
                        scene(CollapseExpandTimeline.frame(at: elapsed, settings: current, reduceMotion: reduceMotion), settings: current)
                            .scaleEffect(scale, anchor: .topLeading)
                            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                            .onChange(of: Int(elapsed / CollapseExpandTimeline.period), initial: true) { loopSettings = settings }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func scene(_ sample: CollapseExpandTimeline.Frame, settings: CollapseExpandTimeline.Settings) -> some View {
        let housing = settings.housing
        return ZStack(alignment: .topLeading) {
            WelcomeScreen.desk(size: Self.size)
            island(sample.island, settings: settings)
            if housing != .zero {
                // The physical notch occludes every window.
                Rectangle().fill(.black).frame(width: housing.width, height: housing.height)
                    .offset(x: (Self.size.width - housing.width) / 2)
            }
            if let point = sample.pointer {
                if let pulse = sample.clickPulse {
                    let diameter = 10 + 26 * WelcomeScreen.ease(pulse)
                    Circle().strokeBorder(.white, lineWidth: 2).opacity(0.9 * (1 - pulse))
                        .frame(width: diameter, height: diameter)
                        .offset(x: point.x - diameter / 2, y: point.y - diameter / 2)
                }
                WelcomePointer().frame(width: 26, height: 42).offset(x: point.x, y: point.y)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
    }

    private func island(_ sample: IslandTransition.Sample, settings: CollapseExpandTimeline.Settings) -> some View {
        let camera = settings.housing != .zero
        let palette = PacerPalette(isLight: appearance.isLight && sample.blackOpacity < 0.5)
        let frame = sample.frame
        return Color.clear.frame(width: frame.width, height: frame.height)
            .overlay(alignment: .top) {
                if sample.header > 0, sample.content < 1 {
                    HStack {
                        Capsule().fill(palette.overlay(0.55)).frame(width: 26, height: 5)
                        Spacer(minLength: 0)
                        Capsule().fill(palette.overlay(0.38)).frame(width: 34, height: 5)
                    }
                    .padding(.horizontal, 14)
                    .frame(width: CollapseExpandTimeline.bar.width, height: CollapseExpandTimeline.bar.height)
                    .blur(radius: sample.alert?.headerBlur ?? 0)
                    .opacity(sample.header * (1 - sample.content))
                }
                if sample.content > 0 {
                    WelcomePanelContent(light: palette.isLight)
                        .fixedSize()
                        .scaleEffect(0.75, anchor: .top)
                        .opacity(sample.content)
                }
                if let face = sample.alert, let alert = Self.sampleAlert {
                    IslandAlertView(alert: alert, face: face, notch: settings.housing,
                                    light: appearance.alertMaterial(camera: camera).isLight, open: {})
                }
            }
            .modifier(IslandSurface(appearance: appearance, attached: settings.canHide, expanded: false,
                                    progress: sample.expansion, notchBlack: sample.blackOpacity, motion: sample, camera: camera))
            .offset(x: frame.minX, y: Self.size.height - frame.maxY)
    }

    static let sampleAlert: IslandAlert? = {
        let now = Date(timeIntervalSinceReferenceDate: 0)
        let task = DemoScenario.collapseExpandAlertTask(at: now)
        let row = ActivityTaskRowPresentation(activity: task, unread: true, at: now)
        let notice = IslandNotice(id: task.id, kind: .completed, title: "", detail: "", taskActivityID: task.id)
        guard let item = IslandAlert.Item(notice: notice, rows: [row], requests: []) else { return nil }
        return IslandAlert(arrivals: [item])
    }()
}
