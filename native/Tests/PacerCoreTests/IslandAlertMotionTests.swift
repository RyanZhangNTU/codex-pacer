import XCTest
@testable import PacerCore

final class IslandAlertMotionTests: XCTestCase {
    private func frame(_ width: Double, _ height: Double) -> CGRect {
        CGRect(x: 500 - width / 2, y: 800 - height, width: width, height: height)
    }

    func testEachOriginAnticipatesStretchesOvershootsThenLands() throws {
        for (rest, camera, origin, lip, wings, drop, landing) in [
            (IslandMotion.Rest.hidden, false, frame(44, 4.5), frame(52, 6), frame(330, 10), 0.28, 0.63),
            (.bar, false, frame(300, 38), frame(291, 35.72), frame(384, 35.72), 0.38, 0.67),
            (.hidden, true, frame(180, 32), frame(198, 37), frame(392, 34), 0.32, 0.66)
        ] {
            let destination = camera ? frame(400, 104) : frame(372, 72)
            var motion = IslandTransition(from: .resting(at: origin, rest: rest, hasBlackHeader: camera),
                to: destination, rest: .alert, hasBlackHeader: camera, start: 0)
            XCTAssertEqual(motion.sample(at: 0).frame, origin)
            let anticipated = motion.sample(at: rest == .bar ? 0.18 : 0.10)
            XCTAssertEqual(anticipated.frame.width, lip.width, accuracy: 1e-8)
            XCTAssertEqual(anticipated.frame.height, lip.height, accuracy: 1e-8)
            if rest == .bar { XCTAssertEqual(anticipated.header, 0) }
            else { XCTAssertEqual(anticipated.geometry.feedback, 1) }
            let stretched = motion.sample(at: drop)
            XCTAssertEqual(stretched.frame.width, wings.width, accuracy: 1e-8)
            XCTAssertEqual(stretched.frame.height, wings.height, accuracy: 1e-8)
            XCTAssertEqual(stretched.handleOpacity, 0, accuracy: 1e-8)
            let peak = motion.sample(at: drop + 0.25)
            XCTAssertEqual(peak.frame.maxY, destination.maxY, accuracy: 1e-8)
            XCTAssertEqual((peak.frame.height - destination.height) / (destination.height - wings.height), 0.055, accuracy: 0.005)
            let landed = motion.sample(at: landing)
            XCTAssertEqual(landed.frame, destination)
            XCTAssertTrue(try XCTUnwrap(landed.alert).didLand)
            XCTAssertEqual(landed.blackOpacity, camera ? 1 : 0)
            XCTAssertFalse(landed.finished, "Content and light still have work")
            XCTAssertTrue(motion.sample(at: 1.12).finished)
        }
    }

    func testContentStaggersRingDrawsAndSweepPassesOnlyOnce() throws {
        var motion = IslandTransition(from: .resting(at: frame(300, 38), rest: .bar, hasBlackHeader: false),
            to: frame(372, 72), rest: .alert, hasBlackHeader: false, start: 0)
        let start = try XCTUnwrap(motion.sample(at: 0.38).alert)
        XCTAssertEqual(start.reveal(0), 0)
        let face = try XCTUnwrap(motion.sample(at: 0.49).alert)
        XCTAssertGreaterThan(face.reveal(0), face.reveal(1))
        XCTAssertGreaterThan(face.reveal(1), face.reveal(2))
        XCTAssertGreaterThan(face.reveal(2), face.reveal(3))
        XCTAssertEqual(face.reveal(3), 0)
        XCTAssertGreaterThan(face.ring, 0)
        XCTAssertEqual(face.mark, 0)
        XCTAssertNil(face.sweep)
        let lit = try XCTUnwrap(motion.sample(at: 0.91).alert)
        XCTAssertEqual(lit.ring, 1)
        XCTAssertGreaterThan(lit.mark, 0)
        XCTAssertLessThan(lit.mark, 1)
        XCTAssertEqual(try XCTUnwrap(lit.sweep), 0.5, accuracy: 1e-6)
        XCTAssertGreaterThan(lit.glow, 0.4)
        let settled = try XCTUnwrap(motion.sample(at: 9).alert)
        XCTAssertNil(settled.sweep)
        XCTAssertEqual(settled.glow, 0.4, accuracy: 1e-6)
        XCTAssertEqual(settled.mark, 1)
    }

    func testRetractFoldsHeightBeforeWidthThenRestoresBarContent() {
        let alert = frame(372, 72), bar = frame(300, 38)
        var motion = IslandTransition(from: .resting(at: alert, rest: .alert, hasBlackHeader: false),
            to: bar, rest: .bar, hasBlackHeader: false, start: 0)
        XCTAssertEqual(motion.sample(at: 0.1).frame, alert)
        let fold = motion.sample(at: 0.19)
        XCTAssertLessThan(fold.frame.height, alert.height)
        XCTAssertEqual(fold.frame.width, alert.width)
        XCTAssertEqual(fold.alert?.reveal(0), 0)
        let overBar = motion.sample(at: 0.42)
        XCTAssertEqual(overBar.frame, bar)
        XCTAssertEqual(overBar.header, 0)
        XCTAssertGreaterThan(motion.sample(at: 0.49).header, 0)
        XCTAssertNil(motion.sample(at: 0.55).alert)
    }

    func testDwellRetargetsFromDisplayedFrameAndVelocityEvenAtCamera() {
        var grow = IslandTransition(from: .resting(at: frame(180, 32), rest: .hidden, hasBlackHeader: true),
            to: frame(400, 104), rest: .alert, hasBlackHeader: true, start: 0)
        let moving = grow.sample(at: 0.40)
        let panel = frame(460, 500)
        var expand = IslandTransition(from: moving, to: panel, rest: .panel, hasBlackHeader: true, start: 0.4)
        let handoff = expand.sample(at: 0.4)
        XCTAssertEqual(handoff.frame, moving.frame)
        XCTAssertEqual(handoff.geometry.velocity.height, moving.geometry.velocity.height)
        XCTAssertGreaterThan(expand.sample(at: 0.41).frame.height, handoff.frame.height)
        XCTAssertEqual(expand.sample(at: 2).frame, panel)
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
        XCTAssertEqual(face.ring, 1)
        XCTAssertEqual(face.mark, 1)
        XCTAssertNil(face.sweep)
        XCTAssertEqual(face.pulse, 0)
        XCTAssertEqual(sample.header, 0.5)
        let settled = grow.sample(at: 0.15)
        XCTAssertTrue(settled.finished)
        var close = IslandTransition(from: settled, to: bar, rest: .bar, hasBlackHeader: false, start: 0, reduceMotion: true)
        XCTAssertEqual(close.sample(at: 0.075).alert?.reveal(2), 0.5)
        XCTAssertEqual(close.sample(at: 0.15).frame, bar)
    }
}
