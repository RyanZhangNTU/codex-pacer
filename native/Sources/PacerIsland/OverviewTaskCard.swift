import AppKit
import PacerCore
import SwiftUI

// MARK: Time

/// The clock running times count from. It stands still while the window is hidden.
struct OverviewTime {
    var runs = true
    var now: () -> Date = { Date() }
}

/// What a row opens. Closures cannot be compared, so two are equal when the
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
    /// Spoken before the time.
    var name = ""
    var body: some View {
        TimelineView(OverviewTicks(runs: time.runs)) { _ in
            let text = HistoryLiveCard.clock(HistoryLiveCard.ms(time.now()) - HistoryLiveCard.ms(since))
            Text(text).monospacedDigit().accessibilityLabel(name.isEmpty ? text : name + " " + text).lineLimit(1).fixedSize()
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

// MARK: Row

/// A running task: what it does now, what the turn has used and the work
/// beside it. A click opens its page.
struct OverviewTaskRow: View, Equatable {
    let task: OverviewTask
    let icon: OverviewTaskIcon.Value
    let columns: [TaskColumn]
    let time: OverviewTime
    let links: OverviewLinks
    @State private var hovered = false
    private typealias F = HistoryFormat

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.task == b.task && a.icon == b.icon && a.columns == b.columns && a.time.runs == b.time.runs && a.links == b.links
    }

    var body: some View {
        HStack(alignment: .top, spacing: TaskTable.gap) {
            OverviewTaskIcon(value: icon, side: TaskTable.icon).padding(.top, 2)
            VStack(alignment: .leading, spacing: 0) {
                headline
                step.padding(.top, 3)
                if task.state != .unconfirmed, !task.lines.isEmpty { lines.padding(.top, 6) }
            }
        }
        .font(.system(size: 12.5)).lineLimit(1)
        .padding(.horizontal, TaskTable.inset).padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RowHighlight(tint: task.state == .waiting ? MainPalette.attention : nil, hovered: hovered && links.task != nil))
        .contentShape(Rectangle())
        .onTapGesture { links.task?() }
        .onHover { hovered = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(task.title)
    }

    // MARK: First line

    private var headline: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(task.title).font(.system(size: 13.5, weight: .semibold))
            Spacer(minLength: 0).layoutPriority(-1)
            if task.state != .unconfirmed {
                TaskCells(columns: columns) { column in
                    switch column {
                    case .turn: if let start = task.turnStart { OverviewClock(since: start, time: time, name: column.name) }
                    case .quota where task.usage == nil: column.cell(task.cost ?? "")
                    // A speed that is no longer live reads fainter.
                    case .speed: column.cell(task.rate.map { F.rate($0) } ?? "").foregroundStyle(task.rateIsFresh ? .primary : .secondary)
                    default: column.cell(column.text(task.usage))
                    }
                }.layoutPriority(1)
                OverviewChatButton(open: links.chat).frame(width: TaskTable.button - 10, height: 18)
            }
        }
    }

    /// Its project, where it runs and its model.
    private var place: String { [task.project, task.source, [task.model, task.effort].compactMap { $0 }.joined(separator: " ")].compactMap { $0 }.joined(separator: " · ") }

    /// What it does now, the command in full as far as it fits.
    private var step: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(task.step.text).foregroundStyle(task.state == .waiting ? MainPalette.attention : .secondary).fixedSize()
            if let command = task.step.command { Text(command).font(.system(size: 11.5, design: .monospaced)) }
            if task.step.others > 0 { Text("+" + F.count(task.step.others)).foregroundStyle(.secondary).fixedSize() }
            if let since = task.step.since, task.state != .unconfirmed { OverviewClock(since: since, time: time).foregroundStyle(.secondary) }
            Spacer(minLength: 16).layoutPriority(-1)
            // The command goes first; the place keeps some room.
            Text(place).font(.system(size: 11.5)).foregroundStyle(.secondary).frame(minWidth: 110, alignment: .trailing).layoutPriority(-0.5)
                .padding(.trailing, TaskTable.button)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Beside the conversation

    private var lines: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(task.lines) { OverviewTaskLine(line: $0, provider: task.provider, columns: columns, time: time) }
            if task.hiddenRunning > 0 || task.finished > 0 {
                Text([task.hiddenRunning > 0 ? historyLabel("agentsRunningMore", F.count(task.hiddenRunning)) : nil,
                      task.finished > 0 ? historyLabel("agentsMore", F.count(task.finished)) : nil].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.leading, 13).frame(height: 22)
            }
        }
    }
}

/// Opens the conversation, at the end of a row.
struct OverviewChatButton: View {
    let open: (() -> Void)?
    @State private var hovered = false
    var body: some View {
        if let open {
            Button(action: open) {
                Image(systemName: "arrow.up.forward.app").font(.system(size: 12.5)).foregroundStyle(hovered ? .primary : .secondary)
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }.buttonStyle(.plain).onHover { hovered = $0 }.help(L10n.text("common.open_chat")).accessibilityLabel(L10n.text("common.open_chat"))
        } else { Color.clear }
    }
}

/// A subagent, a run given to Codex or a background job of a task, with its
/// numbers in the task's columns.
struct OverviewTaskLine: View {
    let line: OverviewTask.Line
    let provider: AgentProvider
    let columns: [TaskColumn]
    let time: OverviewTime

    private var title: some View {
        Text(line.title).font(.system(size: line.kind == .job ? 11.5 : 12, design: line.kind == .job ? .monospaced : .default))
            .truncationMode(line.kind == .job ? .middle : .tail)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(HistoryPalette.service(line.kind == .codex ? .codex : provider)).frame(width: 5, height: 5).opacity(line.kind == .job ? 0.45 : 1)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            if let status = line.status, line.needsUser {
                title
                Text(status).foregroundStyle(MainPalette.attention).fixedSize()
            } else if let status = line.status {
                // What it does goes first when its name needs the room.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) { title; Text(status).foregroundStyle(.secondary) }
                    title
                }
            } else { title }
            // A job has only its time, so its command takes the row.
            if line.kind == .job, let since = line.since { OverviewClock(since: since, time: time).foregroundStyle(.secondary) }
            Spacer(minLength: 0).layoutPriority(-1)
            if line.kind != .job {
                TaskCells(columns: columns) { column in
                    switch column {
                    case .turn: if let since = line.since { OverviewClock(since: since, time: time) }
                    case .speed: column.cell(line.rate.map { HistoryFormat.rate($0) } ?? "")
                    default: column.cell(column.text(line.usage))
                    }
                }.foregroundStyle(.secondary).layoutPriority(1)
            }
        }
        .padding(.trailing, TaskTable.button)
        .font(.system(size: 12))
        .frame(height: 22)
        .accessibilityElement(children: .combine)
    }
}
