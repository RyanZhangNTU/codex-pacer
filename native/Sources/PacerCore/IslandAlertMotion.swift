import Foundation

/// Samples the temporary island on the same display clock as the bar and panel.
package struct IslandAlertMotion {
    package static func size(camera: Bool) -> CGSize {
        camera ? CGSize(width: 400, height: 104) : CGSize(width: 372, height: 72)
    }

    package struct Face {
        var elapsed: Double
        package var shape: Double
        var opacity = 1.0
        package var headerBlur = 0.0
        package var surfaceOpacity = 1.0
        package var reduced = false
        package var didLand = false

        static let landed = Face(elapsed: 1.12, shape: 1, didLand: true)
        private func entrance(_ index: Int) -> Double {
            reduced ? 1 : ramp(elapsed, 0.38 + Double(index) * 0.04, 0.30)
        }
        package func reveal(_ index: Int) -> Double { entrance(index) * opacity }
        package func scale(_ index: Int) -> Double { 0.88 + 0.12 * entrance(index) }
        package var ring: Double { reduced ? 1 : ramp(elapsed, 0.4, 0.45) }
        package var mark: Double { reduced ? 1 : ramp(elapsed, 0.75, 0.30) }
        package var pulse: Double {
            guard !reduced else { return 0 }
            let t = unit((elapsed - 0.40) / 0.70)
            return pow(sin(2 * .pi * t), 2)
        }
        package var sweep: Double? {
            guard !reduced, elapsed > 0.70, elapsed < 1.12 else { return nil }
            return (elapsed - 0.70) / 0.42
        }
        package var depth: Double { (reduced ? 1 : ramp(elapsed, 0.63, 0.12)) * opacity }
        package var glow: Double {
            (reduced ? 0.4 : ramp(elapsed, 0.70, 0.12) * (0.55 - 0.15 * ramp(elapsed, 0.82, 0.30))) * opacity
        }
    }

    private enum Origin { case line, bar, notch }
    private let origin: Origin
    let from: IslandTransition.Sample
    let target: IslandTransition.Sample
    let rest: IslandMotion.Rest
    let reduceMotion: Bool

    init(from: IslandTransition.Sample, target: IslandTransition.Sample, rest: IslandMotion.Rest, camera: Bool, reduceMotion: Bool) {
        self.from = from
        self.target = target
        self.rest = rest
        self.reduceMotion = reduceMotion
        origin = from.geometry.hidden > 0.5 ? (camera ? .notch : .line) : .bar
    }

    private var anticipation: Double { origin == .bar ? 0.18 : 0.10 }
    private var drop: Double { switch origin { case .line: 0.28; case .bar: 0.38; case .notch: 0.32 } }
    private var landing: Double { switch origin { case .line: 0.63; case .bar: 0.67; case .notch: 0.66 } }

    private func enteringFrame(_ t: Double) -> CGRect {
        let start = from.frame, end = target.frame
        let lip: CGSize, wings: CGSize
        switch origin {
        case .line:
            lip = CGSize(width: 52, height: 6)
            wings = CGSize(width: 330, height: 10)
        case .notch:
            lip = CGSize(width: max(start.width, 198), height: max(start.height, 37))
            wings = CGSize(width: 392, height: max(34, start.height))
        case .bar:
            lip = CGSize(width: start.width * 0.97, height: start.height * 0.94)
            wings = CGSize(width: end.width + 12, height: min(lip.height, 38))
        }
        let size: CGSize
        if t < anticipation {
            size = mix(start.size, lip, ramp(t, 0, anticipation))
        } else if t < drop {
            size = mix(lip, wings, ramp(t, anticipation, drop - anticipation))
        } else {
            // Under-damped unit step (zeta .68, omega 17). Taper its small
            // residual after the first peak to meet the landing at zero speed.
            let dt = t - drop, z = 0.68, w = 17.0, d = sqrt(1 - z * z)
            let tail = exp(-z * w * dt) * (cos(w * d * dt) + z / d * sin(w * d * dt))
            let settle = ramp(dt, 0.25, landing - drop - 0.25)
            size = mix(wings, end.size, 1 - tail * (1 - settle))
        }
        let travel = ramp(t, 0, drop)
        return topFrame(x: mix(start.midX, end.midX, travel), y: mix(start.maxY, end.maxY, travel), size: size)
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
            return .init(geometry: rest == .alert || rest == .panel ? target.geometry : from.geometry,
                         blackOpacity: mix(from.blackOpacity, target.blackOpacity, p), finished: false,
                         content: mix(from.content, target.content, p), header: mix(from.header, target.header, p), alert: face)
        }
        if rest == .alert {
            guard t < 1.12 else { return target }
            let frame = enteringFrame(t), after = enteringFrame(t + 0.0001)
            let a = shell.anchor.point(in: frame), b = shell.anchor.point(in: after)
            var velocity = IslandMotion.Velocity.zero
            velocity.width = (after.width - frame.width) * 10_000
            velocity.height = (after.height - frame.height) * 10_000
            velocity.anchorX = (b.x - a.x) * 10_000
            velocity.anchorY = (b.y - a.y) * 10_000
            let stretch = ramp(t, anticipation, drop - anticipation)
            let hidden = from.geometry.hidden * (1 - 0.30 * stretch - 0.70 * ramp(t, drop, landing - drop))
            let feedback = origin == .bar ? 0 : mix(from.geometry.feedback, 1, ramp(t, 0, anticipation)) * (1 - stretch)
            let geometry = IslandMotion.Sample(frame: frame, expansion: 0, hidden: hidden, feedback: feedback,
                                              velocity: velocity, finished: t >= landing)
            let blur = ramp(t, 0, anticipation)
            let face = Face(elapsed: t, shape: mix(from.alert?.shape ?? 0, 1, ramp(t, anticipation, landing - anticipation)),
                            headerBlur: 8 * blur, didLand: t >= landing)
            return .init(geometry: geometry, blackOpacity: mix(from.blackOpacity, target.blackOpacity, stretch),
                         finished: false, header: from.header * (1 - blur), alert: face)
        }

        guard var face = from.alert else { return target }
        let fade = ramp(t, 0, 0.12)
        face.opacity *= 1 - fade
        if rest == .panel {
            let geometry = shell.sample(at: time)
            guard !geometry.finished else { return target }
            let reveal = unit((geometry.content - from.content) / max(1e-8, 1 - from.content))
            face.shape *= 1 - reveal
            face.headerBlur = 0
            return .init(geometry: geometry, blackOpacity: mix(from.blackOpacity, target.blackOpacity, fade),
                         finished: false, header: mix(from.header, target.header, reveal), alert: face)
        }
        // Fade the content, fold the height, then draw in the wings. The bar
        // reveals its own content only after the shell is back in place.
        guard t < 0.54 else { return target }
        let height = critical(t, 0.12, 0.20), width = critical(t, 0.22, 0.20)
        let frame = topFrame(x: mix(from.frame.midX, target.frame.midX, width), y: mix(from.frame.maxY, target.frame.maxY, height),
                             size: CGSize(width: mix(from.frame.width, target.frame.width, width),
                                          height: mix(from.frame.height, target.frame.height, height)))
        let geometry = IslandMotion.Sample(frame: frame, expansion: 0, hidden: mix(from.geometry.hidden, target.geometry.hidden, width),
                                          feedback: target.geometry.feedback * width, velocity: .zero, finished: width == 1)
        let header = ramp(t, 0.42, 0.12)
        face.shape *= 1 - height
        face.headerBlur = 8 * (1 - header)
        return .init(geometry: geometry, blackOpacity: mix(from.blackOpacity, target.blackOpacity, width),
                     finished: false, header: mix(from.header, target.header, header), alert: face)
    }
}

private func unit(_ t: Double) -> Double { min(1, max(0, t)) }
private func ramp(_ t: Double, _ start: Double, _ duration: Double) -> Double {
    let p = unit((t - start) / duration)
    return p * p * (3 - 2 * p)
}
private func critical(_ t: Double, _ start: Double, _ duration: Double) -> Double {
    let p = 8 * unit((t - start) / duration)
    return (1 - (1 + p) * exp(-p)) / (1 - 9 * exp(-8))
}
private func mix(_ a: Double, _ b: Double, _ p: Double) -> Double { a + (b - a) * p }
private func mix(_ a: CGSize, _ b: CGSize, _ p: Double) -> CGSize {
    CGSize(width: mix(a.width, b.width, p), height: mix(a.height, b.height, p))
}
private func topFrame(x: Double, y: Double, size: CGSize) -> CGRect {
    CGRect(x: x - size.width / 2, y: y - size.height, width: size.width, height: size.height)
}
