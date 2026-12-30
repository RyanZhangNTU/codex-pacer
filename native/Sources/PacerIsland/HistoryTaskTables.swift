import PacerCore
import SwiftUI

extension HistoryTaskSort {
    /// The column that shows what the list is ordered by.
    var column: TaskColumn? {
        switch self {
        case .newest: nil
        case .duration: .time
        case .slowest: .speed
        case .tokens: .tokens
        case .value: .value
        }
    }
}

/// The task list: the running tasks, then those of each day, or all of them
/// in the chosen order.
struct HistoryTaskTables: View {
    @ObservedObject var state: HistoryPageState
    let list: HistoryTaskIndex
    /// At first that of a new window.
    @State private var width: CGFloat = 695

    var body: some View {
        let sort = state.taskQuery.sort
        let running = list.offset == 0 ? list.running : []
        let quota = TaskColumn.quota(for: Set(running.map(\.provider) + list.rows.map(\.provider)))
        let columns = TaskColumn.all(width, sorted: sort.column, quota: quota)
        LazyVStack(alignment: .leading, spacing: 22) {
            // Running tasks stay on top whatever the sort, and refresh as they work.
            if !running.isEmpty { HistoryTasks(state: state, title: historyLabel("runningNow"), tasks: running, columns: columns) }
            if let column = sort.column {
                HistoryTasks(state: state, title: historyLabel("sort." + sort.rawValue), tasks: list.rows, columns: columns, sorted: column)
            } else {
                ForEach(Self.days(list.rows, above: running), id: \.day) { day, rows in
                    HistoryTasks(state: state, title: HistoryTasks.heading(day, reference: state.referenceDate), tasks: rows, columns: columns)
                }
            }
            if list.pages > 1 { pager }
        }
        .id(list.offset)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
    }

    /// Each day's tasks, newest day first, without those in the card above.
    static func days(_ rows: [HistoryTaskRow], above running: [HistoryTaskRow]) -> [(day: Int, rows: [HistoryTaskRow])] {
        let rest = rows.filter { row in !running.contains { $0.id == row.id && $0.day == row.day } }
        return Dictionary(grouping: rest, by: \.day).sorted { $0.key > $1.key }.map { ($0.key, $0.value) }
    }

    private var pager: some View {
        let page = list.offset / HistoryTaskIndex.pageSize + 1
        return HStack(spacing: 8) {
            Spacer(minLength: 0)
            HistoryArrow { state.page(list.offset - HistoryTaskIndex.pageSize) }.disabled(page == 1)
            Text(historyLabel("page", HistoryFormat.count(page), HistoryFormat.count(list.pages)))
                .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
            HistoryArrow(next: true) { state.page(list.offset + HistoryTaskIndex.pageSize) }.disabled(page == list.pages)
        }
    }
}

/// Tasks of a day, of the whole range or running now, as one card. Each row
/// has the numbers it has on Overview.
struct HistoryTasks: View {
    @ObservedObject var state: HistoryPageState
    let title: String
    let tasks: [HistoryTaskRow]
    let columns: [TaskColumn]
    /// The column the tasks are ordered by. They then stand once each, so a
    /// row says its day.
    var sorted: TaskColumn?
    private typealias F = HistoryFormat

    static func heading(_ day: Int, reference: Date?) -> String {
        let date = HistoryFormat.date(day)
        let calendar = Calendar.current
        // Past single-day ranges end at midnight, not at the reference clock.
        let reference = reference ?? Date()
        if calendar.isDate(date, inSameDayAs: reference) { return L10n.text("deepseek.group.today") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: reference),
           calendar.isDate(date, inSameDayAs: yesterday) { return historyLabel("yesterday") }
        return L10n.format(date, .dateTime.year().month().day().weekday())
    }

    var body: some View {
        MainSection(title: title) { TaskColumnNames(columns: columns, sorted: sorted, end: 0) } content: { table }
    }

    var table: some View {
        VStack(spacing: 0) {
            ForEach(tasks.indices, id: \.self) { i in
                if i > 0 { RowDivider(leading: TaskTable.inset + TaskTable.dot + TaskTable.dotGap) }
                let title = Self.title(tasks[i], state)
                HistoryTaskLine(row: tasks[i], title: title, when: when(tasks[i]), places: tasks[i].places(state.choices.names, title: title),
                                columns: columns, sorted: sorted) { state.openTask(tasks[i]) }
            }
        }.mainCardSurface(radius: 14)
    }

    private static func title(_ row: HistoryTaskRow, _ state: HistoryPageState) -> String {
        state.listTitles[row.id] ?? row.project ?? L10n.text("activity.hidden_name")
    }

    private func when(_ row: HistoryTaskRow) -> String {
        sorted == nil ? F.times(row) : F.day(row.start) + " " + F.time(row.start)
    }
}

/// One task of the list: its title and numbers, then when and where it ran and
/// its model.
private struct HistoryTaskLine: View {
    let row: HistoryTaskRow
    let title, when: String
    let places: [TaskPlace]
    let columns: [TaskColumn]
    let sorted: TaskColumn?
    let open: () -> Void
    @State private var hovered = false

    /// A task that simply completed, or runs, has nothing to say about it.
    private var result: String? { row.result == .completed || row.result == .running ? nil : historyLabel(row.result.rawValue) }

    var body: some View {
        let color = HistoryPalette.service(row.provider)
        Button(action: open) {
            HStack(spacing: TaskTable.dotGap) {
                Circle().fill(color).frame(width: TaskTable.dot, height: TaskTable.dot)
                    .overlay { if row.result == .running { HistoryLivePulse(color: color).frame(width: 16, height: 16) } }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(title).font(.system(size: 13))
                        if row.agents > 0 { HistoryAgentCount(count: row.agents) }
                        Spacer(minLength: 0).layoutPriority(-1)
                        TaskCells(columns: columns) { column in
                            Text(number(column)).foregroundStyle(column == sorted ? .primary : .secondary)
                        }.layoutPriority(1)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        note.fixedSize()
                        TaskPlaces(places: places)
                        Spacer(minLength: 0).layoutPriority(-1)
                        if let model = row.modelLabel { TaskModel(name: model, speedMode: row.speedMode, provider: row.provider) }
                    }.font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 12.5)).monospacedDigit().lineLimit(1)
            .padding(.horizontal, TaskTable.inset).padding(.vertical, 9)
            .background(RowHighlight(hovered: hovered))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityLabel(spoken)
    }

    private func number(_ column: TaskColumn) -> String {
        column == .speed ? HistoryFormat.rate(row.rate.median) : column.text(row.usage)
    }

    private var note: Text {
        guard let result else { return Text(when) }
        return Text(when + " · ") + Text(result).foregroundStyle(row.result.color)
    }

    private var spoken: String {
        ([title, row.agents > 0 ? HistoryAgentCount.title(row.agents) : nil, when, result].compactMap { $0 } + places.map(\.name)
            + [row.modelLabel, row.speedMode.name].compactMap { $0 } + columns.map { $0.name + " " + number($0) }).joined(separator: ", ")
    }
}
