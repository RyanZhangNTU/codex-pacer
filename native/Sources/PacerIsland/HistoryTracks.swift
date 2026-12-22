import PacerCore
import SwiftUI

/// A speed axis that one odd request cannot flatten: its top follows the 95th
/// percentile and the median line, and faster requests stop there with a break.
struct HistorySpeedScale {
    let ticks: [Double]
    var top: Double { ticks.last ?? 0 }

    init(_ samples: [HistoryTimelineSample]) {
        let rates = samples.compactMap(\.rate).sorted()
        guard !rates.isEmpty else { ticks = []; return }
        // Nearest-rank p95. A request on its own has no median line.
        var peak = rates[rates.count - 1 - rates.count / 20]
        for (a, b) in zip(samples, samples.dropFirst()) where b.follows(a) {
            if let left = a.trend, let right = b.trend { peak = max(peak, left, right) }
        }
        // Headroom of a quarter lets ordinary fast requests fit.
        ticks = HistoryScale.ticks(to: min(rates[rates.count - 1], peak * 1.25).nextUp)
    }
    /// How much of the row a request fills.
    func share(_ rate: Double) -> Double { top > 0 ? min(1, rate / top) : 0 }
    func clips(_ rate: Double) -> Bool { rate > top }
}

/// Rows on one time scale: what ran, how fast the model wrote, how full its
/// context was. The task timeline, the live chart and Overview's running tasks
/// draw the rows they need.
struct HistoryTracks: View {
    enum Row {
        case user, model, tools, activity, background, agents, speed, context, output
        var isLane: Bool {
            switch self {
            case .speed, .context, .output: false
            default: true
            }
        }
    }
    /// A row's place. Lanes sit close together, readings keep room for their ticks.
    struct Band {
        let row: Row
        let top, height: CGFloat
        var bottom: CGFloat { top + height }
    }

    let rows: [Row]
    let start, end: Int
    let color: Color
    let lanes: [HistoryLane]
    let samples: [HistoryTimelineSample]
    var agents: [HistoryAgent] = []
    /// The subagent the rows describe; its bar is bright.
    var focus: String?
    var commands: [String: String] = [:]
    /// The right edge is now, and open work reaches it.
    var live = false
    var heights: (speed: CGFloat, context: CGFloat, output: CGFloat) = (64, 72, 38)
    var metrics = Metrics()
    /// The request shown in full below the chart.
    var selection: Int?
    /// The request under the pointer, by its number.
    @Binding var hover: Int?
    var pick: ((Int) -> Void)?
    var focusAgent: ((String) -> Void)?

    /// Row names sit left of the plot and tick values right of it.
    struct Metrics {
        var left: CGFloat = 62, axis: CGFloat = 54
        var lane: CGFloat = 22, background: CGFloat = 16
        /// Space between two lanes, and before anything else.
        var gap: CGFloat = 5, group: CGFloat = 16
        var times: CGFloat = 22
        /// Room for a tick's label.
        var tick: CGFloat = 14
        /// Commands are written inside their bars.
        var names = true
        /// The request under the pointer is described in place of the times.
        var readout = false
        /// One task among several on Overview.
        static let card = Metrics(left: 34, axis: 44, lane: 10, background: 8, gap: 4, group: 10, times: 18, tick: 22, names: false, readout: true)
    }
    static let agentRows = 8
    private typealias F = HistoryFormat

    /// One thin bar per subagent, thicker while there are few of them.
    struct AgentStack {
        let slots: [String: Int]
        let rows: Int
        var bar: CGFloat { rows <= 2 ? 6 : rows <= 4 ? 4 : 2 }
        var height: CGFloat { max(16, CGFloat(rows) * (bar + 1) + 5) }
        init(_ agents: [HistoryAgent]) {
            slots = HistoryAgentNames.slots(agents, rows: HistoryTracks.agentRows)
            rows = (slots.values.max() ?? 0) + 1
        }
        /// The top of a bar inside the row.
        func y(_ slot: Int) -> CGFloat { (height - CGFloat(rows) * (bar + 1) + 1) / 2 + CGFloat(slot) * (bar + 1) }
        func slot(at y: CGFloat) -> Int { min(rows - 1, max(0, Int((y - self.y(0)) / (bar + 1)))) }
    }

    static func bands(_ rows: [Row], agents: CGFloat, heights: (speed: CGFloat, context: CGFloat, output: CGFloat),
                      metrics: Metrics = .init()) -> [Band] {
        var y: CGFloat = 0, result: [Band] = []
        for row in rows {
            let height: CGFloat
            switch row {
            case .agents: height = agents
            case .background: height = metrics.background
            case .user, .model, .tools, .activity: height = metrics.lane
            case .speed: height = heights.speed
            case .context: height = heights.context
            case .output: height = heights.output
            }
            if let last = result.last { y += row.isLane && last.row.isLane ? metrics.gap : metrics.group }
            result.append(Band(row: row, top: y, height: height))
            y += height
        }
        return result
    }

    var body: some View {
        let stack = AgentStack(agents), bands = Self.bands(rows, agents: stack.height, heights: heights, metrics: metrics)
        GeometryReader { geo in
            let width = max(1, geo.size.width - metrics.left - metrics.axis)
            let canvas = Canvas { ctx, _ in draw(ctx, bands: bands, width: width, stack: stack) }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    var next: Int?
                    if case .active(let p) = phase, p.x >= metrics.left, p.x <= metrics.left + width { next = sample(at: p.x, width: width) }
                    if next != hover { hover = next }
                }
            if pick == nil, focusAgent == nil { canvas } else {
                canvas.onTapGesture { p in
                    if let row = bands.first(where: { $0.row == .agents }), p.y >= row.top - 2, p.y <= row.bottom + 2 {
                        if let agent = agent(at: p, row: row, width: width, stack: stack) { focusAgent?(agent) }
                    } else if let number = sample(at: p.x, width: width) {
                        pick?(number)
                    }
                }
            }
        }
        .frame(height: (bands.last?.bottom ?? 0) + metrics.times)
    }

    private func x(_ at: Int, _ width: CGFloat) -> CGFloat {
        metrics.left + width * CGFloat(min(1, max(0, Double(at - start) / Double(max(1, end - start)))))
    }
    private func sample(at x: CGFloat, width: CGFloat) -> Int? {
        let at = start + Int(Double((x - metrics.left) / width) * Double(end - start))
        func distance(_ r: HistoryTimelineSample) -> (Int, Int) { (max(0, r.start - at, at - r.end), abs(r.midpoint - at)) }
        return samples.min { distance($0) < distance($1) }?.number
    }
    /// The bar under a click, in its own row first; the bars are thin.
    private func agent(at point: CGPoint, row: Band, width: CGFloat, stack: AgentStack) -> String? {
        let slot = stack.slot(at: point.y - row.top), slots = stack.slots
        let hits = agents.filter {
            let a = x($0.start, width), b = max(x($0.last, width), a + 2)
            return !$0.main && a - 4 <= point.x && point.x <= b + 4
        }
        return hits.min { abs((slots[$0.id] ?? 0) - slot) < abs((slots[$1.id] ?? 0) - slot) }?.id
    }

    // MARK: Drawing

    private static func label(_ ctx: GraphicsContext, _ text: String, _ x: CGFloat, _ y: CGFloat, _ anchor: UnitPoint = .leading,
                              _ color: Color = .secondary) {
        ctx.draw(Text(text).font(HistoryChart.labelFont).foregroundColor(color), at: CGPoint(x: x, y: y), anchor: anchor)
    }
    private static func fill(_ ctx: GraphicsContext, _ rect: CGRect, _ color: Color, round: CGFloat = 0) {
        guard rect.width > 0, rect.height > 0 else { return }
        ctx.fill(Path(roundedRect: rect, cornerRadius: round), with: .color(color))
    }
    private func name(_ row: Row) -> String {
        switch row {
        case .user: historyLabel(focus == nil ? "user" : "mainLane")
        case .model: historyLabel("model")
        case .tools: historyLabel("toolCount")
        case .activity: historyLabel("liveActivity")
        case .background: historyLabel("background")
        case .agents: historyLabel("subagents")
        case .speed: historyLabel("speed")
        case .context: historyLabel("context")
        case .output: historyLabel("output")
        }
    }

    private func draw(_ ctx: GraphicsContext, bands: [Band], width: CGFloat, stack: AgentStack) {
        guard let last = bands.last else { return }
        let left = metrics.left, right = left + width, under = last.bottom + metrics.times * 0.6
        for band in bands {
            Self.label(ctx, name(band.row), 0, band.top + band.height / 2)
            if band.row.isLane {
                Self.fill(ctx, CGRect(x: left, y: band.top, width: width, height: band.height), MainPalette.fill, round: min(4, band.height / 4))
            }
        }
        let marked = samples.first { $0.number == hover } ?? samples.first { $0.number == selection }
        let told = metrics.readout ? marked : nil
        // One set of round times under all the rows, with a faint line through them.
        let times = HistoryScale.times(from: start, to: end, limit: max(2, Int(width / 74)))
        for time in times.marks {
            let at = x(time, width)
            Self.fill(ctx, CGRect(x: at, y: 0, width: HistoryChart.hairline, height: last.bottom), HistoryChart.grid)
            guard told == nil, !live || at < right - 44 else { continue }
            let anchor: UnitPoint = at < left + 16 ? .leading : at > right - 16 ? .trailing : .center
            Self.label(ctx, times.label(time), at, under, anchor)
        }
        if let told { Self.label(ctx, Self.readout(told), left, under, .leading, .primary) }
        else if live { Self.label(ctx, historyLabel("liveNowMark"), right, under, .trailing, .primary) }
        for band in bands {
            switch band.row {
            case .user: drawMessages(ctx, band, width)
            case .model: drawWork(ctx, band, width, [.model, .backgroundWait])
            case .tools: drawWork(ctx, band, width, [.tool])
            case .activity: drawWork(ctx, band, width, [.model, .tool, .backgroundWait])
            case .background: drawWork(ctx, band, width, [.background])
            case .agents: drawAgents(ctx, band, width, stack)
            case .speed: drawSpeed(ctx, band, width)
            case .context: drawContext(ctx, band, width)
            case .output: drawOutput(ctx, band, width)
            }
        }
        if let marked {
            Self.fill(ctx, CGRect(x: x(marked.midpoint, width) - 0.5, y: 0, width: 1, height: last.bottom), Color.primary.opacity(0.55))
        }
        if live { Self.fill(ctx, CGRect(x: right - 1, y: 0, width: 1.5, height: last.bottom), Color.primary.opacity(0.35)) }
    }

    private func drawMessages(_ ctx: GraphicsContext, _ band: Band, _ width: CGFloat) {
        if let agent = agents.first(where: { $0.id == focus }) {
            let at = x(agent.start, width)
            Self.fill(ctx, CGRect(x: at, y: band.top + 3, width: 3, height: band.height - 6), color, round: 1.5)
            Self.label(ctx, historyLabel("dispatchedAt", F.time(agent.start, seconds: true)), at + 8, band.top + band.height / 2)
            return
        }
        for lane in lanes where lane.kind == .user && lane.start <= end && lane.end >= start {
            let at = min(x(lane.start, width), metrics.left + width - 3)
            Self.fill(ctx, CGRect(x: at, y: band.top + 3, width: 3, height: band.height - 6), color, round: 1.5)
        }
    }

    private func drawWork(_ ctx: GraphicsContext, _ band: Band, _ width: CGFloat, _ kinds: Set<HistoryLane.Kind>) {
        let round = min(2, band.height / 4)
        func rect(_ a: CGFloat, _ b: CGFloat) -> CGRect { CGRect(x: a, y: band.top + 1, width: b - a, height: band.height - 2) }
        var replies = Path(), waits = Path(), calls = Path(), jobs = Path(), edges = Path(), names: [(String, CGFloat)] = []
        for lane in lanes where kinds.contains(lane.kind) && lane.kind != .backgroundWait {
            let open = live && lane.open == true, until = open ? end : lane.end
            guard lane.start <= end, until >= start else { continue }
            let a = x(lane.start, width), b = max(a + 1.5, x(until, width))
            let bar = Path(roundedRect: rect(a, b), cornerRadius: min(round, (b - a) / 2))
            if lane.kind == .model {
                replies.addPath(bar)
                if let first = lane.firstOutput, x(first, width) - a > 0.5 { waits.addRect(rect(a, x(first, width))) }
                continue
            }
            if lane.kind == .tool { calls.addPath(bar) } else { jobs.addPath(bar) }
            if open { edges.addRect(CGRect(x: b - 2, y: band.top + 1, width: 2, height: band.height - 2)) }
            if metrics.names, b - a > 44, let name = commands[lane.id] ?? lane.tool { names.append((String(name.prefix(Int((b - a - 8) / 7))), a + 4)) }
        }
        ctx.fill(jobs, with: .color(HistoryPalette.background))
        ctx.fill(calls, with: .color(HistoryPalette.tool))
        ctx.fill(edges, with: .color(color))
        // Where one row holds both, a reply hides the calls it ran meanwhile.
        ctx.fill(replies, with: .color(color))
        // Waiting for the first token is the same request, held back.
        ctx.fill(waits, with: .color(MainPalette.card.opacity(0.55)))
        if !kinds.contains(.model) {
            for (name, at) in names { Self.label(ctx, name, at, band.top + band.height / 2, .leading, .primary) }
        }
        guard kinds.contains(.backgroundWait) else { return }
        for lane in lanes where lane.kind == .backgroundWait && lane.start < end && lane.end > start {
            let box = CGRect(x: x(lane.start, width), y: band.top + 1, width: x(lane.end, width) - x(lane.start, width), height: band.height - 2)
            ctx.stroke(Path(roundedRect: box, cornerRadius: round), with: .color(.secondary), style: Self.waitStroke)
        }
    }
    static let waitStroke = StrokeStyle(lineWidth: 1, dash: [3, 2])

    private func drawAgents(_ ctx: GraphicsContext, _ band: Band, _ width: CGFloat, _ stack: AgentStack) {
        var bright = Path(), dim = Path(), done = Path()
        for agent in agents where !agent.main && agent.start <= end {
            let running = live && agent.result == .running, until = running ? end : agent.last
            guard until >= start else { continue }
            let a = x(agent.start, width), b = max(x(until, width), a + 2)
            let bar = Path(roundedRect: CGRect(x: a, y: band.top + stack.y(stack.slots[agent.id] ?? 0), width: b - a, height: stack.bar),
                           cornerRadius: min(2, stack.bar / 2))
            if live { if running { bright.addPath(bar) } else { done.addPath(bar) } }
            else if agent.id == focus { bright.addPath(bar) } else { dim.addPath(bar) }
        }
        // With no subagent picked every bar reads; a pick dims the others.
        ctx.fill(dim, with: .color(color.opacity(focus == nil ? 0.65 : 0.3)))
        ctx.fill(done, with: .color(HistoryPalette.tool))
        ctx.fill(bright, with: .color(color))
    }

    private func drawAxis(_ ctx: GraphicsContext, _ band: Band, _ width: CGFloat, _ ticks: [Double], _ text: (Double) -> String) {
        guard let top = ticks.last, top > 0 else { return }
        // A short row keeps the ends.
        let every = max(1, Int((CGFloat(ticks.count - 1) * metrics.tick / band.height).rounded(.up)))
        for (i, tick) in ticks.enumerated() {
            let shown = i.isMultiple(of: every) && (i == 0 || ticks.count - 1 - i >= every || i == ticks.count - 1) || i == ticks.count - 1
            guard shown else { continue }
            let y = band.bottom - band.height * CGFloat(tick / top)
            Self.fill(ctx, CGRect(x: metrics.left, y: y - 0.25, width: width, height: HistoryChart.hairline),
                      i == 0 ? Color.primary.opacity(0.2) : HistoryChart.grid)
            Self.label(ctx, i == 0 ? "0" : text(tick), metrics.left + width + 6, y)
        }
    }

    /// Each request stands over its own time, as high as it was fast, so its
    /// area is what it wrote. The line is the median of its neighbors.
    private func drawSpeed(_ ctx: GraphicsContext, _ band: Band, _ width: CGFloat) {
        let scale = HistorySpeedScale(samples)
        drawAxis(ctx, band, width, scale.ticks) { F.rate($0) }
        guard scale.top > 0 else { return }
        var bars = Path(), breaks = Path(), marked = Path(), line = Path(), previous: HistoryTimelineSample?
        for r in samples where r.end >= start && r.start <= end {
            if let rate = r.rate {
                let a = x(r.start, width), wide = x(r.end, width) - a
                // Neighbors keep a hairline apart where there is room for one.
                let bar = CGRect(x: a, y: band.bottom - band.height * scale.share(rate),
                                 width: max(2, wide - (wide > 5 ? 1 : 0)), height: band.height * scale.share(rate))
                if r.number == hover || r.number == selection && hover == nil { marked.addRect(bar) } else { bars.addRect(bar) }
                if scale.clips(rate) { breaks.addRect(CGRect(x: bar.minX - 1, y: band.top + 5, width: bar.width + 2, height: 2)) }
            }
            if let trend = r.trend {
                let point = CGPoint(x: x(r.midpoint, width), y: band.bottom - band.height * scale.share(trend))
                if let previous, previous.trend != nil, r.follows(previous) { line.addLine(to: point) } else { line.move(to: point) }
            }
            previous = r
        }
        ctx.fill(bars, with: .color(color.opacity(0.38)))
        ctx.fill(marked, with: .color(color.opacity(0.85)))
        ctx.fill(breaks, with: .color(MainPalette.card))
        ctx.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
    }

    /// How full the context was, split by where its tokens came from. Each
    /// reading holds until the next request, the newest one until now; it ends
    /// at a compaction and where the conversation rested.
    private func drawContext(_ ctx: GraphicsContext, _ band: Band, _ width: CGFloat) {
        let readings = samples.filter { $0.contextPercent != nil && $0.read + $0.write + $0.input > 0 }
        guard !readings.isEmpty else { return }
        drawAxis(ctx, band, width, [0, 50, 100]) { F.percent($0) }
        var reads = Path(), writes = Path(), inputs = Path()
        for (i, r) in readings.enumerated() {
            let used = r.read + r.write + r.input, percent = r.contextPercent ?? 0
            let next = i + 1 < readings.count ? readings[i + 1] : nil
            let until = next.map { $0.segment == r.segment || $0.start - r.end < 120_000 ? $0.start : r.end } ?? (live ? end : r.end)
            let a = x(r.start, width), b = x(min(r.compactionAt ?? until, until), width)
            guard b > a else { continue }
            let full = band.height * CGFloat(min(100, percent) / 100)
            func y(_ count: Int) -> CGFloat { band.bottom - full * CGFloat(Double(count) / Double(used)) }
            let read = y(r.read), write = y(r.read + r.write), input = y(used)
            reads.addRect(CGRect(x: a, y: read, width: b - a, height: band.bottom - read))
            writes.addRect(CGRect(x: a, y: write, width: b - a, height: read - write))
            inputs.addRect(CGRect(x: a, y: input, width: b - a, height: write - input))
        }
        ctx.fill(reads, with: .color(HistoryPalette.read))
        ctx.fill(writes, with: .color(HistoryPalette.write))
        ctx.fill(inputs, with: .color(HistoryPalette.input))
        let text = historyLabel("compaction")
        let size = ctx.resolve(Text(text).font(HistoryChart.labelFont)).measure(in: .init(width: width, height: 20)).width
        var free = -CGFloat.infinity
        for at in samples.compactMap(\.compactionAt) where at >= start && at <= end {
            let mark = x(at, width)
            Self.fill(ctx, CGRect(x: mark - 0.5, y: band.top, width: 1, height: band.height), Color.primary.opacity(0.7))
            let center = min(metrics.left + width - size / 2, max(metrics.left + size / 2, mark))
            if center - size / 2 > free {
                Self.label(ctx, text, center, band.top - 7, .center, .primary)
                free = center + size / 2 + 6
            }
        }
    }

    private func drawOutput(_ ctx: GraphicsContext, _ band: Band, _ width: CGFloat) {
        guard let peak = samples.map(\.output).max(), peak > 0 else { return }
        let ticks = HistoryScale.ticks(to: Double(peak)), top = ticks.last ?? 1
        drawAxis(ctx, band, width, ticks) { F.tokens($0) }
        var bars = Path(), marked = Path()
        for r in samples where r.output > 0 {
            let h = max(1, band.height * CGFloat(Double(r.output) / top))
            let bar = CGRect(x: x(r.midpoint, width) - 1.25, y: band.bottom - h, width: 2.5, height: h)
            if r.number == hover || r.number == selection && hover == nil { marked.addRect(bar) } else { bars.addRect(bar) }
        }
        ctx.fill(bars, with: .color(HistoryPalette.output))
        ctx.fill(marked, with: .color(.primary))
    }

    /// One request in a line: when it was sent, its speed, its output and how
    /// full the context was.
    static func readout(_ r: HistoryTimelineSample, rate: Bool = true) -> String {
        [F.time(r.start, seconds: true), rate ? r.rate.map { F.rate($0) } : nil, historyLabel("output") + " " + F.tokens(Double(r.output)),
         r.contextPercent.map { historyLabel("context") + " " + F.percent($0) }].compactMap { $0 }.joined(separator: " · ")
    }
}

/// The last requests' speeds as bars of one width, the newest in full color.
struct HistoryRateBars: View {
    let samples: [HistoryTimelineSample]
    let color: Color
    var slots = 24
    var body: some View {
        Canvas { ctx, size in
            let shown = Array(samples.filter { $0.rate != nil }.suffix(slots)), scale = HistorySpeedScale(shown)
            guard scale.top > 0 else { return }
            let step = size.width / CGFloat(slots), first = slots - shown.count
            var older = Path(), newest = Path()
            for (i, r) in shown.enumerated() {
                let h = max(1.5, size.height * CGFloat(scale.share(r.rate ?? 0)))
                let bar = CGRect(x: step * CGFloat(first + i) + 0.75, y: size.height - h, width: max(1, step - 1.5), height: h)
                let path = Path(roundedRect: bar, cornerRadius: min(1.5, bar.width / 2))
                if i == shown.count - 1 { newest.addPath(path) } else { older.addPath(path) }
            }
            ctx.fill(older, with: .color(color.opacity(0.42)))
            ctx.fill(newest, with: .color(color))
        }.accessibilityHidden(true)
    }
}
