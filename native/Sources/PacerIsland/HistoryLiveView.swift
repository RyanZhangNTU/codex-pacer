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

/// What a running task does now and its turn so far, at the top of its page.
/// The step, live speed, turn time and estimate come from the task's row on
/// the island while it has one; History supplies the rest.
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
            guard page.task.origin == .delegated else { return model.activities.compactMap(HistoryLiveCandidate.init) }
            // History knows the root, but the run's line gets its readings from the reviewer.
            return model.taskGroups.flatMap(\.delegations).compactMap { run in
                guard run.isCodexReviewRun, let root = run.codexDelegation?.rootThread else { return HistoryLiveCandidate(run) }
                return .init(provider: run.provider, thread: root, id: run.id, remote: run.sourceHostID != nil)
            }
        }
        var body: some View {
            let candidates = candidates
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
        state.live.commands[work.id].map(OverviewTask.command) ?? work.tool.map(OverviewTask.tool) ?? "—"
    }

    /// What it does now, as Overview says it.
    private func step(_ presentation: ActivityTaskRowPresentation?) -> OverviewTask.Step {
        guard let presentation else { return .init(page, live: live, commands: state.live.commands) }
        var detail = HistoryLiveDetail()
        detail.commands = state.live.commands
        return OverviewTask(presentation, page: page, detail: detail).step
    }

    @ViewBuilder private func content(_ now: Date, _ presentation: ActivityTaskRowPresentation?) -> some View {
        let at = Self.ms(now)
        HistoryCard {
            header(presentation, at: at).accessibilityElement(children: .combine)
            HistoryNumbers(items: numbers(presentation, at: at)).padding(.top, 2)
            HistoryLiveChart(page: page, live: live, now: at, commands: state.live.commands).padding(.top, 6)
            // The line at the top names a call that runs alone.
            if live.open.count > 1 || live.open.contains(where: \.background) { openWork(at) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(historyLabel("live"))
    }

    private func header(_ presentation: ActivityTaskRowPresentation?, at: Int) -> some View {
        let step = step(presentation), waiting = presentation?.attention != nil || presentation?.phase == .waitingForInput
        let quiet = at - max(live.lastEvent, presentation?.activity.lastObserved.map(Self.ms) ?? 0)
        return HStack(spacing: 8) {
            HistoryLivePulse(color: tint).frame(width: 15, height: 15).accessibilityHidden(true)
            Text(step.text).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(waiting ? MainPalette.attention : .primary).fixedSize()
            if step.command == nil { OverviewOthers(count: step.others) }
            if let since = step.since { Text(Self.clock(at - Self.ms(since))).foregroundStyle(.secondary).fixedSize() }
            if let command = step.command {
                Text(command).font(.system(size: 12, design: .monospaced))
                OverviewOthers(count: step.others)
            }
            Spacer(minLength: 8)
            // A long step is normal; only say so once nothing has arrived for a while.
            if quiet >= 15_000, step.since == nil { Text(historyLabel("liveQuiet", F.duration(quiet / 1000 * 1000))).historyNote().fixedSize() }
            if let ring = presentation?.progressRing, let percent = ring.percent {
                HistoryLiveRing(fraction: ring.fraction, tint: tint)
                Text(F.percent(Double(percent))).font(.system(size: 12.5, weight: .semibold)).fixedSize()
            }
        }.lineLimit(1)
    }

    /// The turn so far, in the order of the task tables, and the context.
    private func numbers(_ presentation: ActivityTaskRowPresentation?, at: Int) -> [HistoryNumbers.Item] {
        let turn = live.turn, start = presentation?.activity.turnStartedAt.map(Self.ms) ?? live.turnStart
        let fresh = presentation?.rate.flatMap { $0.isFresh ? $0.value : nil }
        let level = presentation?.contextLevel, compacting = presentation?.isCompacting == true
        let used = level?.usedTokens ?? live.context, capacity = level?.capacityTokens ?? live.capacity
        let room = used.flatMap { used in capacity.map { F.tokens(Double(used)) + " / " + F.tokens(Double($0)) } }
        return [
            .init(name: TaskColumn.turn.name, value: Self.clock(at - start), help: TaskColumn.turn.help),
            .init(name: historyLabel("tokens"), value: F.tokens(Double(turn.tokens.total))),
            .init(name: historyLabel("value"), value: F.dollars(turn.apiDollars), help: TaskColumn.value.help),
            HistoryTaskView.quota(turn),
            .init(name: historyLabel("speed"), value: F.rate(fresh ?? live.rate), faint: fresh == nil),
            .init(name: historyLabel("context"), value: compacting ? L10n.text("activity.compacting_context") : F.percent(level.map { $0.fraction * 100 } ?? live.contextPercent),
                  note: compacting ? nil : room)
        ]
    }

    private func openWork(_ at: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(live.open.suffix(5), id: \.id) { work in
                RowDivider(leading: 0)
                HStack(spacing: 8) {
                    Text(name(work)).font(.system(size: 11.5, design: .monospaced)).truncationMode(.middle)
                    if work.background { Text(historyLabel("background")).foregroundStyle(.secondary).fixedSize() }
                    Spacer(minLength: 12)
                    Text(Self.clock(at - work.start)).foregroundStyle(.secondary).fixedSize()
                }.historyTableRow().frame(height: 32)
            }
        }.padding(.bottom, -8)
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
                Text(historyLabel("liveWindow", HistoryFormat.count(window / 60_000))).font(.system(size: 12)).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                // How fast it spends, once the turn is longer than the window.
                if now - live.turnStart > window, let spent = live.recent.apiDollars, spent > 0 {
                    Text(HistoryFormat.dollars(spent)).font(.system(size: 12, weight: .semibold)).help(historyLabel("value"))
                }
                Spacer()
                // The request under the pointer, else the newest one.
                Text((samples.first { $0.number == hover } ?? samples.last).map { HistoryTracks.readout($0) } ?? historyLabel("liveEmpty"))
                    .historyNote().monospacedDigit().lineLimit(1)
            }
            HistoryTracks(rows: rows, start: start, end: now, color: color, lanes: lanes, samples: samples, agents: agents,
                          commands: commands, live: true, heights: (60, 48, 0), hover: $hover)
            FlowRow(spacing: 12) {
                if lanes.contains(where: { $0.kind == .model && $0.firstOutput != nil }) {
                    HistoryLegendItem(color: color.opacity(0.45), title: historyLabel("firstShort"))
                }
                if samples.contains(where: { $0.trend != nil }) { HistoryLegendItem(color: color, title: historyLabel("median"), bar: true) }
                HistoryTokenLegend(samples: samples)
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(historyLabel("live"))
    }
}
