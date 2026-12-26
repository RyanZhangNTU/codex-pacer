import SwiftUI
import XCTest
@testable import PacerCore
@testable import PacerIsland

@MainActor
final class SpeedMarkTests: XCTestCase {
    func testOnlyFastModesHaveAMark() throws {
        func size(_ mode: HistorySpeed) -> CGSize {
            NSHostingView(rootView: HStack(spacing: 0) { SpeedMark(mode: mode, size: 11.5) }).fittingSize
        }
        XCTAssertEqual(size(.standard), .zero)
        XCTAssertEqual(size(.unspecified), .zero)
        let fast = size(.fast), ultrafast = size(.ultrafast)
        XCTAssertEqual(fast.width, fast.height)
        XCTAssertGreaterThan(ultrafast.width, fast.width)
        XCTAssertEqual(ultrafast.height, fast.height)
        XCTAssertNotEqual(HistorySpeed.fast.name, HistorySpeed.ultrafast.name)
    }

    func testBoltsAreCutOutOfTheBox() {
        for bolts in [1, 2] {
            let rect = CGRect(x: 0, y: 0, width: SpeedMarkShape.width(bolts: bolts, height: 100), height: 100)
            let path = SpeedMarkShape(bolts: bolts).path(in: rect)
            XCTAssertEqual(path.boundingRect.width, rect.width, accuracy: 0.5)
            // Counts the holes met along the middle of the box.
            let row = stride(from: 1.0, to: rect.width, by: 1).map { path.contains(CGPoint(x: $0, y: 50), eoFill: true) }
            XCTAssertEqual(zip(row, row.dropFirst()).filter { $0 && !$1 }.count, bolts)
            XCTAssertEqual(row.first, true); XCTAssertEqual(row.last, true)
        }
    }
}
