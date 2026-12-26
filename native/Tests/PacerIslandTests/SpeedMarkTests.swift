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

    func testBoltsAreCutOutOfTheBox() throws {
        for (mode, bolts) in [(HistorySpeed.fast, 1), (.ultrafast, 2)] {
            // Drawn as rows draw it: 110 points high, one pixel a point.
            let renderer = ImageRenderer(content: SpeedMark(mode: mode, size: 100).foregroundStyle(.black))
            renderer.scale = 1
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(CGFloat(image.width), SpeedMarkShape.width(bolts: bolts, height: 110), accuracy: 1)
            var alpha = [UInt8](repeating: 0, count: image.width * image.height)
            let context = try XCTUnwrap(CGContext(data: &alpha, width: image.width, height: image.height, bitsPerComponent: 8,
                                                  bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                                                  bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            // Counts the holes met along the middle of the box.
            let middle = image.height / 2 * image.width
            let row = alpha[(middle + 2)..<(middle + image.width - 2)].map { $0 > 127 }
            XCTAssertEqual(row.first, true); XCTAssertEqual(row.last, true)
            XCTAssertEqual(zip(row, row.dropFirst()).filter { $0 && !$1 }.count, bolts)
        }
    }
}
