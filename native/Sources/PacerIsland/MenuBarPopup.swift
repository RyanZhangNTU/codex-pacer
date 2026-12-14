import AppKit
import PacerCore
import QuartzCore
import SwiftUI

/// Both the popup and its carrier use AppKit's unflipped coordinates. A positive
/// layer translation starts the face above its final position.
struct MenuBarPopupMotion {
    struct Value: Equatable {
        var opacity: CGFloat
        var scale: CGFloat = 1
        var rise: CGFloat = 0

        var transform: CATransform3D {
            var result = CATransform3DMakeScale(scale, scale, 1)
            result.m42 = rise
            return result
        }

        init(opacity: CGFloat, scale: CGFloat = 1, rise: CGFloat = 0) {
            self.opacity = opacity
            self.scale = scale
            self.rise = rise
        }

        init(opacity: CGFloat, transform: CATransform3D) {
            self.init(opacity: opacity, scale: transform.m11, rise: transform.m42)
        }
    }

    let from: Value
    let to: Value
    let duration: TimeInterval
    let opening: Bool

    static func anchor(item: CGRect?, frame: CGRect) -> CGPoint {
        let x = ((item?.midX ?? frame.midX) - frame.minX) / max(1, frame.width)
        return CGPoint(x: min(1, max(0, x)), y: 1)
    }

    init(opening: Bool, alert: Bool, reduceMotion: Bool, presented: Value?) {
        self.opening = opening
        let entry = Value(opacity: 0, scale: alert ? 0.98 : 0.96, rise: alert ? 3 : 6)
        let exit = Value(opacity: 0, scale: alert ? 0.99 : 0.98, rise: alert ? 1 : 2)
        let visible = Value(opacity: 1)
        let start = presented ?? (opening ? entry : visible)
        let end = opening ? visible : exit
        from = reduceMotion ? Value(opacity: start.opacity) : start
        to = reduceMotion ? Value(opacity: end.opacity) : end
        let fullDuration = reduceMotion ? 0.10 : opening ? (alert ? 0.16 : 0.20) : (alert ? 0.12 : 0.14)
        duration = fullDuration * max(0.25, sqrt(Double(abs(from.opacity - to.opacity))))
    }

    var fadeTiming: CAMediaTimingFunction {
        CAMediaTimingFunction(name: opening ? .easeOut : .easeIn)
    }

    func opacity(at elapsed: TimeInterval) -> CGFloat {
        let progress = min(1, max(0, elapsed / duration))
        let fraction = (opening ? UnitCurve.easeOut : .easeIn).value(at: progress)
        return from.opacity + (to.opacity - from.opacity) * fraction
    }

    func transformAnimation() -> CABasicAnimation? {
        guard from.scale != to.scale || from.rise != to.rise else { return nil }
        let animation: CABasicAnimation
        if opening {
            let spring = CASpringAnimation(keyPath: "transform")
            let omega = 10 / duration
            spring.mass = 1
            spring.stiffness = omega * omega
            spring.damping = 2 * omega
            animation = spring
        } else {
            animation = CABasicAnimation(keyPath: "transform")
            animation.timingFunction = fadeTiming
        }
        animation.fromValue = NSValue(caTransform3D: from.transform)
        animation.toValue = NSValue(caTransform3D: to.transform)
        animation.duration = duration
        return animation
    }
}

@MainActor
private final class MenuBarPopupState: ObservableObject {
    @Published var height: CGFloat = 0
    @Published var alert: IslandAlert?
}

private struct MenuBarPopupContent: View {
    @ObservedObject var model: IslandModel
    @ObservedObject var state: MenuBarPopupState
    let measurement: ExpandedContentMeasurement

    var body: some View {
        if state.height > 0 {
            Group {
                if let alert = state.alert {
                    IslandAlertView(alert: alert, face: .landed, light: model.appearance.isLight, open: model.clickAlert)
                } else {
                    IslandExpandedContent(model: model, topInset: 12, measurement: measurement)
                        .padding(.horizontal, IslandMetrics.edgeInset)
                }
            }
            // Lay rows out once at their destination height. Only the outer
            // surface clips and reveals them while its lower edge moves.
            .frame(maxWidth: .infinity)
            .frame(height: state.height, alignment: .top)
            .animation(nil, value: state.height)
            .frame(height: state.height, alignment: .top)
            .modifier(IslandSurface(appearance: model.appearance, attached: false, expanded: state.alert == nil,
                collapsedRadius: IslandAlertMotion.radius(height: state.height), menuBarAlert: state.alert != nil))
            .contentShape(Rectangle())
            .onHover { model.hover($0) }
            .onExitCommand { model.close() }
            .allowsHitTesting(model.expanded || model.alert != nil)
            .accessibilityHidden(!model.expanded && model.alert == nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .foregroundStyle(PacerPalette.primary)
            .environment(\.colorScheme, model.lightTone ? .light : .dark)
            .environment(\.locale, L10n.locale)
        }
    }
}

/// The window fades its composited face and native shadow together. The carrier
/// stays opaque so native glass can sample behind the window throughout motion.
@MainActor
final class MenuBarPopup: NSView {
    private let model: IslandModel
    private let mediaTime: () -> CFTimeInterval
    private let state = MenuBarPopupState()
    private let measurement = ExpandedContentMeasurement()
    private let carrier = NSView()
    private let hosting: NSHostingView<MenuBarPopupContent>
    private(set) var targetFrame: CGRect?
    private var pivot = CGPoint(x: 0.5, y: 1)
    private var sizeRevision = 0
    private final class Fade {
        let motion: MenuBarPopupMotion
        let layoutDeadline: CFTimeInterval
        var contentCommitted = false
        var start: CFTimeInterval?

        init(_ motion: MenuBarPopupMotion, requestedAt: CFTimeInterval) {
            self.motion = motion
            layoutDeadline = requestedAt + 0.120
        }
    }
    private var activeMotion: Fade?
    private var previousWindowBehavior: NSWindow.AnimationBehavior?
    private var reduced = false
    private static let motionKey = "menuBarPopup"

    var isAnimating: Bool { activeMotion != nil }
    /// The opening's transparent first frame has been committed.
    var openingCommitted: Bool { activeMotion?.contentCommitted == true }
    var didFinishFade: (() -> Void)?
    /// A closed popup takes its content out of the window, so nothing in it
    /// follows the model's updates until it shows again. The content keeps its
    /// views and their state; showing it lays out the latest values first.
    var isParked: Bool { hosting.superview == nil }

    init(model: IslandModel, mediaTime: @escaping () -> CFTimeInterval = CACurrentMediaTime) {
        self.model = model
        self.mediaTime = mediaTime
        hosting = NSHostingView(rootView: MenuBarPopupContent(model: model, state: state, measurement: measurement))
        super.init(frame: .zero)
        wantsLayer = true
        carrier.wantsLayer = true
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        hosting.autoresizingMask = [.width, .height]
        carrier.autoresizingMask = [.width, .height]
        addSubview(carrier)
        carrier.addSubview(hosting)
    }

    required init?(coder: NSCoder) { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window, window !== newWindow, let previousWindowBehavior {
            activeMotion = nil
            // A different island mode can reuse this panel during a fade.
            window.alphaValue = 1
            window.animationBehavior = previousWindowBehavior
            self.previousWindowBehavior = nil
        }
        super.viewWillMove(toWindow: newWindow)
        if let newWindow, previousWindowBehavior == nil {
            previousWindowBehavior = newWindow.animationBehavior
            newWindow.animationBehavior = .none
        }
    }

    override func layout() {
        super.layout()
        updatePivot()
    }

    private func updatePivot() {
        guard let layer = carrier.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.anchorPoint = pivot
        layer.position = CGPoint(x: bounds.width * pivot.x, y: bounds.height)
        CATransaction.commit()
    }

    func prepareDropdown(frame: CGRect) {
        guard let window, !window.isVisible else { return }
        attachContent()
        size(to: frame, in: window, animateHeight: false)
        // The warm layout leaves its measurements for the first opening.
        parkContent()
    }

    /// Lays the content out as it returns, before any motion begins, so an
    /// opening's first frame commits without waiting on what changed meanwhile.
    private func attachContent() {
        guard isParked else { return }
        hosting.frame = carrier.bounds
        carrier.addSubview(hosting)
        hosting.needsLayout = true
        hosting.layoutSubtreeIfNeeded()
    }

    private func parkContent() {
        hosting.removeFromSuperview()
    }

    /// `settle` takes the dropdown's reported size and returns the frame for
    /// it. A dropdown laid out afresh, after the park or an alert, moves to
    /// that frame before it shows.
    func update(frame: CGRect?, item: CGRect?, alert: IslandAlert?, animated: Bool, reduceMotion: Bool,
                settle: ((ExpandedContentMeasurement) -> CGRect)? = nil) {
        guard let window, let layer = carrier.layer else { return }
        let previous = targetFrame
        let requestedAt = mediaTime()
        let switchingFace = frame != nil && window.isVisible && (alert == nil) != (state.alert == nil)
        let remeasures = frame != nil && alert == nil && (isParked || state.alert != nil || state.height == 0)
        let opening = frame != nil
        let changedMotion = (previous == nil) != (frame == nil) || switchingFace
            || (isAnimating && reduced != reduceMotion)
        targetFrame = frame
        reduced = reduceMotion

        if var frame {
            pivot = MenuBarPopupMotion.anchor(item: item, frame: frame)
            // Choose the face first, so the returning content lays out with it.
            if state.alert?.id != alert?.id || state.alert?.summary != alert?.summary { state.alert = alert }
            attachContent()
            if frame != previous {
                size(to: frame, in: window, animateHeight: previous != nil && !switchingFace && !reduceMotion)
            }
            if remeasures, let settle {
                frame = settled(frame, in: window, by: settle)
                targetFrame = frame
                pivot = MenuBarPopupMotion.anchor(item: item, frame: frame)
            }
            updatePivot()
        }
        guard changedMotion else { return }

        let presented: MenuBarPopupMotion.Value?
        if !window.isVisible {
            presented = nil
        } else if let activeMotion {
            let transform = activeMotion.start == nil ? layer.transform :
                layer.presentation()?.transform ?? activeMotion.motion.from.transform
            presented = .init(opacity: window.alphaValue, transform: transform)
        } else if !switchingFace {
            presented = .init(opacity: window.alphaValue, transform: layer.transform)
        } else {
            presented = nil
        }
        let motion = MenuBarPopupMotion(opening: opening, alert: state.alert != nil, reduceMotion: reduceMotion,
                                        presented: presented)
        let orderIn = opening && !window.isVisible
        window.alphaValue = orderIn ? 0 : motion.from.opacity
        let fade = Fade(motion, requestedAt: requestedAt)
        activeMotion = fade
        let shouldAnimate = animated && motion.from != motion.to && (opening || motion.from.opacity > 0)
        let needsFirstFrame = shouldAnimate && opening && presented == nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: Self.motionKey)
        layer.transform = shouldAnimate ? motion.from.transform : motion.to.transform
        if needsFirstFrame {
            CATransaction.setCompletionBlock { [weak fade] in fade?.contentCommitted = true }
        }
        if orderIn {
            window.orderFrontRegardless()
        }
        if orderIn || switchingFace {
            layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            window.invalidateShadow()
        }
        CATransaction.commit()
        if !shouldAnimate {
            finish(fade, in: window)
        } else if needsFirstFrame {
            CATransaction.flush()
            // An occluded window may deliver neither the commit callback nor a display tick.
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, fade.layoutDeadline - mediaTime())) { [weak self, weak fade] in
                guard let self, let fade, activeMotion === fade, fade.start == nil else { return }
                start(fade, at: mediaTime())
            }
        } else {
            start(fade, at: mediaTime())
        }
    }

    private func start(_ fade: Fade, at time: CFTimeInterval) {
        guard let layer = carrier.layer else { return }
        fade.start = time
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = fade.motion.to.transform
        if let transform = fade.motion.transformAnimation() {
            layer.add(transform, forKey: Self.motionKey)
        }
        CATransaction.commit()
        // Finish at the deadline even if the display link skips its last callback.
        let remaining = max(0, time + fade.motion.duration - mediaTime())
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self, weak fade] in
            guard let self, let fade, activeMotion === fade, let window else { return }
            finish(fade, in: window)
        }
    }

    func advanceFade(to time: CFTimeInterval) {
        guard let fade = activeMotion, let window else { return }
        guard let start = fade.start else {
            if fade.contentCommitted || time >= fade.layoutDeadline { self.start(fade, at: time) }
            return
        }
        if time < start + fade.motion.duration {
            window.alphaValue = fade.motion.opacity(at: time - start)
        } else {
            finish(fade, in: window)
        }
    }

    private func finish(_ fade: Fade, in window: NSWindow) {
        activeMotion = nil
        window.alphaValue = fade.motion.to.opacity
        if fade.motion.opening {
            if state.alert != nil { model.alertLanded() }
        } else {
            window.orderOut(nil)
            // Release a dismissed alert. A closed dropdown keeps its views for the next opening.
            if state.alert != nil {
                state.height = 0
                state.alert = nil
            }
            parkContent()
        }
        didFinishFade?()
    }

    /// Lays the dropdown out at `frame`, then follows the size it reports
    /// until the frame and the content agree. A new width can rewrap rows.
    private func settled(_ frame: CGRect, in window: NSWindow,
                         by settle: (ExpandedContentMeasurement) -> CGRect) -> CGRect {
        var frame = frame
        for _ in 0..<3 {
            hosting.layoutSubtreeIfNeeded()
            let next = settle(measurement)
            guard next != frame else { break }
            frame = next
            size(to: frame, in: window, animateHeight: false)
        }
        return frame
    }

    private func size(to frame: CGRect, in window: NSWindow, animateHeight: Bool) {
        sizeRevision += 1
        guard window.frame != frame || state.height != frame.height else { return }
        let revision = sizeRevision
        let changesHeight = animateHeight && window.frame.maxY == frame.maxY && state.height != frame.height
        // Give growth its final room immediately. For a contraction retain the
        // outgoing area until the clipped, top-aligned surface finishes shrinking.
        var envelope = frame
        if changesHeight && window.frame.height > frame.height {
            envelope.origin.y = frame.maxY - window.frame.height
            envelope.size.height = window.frame.height
        }
        if window.frame != envelope { window.setFrame(envelope, display: false) }
        if changesHeight {
            withAnimation(.easeOut(duration: 0.16), completionCriteria: .removed) {
                state.height = frame.height
            } completion: { [weak self, weak window] in
                guard let self, let window, self.window === window, self.sizeRevision == revision,
                      self.targetFrame == frame, window.frame != frame else { return }
                window.setFrame(frame, display: false)
                window.invalidateShadow()
            }
        } else if state.height != frame.height {
            state.height = frame.height
        }
        hosting.layoutSubtreeIfNeeded()
        window.invalidateShadow()
    }
}
