import XCTest
@testable import PacerCore

final class IslandAlertPresentationTests: XCTestCase {
    func testOnlyACameraNotchChoosesTheWings() {
        XCTAssertEqual(IslandAlertPresentation.Layout(notchWidth: 186), .wings)
        XCTAssertEqual(IslandAlertPresentation.Layout(notchWidth: 0), .centered)
    }

    /// Dark values are the black notch alert's; every platform reads these.
    func testPaletteKeepsTheNotchColorsAndHasLightCounterparts() {
        XCTAssertEqual(IslandAlertPalette.tint(.completed, light: false), 0x5FD0B0)
        XCTAssertEqual(IslandAlertPalette.tint(.waiting, light: true), 0xB5690F)
        XCTAssertEqual(IslandAlertPalette.ink(.primary, light: false), 0xF5F5F7)
        XCTAssertEqual(IslandAlertPalette.ink(.wing, light: false), 0xE9E9EE)
        XCTAssertEqual(IslandAlertPalette.ink(.secondary, light: false), 0xA1A1A6)
        XCTAssertEqual(IslandAlertPalette.ink(.tertiary, light: false), 0x8E8E93)
        for ink in [IslandAlertPalette.Ink.primary, .wing, .secondary, .tertiary, .quaternary] {
            XCTAssertNotEqual(IslandAlertPalette.ink(ink, light: true), IslandAlertPalette.ink(ink, light: false))
        }
        XCTAssertEqual(IslandAlertPalette.rule(light: false).opacity, 0.12)
        XCTAssertEqual(IslandAlertPalette.rule(summary: true, light: true).rgb, 0x000000)
    }

    private let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let visible = CGRect(x: 0, y: 70, width: 1512, height: 879)
    private let size = CGSize(width: 580, height: 86)

    func testTheTopCentreIslandPopsUpBesideTheNotchOrAtTheCentre() {
        let notch = CGRect(x: 663, y: 950, width: 186, height: 32)
        let beside = IslandAlertPlacement.place(.topCenter(notch: notch), size: size, screen: screen, visible: visible)
        XCTAssertEqual(beside.frame, CGRect(x: notch.midX - 290, y: 896, width: 580, height: 86))
        XCTAssertTrue(beside.atNotch)
        XCTAssertEqual(beside.flat, .top)
        XCTAssertEqual(beside.layout(notchWidth: 186), .wings)
        let plain = IslandAlertPlacement.place(.topCenter(notch: nil), size: size, screen: screen, visible: visible)
        XCTAssertEqual(plain.frame.midX, screen.midX)
        XCTAssertEqual(plain.frame.maxY, screen.maxY)
        XCTAssertFalse(plain.atNotch)
        XCTAssertEqual(plain.layout(notchWidth: 186), .centered, "Only an alert beside the camera uses the wings")
    }

    func testAMovedIslandGrowsItsAlertFromItsOwnPlace() {
        let top = IslandAlertPlacement.place(.island(CGRect(x: 200, y: 911, width: 300, height: 38), edge: .top, anchor: .topCenter),
                                             size: size, screen: screen, visible: visible)
        XCTAssertEqual(top.frame.maxY, 949)
        XCTAssertEqual(top.frame.midX, 350)
        XCTAssertEqual(top.flat, .top)
        XCTAssertFalse(top.atNotch)

        let bottom = IslandAlertPlacement.place(.island(CGRect(x: 600, y: 70, width: 300, height: 38), edge: .bottom,
                                                        anchor: .init(horizontal: .center, vertical: .bottom)),
                                                size: size, screen: screen, visible: visible)
        XCTAssertEqual(bottom.frame.minY, 70, "It grows up from the bottom edge, above the Dock")
        XCTAssertEqual(bottom.anchor, .init(horizontal: .center, vertical: .bottom))
        XCTAssertEqual(bottom.flat, .bottom)

        let strip = CGRect(x: 1480, y: 120, width: 32, height: 160)
        let side = IslandAlertPlacement.place(.island(strip, edge: .right, anchor: .init(horizontal: .right, vertical: .bottom)),
                                              size: size, screen: screen, visible: visible)
        XCTAssertEqual(side.frame.maxX, strip.maxX, "It grows inward from the side")
        XCTAssertEqual(side.frame.minY, strip.minY, "A bottom corner keeps its bottom")
        XCTAssertEqual(side.flat, .right)

        let free = IslandAlertPlacement.place(.island(CGRect(x: 1400, y: 500, width: 100, height: 38), edge: .free, anchor: .topCenter),
                                              size: size, screen: screen, visible: visible)
        XCTAssertEqual(free.frame.maxX, visible.maxX, "A free bar near the side keeps its alert on screen")
        XCTAssertEqual(free.frame.midY, 519)
        XCTAssertEqual(free.flat, [])
    }

    func testAnInPlaceAlertGrowsAroundItsAnchor() {
        let bar = CGRect(x: 600, y: 70, width: 300, height: 38)
        let anchor = IslandGeometry.Anchor(horizontal: .center, vertical: .bottom)
        let target = IslandAlertPlacement.place(.island(bar, edge: .bottom, anchor: anchor), size: size, screen: screen, visible: visible)
        var motion = IslandTransition(from: .resting(at: bar, rest: .bar, hasBlackHeader: false), to: target.frame, rest: .alert,
                                      hasBlackHeader: false, anchor: target.anchor, start: 0)
        for step in 1...50 {
            let frame = motion.sample(at: Double(step) / 100).frame
            XCTAssertEqual(frame.minY, bar.minY, accuracy: 1e-6, "The bottom edge stays on the screen edge")
            XCTAssertEqual(frame.midX, bar.midX, accuracy: 1e-6)
        }
        XCTAssertEqual(motion.sample(at: 1.2).frame, target.frame)
    }
}
