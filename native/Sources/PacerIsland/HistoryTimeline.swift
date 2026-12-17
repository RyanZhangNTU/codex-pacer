import SwiftUI
import PacerCore

/// A single plot area keeps all seven rows on the same time scale, including
/// gaps between messages. Draw the narrow marks together instead of creating
/// thousands of individual SwiftUI controls.
struct HistoryTimeline: View {
    let page: HistoryTaskPage
    let zoom: HistoryMessage?
    let selection: String?
    let commands: [String: String]
    let pick: (Int) -> Void
    private var start: Int { zoom?.at ?? page.task.start }
    private var end: Int { zoom?.end ?? page.task.last }
    private var tint: Color { page.task.provider.tint }
    private typealias F = HistoryFormat
    private let waitStroke = StrokeStyle(lineWidth: 1, dash: [3, 2])
    private func fraction(_ time: Int) -> Double { Double(time - start) / Double(max(1, end - start)) }
    private var visible: [Int] {
        page.requests.indices.filter { i in
            let r = page.requests[i]
            return (r.sent ?? r.at) < end && (r.end ?? r.at) >= start
        }
    }
    private func rate(_ r: HistoryRequestDetail) -> Double? {
        page.task.rate.basis == .generation ? r.generationRate : r.throughput
    }
    var body: some View {
        let indices = visible
        let speed = indices.compactMap { rate(page.requests[$0]) }.max() ?? 0
        let output = indices.map { page.requests[$0].tokens.output }.max() ?? 0
        let capacity = indices.compactMap { page.requests[$0].capacity }.max() ??
            indices.map { page.requests[$0].tokens.read + page.requests[$0].tokens.newInput }.max() ?? 0
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { proxy in
                let w = max(1, proxy.size.width - 90)
                Canvas { context, size in
                    draw(&context, width: w, indices: indices, maxSpeed: speed, capacity: capacity, output: output)
                }
                .contentShape(Rectangle())
                .onTapGesture { p in
                    let at = start + Int((p.x - 78) / w * Double(end - start))
                    if let lane = page.lanes.first(where: { $0.kind == .model && $0.start <= at && $0.end >= at }),
                       let number = lane.requestNumber { pick(number - 1) }
                    else if let index = indices.min(by: { distance(page.requests[$0], at) < distance(page.requests[$1], at) }) {
                        pick(page.offset + index)
                    }
                }
            }.frame(height: 387)
            FlowRow(spacing: 10) {
                if page.split.model == nil || page.split.firstOutput > 0 {
                    HistoryLegendItem(color: tint, title: historyLabel("waitLegend"))
                }
                HistoryLegendItem(color: .secondary, title: historyLabel("waitShort"), outline: waitStroke)
                HistoryLegendItem(color: .teal, title: historyLabel("read"))
                HistoryLegendItem(color: .orange, title: historyLabel("write"))
                HistoryLegendItem(color: .blue, title: historyLabel("output"))
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(historyLabel("timeline"))
    }
    private func distance(_ r: HistoryRequestDetail, _ time: Int) -> Int {
        max(0, (r.sent ?? r.at) - time, time - (r.end ?? r.at))
    }
    private func draw(_ ctx: inout GraphicsContext, width: CGFloat, indices: [Int], maxSpeed: Double, capacity: Int, output: Int) {
        let left = 78.0
        func x(_ at: Int) -> CGFloat { left + min(1, max(0, fraction(at))) * width }
        func label(_ value: String, _ a: CGFloat, _ b: CGFloat, _ anchor: UnitPoint = .leading, _ color: Color = .secondary) {
            ctx.draw(Text(value).font(.system(size: 10.5)).foregroundColor(color), at: CGPoint(x: a, y: b), anchor: anchor)
        }
        func block(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ c: Color, round: CGFloat = 0) {
            if w > 0 && h > 0 {
                ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: round), with: .color(c))
            }
        }
        let keys = ["user","model","toolCount","background","speed","context","output"]
        let centers: [CGFloat] = [12,42,72,102,191,275,355]
        for (i, key) in keys.enumerated() {
            label(historyLabel(key), 0, centers[i])
            if i < 4 { block(left, centers[i] - 12, width, 24, MainPalette.fill, round: 4) }
        }
        label(F.number(maxSpeed) + " t/s", 0, 207)
        label(F.tokens(Double(capacity)), 0, 291)
        label(F.tokens(Double(output)), 0, 371)
        for i in 0...6 {
            let t = start + (end - start) * i / 6
            block(x(t), 0, 1, 378, MainPalette.separator)
            label(F.time(t), x(t), 132, i == 0 ? .leading : i == 6 ? .trailing : .center)
        }
        for y: CGFloat in [222,317,378] { block(left, y, width, 1, MainPalette.separator) }
        for lane in page.lanes where lane.start <= end && lane.end >= start {
            let a = x(lane.start), b = x(lane.end), span = max(1, b - a)
            switch lane.kind {
            case .user: block(a, 3, 3, 18, tint, round: 1.5)
            case .model:
                block(a, 32, span, 20, tint, round: 1.5)
                if let first = lane.firstOutput { block(a, 32, x(first) - a, 20, Color.black.opacity(0.38)) }
            case .tool, .background:
                let y = lane.kind == .tool ? 62.0 : 92.0
                block(a, y, span, 20, Color.secondary.opacity(lane.kind == .tool ? 0.52 : 0.26), round: 2)
                if span > 36, let name = commands[lane.id] ?? lane.tool {
                    label(String(name.prefix(Int((span - 8) / 8))), a + 4, y + 10, .leading, .primary)
                }
            case .backgroundWait: break
            }
        }
        for lane in page.lanes where lane.kind == .backgroundWait && lane.start < end && lane.end > start {
            let box = CGRect(x: x(lane.start), y: 30, width: x(lane.end) - x(lane.start), height: 24)
            ctx.stroke(Path(roundedRect: box, cornerRadius: 2), with: .color(.secondary), style: waitStroke)
        }
        var path = Path(), previous: String?
        for i in indices {
            let r = page.requests[i]
            guard let begin = r.sent, let finish = r.end else { previous = nil; continue }
            let a = x(begin), b = x(finish), w = max(1, b - a)
            if let rate = rate(r) {
                let p = CGPoint(x: (a+b)/2, y: 222 - 62 * rate / max(1,maxSpeed))
                if previous == r.segment { path.addLine(to: p) } else { path.move(to: p) }
                previous = r.segment
                block(p.x - 1.5, p.y - 1.5, 3, 3, tint, round: 1.5)
            } else { previous = nil }
            var y = 317.0
            for (n, c) in [(r.tokens.read, Color.teal), (r.tokens.write, .orange), (r.tokens.input, .indigo)] {
                let h = min(y - 236, 81 * Double(n) / Double(max(1,capacity)))
                y -= h
                block(a, y, w, h, c)
            }
            let h = 46 * Double(r.tokens.output) / Double(max(1,output))
            block(a, 378 - h, w, h, .blue)
            if r.compaction {
                label(historyLabel("compaction"), min(left + width - 58, max(left + 58, a)), 232, .center, .orange)
            }
            if selection == r.id { block((a+b)/2, 30, 1.5, 348, Color.primary.opacity(0.7)) }
        }
        ctx.stroke(path, with: .color(tint), lineWidth: 1.4)
    }
}
