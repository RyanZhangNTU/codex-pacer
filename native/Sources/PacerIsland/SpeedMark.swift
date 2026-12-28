import PacerCore
import SwiftUI

/// Marks a model that runs in Fast mode with a bolt, and in Ultrafast mode
/// with two. A standard speed has no mark. It takes the color of its text.
struct SpeedMark: View {
    let mode: HistorySpeed
    /// The text size of the model beside it.
    var size: CGFloat = 11.5

    var body: some View {
        if let name = mode.name {
            let height = (size * 1.1).rounded()
            SpeedMarkShape(bolts: mode.bolts).fill(.foreground, style: FillStyle(eoFill: true))
                .frame(width: SpeedMarkShape.width(bolts: mode.bolts, height: height), height: height)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - size * 0.2 }
                .accessibilityElement().accessibilityLabel(name)
        }
    }
}

/// A rounded box with its bolts cut out, so the row shows through them.
struct SpeedMarkShape: Shape {
    let bolts: Int
    /// The bolt in a box of 8 by 10.
    private static let bolt: [CGPoint] = [.init(x: 5, y: 0), .init(x: 0, y: 5.8), .init(x: 3, y: 5.8), .init(x: 2.4, y: 10),
                                          .init(x: 8, y: 3.9), .init(x: 4.7, y: 3.9)]
    private static let share = 0.68, step = 0.52

    static func width(bolts: Int, height: CGFloat) -> CGFloat { height * (1 + step * CGFloat(max(0, bolts - 1))) }

    func path(in rect: CGRect) -> Path {
        var path = Path(roundedRect: rect, cornerRadius: rect.height * 0.28, style: .continuous)
        let scale = rect.height * Self.share / 10, step = rect.height * Self.step
        let left = rect.midX - (scale * 8 + step * CGFloat(bolts - 1)) / 2, top = rect.midY - scale * 5
        for i in 0..<bolts {
            path.addLines(Self.bolt.map { CGPoint(x: left + step * CGFloat(i) + $0.x * scale, y: top + $0.y * scale) })
            path.closeSubpath()
        }
        return path
    }
}
