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
}
