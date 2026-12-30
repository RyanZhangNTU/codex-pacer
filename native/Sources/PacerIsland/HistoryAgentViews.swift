import SwiftUI
import PacerCore

/// The island's two-person glyph with a task's subagent count.
struct HistoryAgentCount: View {
    let count: Int
    static func title(_ count: Int) -> String {
        historyLabel(count == 1 ? "subagentTotalOne" : "subagentTotal", HistoryFormat.count(count))
    }
    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "person.2").font(.system(size: 9.5, weight: .semibold))
            Text(HistoryFormat.count(count)).font(.system(size: 11))
        }
        .foregroundStyle(.secondary).fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.title(count))
    }
}

/// What to call a task's conversations: the name Claude Code or Codex gave a
/// subagent, else its place in the order the subagents started.
struct HistoryAgentNames {
    let agents: [HistoryAgent]
    let names: [String: HistoryAgentName]
    private typealias F = HistoryFormat

    func title(_ agent: HistoryAgent) -> String {
        if agent.main { return historyLabel("mainAgent") }
        if let title = names[agent.id]?.title { return title }
        let index = agents.filter { !$0.main }.firstIndex { $0.id == agent.id } ?? 0
        return historyLabel("agentFallback", F.count(index + 1))
    }
    func tag(_ agent: HistoryAgent) -> String? { agent.main ? nil : names[agent.id]?.type }
    /// "20:43–21:49", or "22:48 · 52 seconds" for a short run.
    func when(_ agent: HistoryAgent) -> String {
        agent.last - agent.start < 120_000 ? F.time(agent.start) + " · " + F.duration(agent.last - agent.start)
            : F.time(agent.start) + "–" + F.time(agent.last)
    }
    /// "Explore · 20:06–20:13 · Opus 5.5", beside the menu of a shown subagent.
    func note(_ agent: HistoryAgent, provider: AgentProvider) -> String {
        [tag(agent), when(agent), agent.model.map { ModelDisplay.name($0, provider: provider) }].compactMap { $0 }.joined(separator: " · ")
    }

    /// Rows for the stacked bars: a subagent takes the first row free when it
    /// starts. Bars beyond the last row share it.
    static func slots(_ agents: [HistoryAgent], rows: Int) -> [String: Int] {
        var ends: [Int] = [], slots: [String: Int] = [:]
        for agent in agents where !agent.main {
            let row = ends.firstIndex { $0 <= agent.start } ?? (ends.count < rows ? ends.count : rows - 1)
            if row < ends.count { ends[row] = max(ends[row], agent.last) } else { ends.append(agent.last) }
            slots[agent.id] = row
        }
        return slots
    }
}

/// Each conversation of the task with its own numbers: the main one, those at
/// work, then the ones that used the most. A click shows that conversation's
/// work in the timeline, request card and tool table.
struct HistoryAgentsCard: View {
    let page: HistoryTaskPage
    let names: HistoryAgentNames
    let pick: (String?) -> Void
    @State private var expanded = false
    private static let limit = 9

    static func order(_ agents: [HistoryAgent]) -> [HistoryAgent] {
        func rank(_ a: HistoryAgent) -> Int { a.main ? 0 : a.result == .running ? 1 : 2 }
        return agents.enumerated().sorted { x, y in
            let a = x.element, b = y.element
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            if rank(a) == 2, a.usage?.apiDollars != b.usage?.apiDollars { return (a.usage?.apiDollars ?? -1) > (b.usage?.apiDollars ?? -1) }
            return x.offset < y.offset
        }.map(\.element)
    }

    var body: some View {
        let all = Self.order(page.agents), count = page.agents.filter { !$0.main }.count
        // The one shown below stays in the list.
        let shown = expanded || all.count <= Self.limit + 1 ? all : all.enumerated().filter { $0.offset < Self.limit || $0.element.id == page.focus }.map(\.element)
        WidthReader { width in
            let columns = TaskColumn.all(width, quota: .quota(for: [page.task.provider]))
            MainSection(title: historyLabel("subagents"), note: HistoryFormat.count(count)) { TaskColumnNames(columns: columns, end: 0) } content: {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(shown, id: \.id) { agent in
                        if agent.id != shown.first?.id { RowDivider(leading: TaskTable.inset + TaskTable.dot + TaskTable.dotGap) }
                        HistoryAgentLine(agent: agent, title: names.title(agent), tag: names.tag(agent), provider: page.task.provider, columns: columns,
                                         selected: agent.main ? page.focus == nil : page.focus == agent.id) { pick(agent.main ? nil : agent.id) }
                    }
                    if shown.count < all.count {
                        RowDivider(leading: TaskTable.inset + TaskTable.dot + TaskTable.dotGap)
                        Button(historyLabel("showAll", HistoryFormat.count(count))) { expanded = true }.buttonStyle(.link).font(.system(size: 12))
                            .padding(.leading, TaskTable.inset + TaskTable.dot + TaskTable.dotGap).frame(height: 36)
                    }
                }.mainCardSurface(radius: 14)
            }
        }
    }
}

private struct HistoryAgentLine: View {
    let agent: HistoryAgent
    let title: String
    let tag: String?
    let provider: AgentProvider
    let columns: [TaskColumn]
    let selected: Bool
    let open: () -> Void
    @State private var hovered = false

    private var status: (text: String, color: Color)? {
        switch agent.result {
        case .running: (agent.running.map(OverviewTask.runs) ?? historyLabel("running"), .secondary)
        case .failed, .interrupted: (historyLabel(agent.result.rawValue), agent.result.color)
        default: nil
        }
    }

    var body: some View {
        let color = HistoryPalette.service(provider)
        let model = agent.model.map { ModelDisplay.name($0, provider: provider) }
        Button(action: open) {
            HStack(spacing: TaskTable.dotGap) {
                Circle().fill(color.opacity(agent.main || agent.result == .running ? 1 : 0.45)).frame(width: TaskTable.dot, height: TaskTable.dot)
                    .overlay { if agent.result == .running { HistoryLivePulse(color: color).frame(width: 16, height: 16) } }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(title).font(.system(size: 12.5, weight: agent.main ? .semibold : .regular))
                        Spacer(minLength: 0).layoutPriority(-1)
                        TaskCells(columns: columns) { Text(number($0)).foregroundStyle(.secondary) }.layoutPriority(1)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        if let status { Text(status.text).foregroundStyle(status.color) }
                        if let tag { Text(tag) }
                        Spacer(minLength: 0).layoutPriority(-1)
                        if let model { TaskModel(name: model, speedMode: agent.speedMode, provider: provider) }
                    }.font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 12)).monospacedDigit().lineLimit(1)
            .padding(.horizontal, TaskTable.inset).padding(.vertical, 8)
            .background(RowHighlight(hovered: hovered))
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(selected ? 0.07 : 0)).padding(5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel(([title, tag, model, agent.speedMode.name, status?.text].compactMap { $0 } + columns.map { $0.name + " " + number($0) }).joined(separator: ", "))
    }

    private func number(_ column: TaskColumn) -> String {
        switch column {
        case .time: agent.runningMS > 0 ? HistoryFormat.duration(agent.runningMS) : "—"
        case .speed: HistoryFormat.rate(agent.result == .running ? agent.latestRate ?? agent.rate : agent.rate)
        default: column.text(agent.usage)
        }
    }
}

extension HistoryResult {
    /// Most tasks simply complete, so only the other endings stand out.
    var color: Color {
        switch self {
        case .failed: .red
        case .interrupted: MainPalette.attention
        default: .secondary
        }
    }
}
