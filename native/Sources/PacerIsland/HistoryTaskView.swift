import SwiftUI
import PacerCore

struct HistoryTaskView: View {
    @ObservedObject var state: HistoryPageState
    let page: HistoryTaskPage
    var model: IslandModel? = nil
    @State private var message: String?
    @State private var index = 0
    private typealias F = HistoryFormat
    private var row: HistoryTaskRow { page.task }
    private var selected: HistoryRequestDetail? { page.requests.indices.contains(index) ? page.requests[index] : page.requests.first }
    private var zoom: HistoryMessage? { page.messages.first { $0.id == message } }
    private var names: HistoryAgentNames { HistoryAgentNames(agents: page.agents, names: state.live.agents) }
    /// The subagent the timeline, request card and tools show.
    private var focused: HistoryAgent? { page.agents.first { $0.id == page.focus } }
    private var subagents: [HistoryAgent] { page.agents.filter { !$0.main } }
    private var title: String { state.live.titles[row.id] ?? row.project ?? L10n.text("activity.hidden_name") }
    private var subtitle: String {
        let name = row.model.map { ModelDisplay.name($0, provider: row.provider) } ?? ""
        let tag = F.source(row, names: state.choices.names).map(F.compactTag)
        let agents = subagents.isEmpty ? nil : HistoryAgentCount.title(subagents.count)
        return [row.project == title ? nil : row.project, row.provider.displayName + " " + name, tag,
                F.day(row.start) + " " + F.time(row.start) + " – " + F.time(row.last), agents, historyLabel(row.result.rawValue)]
            .compactMap { $0 }.joined(separator: " · ")
    }
    var body: some View {
        PageHeader(title: title, subtitle: subtitle) {
            HistoryArrow { state.back() }.accessibilityLabel(historyLabel("back"))
        } trailing: { EmptyView() }
        .lineLimit(2)
        if let live = page.live { HistoryLiveSection(state: state, page: page, live: live, model: model) }
        overview
        timeSplit
        if !subagents.isEmpty { HistoryAgentsCard(page: page, names: names, pick: focus) }
        HistoryCard {
            HStack {
                HistoryHeading("timeline", page.truncated ? historyLabel("partial") : nil)
                if !subagents.isEmpty { agentMenu }
                Spacer()
                if page.messages.count > 1 {
                    let options = [(String?.none, historyLabel("all"))] + page.messages.map { (Optional($0.id), F.time($0.at)) }
                    let choice = Binding<String?>(get: { message }, set: { id in
                        message = id
                        if let id, let sample = page.timeline.first(where: { $0.segment == id }) {
                            selectRequest(sample.number - 1)
                        } else if let msg = page.messages.first(where: { $0.id == id }),
                                  let sample = page.timeline.first(where: { $0.start >= msg.at && $0.start < msg.end }) {
                            selectRequest(sample.number - 1)
                        }
                    })
                    if options.count <= 6 {
                        MainSegmented(options: options, selection: choice, label: historyLabel("timeline"))
                    } else {
                        OutlineMenu(title: historyLabel("timeline"), selection: choice, options: options)
                    }
                }
            }
            HistoryTimeline(page: page, zoom: zoom, selection: selected?.number, commands: state.live.commands,
                            pick: selectRequest, focus: focus)
            if let request = selected { detail(request) }
        }
        if !page.tools.isEmpty { tools }
    }
    /// The main conversation and each subagent, with when it ran.
    private var agentMenu: some View {
        let choice = Binding<String?>(get: { page.focus }, set: { focus($0) })
        let options = page.agents.map { agent in
            (agent.main ? String?.none : agent.id,
             ([names.title(agent), names.tag(agent), names.when(agent)].compactMap { $0 }).joined(separator: " · "))
        }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            OutlineMenu(title: historyLabel("subagents"), selection: choice, options: options,
                        selectionLabel: focused.map(names.title) ?? historyLabel("mainAgent"))
            if let focused { Text(names.note(focused, provider: row.provider)).historyNote().lineLimit(1) }
        }
    }
    private func focus(_ agent: String?) {
        guard agent != page.focus else { return }
        index = 0
        message = nil
        state.focus(agent)
    }
    private func selectRequest(_ position: Int) {
        guard position >= 0, position < page.count else { return }
        if page.requests.indices.contains(position - page.offset) { choose(position - page.offset) }
        else {
            index = position % 256
            state.offset(position - index)
        }
    }
    private func choose(_ i: Int) {
        guard page.requests.indices.contains(i) else { return }
        index = i
        if message != nil {
            let at = page.requests[i].at
            message = page.messages.last(where: { $0.at <= at })?.id
        }
    }
    private func move(_ delta: Int) {
        let i = index + delta
        if page.requests.indices.contains(i) { choose(i) }
        else {
            message = nil
            index = delta > 0 ? 0 : 255
            state.offset(page.offset + (delta > 0 ? 256 : -256))
        }
    }
    private func stat(_ label: String, _ value: String, _ note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HistoryFact(label, value)
            if let note { Text(note).historyNote().lineLimit(1).minimumScaleFactor(0.8).truncationMode(.tail) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    /// The whole task's totals; speed and context are the main conversation's.
    private var overview: some View {
        let u = row.usage, many = !subagents.isEmpty
        let requests = many ? page.agents.reduce(0) { $0 + $1.requests } : page.count
        let share = u.tokens.total > 0 ? min(100, Double(subagents.reduce(0) { $0 + $1.tokens }) * 100 / Double(u.tokens.total)) : nil
        let median = historyLabel(many ? "mainMedian" : "rateMedian")
        return HistoryCard {
            HistoryHeading("summary", u.partial ? historyLabel("partial") : nil)
            Grid(alignment: .topLeading, horizontalSpacing: 6, verticalSpacing: 16) {
                GridRow {
                    // Claude, not the user, writes to a run it gave to Codex.
                    stat("run", F.duration(u.runningMS), page.userMessages == 0 ? nil
                         : historyLabel(page.userMessages == 1 ? "messagesOne" : "messages", F.count(page.userMessages)))
                    stat("requests", F.count(requests),
                         many ? historyLabel("subagentTimes", F.count(subagents.reduce(0) { $0 + $1.requests })) : nil)
                    stat("toolCount", F.count(page.toolCount),
                         many ? historyLabel("subagentTimes", F.count(subagents.reduce(0) { $0 + $1.tools }))
                              : page.commandCount > 0 ? historyLabel("commands", F.count(page.commandCount)) : nil)
                    stat("speed", F.rate(row.rate.median), median)
                        .frame(width: 146, alignment: .leading)
                    stat("ttft", F.seconds(row.rate.ttftMS), median)
                }
                GridRow {
                    stat("tokens", F.tokens(Double(u.tokens.total)), many ? historyLabel("subagentShare", F.percent(share)) : nil)
                    stat("hit", F.percent(u.tokens.hitPercent), historyLabel("write") + " " + F.tokens(Double(u.tokens.write)))
                    stat("output", F.tokens(Double(u.tokens.output)))
                    stat("context", F.percent(page.peakContextPercent),
                         many ? historyLabel("mainCompactions", F.count(page.automatic))
                              : historyLabel("compaction") + " " + F.count(page.automatic))
                        .frame(width: 146, alignment: .leading)
                    stat(u.cny != nil ? "cost" : u.credits != nil ? "credits" : "quota", F.amount(u),
                         u.apiDollars.map { historyLabel("value") + " " + F.dollars($0) })
                }
            }
        }
    }
    private var timeSplit: some View {
        let s = page.split, tint = HistoryPalette.service(row.provider), reply = s.reply
        let parts: [(String, Int, Color)] = [
            ("model", reply.model, tint), ("generating", reply.generation, tint), ("firstShort", reply.firstOutput, tint.opacity(0.45)),
            ("toolCount", s.tools, HistoryPalette.tool),
            ("subagents", s.subagents, tint),
            ("waitShort", s.backgroundWait, HistoryPalette.background), ("uncategorized", s.other, .primary.opacity(0.14))
        ].filter { $0.1 > 0 && $0.1 * 200 >= s.total }
        return HistoryCard {
            HistoryHeading("split", F.duration(s.total))
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(parts.indices, id: \.self) { i in
                        let width = geo.size.width * CGFloat(parts[i].1) / CGFloat(max(1, s.total))
                        if parts[i].0 == "subagents" { HistoryHatch(color: parts[i].2).frame(width: width) }
                        else { parts[i].2.frame(width: width) }
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 5))
            }.frame(height: 18)
            FlowRow(spacing: 14) {
                ForEach(parts.indices, id: \.self) { i in
                    HistoryLegendItem(color: parts[i].2, title: historyLabel(parts[i].0) + " " + F.duration(parts[i].1),
                                      hatched: parts[i].0 == "subagents")
                }
            }
        }
    }
    private func detail(_ r: HistoryRequestDetail) -> some View {
        let next = page.lanes.first { $0.id == r.nextTool }
        let tag = r.compaction ? historyLabel("compaction") : r.afterCompaction ? historyLabel("afterCompact") : nil
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                HistoryHeading("requests", F.count(r.number) + " / " + F.count(page.count))
                if !subagents.isEmpty { Text(who).historyNote().lineLimit(1) }
                if let tag { Text(tag).foregroundStyle(.secondary) }
                if r.partial { Text(historyLabel("partial")).historyNote() }
                Spacer()
                HistoryArrow { move(-1) }.disabled(r.number == 1)
                HistoryArrow(next: true) { move(1) }.disabled(r.number == page.count)
            }
            HStack(alignment: .top) {
                stat("sent", r.sent.map { F.time($0, seconds: true) } ?? "—")
                stat("ttft", F.seconds(r.ttftMS.map(Double.init)))
                stat("replyTime", F.seconds(r.durationMS.map(Double.init)))
                stat("speed", F.rate(r.rate))
                stat("context", F.percent(r.contextPercent), r.context.map { F.tokens(Double($0)) })
            }
            HStack {
                stat("read", F.tokens(Double(r.tokens.read)))
                stat("write", F.tokens(Double(r.tokens.write)))
                stat("plainInput", F.tokens(Double(r.tokens.input)))
                stat("output", F.tokens(Double(r.tokens.output)))
                stat("hit", F.percent(r.tokens.hitPercent))
            }
            if let next, let name = state.live.commands[next.id] ?? next.tool {
                HistoryLine("after", name + " · " + F.toolDuration(next.end - next.start))
            }
        }.padding(14).background(MainPalette.fill, in: RoundedRectangle(cornerRadius: 10))
    }
    /// Whose requests and tools the cards show.
    private var who: String {
        guard let focused else { return historyLabel("mainAgent") }
        return [names.title(focused), names.tag(focused)].compactMap { $0 }.joined(separator: " · ")
    }
    private var tools: some View {
        let rows = page.liveTools(commands: state.live.commands)
        let note = subagents.isEmpty ? historyLabel("sorted") : (focused.map(names.title) ?? historyLabel("mainAgent")) + " · " + historyLabel("sorted")
        return HistoryCard {
            HistoryHeading(row.isLocal ? "tools" : "toolCount", note)
            toolRow(nil)
            ForEach(rows.indices, id: \.self) { i in
                Divider()
                toolRow(rows[i])
            }
            if row.isLocal && !state.query.hideProjectNames { Text(historyLabel("commandHint")).historyNote() }
        }
    }
    private func toolRow(_ tool: HistoryLiveTool?) -> some View {
        HStack(alignment: .top) {
            Text(tool == nil ? historyLabel("name") : tool?.name ?? "—")
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Text(historyLabel(tool?.mode.rawValue ?? "mode")).frame(width: 97, alignment: .leading)
            Text(tool.map { F.count($0.count) } ?? historyLabel("count")).frame(width: 52, alignment: .trailing)
            Text(tool.map { $0.totalMS.map(F.toolDuration) ?? "—" } ?? historyLabel("total")).frame(width: 100, alignment: .trailing)
            Text(tool.map { $0.longestMS.map(F.toolDuration) ?? "—" } ?? historyLabel("longest")).frame(width: 100, alignment: .trailing)
        }.historyTableRow().foregroundStyle(tool == nil ? Color.secondary : Color.primary)
    }
}
