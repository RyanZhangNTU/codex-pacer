import AppKit
import PacerCore
import SwiftUI

// MARK: Time

/// The clock running times count from. It stands still while the window is hidden.
struct OverviewTime {
    var runs = true
    var now: () -> Date = { Date() }
}

/// What a card opens. Closures cannot be compared, so two are equal when the
/// same ones are there.
struct OverviewLinks: Equatable {
    var task, chat: (() -> Void)?
    static func == (a: Self, b: Self) -> Bool { (a.task == nil) == (b.task == nil) && (a.chat == nil) == (b.chat == nil) }
}

/// Whole steps of the clock, so everything that counts moves together.
struct OverviewTicks: TimelineSchedule {
    var step: TimeInterval = 1
    let runs: Bool
    func entries(from start: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
        guard runs else { return AnyIterator([start].makeIterator()) }
        var next = (start.timeIntervalSinceReferenceDate / step).rounded(.down) * step
        return AnyIterator { defer { next += step }; return Date(timeIntervalSinceReferenceDate: next) }
    }
}

struct OverviewClock: View {
    let since: Date
    let time: OverviewTime
    var text: (String) -> String = { $0 }
    var body: some View {
        TimelineView(OverviewTicks(runs: time.runs)) { _ in
            Text(text(HistoryLiveCard.clock(HistoryLiveCard.ms(time.now()) - HistoryLiveCard.ms(since))))
                .monospacedDigit().lineLimit(1).fixedSize()
        }
    }
}

// MARK: Icon

/// A task's icon as the island draws it: its stage, estimate and context level.
struct OverviewTaskIcon: View {
    struct Value: Equatable {
        let id: String
        var ring: TaskProgressRing?
        let face: TaskStatusIconNSView.Face
        var context: Double?
        var compactingSince: Date?
        let dark, light: Color
        var pulses = false

        init(_ row: ActivityTaskRowPresentation) {
            id = row.activity.id
            ring = row.progressRing
            face = TaskRowView.face(row)
            context = row.contextLevel?.fraction
            compactingSince = row.compactingSince
            dark = TaskRowView.color(row, palette: .init(isLight: false))
            light = TaskRowView.color(row, palette: .init(isLight: true))
            pulses = row.activity.provider == .codex
        }
        /// An ending is colored until it is read, as on the island.
        init(_ item: OverviewEnding) {
            func color(_ palette: PacerPalette) -> Color {
                guard item.unread else { return palette.secondary }
                return switch item.symbol {
                case .completed: item.provider.shade(light: palette.isLight)
                case .failed: palette.danger
                case .interrupted: palette.paused
                default: palette.secondary
                }
            }
            id = item.id
            face = item.symbol == .unknown ? .plain(.unknown) : .solid(item.symbol, read: !item.unread)
            dark = color(.init(isLight: false))
            light = color(.init(isLight: true))
        }
    }
    let value: Value
    let side: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let full = TaskStatusIconNSView.diameter
        TaskStatusIconView(id: value.id, ring: value.ring, face: value.face, contextFraction: value.context,
                           compactingSince: value.compactingSince, color: scheme == .light ? value.light : value.dark,
                           animates: !reduceMotion, completionPulseOnly: value.pulses)
            .environment(\.pacerPreviewPalette, .init(isLight: scheme == .light))
            .frame(width: full, height: full)
            .scaleEffect(side / full).frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

// MARK: Card

/// A running task: what it does now and for how long, its last minutes, the
/// turn's numbers and the work beside it. A click opens its page.
struct OverviewTaskCard: View, Equatable {
    let task: OverviewTask
    let icon: OverviewTaskIcon.Value
    /// What History has of the task.
    var page: HistoryTaskPage?
    /// History has not answered yet, so the chart's place stays free.
    var pending = false
    let time: OverviewTime
    let links: OverviewLinks
    @State private var hovered = false
    private typealias F = HistoryFormat

    /// The page is read again with every write, which its time stamp tells.
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.task == b.task && a.icon == b.icon && a.page?.live?.at == b.page?.live?.at && a.pending == b.pending
            && a.time.runs == b.time.runs && a.links == b.links
    }

    private var tint: Color { HistoryPalette.service(task.provider) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            header
            if task.state != .unconfirmed {
                if let page, page.live != nil {
                    HStack(alignment: .top, spacing: 20) {
                        OverviewStrip(page: page, time: time).frame(maxWidth: .infinity)
                        numbers.frame(width: 200)
                    }
                } else if pending {
                    Color.clear.frame(height: OverviewStrip.height)
                } else if !facts.isEmpty {
                    HStack(spacing: 20) {
                        ForEach(facts.indices, id: \.self) { i in
                            HStack(spacing: 6) { Text(facts[i].label).foregroundStyle(.secondary); facts[i].value }
                        }
                    }.padding(.leading, 40)
                }
                if !task.lines.isEmpty { lines }
            }
        }
        .font(.system(size: 12)).monospacedDigit().lineLimit(1)
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(hovered && links.task != nil ? 0.03 : 0), in: shape)
        .mainCardSurface(radius: 14)
        .overlay { if task.state == .waiting { shape.strokeBorder(MainPalette.attention.opacity(0.45)) } }
        .contentShape(shape)
        .onTapGesture { links.task?() }
        .onHover { hovered = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(task.title)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            OverviewTaskIcon(value: icon, side: 30)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(task.title).font(.system(size: 13.5, weight: .semibold)).truncationMode(.tail)
                    if !place.isEmpty { Text(place).font(.system(size: 11.5)).foregroundStyle(.secondary).truncationMode(.middle) }
                    // When both are long, the title and the place share the line evenly.
                    Spacer(minLength: 4).layoutPriority(-1)
                    if let percent = task.percent { Text(F.percent(Double(percent))).font(.system(size: 12.5, weight: .semibold)).fixedSize() }
                    if let start = task.turnStart, task.state != .unconfirmed {
                        OverviewClock(since: start, time: time) { historyLabel("liveTurn", $0) }.foregroundStyle(.secondary)
                    }
                }
                step
            }
            if links.chat != nil || links.task != nil {
                HStack(spacing: 8) {
                    if let open = links.chat { Button(L10n.text("common.open_chat"), action: open).buttonStyle(.main).fixedSize() }
                    if let open = links.task {
                        Button(action: open) {
                            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
                                .frame(width: 12, height: 24).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(L10n.text("main.overview.details"))
                    }
                }.padding(.leading, 4)
            }
        }
    }

    /// Its project and where it runs.
    private var place: String { [task.project, task.source].compactMap { $0 }.joined(separator: " · ") }

    /// What it does now, the command in full as far as it fits.
    private var step: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(task.step.text).foregroundStyle(task.state == .waiting ? MainPalette.attention : .secondary).fixedSize()
            if let command = task.step.command {
                Text(command).font(.system(size: 11.5, design: .monospaced)).truncationMode(.tail)
            }
            if task.step.others > 0 { Text("+" + F.count(task.step.others)).foregroundStyle(.secondary).fixedSize() }
            if let since = task.step.since, task.state != .unconfirmed { OverviewClock(since: since, time: time).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Numbers

    private struct Fact {
        let label: String
        let value: Text
        var note: String?
    }
    private var model: Fact {
        Fact(label: historyLabel("model"), value: Text([task.model, task.effort].compactMap { $0 }.joined(separator: " ")))
    }
    private var speed: Fact? {
        task.rate.map { rate in
            // A number that is no longer live reads fainter.
            Fact(label: historyLabel("speed"), value: Text(F.rate(rate)).foregroundStyle(task.rateIsFresh ? .primary : .secondary))
        }
    }
    private var context: Fact? {
        task.context.map { level in
            let used = level.used.flatMap { used in level.capacity.map { F.tokens(Double(used)) + " / " + F.tokens(Double($0)) } }
            return Fact(label: historyLabel("context"), value: Text(F.percent((level.fraction * 100).rounded())), note: used)
        }
    }
    /// All there is for a task History has no records of.
    private var facts: [Fact] {
        [model, speed, context, task.cost.map { Fact(label: historyLabel("liveTurnCost"), value: Text($0)) }].compactMap { $0 }
    }
    private var numbers: some View {
        let turn = task.turn, none = Text("—").foregroundStyle(.secondary)
        let amount: Fact = if let cny = turn?.cny { .init(label: historyLabel("liveTurnCost"), value: Text(F.money(cny))) }
            else if let credits = turn?.credits { .init(label: historyLabel("liveTurnCredits"), value: Text(F.number(credits, 2))) }
            else { .init(label: historyLabel("value"), value: turn?.dollars.map { Text(F.dollars($0)) } ?? none) }
        let rows = [
            model,
            speed ?? .init(label: historyLabel("speed"), value: none),
            context ?? .init(label: historyLabel("context"), value: none),
            .init(label: historyLabel("liveTurnTokens"), value: turn.map { Text(F.tokens(Double($0.tokens))) } ?? none,
                  note: turn?.hit.map { L10n.text("overview.hit", F.percent($0 < 100 ? min(99, $0.rounded()) : 100)) }),
            amount
        ]
        return VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { i in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(rows[i].label).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize()
                    Spacer(minLength: 4)
                    if let note = rows[i].note { Text(note).font(.system(size: 11)).foregroundStyle(.secondary) }
                    rows[i].value.fontWeight(.medium).layoutPriority(1)
                }
                .frame(height: OverviewStrip.height / CGFloat(rows.count))
                .accessibilityElement(children: .combine)
            }
        }
    }

    // MARK: Beside the conversation

    private var lines: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(MainPalette.separator).frame(height: 1).padding(.bottom, 5)
            ForEach(task.lines) { OverviewTaskLine(line: $0, provider: task.provider, time: time) }
            if task.hiddenRunning > 0 || task.finished > 0 {
                Text([task.hiddenRunning > 0 ? historyLabel("agentsRunningMore", F.count(task.hiddenRunning)) : nil,
                      task.finished > 0 ? historyLabel("agentsMore", F.count(task.finished)) : nil].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.leading, 24).frame(height: 24)
            }
        }
    }
}

/// A subagent, a run given to Codex or a background job of a task.
struct OverviewTaskLine: View {
    let line: OverviewTask.Line
    let provider: AgentProvider
    let time: OverviewTime

    var body: some View {
        HStack(spacing: 8) {
            icon.frame(width: 16)
            HStack(spacing: 6) {
                Text(line.title).font(.system(size: line.kind == .job ? 11.5 : 12, design: line.kind == .job ? .monospaced : .default))
                    .truncationMode(line.kind == .job ? .middle : .tail)
                if let tag = line.tag, !tag.isEmpty { HistoryAgentTag(text: tag) }
            }
            Spacer(minLength: 8)
            // A command has no model and takes its place.
            if line.kind != .job { Text(line.model ?? "").foregroundStyle(.secondary).frame(width: 116, alignment: .leading) }
            Group {
                if let status = line.status { Text(status).foregroundStyle(line.needsUser ? MainPalette.attention : .secondary) }
                else if let rate = line.rate { Text(HistoryFormat.rate(rate)) }
                else { Text("") }
            }.frame(width: 116, alignment: .leading)
            Text(line.tokens.map { HistoryFormat.tokens(Double($0)) } ?? "").foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
            Group {
                if let since = line.since { OverviewClock(since: since, time: time) } else { Text("") }
            }.frame(width: 52, alignment: .trailing)
        }
        .frame(height: 24)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var icon: some View {
        switch line.kind {
        case .subagent: Circle().fill(HistoryPalette.service(provider)).frame(width: 6, height: 6)
        case .codex: ProviderAppIcon(provider: .codex, size: 13)
        case .job: Image(systemName: "clock.arrow.circlepath").font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

// MARK: Last minutes

/// The last minutes of a task, ending now: its requests, its calls and how
/// fast it wrote. The one under the pointer is described below the rows.
struct OverviewStrip: View {
    let page: HistoryTaskPage
    let time: OverviewTime
    @State private var hover: Int?
    @State private var width: CGFloat = 400
    private static let rows: [HistoryTracks.Row] = [.model, .tools, .speed]
    private static let heights: (CGFloat, CGFloat, CGFloat) = (50, 0, 0)
    static let height = (HistoryTracks.bands(rows, agents: 0, heights: heights, metrics: .card).last?.bottom ?? 0) + HistoryTracks.Metrics.card.times

    /// A step moves the rows by about two points.
    static func step(window: Int, width: CGFloat) -> TimeInterval {
        max(1, (Double(window) / 1000 / Double(max(1, width)) * 2).rounded())
    }

    var body: some View {
        let turn = page.live?.turnStart ?? page.task.start
        let window = HistoryLiveChart.window(turn: turn, now: HistoryLiveCard.ms(time.now()))
        TimelineView(OverviewTicks(step: Self.step(window: window, width: width), runs: time.runs)) { _ in
            let now = HistoryLiveCard.ms(time.now()), window = HistoryLiveChart.window(turn: turn, now: now), start = now - window
            let lanes = page.live?.lanes ?? [], samples = page.live?.timeline ?? []
            HistoryTracks(rows: Self.rows, start: start, end: now, color: HistoryPalette.service(page.task.provider),
                          lanes: lanes.filter { [.model, .tool].contains($0.kind) && $0.start <= now && ($0.open == true || $0.end >= start) },
                          samples: samples.filter { $0.start <= now && $0.end >= start }, agents: [], live: true,
                          heights: Self.heights, metrics: .card, hover: $hover)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityElement(children: .ignore).accessibilityLabel(historyLabel("live"))
    }
}
