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
        private var color = NSColor.clear
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            paint()
        }
        /// Layers keep plain colors, so a dynamic one is read for the window's appearance.
        private func paint() {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                dot.backgroundColor = color.cgColor
                halo.backgroundColor = color.withAlphaComponent(0.45).cgColor
            }
            CATransaction.commit()
        }
        func update(color: NSColor, animates: Bool) {
            self.color = color
            paint()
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
    private var tint: Color { HistoryPalette.service(row.provider) }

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
                    Text(historyLabel("liveQuiet", F.duration(quiet / 1000 * 1000))).historyNote().monospacedDigit()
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
        let when = historyLabel(fresh != nil ? "liveNow" : "liveLastRequest")
        return tile(historyLabel("speed"), F.rate(fresh ?? live.rate),
                    subagents.isEmpty ? when : historyLabel("mainNote", when)) {
            HistoryRateBars(samples: live.timeline, color: tint)
        }
    }

    private func contextTile(_ presentation: ActivityTaskRowPresentation?) -> some View {
        let level = presentation?.contextLevel
        let percent = level.map { $0.fraction * 100 } ?? live.contextPercent
        let compacting = presentation?.isCompacting == true
        let used = level?.usedTokens ?? live.context, capacity = level?.capacityTokens ?? live.capacity
        var note: String?
        if live.compactions > 0 { note = historyLabel("liveCompactions", F.count(live.compactions)) }
        else if let used, let capacity, capacity > 0 { note = F.tokens(Double(used)) + " / " + F.tokens(Double(capacity)) }
        return tile(historyLabel("context"), compacting ? L10n.text("activity.compacting_context") : F.percent(percent), note) {
            HistoryGauge(fraction: (percent ?? 0) / 100, tint: (percent ?? 0) >= 85 ? MainPalette.attention : tint)
        }
    }

    private var tokenTile: some View {
        let t = live.turn.tokens
        let share = t.total > 0 ? min(100, Double(live.agentTokens) * 100 / Double(t.total)) : nil
        let note = !subagents.isEmpty ? historyLabel("subagentShare", F.percent(share))
            : t.total > 0 ? historyLabel("hitShort") + " " + F.percent(t.hitPercent) : nil
        return tile(historyLabel("liveTurnTokens"), F.tokens(Double(t.total)), note) {
            HistoryStackBar(parts: [(t.read, HistoryPalette.read), (t.write, HistoryPalette.write), (t.input, HistoryPalette.input), (t.output, HistoryPalette.output)])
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

/// The latest work of a running task, ending now: what ran, how fast it wrote
/// and how full its context was. The window moves with the clock.
struct HistoryLiveChart: View {
    let page: HistoryTaskPage
    let live: HistoryLiveTask
    let now: Int
    let commands: [String: String]
    @State private var hover: Int?

    /// The shortest round window that holds the turn, so a turn that has just
    /// begun fills the chart and a long one shows its last quarter hour.
    static func window(turn: Int, now: Int) -> Int {
        [3, 5, 10].map { $0 * 60_000 }.first { now - turn <= $0 } ?? HistoryLiveTask.window
    }

    var body: some View {
        let window = Self.window(turn: live.turnStart, now: now), start = now - window
        let color = HistoryPalette.service(page.task.provider)
        // The main conversation's own work, also while a subagent is shown below.
        let samples = live.timeline.filter { $0.start <= now && ($0.end >= start || ($0.compactionAt ?? 0) >= start) }
        let lanes = live.lanes.filter { $0.kind != .user && $0.start <= now && ($0.open == true || $0.end >= start) }
        let agents = page.agents.filter { !$0.main && ($0.result == .running || $0.last >= start) && $0.start <= now }
        let rows: [HistoryTracks.Row] = [.model, .tools] + (lanes.contains { $0.kind == .background } ? [.background] : [])
            + (page.agents.isEmpty ? [] : [.agents]) + (samples.isEmpty ? [] : [.speed, .context])
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(historyLabel("liveWindow", HistoryFormat.count(window / 60_000))).font(.system(size: 13.5, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                // The request under the pointer, else the newest one.
                Text((samples.first { $0.number == hover } ?? samples.last).map { HistoryTracks.readout($0) } ?? historyLabel("liveEmpty"))
                    .historyNote().monospacedDigit().lineLimit(1)
            }
            HistoryTracks(rows: rows, start: start, end: now, color: color, lanes: lanes, samples: samples, agents: agents,
                          commands: commands, live: true, heights: (60, 48, 0), hover: $hover)
            FlowRow(spacing: 12) {
                if lanes.contains(where: { $0.kind == .model && $0.firstOutput != nil }) {
                    HistoryLegendItem(color: color, title: historyLabel("waitLegend"))
                }
                if !samples.isEmpty { HistoryLegendItem(color: color, title: historyLabel("speedLegend"), bar: true) }
                if !page.agents.isEmpty { HistoryLegendItem(color: color, title: historyLabel("agentsLiveLegend"), bar: true) }
                HistoryTokenLegend(samples: samples)
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(historyLabel("live"))
    }
}
