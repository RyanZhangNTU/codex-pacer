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
    /// The pages of its Codex runs, by their line.
    var runs: [String: () -> Void] = [:]
    static func == (a: Self, b: Self) -> Bool { (a.task == nil) == (b.task == nil) && (a.chat == nil) == (b.chat == nil) && a.runs.keys == b.runs.keys }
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

/// A running task as the island shows it, with more numbers: its name and what
/// the turn has used, then its state, where it runs and its model. Below stand
/// the command it runs and, on a line from its icon, the agents that work for
/// it. A click opens its page, or that of the Codex run under the pointer.
struct OverviewTaskRow: View, Equatable {
    let task: OverviewTask
    let icon: OverviewTaskIcon.Value
    /// Of its Codex runs, by their line.
    var icons: [String: OverviewTaskIcon.Value] = [:]
    let columns: [TaskColumn]
    let time: OverviewTime
    let links: OverviewLinks
    @State private var hovered = false
    @State private var hoveredRun: String?
    private typealias F = HistoryFormat

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.task == b.task && a.icon == b.icon && a.icons == b.icons && a.columns == b.columns && a.time.runs == b.time.runs && a.links == b.links
    }

    var body: some View {
        HStack(alignment: .top, spacing: TaskTable.gap) {
            OverviewTaskIcon(value: icon, side: TaskTable.icon).padding(.top, 2)
            VStack(alignment: .leading, spacing: 0) {
                headline
                VStack(alignment: .leading, spacing: 5) {
                    state
                    if let command = task.step.command ?? task.lastCommand {
                        let ended = task.step.command == nil
                        HStack(spacing: 6) {
                            Text(command).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(task.state == .waiting ? .primary : .secondary)
                            if !ended { OverviewOthers(count: task.step.others).font(.system(size: 11.5)) }
                        }.opacity(ended ? 0.75 : 1).accessibilityHidden(ended)
                    }
                    if known { ForEach(Array(task.jobs.enumerated()), id: \.offset) { OverviewStepText(step: $1, time: time) } }
                }
                .font(.system(size: 12.5)).padding(.top, 5).padding(.trailing, TaskTable.button)
                if known {
                    ForEach(task.branches) { branch in
                        OverviewBranch(branch: branch, provider: task.provider, icons: icons, columns: columns, time: time, open: links.runs, hovered: $hoveredRun)
                            .padding(.top, 14)
                    }
                }
            }
            .background(alignment: .topLeading) {
                if known, !task.branches.isEmpty {
                    Capsule().fill(Color.primary.opacity(0.12)).frame(width: 1.5).padding(.top, TaskTable.icon + 10)
                        .offset(x: -(TaskTable.gap + TaskTable.icon / 2) - 0.75)
                }
            }
        }
        .lineLimit(1)
        .padding(.horizontal, TaskTable.inset).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RowHighlight(tint: task.state == .waiting ? MainPalette.attention : nil, hovered: hovered && !overRun && links.task != nil))
        .contentShape(Rectangle())
        .onTapGesture { links.task?() }
        .onHover { hovered = $0; if !$0 { hoveredRun = nil } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(task.title)
    }

    private var known: Bool { task.state != .unconfirmed }
    /// A run that ends under the pointer takes its line along.
    private var overRun: Bool { hoveredRun.map { links.runs[$0] != nil } ?? false }

    /// The name has two lines, as the numbers leave it little room in a narrow window.
    private var headline: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(task.title).font(.system(size: 13.5, weight: .semibold)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0).layoutPriority(-1)
            if known {
                TaskCells(columns: columns) { column in
                    switch column {
                    case .turn: if let start = task.turnStart { OverviewClock(since: start, time: time, name: column.name) }
                    case .quota where task.usage == nil, .mixedQuota where task.usage == nil: column.cell(task.cost ?? "")
                    case .credits where task.usage == nil: column.cell(String((task.cost ?? "").prefix { !$0.isWhitespace }))
                    // A speed that is no longer live reads fainter.
                    case .speed: column.cell(task.rate.map { F.rate($0) } ?? "").foregroundStyle(task.rateIsFresh ? .primary : .secondary)
                    default: column.cell(column.text(task.usage))
                    }
                }.font(.system(size: 12.5, weight: .medium)).layoutPriority(1)
                OverviewChatButton(open: links.chat).frame(width: TaskTable.button - 10, height: 18)
            }
        }
    }

    /// What it does now and where, and its model under its speed.
    private var state: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            ZStack(alignment: .leadingFirstTextBaseline) {
                OverviewStepState.room
                OverviewStepState(step: task.step, color: task.state == .waiting ? MainPalette.attention : .primary, time: known ? time : nil)
            }
            TaskPlaces(places: task.places).font(.system(size: 11.5))
            Spacer(minLength: 0).layoutPriority(-1)
            TaskModel(name: task.model, effort: task.effort, speedMode: task.speedMode, provider: task.provider)
        }
    }
}

/// How many more calls run at the same time.
struct OverviewOthers: View {
    let count: Int
    var body: some View { if count > 0 { Text("+" + HistoryFormat.count(count)).foregroundStyle(.secondary).fixedSize() } }
}

/// What a task or an agent of it does now, and for how long. The command
/// follows the time, which would read like a part of it at its end.
struct OverviewStepState: View {
    let step: OverviewTask.Step
    let color: Color
    let time: OverviewTime?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(step.text).foregroundStyle(color)
            if step.command == nil { OverviewOthers(count: step.others) }
            if let since = step.since, let time { OverviewClock(since: since, time: time).foregroundStyle(.secondary) }
        }.fixedSize()
    }

    /// The room of a usual state, so that what stands after it stays in place
    /// while the state changes.
    static var room: some View {
        HStack(spacing: 6) {
            Text(["overview.runs_command", "activity.tool", "subagent.waiting_parent"].map { L10n.text($0) }.max { $0.count < $1.count } ?? "")
            Text("0:00").monospacedDigit()
        }.fixedSize().hidden().accessibilityHidden(true)
    }
}

/// On one gray line, what an agent does now or a job in the background.
struct OverviewStepText: View {
    let step: OverviewTask.Step
    var needsUser = false
    let time: OverviewTime

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            OverviewStepState(step: step, color: needsUser ? MainPalette.attention : .secondary, time: time)
            if let command = step.command {
                Text(command).font(.system(size: 11.5, design: .monospaced))
                OverviewOthers(count: step.others)
            }
        }
        .foregroundStyle(.secondary).accessibilityElement(children: .combine)
    }
}

/// The agents of one kind that work for a task: each one that runs with its
/// numbers in the task's columns, and what the others used.
struct OverviewBranch: View {
    let branch: OverviewTask.Branch
    let provider: AgentProvider
    let icons: [String: OverviewTaskIcon.Value]
    let columns: [TaskColumn]
    let time: OverviewTime
    /// Opens the page of a run.
    var open: [String: () -> Void] = [:]
    @Binding var hovered: String?
    static let icon: CGFloat = 20, gap: CGFloat = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(branch.kind.name).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                if branch.lines.isEmpty { rest }
            }
            .font(.system(size: 11.5))
            if !branch.lines.isEmpty {
                VStack(alignment: .leading, spacing: 0) { ForEach(branch.lines, content: line) }.padding(.top, 5)
                rest.font(.system(size: 11.5)).padding(.leading, Self.icon + Self.gap).padding(.top, 5)
            }
        }
        .foregroundStyle(.secondary).padding(.trailing, TaskTable.button)
    }

    private func line(_ line: OverviewTask.Line) -> some View {
        let open = open[line.id], provider = branch.kind == .codex ? .codex : provider
        return HStack(spacing: Self.gap) {
            Group {
                if let icon = icons[line.id] { OverviewTaskIcon(value: icon, side: Self.icon) }
                else { Circle().fill(HistoryPalette.service(provider)).frame(width: 6, height: 6) }
            }.frame(width: Self.icon, height: Self.icon)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(line.title).font(.system(size: 12.5)).foregroundStyle(.primary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0).layoutPriority(-1)
                    TaskCells(columns: columns) { column in
                        switch column {
                        case .turn: if let since = line.since { OverviewClock(since: since, time: time, name: column.name) }
                        case .speed: column.cell(line.rate.map { HistoryFormat.rate($0) } ?? "")
                        default: column.cell(column.text(line.usage))
                        }
                    }.font(.system(size: 12)).layoutPriority(1)
                }
                if line.step != nil || line.model != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        if let step = line.step { OverviewStepText(step: step, needsUser: line.needsUser, time: time) }
                        Spacer(minLength: 0).layoutPriority(-1)
                        if let model = line.model { TaskModel(name: model, effort: line.effort, speedMode: line.speedMode, provider: provider) }
                    }.font(.system(size: 11.5))
                }
            }
        }
        .padding(.vertical, 5)
        .background { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(open != nil && hovered == line.id ? 0.05 : 0)).padding(.horizontal, -6) }
        .contentShape(Rectangle())
        .onHover { inside in
            guard open != nil else { return }
            if inside { hovered = line.id } else if hovered == line.id { hovered = nil }
        }
        .gesture(TapGesture().onEnded { open?() }, isEnabled: open != nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(open == nil ? [] : .isButton)
        .accessibilityAction { open?() }
    }

    @ViewBuilder private var rest: some View {
        if let text = branch.rest {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(text)
                Spacer(minLength: 0).layoutPriority(-1)
                if let usage = branch.restUsage { TaskCells(columns: columns) { column in column.cell(column.text(usage)) }.font(.system(size: 12)).layoutPriority(1) }
            }
            .accessibilityElement(children: .combine)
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
