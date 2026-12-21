import AppKit
import PacerCore
import SwiftUI

/// Reports whether the window that shows this view is on screen, so live
/// pages stop reading while it is hidden or covered.
struct HistoryWindowVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void
    func makeNSView(context: Context) -> Probe { Probe(changed: changed) }
    func updateNSView(_ view: Probe, context: Context) { view.changed = changed }

    final class Probe: NSView {
        var changed: (Bool) -> Void
        private var observer: NSObjectProtocol?
        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = window.map { window in
                NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                       object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.report() }
                }
            }
            report()
        }
        private func report() {
            // A closed, minimized or covered window reads nothing; showing it
            // again changes its occlusion and reports once more.
            guard let window else { return }
            changed(window.isVisible && window.occlusionState.contains(.visible))
        }
    }
}

/// A dot with a fading halo beside a running task. Core Animation runs the
/// halo in the render server, so the page does not redraw every frame; it
/// holds still with Reduce Motion.
struct HistoryLivePulse: NSViewRepresentable {
    let color: Color
    func makeNSView(context: Context) -> PulseView { PulseView() }
    func updateNSView(_ view: PulseView, context: Context) {
        view.update(color: NSColor(color), animates: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    final class PulseView: NSView {
        private let halo = CALayer(), dot = CALayer()
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(halo)
            layer?.addSublayer(dot)
        }
        required init?(coder: NSCoder) { nil }
        override var intrinsicContentSize: NSSize { NSSize(width: 15, height: 15) }
        override func layout() {
            super.layout()
            let side = min(bounds.width, bounds.height), center = CGPoint(x: bounds.midX, y: bounds.midY)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            halo.frame = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
            halo.cornerRadius = side / 2
            dot.frame = CGRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7)
            dot.cornerRadius = 3.5
            CATransaction.commit()
        }
        func update(color: NSColor, animates: Bool) {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            dot.backgroundColor = color.cgColor
            halo.backgroundColor = color.withAlphaComponent(0.45).cgColor
            CATransaction.commit()
            if !animates {
                halo.removeAllAnimations()
                halo.opacity = 0
            } else if halo.animation(forKey: "pulse") == nil {
                let scale = CABasicAnimation(keyPath: "transform.scale")
                scale.fromValue = 0.45; scale.toValue = 1
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0.9; fade.toValue = 0
                let group = CAAnimationGroup()
                group.animations = [scale, fade]
                group.duration = 1.6
                group.repeatCount = .infinity
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)
                halo.opacity = 0
                halo.add(group, forKey: "pulse")
            }
        }
    }
}

/// The running task's own readings at the top of its page. The stage, live
/// speed, turn time and estimate come from the task's row in the island when
/// it runs on this Mac; History supplies the rest.
struct HistoryLiveSection: View {
    @ObservedObject var state: HistoryPageState
    let page: HistoryTaskPage
    let live: HistoryLiveTask
    var model: IslandModel?

    var body: some View {
        if let model {
            Observed(state: state, model: model, page: page, live: live)
        } else {
            HistoryLiveCard(state: state, page: page, live: live, island: { _ in nil })
        }
    }

    private struct Observed: View {
        @ObservedObject var state: HistoryPageState
        @ObservedObject var model: IslandModel
        let page: HistoryTaskPage
        let live: HistoryLiveTask
        private var candidates: [HistoryLiveCandidate] {
            model.activities.compactMap { activity in
                guard activity.sourceHostID == nil, activity.parentThreadID == nil, let thread = activity.threadID else { return nil }
                return HistoryLiveCandidate(provider: activity.provider, thread: thread, id: activity.id)
            }
        }
        var body: some View {
            let match = state.liveIDs[page.task.id].flatMap { id in model.activities.first { $0.id == id } }
            HistoryLiveCard(state: state, page: page, live: live, island: { now in
                match.map { ActivityTaskRowPresentation(activity: $0, unread: false,
                                                         options: model.taskPresentationOptions(for: [$0]), at: now) }
            })
            .task(id: candidates) { await state.matchLive(candidates) }
        }
    }
}

struct HistoryLiveCard: View {
    @ObservedObject var state: HistoryPageState
    let page: HistoryTaskPage
    let live: HistoryLiveTask
    let island: (Date) -> ActivityTaskRowPresentation?
    private typealias F = HistoryFormat
    private var row: HistoryTaskRow { page.task }
    private var tint: Color { row.provider.tint }

    var body: some View {
        // One tick a second moves the clock, the quiet time and the chart's window.
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let now = state.now()
            content(now, island(now))
        }
    }

    static func ms(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded()) }

    /// A running clock: 4:05, then 1:02:03.
    static func clock(_ ms: Int) -> String {
        let seconds = max(0, ms / 1000), h = seconds / 3600, m = seconds / 60 % 60, s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private func name(_ work: HistoryOpenWork) -> String {
        state.live.commands[work.id] ?? work.tool ?? "—"
    }

    private var subagents: [HistoryAgent] { page.agents.filter { !$0.main } }

    private func stage(_ presentation: ActivityTaskRowPresentation?) -> String {
        if let status = presentation?.status, !status.isEmpty { return status }
        let running = subagents.filter { $0.result == .running }.count
        if running > 0 { return L10n.text(running == 1 ? "activity.subagent_running" : "activity.subagents_running", running) }
        if live.state == .background { return L10n.text("activity.background_wait") }
        if let call = live.open.last(where: { !$0.background }) { return historyLabel("liveTool", name(call)) }
        return historyLabel("liveWorking")
    }

    @ViewBuilder private func content(_ now: Date, _ presentation: ActivityTaskRowPresentation?) -> some View {
        let at = Self.ms(now)
        let turnStart = presentation?.activity.turnStartedAt.map(Self.ms) ?? live.turnStart
        let quiet = at - max(live.lastEvent, presentation?.activity.lastObserved.map(Self.ms) ?? 0)
        HistoryCard {
            HStack(alignment: .center, spacing: 8) {
                HistoryLivePulse(color: tint).frame(width: 15, height: 15).accessibilityHidden(true)
                Text(stage(presentation)).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                Text(historyLabel("liveTurn", Self.clock(at - turnStart))).historyNote().monospacedDigit()
                Spacer(minLength: 8)
                // A long step is normal; only say so once nothing has arrived for a while.
                if quiet >= 15_000 {
                    Text(historyLabel("liveQuiet", F.toolDuration(quiet))).historyNote().monospacedDigit()
                }
                if let ring = presentation?.progressRing, let percent = ring.percent {
                    HistoryLiveRing(fraction: ring.fraction, tint: tint)
                    Text(F.percent(Double(percent))).font(.system(size: 12.5, weight: .semibold)).monospacedDigit()
                }
            }
            .accessibilityElement(children: .combine)
            HStack(alignment: .top, spacing: 10) {
                speedTile(presentation, at: at)
                contextTile(presentation)
                tokenTile
                amountTile
            }
            HistoryLiveChart(page: page, live: live, now: at, commands: state.live.commands)
            if !subagents.isEmpty {
                HistoryLiveAgents(page: page, names: HistoryAgentNames(agents: page.agents, names: state.live.agents), now: at)
            }
            if !live.open.isEmpty { openWork(at) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(historyLabel("live"))
    }

    private func tile<Chart: View>(_ title: String, _ value: String, _ note: String?, @ViewBuilder chart: () -> Chart) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).historyNote().lineLimit(1)
            Text(value).historyValue(18)
            chart().frame(height: 22, alignment: .bottom)
            Text(note ?? " ").historyNote().lineLimit(1).truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(MainPalette.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func speedTile(_ presentation: ActivityTaskRowPresentation?, at: Int) -> some View {
        let fresh = presentation?.rate.flatMap { $0.isFresh ? $0.value : nil }
        let recent = Array(live.timeline.suffix(24))
        let when = historyLabel(fresh != nil ? "liveNow" : "liveLastRequest")
        return tile(historyLabel("speed"), F.rate(fresh ?? live.rate),
                    subagents.isEmpty ? when : historyLabel("mainNote", when)) {
            HistorySparkline(samples: recent, tint: tint)
        }
    }

    private func contextTile(_ presentation: ActivityTaskRowPresentation?) -> some View {
        let level = presentation?.contextLevel
        let percent = level.map { $0.fraction * 100 } ?? live.contextPercent
        let compacting = presentation?.isCompacting == true
        let used = level?.usedTokens ?? live.context, capacity = level?.capacityTokens ?? live.timeline.last?.capacity
        var note: String?
        if live.compactions > 0 { note = historyLabel("liveCompactions", F.count(live.compactions)) }
        else if let used, let capacity, capacity > 0 { note = F.tokens(Double(used)) + " / " + F.tokens(Double(capacity)) }
        return tile(historyLabel("context"), compacting ? L10n.text("activity.compacting_context") : F.percent(percent), note) {
            HistoryGauge(fraction: (percent ?? 0) / 100, tint: (percent ?? 0) >= 85 ? .orange : tint)
        }
    }

    private var tokenTile: some View {
        let t = live.turn.tokens
        let share = t.total > 0 ? min(100, Double(live.agentTokens) * 100 / Double(t.total)) : nil
        let note = !subagents.isEmpty ? historyLabel("subagentShare", F.percent(share))
            : t.total > 0 ? historyLabel("hitShort") + " " + F.percent(t.hitPercent) : nil
        return tile(historyLabel("liveTurnTokens"), F.tokens(Double(t.total)), note) {
            HistoryStackBar(parts: [(t.read, .teal), (t.write, .orange), (t.input, .indigo), (t.output, .blue)])
        }
    }

    private var amountTile: some View {
        let turn = live.turn, recent = live.recent
        let key = turn.cny != nil ? "liveTurnCost" : turn.credits != nil ? "liveTurnCredits"
            : turn.estimatedPoints != nil ? "liveTurnQuota" : "value"
        let value = key == "value" ? F.dollars(turn.apiDollars) : F.amount(turn)
        let pace = key == "value" ? F.dollars(recent.apiDollars) : F.amount(recent)
        return tile(historyLabel(key), value, historyLabel("liveRecent", pace)) {
            if key != "value", let dollars = turn.apiDollars {
                Text(historyLabel("value") + " " + F.dollars(dollars)).historyNote().lineLimit(1)
            } else { Color.clear }
        }
    }

    private func openWork(_ at: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HistoryHeading("liveOpen").padding(.bottom, 6)
            ForEach(live.open.suffix(5), id: \.id) { work in
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: work.background ? "clock.arrow.circlepath" : "terminal")
                        .font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 16)
                    Text(name(work)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 12)
                    Text(historyLabel(work.background ? "background" : "foreground")).foregroundStyle(.secondary)
                        .frame(width: 92, alignment: .leading)
                    Text(Self.clock(at - work.start)).frame(width: 64, alignment: .trailing)
                }.historyTableRow().padding(.vertical, 7)
            }
        }
    }
}

/// The reported estimate as a thin ring, as on the island.
struct HistoryLiveRing: View {
    let fraction: Double
    let tint: Color
    var body: some View {
        ZStack {
            Circle().stroke(tint.opacity(0.22), lineWidth: 2.5)
            Circle().trim(from: 0, to: max(0, min(1, fraction))).stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }.frame(width: 16, height: 16).accessibilityHidden(true)
    }
}

/// The last requests' speeds: faint dots under their rolling median.
struct HistorySparkline: View {
    let samples: [HistoryTimelineSample]
    let tint: Color
    var body: some View {
        Canvas { ctx, size in
            let rates = samples.compactMap(\.rate)
            guard let peak = rates.max(), peak > 0 else { return }
            let top = peak * 1.1, n = max(1, samples.count - 1)
            func point(_ i: Int, _ v: Double) -> CGPoint {
                CGPoint(x: size.width * CGFloat(i) / CGFloat(n), y: size.height - size.height * CGFloat(min(v, top) / top))
            }
            var dots = Path(), line = Path(), started = false
            for (i, s) in samples.enumerated() {
                if let rate = s.rate {
                    let p = point(i, rate)
                    dots.addEllipse(in: CGRect(x: p.x - 1.2, y: p.y - 1.2, width: 2.4, height: 2.4))
                }
                if let trend = s.trend {
                    let p = point(i, trend)
                    if started { line.addLine(to: p) } else { line.move(to: p); started = true }
                }
            }
            ctx.fill(dots, with: .color(tint.opacity(0.35)))
            ctx.stroke(line, with: .color(tint), style: HistoryChart.line)
        }.accessibilityHidden(true)
    }
}

/// How full the context is, toward the point where it compacts.
struct HistoryGauge: View {
    let fraction: Double
    let tint: Color
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(tint).frame(width: geo.size.width * max(0, min(1, fraction)))
            }
        }.frame(height: 6).frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 4).accessibilityHidden(true)
    }
}

/// A turn's tokens by kind, in the timeline's colors.
struct HistoryStackBar: View {
    let parts: [(Int, Color)]
    var body: some View {
        let shown = parts.filter { $0.0 > 0 }
        let total = max(1, shown.reduce(0) { $0 + $1.0 })
        GeometryReader { geo in
            HStack(spacing: 1) {
                ForEach(shown.indices, id: \.self) { i in
                    shown[i].1.frame(width: max(1, (geo.size.width - CGFloat(max(0, shown.count - 1))) * CGFloat(shown[i].0) / CGFloat(total)))
                }
            }
            .frame(width: geo.size.width, alignment: .leading)
            .background(Color.primary.opacity(0.08))
            .clipShape(Capsule())
        }.frame(height: 6).frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 4).accessibilityHidden(true)
    }
}

/// The last quarter hour of a running task, ending now: what ran, how fast it
/// wrote and how full its context was. The window moves with the clock.
struct HistoryLiveChart: View {
    let page: HistoryTaskPage
    let live: HistoryLiveTask
    let now: Int
    let commands: [String: String]
    @State private var hover: CGFloat?
    private typealias F = HistoryFormat
    private var start: Int { now - HistoryLiveTask.window }
    private var tint: Color { page.task.provider.tint }
    private static let left = HistoryTimeline.plotLeft, axis = HistoryTimeline.axisWidth
    private let waitStroke = StrokeStyle(lineWidth: 1, dash: [3, 2])
    /// The subagents of the window, in the row under background work.
    private var agents: [HistoryAgent] {
        page.agents.filter { !$0.main && ($0.result == .running || $0.last >= start) && $0.start <= now }
    }
    private var shift: CGFloat { page.agents.isEmpty ? 0 : 36 }

    // The main conversation's own work, also while a subagent is shown below.
    private var visible: [HistoryTimelineSample] { live.timeline.filter { $0.end >= start && $0.start <= now } }

    var body: some View {
        let requests = visible
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                HistoryHeading("liveWindow")
                Spacer()
                readout(requests).historyNote().monospacedDigit()
            }
            GeometryReader { proxy in
                let width = max(1, proxy.size.width - Self.left - Self.axis)
                Canvas { ctx, _ in draw(&ctx, width: width, requests: requests) }
                    .onContinuousHover { phase in
                        if case .active(let p) = phase, p.x >= Self.left, p.x <= Self.left + width { hover = (p.x - Self.left) / width }
                        else { hover = nil }
                    }
            }.frame(height: 196 + shift)
            if shift > 0 {
                FlowRow(spacing: 10) {
                    HistoryLegendItem(color: tint, title: historyLabel("mainRequests"))
                    HistoryLegendItem(color: Color.secondary.opacity(0.52), title: historyLabel("toolCount"))
                    HistoryLegendItem(color: tint, title: historyLabel("agentsLiveLegend"), bar: true)
                }
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(historyLabel("liveWindow"))
    }

    private func hovered(_ requests: [HistoryTimelineSample]) -> HistoryTimelineSample? {
        guard let hover else { return nil }
        let at = start + Int(hover * Double(HistoryLiveTask.window))
        return requests.min { abs($0.midpoint - at) < abs($1.midpoint - at) }
    }

    /// The request under the pointer, else the newest one.
    private func readout(_ requests: [HistoryTimelineSample]) -> Text {
        guard let r = hovered(requests) ?? requests.last else { return Text(historyLabel("liveEmpty")) }
        let context = r.capacity > 0 ? historyLabel("context") + " " + F.percent(100 * Double(r.read + r.write + r.input) / Double(r.capacity)) : nil
        let parts = [F.time(r.start, seconds: true), r.rate.map { F.rate($0) }, historyLabel("output") + " " + F.tokens(Double(r.output)), context]
        return Text(parts.compactMap { $0 }.joined(separator: " · "))
    }

    private func draw(_ ctx: inout GraphicsContext, width: CGFloat, requests: [HistoryTimelineSample]) {
        let left = Self.left
        func x(_ at: Int) -> CGFloat { left + width * CGFloat(min(1, max(0, Double(at - start) / Double(HistoryLiveTask.window)))) }
        func label(_ text: String, _ px: CGFloat, _ py: CGFloat, _ anchor: UnitPoint = .leading, _ color: Color = .secondary) {
            ctx.draw(Text(text).font(HistoryChart.labelFont).foregroundColor(color), at: CGPoint(x: px, y: py), anchor: anchor)
        }
        func block(_ rect: CGRect, _ color: Color, round: CGFloat = 0) {
            guard rect.width > 0, rect.height > 0 else { return }
            ctx.fill(Path(roundedRect: rect, cornerRadius: round), with: .color(color))
        }
        // Rows: activity 0–20, background 28–42, speed 54–108, context 128–172, times at 188.
        for (key, y, h) in [("liveActivity", 0.0, 20.0), ("background", 28.0, 14.0)] {
            label(historyLabel(key), 0, y + h / 2)
            block(CGRect(x: left, y: y, width: width, height: h), MainPalette.fill, round: 4)
        }
        for lane in live.lanes where lane.kind != .user && lane.start <= now && max(lane.end, lane.open == true ? now : lane.end) >= start {
            let end = lane.open == true ? now : lane.end
            let a = x(lane.start), b = max(a + 1.5, x(end))
            switch lane.kind {
            case .model:
                block(CGRect(x: a, y: 0, width: b - a, height: 20), tint, round: 1.5)
                if let first = lane.firstOutput { block(CGRect(x: a, y: 0, width: x(first) - a, height: 20), Color.black.opacity(0.38)) }
            case .tool:
                block(CGRect(x: a, y: 0, width: b - a, height: 20), Color.secondary.opacity(0.52), round: 2)
                if lane.open == true { block(CGRect(x: b - 2, y: 0, width: 2, height: 20), tint) }
                if b - a > 44, let name = commands[lane.id] ?? lane.tool {
                    label(String(name.prefix(Int((b - a - 8) / 7))), a + 4, 10, .leading, .primary)
                }
            case .background:
                block(CGRect(x: a, y: 28, width: b - a, height: 14), Color.secondary.opacity(0.3), round: 2)
                if b - a > 44, let name = commands[lane.id] ?? lane.tool {
                    label(String(name.prefix(Int((b - a - 8) / 7))), a + 4, 35, .leading, .primary)
                }
            case .backgroundWait:
                ctx.stroke(Path(roundedRect: CGRect(x: a, y: 27, width: b - a, height: 16), cornerRadius: 2),
                           with: .color(.secondary), style: waitStroke)
            case .user: break
            }
        }
        if shift > 0 {
            // Rows 49–78: one bar per subagent, bright while it runs.
            label(historyLabel("subagents"), 0, 63.5)
            block(CGRect(x: left, y: 49, width: width, height: 29), MainPalette.fill, round: 4)
            let slots = HistoryAgentNames.slots(agents, rows: 9)
            var running = Path(), done = Path()
            for agent in agents {
                let on = agent.result == .running
                let a = x(agent.start), b = max(a + 2, x(on ? now : agent.last))
                let bar = CGRect(x: a, y: 51 + 3 * CGFloat(slots[agent.id] ?? 0), width: b - a, height: 2)
                if on { running.addRect(bar) } else { done.addRect(bar) }
            }
            ctx.fill(done, with: .color(Color.secondary.opacity(0.4)))
            ctx.fill(running, with: .color(tint))
        }
        // The rows below move down past the subagents' row.
        ctx.translateBy(x: 0, y: shift)
        label(historyLabel("speed"), 0, 81)
        label(historyLabel("context"), 0, 150)
        // Speed: dots under the rolling median, with the history chart's scale.
        let scale = HistoryTimeline.SpeedScale(requests)
        func speedY(_ v: Double) -> CGFloat { 108 - 54 * CGFloat(min(v, scale.top) / max(1, scale.top)) }
        // Context: each reading holds until the next request, the newest until now.
        let capacity = requests.map { max($0.capacity, $0.read + $0.write + $0.input) }.max() ?? 0
        func contextY(_ count: Int) -> CGFloat { 172 - 44 * CGFloat(min(1, Double(count) / Double(max(1, capacity)))) }
        for (top, base, height, text) in [(scale.top, 108.0, 54.0, { (v: Double) in F.rate(v) }),
                                          (Double(capacity), 172.0, 44.0, { (v: Double) in F.tokens(v) })] where top > 0 {
            for step in 0...2 {
                let y = base - height * Double(step) / 2
                block(CGRect(x: left, y: y, width: width, height: HistoryChart.hairline), HistoryChart.grid)
                label(step == 0 ? "0" : text(top * Double(step) / 2), left + width + 6, y)
            }
        }
        if capacity > 0 {
            var reads = Path(), writes = Path(), inputs = Path()
            for (i, r) in requests.enumerated() {
                let next = i + 1 < requests.count ? requests[i + 1] : nil
                let until = next.map { $0.segment == r.segment ? $0.start : r.end } ?? now
                let a = x(r.start), b = x(min(r.compactionAt ?? until, until))
                guard b > a else { continue }
                let read = contextY(r.read), write = contextY(r.read + r.write), input = contextY(r.read + r.write + r.input)
                reads.addRect(CGRect(x: a, y: read, width: b - a, height: 172 - read))
                writes.addRect(CGRect(x: a, y: write, width: b - a, height: read - write))
                inputs.addRect(CGRect(x: a, y: input, width: b - a, height: write - input))
            }
            ctx.fill(reads, with: .color(.teal))
            ctx.fill(writes, with: .color(.orange))
            ctx.fill(inputs, with: .color(.indigo))
        }
        // The median line breaks at a gap or a new turn, as on the task timeline.
        var dots = Path(), line = Path(), drawing = false
        for (i, r) in requests.enumerated() {
            let mid = x(r.midpoint)
            if let rate = r.rate { dots.addEllipse(in: CGRect(x: mid - 1.4, y: speedY(rate) - 1.4, width: 2.8, height: 2.8)) }
            if r.trend == nil || (i > 0 && !r.follows(requests[i - 1])) { drawing = false }
            if let trend = r.trend {
                let p = CGPoint(x: mid, y: speedY(trend))
                if drawing { line.addLine(to: p) } else { line.move(to: p); drawing = true }
            }
            if let at = r.compactionAt, at >= start { block(CGRect(x: x(at) - 0.5, y: 128, width: 1, height: 44), .orange) }
        }
        ctx.fill(dots, with: .color(tint.opacity(0.4)))
        ctx.stroke(line, with: .color(tint), style: HistoryChart.line)
        // Five-minute marks, and now at the right edge.
        let step = 5 * 60_000, first = (start / step + 1) * step
        for tick in stride(from: first, to: now - 90_000, by: step) {
            label(F.time(tick), x(tick), 188, .center)
        }
        label(historyLabel("liveNowMark"), left + width, 188, .trailing, tint)
        block(CGRect(x: left + width - 0.75, y: -shift, width: 1.5, height: 172 + shift), tint.opacity(0.55))
        if let r = hovered(requests) {
            block(CGRect(x: x(r.midpoint) - 0.5, y: -shift, width: 1, height: 172 + shift), Color.primary.opacity(0.5))
        }
        if requests.isEmpty, !live.lanes.contains(where: { $0.end >= start || $0.open == true }) {
            label(historyLabel("liveEmpty"), left + width / 2, 81, .center)
        }
    }
}
