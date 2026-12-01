import XCTest
@testable import PacerCore

final class IslandHiddenGeometryTests: XCTestCase {
    func testTheTopCentreAndEdgeDocksHideButAFreeBarDoesNot() {
        XCTAssertTrue(IslandHiddenGeometry.canHide(attached: true, edge: nil))
        for edge in [IslandPlacement.Edge.top, .bottom, .left, .right] {
            XCTAssertTrue(IslandHiddenGeometry.canHide(attached: false, edge: edge))
        }
        XCTAssertFalse(IslandHiddenGeometry.canHide(attached: false, edge: .free))
        XCTAssertFalse(IslandHiddenGeometry.canHide(attached: false, edge: nil))
        XCTAssertNil(IslandHiddenGeometry.frame(bar: CGRect(x: 0, y: 0, width: 300, height: 38), edge: .free, camera: nil, feedback: false))
    }

    /// The line stays on the side the bar or strip rests against.
    func testTheLineHugsTheEdgeItsIslandRestsAgainst() throws {
        let bar = CGRect(x: 200, y: 911, width: 300, height: 38)
        let top = try XCTUnwrap(IslandHiddenGeometry.frame(bar: bar, edge: .top, camera: nil, feedback: false))
        XCTAssertEqual(top, CGRect(x: 328, y: 944.5, width: 44, height: 4.5))
        let low = CGRect(x: 600, y: 70, width: 300, height: 38)
        let bottom = try XCTUnwrap(IslandHiddenGeometry.frame(bar: low, edge: .bottom, camera: nil, feedback: true))
        XCTAssertEqual(bottom, CGRect(x: 724, y: 70, width: 52, height: 6))
        let strip = CGRect(x: 1480, y: 120, width: 32, height: 160)
        let right = try XCTUnwrap(IslandHiddenGeometry.frame(bar: strip, edge: .right, camera: nil, feedback: false))
        XCTAssertEqual(right, CGRect(x: 1507.5, y: 178, width: 4.5, height: 44))
        let left = try XCTUnwrap(IslandHiddenGeometry.frame(bar: strip.offsetBy(dx: -1480, dy: 0), edge: .left, camera: nil, feedback: true))
        XCTAssertEqual(left, CGRect(x: 0, y: 174, width: 6, height: 52))
    }

    func testAnEdgeDockIgnoresTheCamera() throws {
        let bar = CGRect(x: 200, y: 911, width: 300, height: 38), camera = CGRect(x: 663, y: 950, width: 186, height: 32)
        XCTAssertEqual(IslandHiddenGeometry.frame(bar: bar, edge: nil, camera: camera, feedback: false), camera)
        XCTAssertEqual(try XCTUnwrap(IslandHiddenGeometry.frame(bar: bar, edge: .top, camera: camera, feedback: false)).size,
                       IslandHiddenGeometry.line)
    }
}
