import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Sequences the physical-notch backing around the shell's spring. Sample in
/// display-time order; retarget from the last displayed sample on interruption.
public struct IslandTransition {
    public struct Sample {
        public let geometry: IslandMotion.Sample
        public let blackOpacity: Double
        public let finished: Bool

        public var frame: CGRect { geometry.frame }
        public var expansion: Double { geometry.expansion }
        // Reduce Motion fades the content independently of the instantaneous resize.
        private var fadedContent: Double?
        private var fadedHeader: Double?
        public var content: Double { fadedContent ?? geometry.content }
        public var header: Double { fadedHeader ?? min(1, max(0, 1 - geometry.hidden)) }
        public var handleOpacity: Double { min(1, max(0, 1 - (1 - geometry.hidden) / 0.30)) }

        package let alert: IslandAlertMotion.Face?

        init(geometry: IslandMotion.Sample, blackOpacity: Double, finished: Bool,
             content: Double? = nil, header: Double? = nil, alert: IslandAlertMotion.Face? = nil) {
            self.alert = alert
            self.geometry = geometry
            self.blackOpacity = blackOpacity
            self.finished = finished
            fadedContent = content
            fadedHeader = header
        }

        public static func resting(at frame: CGRect, expanded: Bool, hasBlackHeader: Bool) -> Self {
            resting(at: frame, rest: expanded ? .panel : .bar, hasBlackHeader: hasBlackHeader)
        }

        public static func resting(at frame: CGRect, rest: IslandMotion.Rest, hasBlackHeader: Bool, reduceMotion: Bool = false) -> Self {
            var face: IslandAlertMotion.Face? = rest == .alert ? .landed : nil
            face?.reduced = reduceMotion
            return Self(geometry: .resting(at: frame, rest: rest),
                 blackOpacity: hasBlackHeader && rest != .panel ? 1 : 0, finished: true,
                 header: rest == .alert ? 0 : nil, alert: face)
        }
    }

    public let target: Sample
    public let hasBlackHeader: Bool
    public var anchor: IslandGeometry.Anchor { shell.anchor }
    public let rest: IslandMotion.Rest
    public let reduceMotion: Bool
    private let start: TimeInterval
    private let handleTransition: Bool
    private let backingFade: Fade?
    private let initial: Sample
    private let alertMotion: IslandAlertMotion?
    private let shell: IslandMotion
    private let fadeOut: Fade?
    private var fadeIn: Fade?

    public init(from sample: Sample, to frame: CGRect, opening: Bool, hasBlackHeader: Bool,
                anchor: IslandGeometry.Anchor = .topCenter, start: TimeInterval) {
        self.init(from: sample, to: frame, rest: opening ? .panel : .bar, hasBlackHeader: hasBlackHeader, anchor: anchor, start: start)
    }

    public init(from sample: Sample, to frame: CGRect, rest: IslandMotion.Rest, hasBlackHeader: Bool,
                anchor: IslandGeometry.Anchor = .topCenter, start: TimeInterval, reduceMotion: Bool = false) {
        initial = sample
        self.rest = rest
        self.start = start
        self.reduceMotion = reduceMotion
        let opening = rest == .panel
        self.hasBlackHeader = hasBlackHeader
        target = .resting(at: frame, rest: rest, hasBlackHeader: hasBlackHeader, reduceMotion: reduceMotion)
        alertMotion = rest == .alert || sample.alert != nil
            ? IslandAlertMotion(from: sample, target: target, rest: rest, camera: hasBlackHeader, reduceMotion: reduceMotion) : nil
        handleTransition = rest.isHidden || sample.geometry.hidden > 0
        backingFade = handleTransition && hasBlackHeader
            ? Fade(from: sample.blackOpacity, to: target.blackOpacity, start: start, duration: 0.13) : nil
        let fadeOut = alertMotion == nil && !handleTransition && hasBlackHeader && opening && sample.blackOpacity > 0
            ? Fade(from: sample.blackOpacity, to: 0, start: start, duration: 0.10) : nil
        self.fadeOut = fadeOut
        shell = IslandMotion(from: sample.geometry, to: frame, rest: rest, anchor: anchor, start: fadeOut?.end ?? start)
        // Reversing during the opening fade never moved the shell, so the
        // backing can fade straight back in from its current opacity.
        if hasBlackHeader && !opening && Self.isVisuallyClosed(sample.geometry, at: frame, anchor: anchor) {
            fadeIn = Fade(from: sample.blackOpacity, to: 1, start: start, duration: 0.13)
        }
    }

    public mutating func sample(at time: TimeInterval) -> Sample {
        if let alertMotion {
            return alertMotion.sample(elapsed: max(0, time - start), shell: shell, at: time)
        }
        if reduceMotion {
            let t = min(1, max(0, (time - start) / 0.15))
            guard t < 1, initial.header != target.header || initial.content != target.content else { return target }
            return Sample(geometry: target.geometry, blackOpacity: target.blackOpacity, finished: false,
                          content: initial.content + (target.content - initial.content) * t,
                          header: initial.header + (target.header - initial.header) * t)
        }
        if let fadeOut, time < fadeOut.end {
            return Sample(geometry: initial.geometry, blackOpacity: fadeOut.value(at: time), finished: false)
        }
        let geometry = shell.sample(at: time)
        if handleTransition {
            return Sample(geometry: geometry, blackOpacity: backingFade?.value(at: time) ?? 0,
                          finished: geometry.finished && time >= (backingFade?.end ?? start))
        }
        guard hasBlackHeader && rest != .panel else {
            return Sample(geometry: geometry, blackOpacity: 0, finished: geometry.finished)
        }
        if fadeIn == nil, Self.isVisuallyClosed(geometry, at: target.frame, anchor: anchor) {
            // The integral window is already fully folded. Do not wait for the
            // invisible subpoint spring tail before beginning the backing fade.
            fadeIn = Fade(from: initial.blackOpacity, to: 1, start: time, duration: 0.13)
        }
        return Sample(geometry: geometry, blackOpacity: fadeIn?.value(at: time) ?? 0,
                      finished: geometry.finished && fadeIn.map { time >= $0.end } == true)
    }

    private static func isVisuallyClosed(_ geometry: IslandMotion.Sample, at frame: CGRect, anchor: IslandGeometry.Anchor) -> Bool {
        geometry.content == 0 && IslandGeometry.windowFrame(geometry.frame, anchor: anchor) == frame
    }

    private struct Fade {
        let from: Double
        let to: Double
        let start: TimeInterval
        let duration: TimeInterval
        var end: TimeInterval { start + duration }

        init(from: Double, to: Double, start: TimeInterval, duration: TimeInterval) {
            self.from = from
            self.to = to
            self.start = start
            self.duration = duration * sqrt(abs(to - from))
        }

        func value(at time: TimeInterval) -> Double {
            guard duration > 0, time < end else { return to }
            let fraction = min(1, max(0, (time - start) / duration))
            let eased = fraction * fraction * (3 - 2 * fraction)
            return from + (to - from) * eased
        }
    }
}
