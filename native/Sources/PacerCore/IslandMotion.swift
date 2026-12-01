import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A critically damped spring shared by both shell dimensions and the reveal.
/// Retargeting carries the displayed position AND velocity into the next spring.
/// The anchor point springs too, so an unchanged anchor stays exactly fixed.
public struct IslandMotion {
    public enum Rest {
        case hidden, hiddenHover, bar, alert, panel
        public var isHidden: Bool { self == .hidden || self == .hiddenHover }
    }

    public struct Velocity {
        public var width: Double = 0
        public var height: Double = 0
        /// The anchor point's coordinates: top center, or a docked strip's corner.
        public var anchorX: Double = 0
        public var anchorY: Double = 0
        public var expansion: Double = 0

        public var hidden: Double = 0
        public var feedback: Double = 0

        public static let zero = Self()
    }

    public struct Sample {
        public let frame: CGRect
        public let expansion: Double
        /// Independent weights for the hidden silhouette and its hover feedback.
        public let hidden: Double
        public let feedback: Double
        public let velocity: Velocity
        public let finished: Bool

        /// Reveal follows the available space, so reversing also reverses the
        /// fade continuously. There is no separate fade-out / resize phase.
        public var content: Double {
            let fraction = min(1, max(0, (expansion - 0.12) / 0.76))
            return fraction * fraction * (3 - 2 * fraction)
        }

        public static func resting(at frame: CGRect, expanded: Bool) -> Self {
            resting(at: frame, rest: expanded ? .panel : .bar)
        }

        public static func resting(at frame: CGRect, rest: Rest) -> Self {
            Self(frame: frame, expansion: rest == .panel ? 1 : 0, hidden: rest.isHidden ? 1 : 0,
                 feedback: rest == .hiddenHover ? 1 : 0, velocity: .zero, finished: true)
        }
    }

    public let target: Sample
    public let anchor: IslandGeometry.Anchor
    private let initial: Sample
    private let start: TimeInterval
    private let frequency: Double
    private let easingFeedback: Bool

    public init(from sample: Sample, to frame: CGRect, opening: Bool,
                anchor: IslandGeometry.Anchor = .topCenter, start: TimeInterval) {
        self.init(from: sample, to: frame, rest: opening ? .panel : .bar, anchor: anchor, start: start)
    }

    public init(from sample: Sample, to frame: CGRect, rest: Rest,
                anchor: IslandGeometry.Anchor = .topCenter, start: TimeInterval) {
        initial = sample
        target = .resting(at: frame, rest: rest)
        easingFeedback = rest.isHidden && sample.hidden == 1 && sample.expansion == 0 &&
            (target.feedback != sample.feedback || sample.velocity.feedback != 0)
        self.anchor = anchor
        self.start = start
        // Opening has a soft landing; closing is a little more responsive.
        // Both dimensions start together and keep the same response throughout.
        // Revealing a camera bar from hover feedback grows its wings even
        // when the resulting bar is slightly shorter than the hovered notch.
        let growing = rest == .panel || (rest == .bar && sample.hidden > sample.expansion)
        frequency = growing ? 20 : 26
    }

    public func sample(at time: TimeInterval) -> Sample {
        let elapsed = max(0, time - start)
        if elapsed == 0 {
            return Sample(frame: initial.frame, expansion: initial.expansion,
                          hidden: initial.hidden, feedback: initial.feedback, velocity: initial.velocity, finished: false)
        }
        // Also bounds the display-link lifetime after sleep or a stalled frame.
        guard elapsed < (easingFeedback ? 0.12 : 1.2) else { return target }
        let width = component(initial.frame.width, target.frame.width, initial.velocity.width, elapsed)
        let height = component(initial.frame.height, target.frame.height, initial.velocity.height, elapsed)
        let from = anchor.point(in: initial.frame), to = anchor.point(in: target.frame)
        let x = component(from.x, to.x, initial.velocity.anchorX, elapsed)
        let y = component(from.y, to.y, initial.velocity.anchorY, elapsed)
        let expansion = component(initial.expansion, target.expansion, initial.velocity.expansion, elapsed)
        let hidden = component(initial.hidden, target.hidden, initial.velocity.hidden, elapsed)
        let feedback = component(initial.feedback, target.feedback, initial.velocity.feedback, elapsed)
        if abs(hidden.value - target.hidden) < 0.0002 && abs(hidden.velocity) < 0.005 &&
            abs(feedback.value - target.feedback) < 0.0002 && abs(feedback.velocity) < 0.005 &&
            width.settled && height.settled && x.settled && y.settled &&
            abs(expansion.value - target.expansion) < 0.0002 && abs(expansion.velocity) < 0.005 {
            return target
        }
        return Sample(frame: anchor.frame(at: CGPoint(x: x.value, y: y.value), size: CGSize(width: width.value, height: height.value)),
                      expansion: expansion.value, hidden: hidden.value, feedback: feedback.value,
                      velocity: Velocity(width: width.velocity, height: height.velocity,
                                         anchorX: x.velocity, anchorY: y.velocity, expansion: expansion.velocity,
                                         hidden: hidden.velocity, feedback: feedback.velocity),
                      finished: false)
    }

    private func component(_ value: Double, _ destination: Double, _ velocity: Double,
                        _ elapsed: TimeInterval) -> (value: Double, velocity: Double, settled: Bool) {
        if easingFeedback {
            // A short cubic ease-out for pointer feedback. Supply its derivative
            // so opening mid-feedback can pick up the actual displayed velocity.
            let remaining = 1 - elapsed / 0.12
            let delta = value - destination
            return (destination + delta * remaining * remaining * remaining,
                    -3 * delta * remaining * remaining / 0.12, false)
        }
        // Closed-form solution: independent of refresh rate and dropped frames.
        let displacement = value - destination
        let coefficient = velocity + frequency * displacement
        let decay = exp(-frequency * elapsed)
        let offset = (displacement + coefficient * elapsed) * decay
        let speed = (velocity - frequency * coefficient * elapsed) * decay
        return (destination + offset, speed, abs(offset) < 0.05 && abs(speed) < 0.5)
    }
}
