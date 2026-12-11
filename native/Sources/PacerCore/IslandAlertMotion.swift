import Foundation

/// Samples the temporary island on the same display clock as the bar and panel.
/// The shell grows on one slightly under-damped spring per dimension, the
/// content comes into focus while it is still moving, and the status mark
/// draws once. Retracting overlaps the outgoing and incoming content, so the
/// shell is never shown empty.
package struct IslandAlertMotion {
    /// One layout on every screen; the summary line adds a row below.
    package static func size(summary: Bool = false) -> CGSize {
        CGSize(width: 580, height: summary ? 112 : 86)
    }

    package static func radius(height: CGFloat) -> CGFloat {
        let base = size().height, extended = size(summary: true).height
        return 26 + 2 * unit((height - base) / (extended - base))
    }

    /// The shell is in place and the dismissal deadline may start.
    static let landing = 0.55
    /// The mark, its ring and the glow have finished.
    static let settled = 1.0

    package struct Face {
        var elapsed: Double
        package var shape: Double
        var opacity = 1.0
        package var headerBlur = 0.0
        package var surfaceOpacity = 1.0
        package var reduced = false
        package var didLand = false

        package static let landed = Face(elapsed: IslandAlertMotion.settled, shape: 1, didLand: true)

        /// Icon, title, detail and trailing label come into focus in turn.
        private func entrance(_ index: Int) -> Double {
            reduced ? 1 : easeOut(unit((elapsed - 0.10 - Double(index) * 0.035) / 0.24))
        }
        package func reveal(_ index: Int) -> Double { entrance(index) * opacity }
        package func offset(_ index: Int, distance: Double) -> Double { distance * (1 - entrance(index)) }
        package func blur(_ index: Int) -> Double { reduced ? 0 : 6 * (1 - entrance(index)) + 4 * (1 - opacity) }
        package func scale(_ index: Int) -> Double { reduced ? 1 : (0.92 + 0.08 * entrance(index)) * (0.96 + 0.04 * opacity) }
        /// The status disc pops in on its own small spring.
        package var badge: Double { reduced ? 1 : pop(elapsed - 0.10) }
        /// How much of the check or cross is drawn.
        package var mark: Double { reduced ? 1 : ramp(elapsed, 0.22, 0.26) }
        /// One ring leaves the status disc as the mark completes.
        package var halo: (scale: Double, opacity: Double) {
            guard !reduced, elapsed > 0.42, elapsed < 0.98 else { return (1, 0) }
            let p = (elapsed - 0.42) / 0.56
            return (1 + 0.5 * easeOut(p), 0.5 * (1 - p) * opacity)
        }
        /// A waiting alert's raised hand waves once, in degrees.
        package var wave: Double {
            let t = elapsed - 0.30
            guard !reduced, t > 0, t < 0.9 else { return 0 }
            return 16 * exp(-5.5 * t) * sin(19 * t)
        }
        package var depth: Double { (reduced ? 1 : ramp(elapsed, 0.06, 0.26)) * opacity }
        /// A brief tinted light under the shell as it lands. At rest only the
        /// neutral shadow remains, so nothing tints the page below.
        package var glow: Double {
            reduced ? 0 : ramp(elapsed, 0.24, 0.20) * 0.14 * (1 - ramp(elapsed, 0.55, 0.35)) * opacity
        }
    }

    let from: IslandTransition.Sample
    let target: IslandTransition.Sample
    let rest: IslandMotion.Rest
    let reduceMotion: Bool
    /// The point that stays put: the top centre at the notch, or the edge or
    /// corner an in-place alert grows from.
    let anchor: IslandGeometry.Anchor
    private let continuingFace: Face?

    init(from: IslandTransition.Sample, target: IslandTransition.Sample, rest: IslandMotion.Rest,
         anchor: IslandGeometry.Anchor = .topCenter, reduceMotion: Bool) {
        self.from = from
        self.target = target
        self.rest = rest
        self.anchor = anchor
        self.reduceMotion = reduceMotion
        // A replacement or a summary resize continues the face already shown.
        continuingFace = rest == .alert ? from.alert : nil
    }

    /// Height is softer than width, so the shell drops in as it widens and
    /// settles with a small bounce; width barely overshoots.
    private static let width = Spring(omega: 19, zeta: 0.80)
    private static let height = Spring(omega: 15, zeta: 0.68)

    private func enteringFrame(_ t: Double) -> CGRect {
        let velocity = from.geometry.velocity
        let width = Self.width.value(t, from.frame.width, target.frame.width, velocity.width)
        let height = Self.height.value(t, from.frame.height, target.frame.height, velocity.height)
        let start = anchor.point(in: from.frame), end = anchor.point(in: target.frame)
        let point = CGPoint(x: Self.width.value(t, start.x, end.x, 0), y: Self.width.value(t, start.y, end.y, 0))
        return anchor.frame(at: point, size: CGSize(width: max(1, width), height: max(1, height)))
    }

    func sample(elapsed t: Double, shell: IslandMotion, at time: Double) -> IslandTransition.Sample {
        if reduceMotion {
            let p = unit(t / 0.15)
            if p == 1 { return target }
            var face = rest == .alert ? Face.landed : from.alert ?? .landed
            face.reduced = true
            face.opacity = rest == .alert ? mix(from.alert?.opacity ?? 0, 1, p) : face.opacity * (1 - p)
            face.surfaceOpacity = rest == .panel ? 1 : face.opacity
            face.didLand = false
            // Keep room for the outgoing summary's fade before the shell snaps shorter.
            let fadingSummary = continuingFace != nil && target.frame.height < from.frame.height
            let resize = (rest == .alert || rest == .panel) && !fadingSummary
            return .init(geometry: resize ? target.geometry : from.geometry,
                         blackOpacity: mix(from.blackOpacity, target.blackOpacity, p), finished: false,
                         content: mix(from.content, target.content, p), header: mix(from.header, target.header, p), alert: face)
        }
        if rest == .alert {
            let elapsed = (continuingFace?.elapsed ?? 0) + t
            guard t < Self.landing || elapsed < Self.settled else { return target }
            let landed = t >= Self.landing
            let frame = landed ? target.frame : enteringFrame(t)
            var velocity = IslandMotion.Velocity.zero
            if !landed {
                let after = enteringFrame(t + 0.0001)
                let a = shell.anchor.point(in: frame), b = shell.anchor.point(in: after)
                velocity.width = (after.width - frame.width) * 10_000
                velocity.height = (after.height - frame.height) * 10_000
                velocity.anchorX = (b.x - a.x) * 10_000
                velocity.anchorY = (b.y - a.y) * 10_000
            }
            // The line or hover feedback gives way to the material at once;
            // the bar's own content leaves before the alert's arrives.
            let handoff = ramp(t, 0, 0.14), leave = ramp(t, 0, 0.10)
            let geometry = IslandMotion.Sample(frame: frame, expansion: 0, hidden: from.geometry.hidden * (1 - handoff),
                                              feedback: from.geometry.feedback * (1 - handoff), velocity: velocity, finished: landed)
            let face = Face(elapsed: elapsed, shape: mix(from.alert?.shape ?? 0, 1, ramp(t, 0, 0.30)),
                            headerBlur: 3 * leave, didLand: landed || continuingFace?.didLand == true)
            return .init(geometry: geometry, blackOpacity: mix(from.blackOpacity, target.blackOpacity, ramp(t, 0, 0.12)),
                         finished: false, header: from.header * (1 - leave), alert: face)
        }

        guard var face = from.alert else { return target }
        face.opacity *= 1 - ramp(t, 0, 0.12)
        if rest == .panel {
            let geometry = shell.sample(at: time)
            guard !geometry.finished else { return target }
            let reveal = unit((geometry.content - from.content) / max(1e-8, 1 - from.content))
            face.shape *= 1 - reveal
            face.headerBlur = 0
            return .init(geometry: geometry, blackOpacity: mix(from.blackOpacity, target.blackOpacity, ramp(t, 0, 0.12)),
                         finished: false, header: mix(from.header, target.header, reveal), alert: face)
        }
        // Both dimensions fold together on the closing spring. The bar's
        // content focuses in while the shell is still wrapping around it, and
        // the line or notch silhouette arrives only as the shell reaches it.
        let shellSample = shell.sample(at: time)
        guard t < 0.32 || !shellSample.finished else { return target }
        let travel = max(abs(from.frame.width - target.frame.width), abs(from.frame.height - target.frame.height), 1)
        let remaining = max(abs(shellSample.frame.width - target.frame.width), abs(shellSample.frame.height - target.frame.height))
        let arrival = ramp(1 - remaining / travel, 0.6, 0.4)
        var velocity = shellSample.velocity
        velocity.hidden = 0
        velocity.feedback = 0
        let geometry = IslandMotion.Sample(frame: shellSample.frame, expansion: 0, hidden: target.geometry.hidden * arrival,
                                          feedback: target.geometry.feedback * arrival, velocity: velocity, finished: false)
        let header = ramp(t, 0.08, 0.16)
        face.shape *= 1 - ramp(t, 0.02, 0.22)
        face.headerBlur = 3 * (1 - header)
        return .init(geometry: geometry, blackOpacity: mix(from.blackOpacity, target.blackOpacity, ramp(t, 0.08, 0.14)),
                     finished: false, header: mix(from.header, target.header, header), alert: face)
    }
}

/// Closed-form damped spring, independent of refresh rate and dropped frames.
private struct Spring {
    let omega: Double
    let zeta: Double

    func value(_ t: Double, _ start: Double, _ end: Double, _ velocity: Double) -> Double {
        let displacement = start - end, damped = omega * sqrt(1 - zeta * zeta)
        let sine = (velocity + zeta * omega * displacement) / damped
        return end + exp(-zeta * omega * t) * (displacement * cos(damped * t) + sine * sin(damped * t))
    }
}

/// A unit step on a lively spring, for the status disc.
private func pop(_ t: Double) -> Double {
    guard t > 0 else { return 0 }
    guard t < 0.8 else { return 1 }
    let zeta = 0.5, omega = 22.0, damped = omega * sqrt(1 - zeta * zeta)
    return 1 - exp(-zeta * omega * t) * (cos(damped * t) + zeta * omega / damped * sin(damped * t))
}

private func unit(_ t: Double) -> Double { min(1, max(0, t)) }
private func easeOut(_ p: Double) -> Double { 1 - pow(1 - unit(p), 3) }
private func ramp(_ t: Double, _ start: Double, _ duration: Double) -> Double {
    let p = unit((t - start) / duration)
    return p * p * (3 - 2 * p)
}
private func mix(_ a: Double, _ b: Double, _ p: Double) -> Double { a + (b - a) * p }
