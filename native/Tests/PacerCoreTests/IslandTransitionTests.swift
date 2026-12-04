import XCTest
@testable import PacerCore

final class IslandTransitionTests: XCTestCase {
    private let folded = CGRect(x: 652, y: 1085, width: 424, height: 32)
    private let open = CGRect(x: 644, y: 535, width: 440, height: 582)

    func testHiddenToBarAndDirectlyToPanelShareOneSpringAndReverseFromTheDisplayedFrame() {
        for camera in [false, true] {
            let hidden = camera ? CGRect(x: 765, y: 1086, width: 181, height: 31)
                : CGRect(x: 842, y: 1112.5, width: 44, height: 4.5)
            let initial = IslandTransition.Sample.resting(at: hidden, rest: .hidden, hasBlackHeader: camera)
            for rest in [IslandMotion.Rest.bar, .panel] {
                let destination = rest == .panel ? open : folded
                var grow = IslandTransition(from: initial, to: destination, rest: rest, hasBlackHeader: camera, start: 0)
                for time in [1.0 / 120, 0.03, 0.08, 0.2] {
                    let sample = grow.sample(at: time)
                    let progress = 1 - (1 + 20 * time) * exp(-20 * time)
                    XCTAssertEqual(sample.frame.width, hidden.width + (destination.width - hidden.width) * progress, accuracy: 1e-8)
                    XCTAssertEqual(sample.frame.height, hidden.height + (destination.height - hidden.height) * progress, accuracy: 1e-8)
                    XCTAssertEqual(sample.handleOpacity, max(0, 1 - progress / 0.3), accuracy: 1e-8)
                    XCTAssertEqual(sample.expansion, rest == .panel ? progress : 0, accuracy: 1e-8)
                }
                let middle = grow.sample(at: 0.22)
                var reverse = IslandTransition(from: middle, to: hidden, rest: .hidden, hasBlackHeader: camera, start: 0.22)
                XCTAssertEqual(reverse.sample(at: 0.22).frame, middle.frame)
                XCTAssertEqual(reverse.sample(at: 0.22).geometry.velocity.width, middle.geometry.velocity.width)
                let end = reverse.sample(at: 2)
                XCTAssertTrue(end.finished)
                XCTAssertEqual(end.frame, hidden)
                XCTAssertEqual(end.handleOpacity, 1)
            }
        }
    }

    func testHiddenHoverGrowsAndWithdrawsOver120Milliseconds() {
        let line = CGRect(x: 100, y: 95.5, width: 44, height: 4.5)
        let hovered = CGRect(x: 96, y: 94, width: 52, height: 6)
        var grow = IslandTransition(from: .resting(at: line, rest: .hidden, hasBlackHeader: false),
                                    to: hovered, rest: .hiddenHover, hasBlackHeader: false, start: 0)
        let middle = grow.sample(at: 0.06)
        XCTAssertEqual(middle.frame.width, 51, accuracy: 1e-8)
        XCTAssertEqual(middle.geometry.feedback, 0.875, accuracy: 1e-8)
        XCTAssertEqual(grow.sample(at: 0.12).frame, hovered)
        let lip = CGRect(x: folded.midX - 99, y: folded.maxY - 37, width: 198, height: 37)
        var revealBar = IslandTransition(from: .resting(at: lip, rest: .hiddenHover, hasBlackHeader: true),
                                         to: folded, rest: .bar, hasBlackHeader: true, start: 0)
        let revealing = revealBar.sample(at: 0.05)
        XCTAssertEqual(revealing.frame.width, lip.width + (folded.width - lip.width) * (1 - 2 / exp(1.0)), accuracy: 1e-8)
        var leave = IslandTransition(from: middle, to: line, rest: .hidden, hasBlackHeader: false, start: 0.06)
        XCTAssertEqual(leave.sample(at: 0.06).frame, middle.frame)
        XCTAssertLessThan(leave.sample(at: 0.12).frame.width, middle.frame.width)
        XCTAssertEqual(leave.sample(at: 0.181).frame, line)
    }

    func testReduceMotionChangesShapeImmediatelyAndFadesContentOver150Milliseconds() {
        let line = CGRect(x: 100, y: 95.5, width: 44, height: 4.5)
        let start = IslandTransition.Sample.resting(at: line, rest: .hidden, hasBlackHeader: false)
        var opening = IslandTransition(from: start, to: open, rest: .panel, hasBlackHeader: false, start: 0, reduceMotion: true)
        XCTAssertEqual(opening.sample(at: 0).frame, open)
        XCTAssertEqual(opening.sample(at: 0).content, 0)
        let half = opening.sample(at: 0.075)
        XCTAssertEqual(half.content, 0.5, accuracy: 1e-8)
        XCTAssertEqual(half.header, 0.5, accuracy: 1e-8)
        XCTAssertTrue(opening.sample(at: 0.15).finished)
        var closing = IslandTransition(from: half, to: line, rest: .hidden, hasBlackHeader: false, start: 0.075, reduceMotion: true)
        XCTAssertEqual(closing.sample(at: 0.075).frame, line)
        XCTAssertEqual(closing.sample(at: 0.075).header, half.header)
        XCTAssertEqual(closing.sample(at: 0.151).content, 0.24666667, accuracy: 1e-6)
        XCTAssertTrue(closing.sample(at: 0.226).finished)
    }

    func testNotchBackingClearsBeforeTheShellStartsOpening() {
        var transition = IslandTransition(from: .resting(at: folded, expanded: false, hasBlackHeader: true),
                                          to: open, opening: true, hasBlackHeader: true, start: 0)
        var opacity = 1.0
        for time in [0.0, 0.025, 0.05, 0.075, 0.099] {
            let sample = transition.sample(at: time)
            XCTAssertEqual(sample.frame, folded)
            XCTAssertEqual(sample.expansion, 0)
            XCTAssertEqual(sample.content, 0)
            XCTAssertGreaterThan(sample.blackOpacity, 0)
            XCTAssertLessThanOrEqual(sample.blackOpacity, opacity)
            XCTAssertFalse(sample.finished)
            opacity = sample.blackOpacity
        }
        let moving = transition.sample(at: 0.12)
        XCTAssertEqual(moving.blackOpacity, 0)
        XCTAssertGreaterThan(moving.frame.height, folded.height)
        let end = transition.sample(at: 2)
        XCTAssertTrue(end.finished)
        XCTAssertEqual(end.frame, open)
        XCTAssertEqual(end.blackOpacity, 0)
    }

    func testNotchBackingAppearsOnlyAfterTheVisibleWindowHasFolded() {
        for refreshRate in [30.0, 60.0, 120.0] {
            var transition = IslandTransition(from: .resting(at: open, expanded: true, hasBlackHeader: true),
                                              to: folded, opening: false, hasBlackHeader: true, start: 0)
            var reachedFoldedAt: Double?
            var firstBlackAt: Double?
            var opacity = 0.0
            var sawPartialFade = false
            var finished = false
            for tick in 0...Int(refreshRate * 2) {
                let time = Double(tick) / refreshRate
                let sample = transition.sample(at: time)
                let window = IslandGeometry.windowFrame(sample.frame)
                if window == folded, reachedFoldedAt == nil { reachedFoldedAt = time }
                if window != folded { XCTAssertEqual(sample.blackOpacity, 0) }
                if sample.blackOpacity > 0 {
                    XCTAssertEqual(window, folded)
                    XCTAssertEqual(sample.content, 0)
                    if firstBlackAt == nil { firstBlackAt = time }
                }
                if sample.blackOpacity > 0 && sample.blackOpacity < 1 {
                    sawPartialFade = true
                    XCTAssertFalse(sample.finished)
                }
                XCTAssertGreaterThanOrEqual(sample.blackOpacity, opacity)
                opacity = sample.blackOpacity
                if sample.finished {
                    XCTAssertEqual(sample.blackOpacity, 1)
                    XCTAssertEqual(window, folded)
                    finished = true
                    break
                }
            }
            XCTAssertTrue(finished)
            XCTAssertTrue(sawPartialFade)
            if let reachedFoldedAt, let firstBlackAt {
                XCTAssertLessThanOrEqual(firstBlackAt - reachedFoldedAt, 2 / refreshRate)
            } else { XCTFail("Missing the folded window or the backing fade") }
        }
    }

    func testClosingJustAfterTheOpeningFadeDoesNotStopBeforeBlackReturns() {
        var opening = IslandTransition(from: .resting(at: folded, expanded: false, hasBlackHeader: true),
                                       to: open, opening: true, hasBlackHeader: true, start: 0)
        let clear = opening.sample(at: 0.1)
        XCTAssertEqual(clear.frame, folded)
        XCTAssertEqual(clear.blackOpacity, 0)
        var closing = IslandTransition(from: clear, to: folded, opening: false, hasBlackHeader: true, start: 0.1)
        let fade = closing.sample(at: 0.15)
        XCTAssertTrue(fade.geometry.finished)
        XCTAssertGreaterThan(fade.blackOpacity, 0)
        XCTAssertLessThan(fade.blackOpacity, 1)
        XCTAssertFalse(fade.finished)
        XCTAssertTrue(closing.sample(at: 0.3).finished)
    }

    func testReversingTheBackingFadeKeepsTheCurrentOpacityAndSize() {
        var opening = IslandTransition(from: .resting(at: folded, expanded: false, hasBlackHeader: true),
                                       to: open, opening: true, hasBlackHeader: true, start: 0)
        let current = opening.sample(at: 0.04)
        var closing = IslandTransition(from: current, to: folded, opening: false, hasBlackHeader: true, start: 0.04)
        let reversed = closing.sample(at: 0.04)
        XCTAssertEqual(reversed.blackOpacity, current.blackOpacity)
        XCTAssertEqual(reversed.frame, current.frame)
        let darkening = closing.sample(at: 0.08)
        XCTAssertGreaterThan(darkening.blackOpacity, current.blackOpacity)
        XCTAssertEqual(darkening.frame, folded)
        var reopened = IslandTransition(from: darkening, to: open, opening: true, hasBlackHeader: true, start: 0.08)
        XCTAssertEqual(reopened.sample(at: 0.08).blackOpacity, darkening.blackOpacity)
        let fading = reopened.sample(at: 0.12)
        XCTAssertLessThan(fading.blackOpacity, darkening.blackOpacity)
        XCTAssertEqual(fading.frame, folded)
        XCTAssertEqual(reopened.sample(at: 2).frame, open)
    }

    func testReversingMovingGeometryPreservesVelocityWithoutASecondFade() {
        var closing = IslandTransition(from: .resting(at: open, expanded: true, hasBlackHeader: true),
                                       to: folded, opening: false, hasBlackHeader: true, start: 0)
        let current = closing.sample(at: 0.1)
        XCTAssertEqual(current.blackOpacity, 0)
        var opening = IslandTransition(from: current, to: open, opening: true, hasBlackHeader: true, start: 0.1)
        let first = opening.sample(at: 0.1)
        XCTAssertEqual(first.frame, current.frame)
        XCTAssertEqual(first.geometry.velocity.height, current.geometry.velocity.height)
        let next = opening.sample(at: 0.100001)
        XCTAssertEqual((next.frame.height - current.frame.height) / 0.000001,
                       current.geometry.velocity.height, accuracy: 0.2)
        XCTAssertEqual(next.blackOpacity, 0)
        XCTAssertNotEqual(next.frame, first.frame)
    }

    func testFloatingAndClassicModesKeepTheirImmediateSpring() {
        for opening in [true, false] {
            let initial = IslandTransition.Sample.resting(at: opening ? folded : open,
                                                         expanded: !opening, hasBlackHeader: false)
            var transition = IslandTransition(from: initial, to: opening ? open : folded,
                                              opening: opening, hasBlackHeader: false, start: 0)
            let spring = IslandMotion(from: initial.geometry, to: opening ? open : folded, opening: opening, start: 0)
            for time in [0.0, 1.0 / 120, 0.1, 0.3, 1] {
                let sample = transition.sample(at: time)
                XCTAssertEqual(sample.frame, spring.sample(at: time).frame)
                XCTAssertEqual(sample.finished, spring.sample(at: time).finished)
                XCTAssertEqual(sample.blackOpacity, 0)
            }
        }
    }

    func testAnExpandedContentResizeDoesNotReplayTheBlackBacking() {
        let taller = CGRect(x: open.minX, y: open.minY - 64, width: open.width, height: open.height + 64)
        var transition = IslandTransition(from: .resting(at: open, expanded: true, hasBlackHeader: true),
                                          to: taller, opening: true, hasBlackHeader: true, start: 0)
        for tick in 0...120 {
            let sample = transition.sample(at: Double(tick) / 120)
            XCTAssertEqual(sample.blackOpacity, 0)
            XCTAssertEqual(sample.content, 1)
        }
        XCTAssertTrue(transition.sample(at: 2).finished)
    }
}
