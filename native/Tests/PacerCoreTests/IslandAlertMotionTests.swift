import XCTest
@testable import PacerCore

final class IslandAlertMotionTests: XCTestCase {
    private func frame(_ width: Double, _ height: Double) -> CGRect {
        CGRect(x: 500 - width / 2, y: 800 - height, width: width, height: height)
    }

    func testAlertSizesAndCameraCornersFollowTheSummary() {
        XCTAssertEqual(IslandAlertMotion.size(camera: false), CGSize(width: 372, height: 72))
        XCTAssertEqual(IslandAlertMotion.size(camera: false, summary: true), CGSize(width: 372, height: 72))
        XCTAssertEqual(IslandAlertMotion.size(camera: true), CGSize(width: 580, height: 86))
        XCTAssertEqual(IslandAlertMotion.size(camera: true, summary: true), CGSize(width: 580, height: 112))
        XCTAssertEqual(IslandAlertMotion.cameraRadius(height: 86), 26)
        XCTAssertEqual(IslandAlertMotion.cameraRadius(height: 112), 28)
    }

    func testEachOriginGrowsOnOneSpringWithASmallBounceThenLands() throws {
        for (rest, camera, origin) in [
            (IslandMotion.Rest.hidden, false, frame(44, 4.5)),
            (.bar, false, frame(300, 38)),
            (.hidden, true, frame(180, 32)),
            (.bar, true, frame(376, 32))
        ] {
            let size = IslandAlertMotion.size(camera: camera, summary: camera && rest == .bar)
            let destination = frame(size.width, size.height)
            var motion = IslandTransition(from: .resting(at: origin, rest: rest, hasBlackHeader: camera),
                to: destination, rest: .alert, hasBlackHeader: camera, start: 0)
            XCTAssertEqual(motion.sample(at: 0).frame, origin)
            var tallest = 0.0, widest = 0.0
            for step in 1...54 {
                let sample = motion.sample(at: Double(step) / 100)
                XCTAssertEqual(sample.frame.maxY, destination.maxY, accuracy: 1e-6, "The top edge stays put")
                XCTAssertFalse(try XCTUnwrap(sample.alert).didLand)
                if step == 5 {
                    // Both dimensions move from the first frames; nothing waits.
                    XCTAssertGreaterThan(sample.frame.width, origin.width + 1)
                    XCTAssertGreaterThan(sample.frame.height, origin.height + 1)
                }
                if step == 10, rest == .bar { XCTAssertEqual(sample.header, 0, "The bar's content has left") }
                if step == 14 { XCTAssertEqual(sample.geometry.hidden, 0) }
                tallest = max(tallest, sample.frame.height)
                widest = max(widest, sample.frame.width)
            }
            let bounce = (tallest - destination.height) / (destination.height - origin.height)
            XCTAssertGreaterThan(bounce, 0.03)
            XCTAssertLessThan(bounce, 0.08)
            XCTAssertLessThan((widest - destination.width) / (destination.width - origin.width), 0.03)
            let landed = motion.sample(at: 0.55)
            XCTAssertEqual(landed.frame, destination)
            XCTAssertTrue(try XCTUnwrap(landed.alert).didLand)
            XCTAssertEqual(landed.blackOpacity, camera ? 1 : 0)
            XCTAssertFalse(landed.finished, "The mark and its light still have work")
            XCTAssertTrue(motion.sample(at: 1.0).finished)
        }
    }

    func testContentFocusesWhileTheShellMovesAndTheMarkDrawsOnce() throws {
        var motion = IslandTransition(from: .resting(at: frame(300, 38), rest: .bar, hasBlackHeader: false),
            to: frame(372, 72), rest: .alert, hasBlackHeader: false, start: 0)
        let first = try XCTUnwrap(motion.sample(at: 0.10).alert)
        XCTAssertEqual(first.reveal(0), 0)
        XCTAssertEqual(first.badge, 0)
        let staggered = try XCTUnwrap(motion.sample(at: 0.20).alert)
        XCTAssertGreaterThan(staggered.reveal(0), staggered.reveal(1))
        XCTAssertGreaterThan(staggered.reveal(1), staggered.reveal(2))
        XCTAssertEqual(staggered.reveal(3), 0)
        XCTAssertGreaterThan(staggered.blur(1), 0)
        XCTAssertEqual(staggered.mark, 0)
        let readable = motion.sample(at: 0.40)
        XCTAssertFalse(readable.geometry.finished, "The text is sharp before the shell lands")
        let face = try XCTUnwrap(readable.alert)
        XCTAssertEqual(face.reveal(1), 1)
        XCTAssertEqual(face.blur(1), 0)
        XCTAssertGreaterThan(face.mark, 0.5)
        XCTAssertEqual(face.halo.opacity, 0)
        XCTAssertGreaterThan(try XCTUnwrap(motion.sample(at: 0.25).alert).badge, 1.05, "The disc pops past full size")
        let ringing = try XCTUnwrap(motion.sample(at: 0.60).alert)
        XCTAssertEqual(ringing.mark, 1)
        XCTAssertGreaterThan(ringing.halo.opacity, 0)
        XCTAssertGreaterThan(ringing.halo.scale, 1)
        XCTAssertGreaterThan(try XCTUnwrap(motion.sample(at: 0.45).alert).glow, 0.1)
        let settled = try XCTUnwrap(motion.sample(at: 9).alert)
        XCTAssertEqual(settled.halo.opacity, 0)
        XCTAssertEqual(settled.badge, 1)
        XCTAssertEqual(settled.mark, 1)
        XCTAssertEqual(settled.glow, 0, "Only the neutral shadow stays")
    }

    func testRetractFoldsBothDimensionsAndRestoresTheBarWithoutAGap() {
        let alert = frame(372, 72), bar = frame(300, 38)
        var motion = IslandTransition(from: .resting(at: alert, rest: .alert, hasBlackHeader: false),
            to: bar, rest: .bar, hasBlackHeader: false, start: 0)
        let started = motion.sample(at: 0.06)
        XCTAssertLessThan(started.frame.width, alert.width)
        XCTAssertLessThan(started.frame.height, alert.height)
        XCTAssertEqual(motion.sample(at: 0.12).alert?.reveal(0), 0)
        let overlap = motion.sample(at: 0.17)
        XCTAssertGreaterThan(overlap.header, 0, "The bar's content arrives before the shell does")
        XCTAssertGreaterThan(overlap.frame.height, bar.height + 1)
        XCTAssertEqual(motion.sample(at: 0.30).header, 1)
        XCTAssertNil(motion.sample(at: 0.6).alert)
        XCTAssertEqual(motion.sample(at: 0.6).frame, bar)

        let line = frame(44, 4.5)
        var hide = IslandTransition(from: .resting(at: alert, rest: .alert, hasBlackHeader: false),
            to: line, rest: .hidden, hasBlackHeader: false, start: 0)
        XCTAssertEqual(hide.sample(at: 0.08).handleOpacity, 0, "The line's gray waits for the shell to arrive")
        XCTAssertEqual(hide.sample(at: 0.6).frame, line)
        XCTAssertEqual(hide.sample(at: 0.6).geometry.hidden, 1)
    }

    func testDwellRetargetsFromDisplayedFrameAndVelocityEvenAtCamera() {
        var grow = IslandTransition(from: .resting(at: frame(180, 32), rest: .hidden, hasBlackHeader: true),
            to: frame(580, 86), rest: .alert, hasBlackHeader: true, start: 0)
        let moving = grow.sample(at: 0.40)
        let panel = frame(460, 500)
        var expand = IslandTransition(from: moving, to: panel, rest: .panel, hasBlackHeader: true, start: 0.4)
        let handoff = expand.sample(at: 0.4)
        XCTAssertEqual(handoff.frame, moving.frame)
        XCTAssertEqual(handoff.geometry.velocity.height, moving.geometry.velocity.height)
        XCTAssertGreaterThan(expand.sample(at: 0.41).frame.height, handoff.frame.height)
        XCTAssertEqual(expand.sample(at: 2).frame, panel)
    }

    func testCameraSummaryRetargetsWithoutReplayingTheStatusMarkOrMovingTheTopEdge() throws {
        let base = frame(580, 86), extended = frame(580, 112)
        var enter = IslandTransition(from: .resting(at: frame(186, 32), rest: .hidden, hasBlackHeader: true),
            to: base, rest: .alert, hasBlackHeader: true, start: 0)
        let early = try XCTUnwrap(enter.sample(at: 0.14).alert)
        XCTAssertGreaterThan(early.offset(0, distance: 16), 0)
        XCTAssertLessThan(early.offset(1, distance: -16), 0)
        XCTAssertEqual(early.offset(2, distance: -6), -6)
        let moving = enter.sample(at: 0.35)
        var grow = IslandTransition(from: moving, to: extended, rest: .alert, hasBlackHeader: true, start: 0.35)
        let handoff = grow.sample(at: 0.35)
        XCTAssertEqual(handoff.frame, moving.frame)
        XCTAssertEqual(handoff.alert?.mark, moving.alert?.mark)
        XCTAssertEqual(handoff.alert?.reveal(0), moving.alert?.reveal(0))
        let growing = grow.sample(at: 0.5)
        XCTAssertEqual(growing.frame.maxY, base.maxY)
        XCTAssertEqual(growing.alert?.mark, 1)
        var shrink = IslandTransition(from: growing, to: base, rest: .alert, hasBlackHeader: true, start: 0.5)
        XCTAssertEqual(shrink.sample(at: 0.5).frame, growing.frame)
        XCTAssertEqual(shrink.sample(at: 0.6).alert?.mark, 1)
        XCTAssertEqual(shrink.sample(at: 1.1).frame, base)
    }

    func testReduceMotionUsesOnly150MillisecondFades() throws {
        let bar = frame(300, 38), alert = frame(372, 72)
        var grow = IslandTransition(from: .resting(at: bar, rest: .bar, hasBlackHeader: false), to: alert, rest: .alert,
                                    hasBlackHeader: false, start: 0, reduceMotion: true)
        let sample = grow.sample(at: 0.075)
        XCTAssertEqual(sample.frame, alert)
        let face = try XCTUnwrap(sample.alert)
        XCTAssertTrue(face.reduced)
        XCTAssertEqual(face.surfaceOpacity, 0.5)
        XCTAssertEqual(face.reveal(3), 0.5)
        XCTAssertEqual(face.badge, 1)
        XCTAssertEqual(face.mark, 1)
        XCTAssertEqual(face.halo.opacity, 0)
        XCTAssertEqual(face.wave, 0)
        XCTAssertEqual(face.blur(1), 0)
        XCTAssertEqual(face.offset(1, distance: 16), 0)
        XCTAssertEqual(sample.header, 0.5)
        let settled = grow.sample(at: 0.15)
        XCTAssertTrue(settled.finished)
        var close = IslandTransition(from: settled, to: bar, rest: .bar, hasBlackHeader: false, start: 0, reduceMotion: true)
        XCTAssertEqual(close.sample(at: 0.075).alert?.reveal(2), 0.5)
        XCTAssertEqual(close.sample(at: 0.15).frame, bar)

        let camera = frame(580, 86), summary = frame(580, 112)
        var removeSummary = IslandTransition(from: .resting(at: summary, rest: .alert, hasBlackHeader: true, reduceMotion: true),
            to: camera, rest: .alert, hasBlackHeader: true, start: 0, reduceMotion: true)
        XCTAssertEqual(removeSummary.sample(at: 0.075).frame, summary)
        XCTAssertEqual(removeSummary.sample(at: 0.075).alert?.reveal(0), 1)
        XCTAssertEqual(removeSummary.sample(at: 0.15).frame, camera)
    }
}
