import SwiftUI
import PacerCore

/// A single plot area keeps all seven rows on the same time scale, including
/// gaps between messages. Draw the narrow marks together instead of creating
/// thousands of individual SwiftUI controls.
struct HistoryTimeline: View {
    let page: HistoryTaskPage
    let zoom: HistoryMessage?
    let selection: Int?
    let commands: [String: String]
    let pick: (Int) -> Void
    private var start: Int { zoom?.at ?? page.task.start }
    private var end: Int { zoom?.end ?? page.task.last }
    private var tint: Color { page.task.provider.tint }
    private typealias F = HistoryFormat
    private let waitStroke = StrokeStyle(lineWidth: 1, dash: [3, 2])
    private func fraction(_ time: Int) -> Double { Double(time - start) / Double(max(1, end - start)) }
    // Row names sit left of the plot and tick values right of it.
    static let plotLeft: CGFloat = 78
    static let axisWidth: CGFloat = 52

    struct SpeedScale {
        let top: Double

        init(_ visible: [HistoryTimelineSample]) {
            let rates = visible.compactMap(\.rate).sorted()
            guard !rates.isEmpty else { top = 0; return }
            // Nearest-rank p95. A singleton run draws a dot but no trend line.
            let p95 = rates[rates.count - 1 - rates.count / 20]
            var peak = p95
            for (a, b) in zip(visible, visible.dropFirst()) where b.follows(a) {
                if let left = a.trend, let right = b.trend { peak = max(peak, left, right) }
            }
            // Leave 25% headroom so ordinary fast requests fit; only rarer
            // values well above the robust peak are clamped as hollow dots.
            top = HistoryChart.top(min(rates[rates.count - 1], peak * 1.25).nextUp)
        }

        func y(_ rate: Double) -> CGFloat {
            222 - 62 * rate / max(1, top)
        }

        func dot(_ rate: Double) -> (y: CGFloat, hollow: Bool) {
            (y(min(rate, top)), rate > top)
        }
    }

    var body: some View {
        let requests = page.timeline.filter { $0.start < end && $0.end >= start }
        let speed = SpeedScale(requests)
        let peakOutput = requests.map(\.output).max() ?? 0
        let output = peakOutput > 0 ? HistoryChart.top(Double(peakOutput)) : 0
        let capacity = requests.map { max($0.capacity, $0.read + $0.write + $0.input) }.max() ?? 0
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { proxy in
                let w = max(1, proxy.size.width - Self.plotLeft - Self.axisWidth)
                Canvas { context, size in
                    draw(&context, width: w, requests: requests, speed: speed, capacity: capacity, output: output)
                }
                .contentShape(Rectangle())
                .onTapGesture { p in
                    let at = start + Int((p.x - Self.plotLeft) / w * Double(end - start))
                    if let request = requests.min(by: { distance($0, at) < distance($1, at) }) {
                        pick(request.number - 1)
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
                HistoryLegendItem(color: .indigo, title: historyLabel("input"))
                HistoryLegendItem(color: .blue, title: historyLabel("output"))
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(historyLabel("timeline"))
    }
    private func distance(_ r: HistoryTimelineSample, _ time: Int) -> (Int, Int) {
        (max(0, r.start - time, time - r.end), abs(r.midpoint - time))
    }
    private func draw(_ ctx: inout GraphicsContext, width: CGFloat, requests: [HistoryTimelineSample],
                      speed: SpeedScale, capacity: Int, output: Double) {
        let left = Self.plotLeft
        func x(_ at: Int) -> CGFloat { left + min(1, max(0, fraction(at))) * width }
        func label(_ value: String, _ a: CGFloat, _ b: CGFloat, _ anchor: UnitPoint = .leading, _ color: Color = .secondary) {
            ctx.draw(Text(value).font(HistoryChart.labelFont).foregroundColor(color), at: CGPoint(x: a, y: b), anchor: anchor)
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
        // Trailing three-tick axes as on the period charts: hairlines at the
        // middle and top of each row, values beside the plot.
        func axis(_ top: Double, base: CGFloat, height: CGFloat, _ text: (Double) -> String) {
            guard top > 0 else { return }
            for step in 0...2 {
                let y = base - height * CGFloat(step) / 2
                if step > 0 { block(left, y, width, HistoryChart.hairline, HistoryChart.grid) }
                label(step == 0 ? "0" : text(top * Double(step) / 2), left + width + 6, y)
            }
        }
        axis(speed.top, base: 222, height: 62) { F.rate($0) }
        axis(Double(capacity), base: 317, height: 77) { F.tokens($0) }
        axis(output, base: 378, height: 46) { F.tokens($0) }
        for i in 0...6 {
            let t = start + (end - start) * i / 6
            label(F.time(t), x(t), 132, i == 0 ? .leading : i == 6 ? .trailing : .center)
        }
        for y: CGFloat in [222,317,378] { block(left, y, width, HistoryChart.hairline, HistoryChart.grid) }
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
        drawContext(&ctx, requests: requests, capacity: capacity, x: x)
        var run: [CGPoint] = [], selectedX: CGFloat?
        var dots = Path(), rings = Path()
        var lastLabel = -CGFloat.infinity
        let compact = historyLabel("compaction")
        let labelWidth = ctx.resolve(Text(compact).font(HistoryChart.labelFont))
            .measure(in: .init(width: width, height: 20)).width
        for (i, r) in requests.enumerated() {
            if let at = r.compactionAt, at >= start, at <= end {
                let marker = x(at)
                block(marker - 0.5, 240, 1, 77, .orange)
                let center = min(left + width - labelWidth / 2, max(left + labelWidth / 2, marker))
                if center - lastLabel > labelWidth + 6 {
                    label(compact, center, 232, .center, .orange)
                    lastLabel = center
                }
            }
            let mid = x(r.midpoint)
            if r.trend == nil || (i > 0 && !r.follows(requests[i - 1])) {
                drawSpeed(&ctx, points: run)
                run.removeAll(keepingCapacity: true)
            }
            if let rate = r.rate {
                let dot = speed.dot(rate)
                if dot.hollow {
                    rings.addEllipse(in: CGRect(x: mid - 2, y: dot.y - 2, width: 4, height: 4))
                } else {
                    dots.addEllipse(in: CGRect(x: mid - 1.25, y: dot.y - 1.25, width: 2.5, height: 2.5))
                }
            }
            if let trend = r.trend {
                run.append(CGPoint(x: mid, y: speed.y(trend)))
            }
            if r.output > 0 {
                let h = 46 * min(1, Double(r.output) / max(1, output))
                let bar = CGRect(x: mid - 1, y: 378 - h, width: 2, height: h)
                ctx.fill(HistoryBarShape().path(in: bar), with: .color(.blue))
            }
            if selection == r.number { selectedX = mid }
        }
        drawSpeed(&ctx, points: run)
        ctx.fill(dots, with: .color(tint.opacity(0.35)))
        if let selectedX { block(selectedX - 0.5, 30, 1, 348, Color.primary.opacity(0.6)) }
        ctx.fill(rings, with: .color(MainPalette.card))
        ctx.stroke(rings, with: .color(tint), lineWidth: 1)
    }

    // Hold each input sample until the next request in this turn. End the
    // step at a compaction, a turn boundary or the end of the visible range.
    private func drawContext(_ ctx: inout GraphicsContext, requests: [HistoryTimelineSample],
                             capacity: Int, x: (Int) -> CGFloat) {
        guard capacity > 0 else { return }
        var reads = Path(), writes = Path(), inputs = Path()
        for (i, r) in requests.enumerated() {
            let a = x(r.start)
            let next = i + 1 < requests.count ? requests[i + 1] : nil
            let until = next?.segment == r.segment ? next?.start ?? r.end : r.end
            let b = x(min(r.compactionAt ?? until, until))
            guard b > a else { continue }
            func y(_ count: Int) -> CGFloat { 317 - 77 * min(1, Double(count) / Double(capacity)) }
            let read = y(r.read)
            let write = y(r.read + r.write)
            let input = y(r.read + r.write + r.input)
            reads.addRect(CGRect(x: a, y: read, width: b - a, height: 317 - read))
            writes.addRect(CGRect(x: a, y: write, width: b - a, height: read - write))
            inputs.addRect(CGRect(x: a, y: input, width: b - a, height: write - input))
        }
        ctx.fill(reads, with: .color(.teal))
        ctx.fill(writes, with: .color(.orange))
        ctx.fill(inputs, with: .color(.indigo))
    }

    private func drawSpeed(_ ctx: inout GraphicsContext, points: [CGPoint]) {
        guard points.count > 1, let first = points.first, let last = points.last else { return }
        var line = Path()
        line.addLines(points)
        var area = line
        area.addLine(to: CGPoint(x: last.x, y: 222))
        area.addLine(to: CGPoint(x: first.x, y: 222))
        area.closeSubpath()
        ctx.fill(area, with: .linearGradient(Gradient(colors: [tint.opacity(0.15), tint.opacity(0.015)]),
                                            startPoint: CGPoint(x: 0, y: 160), endPoint: CGPoint(x: 0, y: 222)))
        ctx.stroke(line, with: .color(tint), style: HistoryChart.line)
    }
}
