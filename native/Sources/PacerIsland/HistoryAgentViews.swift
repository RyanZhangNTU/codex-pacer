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

/// A subagent's type, in a thin outline after its name.
struct HistoryAgentTag: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            .padding(.horizontal, 4).padding(.vertical, 0.5)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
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

/// Each conversation of the task with its own numbers. A click shows that
/// conversation's work in the timeline, request card and tool table.
struct HistoryAgentsCard: View {
    let page: HistoryTaskPage
    let names: HistoryAgentNames
    let pick: (String?) -> Void
    private typealias F = HistoryFormat
    /// Chinese headers and results are short, so the names get that room.
    private static let widths: [CGFloat] = L10n.language == .simplifiedChinese ? [70, 72, 80, 44, 52, 56, 40] : [70, 72, 80, 54, 52, 56, 74]
    private var tint: Color { HistoryPalette.service(page.task.provider) }

    var body: some View {
        let subagents = page.agents.filter { !$0.main }
        let total = page.task.usage.tokens.total
        let share = total > 0 ? Double(subagents.reduce(0) { $0 + $1.tokens }) * 100 / Double(total) : nil
        HistoryCard {
            HistoryHeading("subagents", historyLabel("agentsNote", F.count(subagents.count), F.percent(share)))
            VStack(spacing: 0) {
                header.padding(.bottom, 6)
                ForEach(page.agents, id: \.id) { agent in
                    Divider()
                    row(agent)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(historyLabel("name")).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(Array(["runSpan", "model", "run", "requests", "tokens", "speed", "result"].enumerated()), id: \.offset) { i, key in
                Text(historyLabel(key)).frame(width: Self.widths[i], alignment: (2...5).contains(i) ? .trailing : .leading)
                    .padding(.leading, i == 6 ? 8 : 0)
            }
        }.historyTableRow().foregroundStyle(.secondary)
    }

    private func row(_ agent: HistoryAgent) -> some View {
        let on = agent.main ? page.focus == nil : page.focus == agent.id
        return Button { pick(agent.main ? nil : agent.id) } label: {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 1.5).fill(on ? tint : .clear).frame(width: 3, height: 14)
                    let title = Text(names.title(agent)).fontWeight(agent.main ? .semibold : .regular).lineLimit(1).truncationMode(.tail)
                    // The type tag goes first when the name needs the room.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            title
                            if let tag = names.tag(agent) { HistoryAgentTag(text: tag) }
                        }
                        title
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                spans(agent, on: on).frame(width: Self.widths[0], height: 6)
                Text(agent.model.map { ModelDisplay.name($0, provider: page.task.provider) } ?? "—").frame(width: Self.widths[1], alignment: .leading)
                Text(F.duration(agent.runningMS)).frame(width: Self.widths[2], alignment: .trailing)
                Text(F.count(agent.requests)).frame(width: Self.widths[3], alignment: .trailing)
                Text(F.tokensCell(Double(agent.tokens))).frame(width: Self.widths[4], alignment: .trailing)
                Text(F.rate(agent.rate)).frame(width: Self.widths[5], alignment: .trailing)
                Text(historyLabel(agent.result.rawValue)).foregroundStyle(agent.result.color)
                    .frame(width: Self.widths[6], alignment: .leading).padding(.leading, 8)
            }
            .historyTableRow().frame(minHeight: 31)
            .background(on ? Color.primary.opacity(0.06) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityLabel([names.title(agent), names.tag(agent), names.when(agent), F.duration(agent.runningMS),
                             historyLabel(agent.result.rawValue)].compactMap { $0 }.joined(separator: ", "))
    }

    /// When the conversation worked, on the task's own time scale.
    private func spans(_ agent: HistoryAgent, on: Bool) -> some View {
        let start = page.task.start, length = max(1, page.task.last - start)
        return Canvas { ctx, size in
            ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3), with: .color(Color.primary.opacity(0.06)))
            let color = on ? tint : agent.main ? Color.primary.opacity(0.4) : tint.opacity(0.4)
            for span in agent.spans {
                let a = size.width * CGFloat(max(0, span.start - start)) / CGFloat(length)
                let b = size.width * CGFloat(min(length, span.end - start)) / CGFloat(length)
                let rect = CGRect(x: a, y: 0, width: max(2, b - a), height: size.height)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(color))
            }
        }.accessibilityHidden(true)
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

/// The subagents of a running task: those at work, then how many finished.
struct HistoryLiveAgents: View {
    let page: HistoryTaskPage
    let names: HistoryAgentNames
    let now: Int
    private typealias F = HistoryFormat

    var body: some View {
        let running = page.agents.filter { !$0.main && $0.result == .running }
        let finished = page.agents.filter { !$0.main && $0.result != .running }.count
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                HistoryHeading("subagents")
                Spacer()
                Text([running.isEmpty ? nil : historyLabel("agentsRunning", F.count(running.count)),
                      finished > 0 ? historyLabel("agentsMore", F.count(finished)) : nil].compactMap { $0 }.joined(separator: " · "))
                    .historyNote()
            }.padding(.bottom, 6)
            ForEach(running.suffix(8), id: \.id) { agent in
                Divider()
                HStack(spacing: 8) {
                    Circle().fill(HistoryPalette.service(page.task.provider)).frame(width: 6, height: 6).frame(width: 16)
                    let title = Text(names.title(agent)).lineLimit(1).truncationMode(.tail)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            title
                            if let tag = names.tag(agent) { HistoryAgentTag(text: tag) }
                        }
                        title
                    }
                    Spacer(minLength: 12)
                    Text(agent.model.map { ModelDisplay.name($0, provider: page.task.provider) } ?? "—")
                        .foregroundStyle(.secondary).frame(width: 92, alignment: .leading)
                    Group {
                        if let tool = agent.running { Text(historyLabel("liveTool", tool)).foregroundStyle(.secondary) }
                        else { Text(F.rate(agent.latestRate)) }
                    }.frame(width: 92, alignment: .leading)
                    Text(HistoryLiveCard.clock(now - agent.start)).frame(width: 64, alignment: .trailing)
                }.historyTableRow().padding(.vertical, 7)
            }
        }
    }
}
