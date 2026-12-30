import SwiftUI
import PacerCore

struct HistoryTaskView: View {
    @ObservedObject var state: HistoryPageState
    let page: HistoryTaskPage
    var model: IslandModel? = nil
    @State private var allTools = false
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
    static func subtitle(_ row: HistoryTaskRow) -> String {
        let same = Calendar.current.isDate(F.date(row.start), inSameDayAs: F.date(row.last))
        let times = same || row.result == .running ? F.times(row) : F.time(row.start) + "–" + F.day(row.last) + " " + F.time(row.last)
        return [F.day(row.start) + " " + times, row.result == .running ? nil : historyLabel(row.result.rawValue)].compactMap { $0 }.joined(separator: " · ")
    }
    /// Where it ran and its model, as in the tables that lead here.
    private var place: some View {
        let places = row.places(state.choices.names, title: title)
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            if !places.isEmpty { TaskPlaces(places: places) }
            TaskModel(name: row.modelLabel ?? row.provider.displayName, speedMode: row.speedMode, provider: row.provider, size: 12.5)
        }.lineLimit(1)
    }
    var body: some View {
        PageHeader(title: title, subtitle: Self.subtitle(row), note: AnyView(place)) {
            HistoryArrow { state.back() }.accessibilityLabel(historyLabel("back"))
        } trailing: { EmptyView() }
        .lineLimit(2)
        if let live = page.live {
            HistoryLiveSection(state: state, page: page, live: live, model: model)
            agents
            MainSection(title: historyLabel("wholeTask")) { summary }
        } else {
            summary
            agents
        }
        MainSection(title: historyLabel("timeline"), note: page.truncated ? historyLabel("partial") : focused.map { names.note($0, provider: row.provider) }) {
            HStack(spacing: 8) {
                if !subagents.isEmpty { agentMenu }
                if page.messages.count > 1 { messageMenu }
            }.padding(.trailing, -4)
        } content: {
            HistoryCard {
                HistoryTimeline(page: page, zoom: zoom, selection: selected?.number, commands: state.live.commands,
                                pick: selectRequest, focus: focus)
                if let request = selected { detail(request) }
            }
        }
        if !page.tools.isEmpty { tools }
    }
    @ViewBuilder private var agents: some View {
        if !subagents.isEmpty { HistoryAgentsCard(page: page, names: names, pick: focus) }
    }
    /// The whole task or one message of it.
    @ViewBuilder private var messageMenu: some View {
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
        OutlineMenu(title: historyLabel("timeline"), selection: choice, options: options,
                    selectionLabel: message == nil ? historyLabel("allMessages") : nil)
    }
    /// The main conversation and each subagent, with when it ran.
    private var agentMenu: some View {
        let choice = Binding<String?>(get: { page.focus }, set: { focus($0) })
        let options = page.agents.map { agent in
            (agent.main ? String?.none : agent.id,
             ([names.title(agent), names.tag(agent), names.when(agent)].compactMap { $0 }).joined(separator: " · "))
        }
        return OutlineMenu(title: historyLabel("subagents"), selection: choice, options: options,
                           selectionLabel: focused.map(names.title) ?? historyLabel("mainAgent"), flexible: true)
            .truncationMode(.middle).frame(maxWidth: 190, alignment: .trailing).fixedSize(horizontal: true, vertical: false)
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
    /// What the whole task used, where its time went and, in one quiet line, the
    /// rest. Speed and context are the main conversation's.
    private var summary: some View {
        let u = row.usage, many = !subagents.isEmpty
        let requests = many ? page.agents.reduce(0) { $0 + $1.requests } : page.count
        let details: [(String, String)?] = [
            ("requests", F.count(requests)), ("toolCount", F.count(page.toolCount)), row.rate.ttftMS.map { ("ttft", F.seconds($0)) },
            ("output", F.tokens(Double(u.tokens.output))), u.tokens.write > 0 ? ("write", F.tokens(Double(u.tokens.write))) : nil,
            page.peakContextPercent.map { ("peakContext", F.percent($0)) }, page.automatic > 0 ? ("compaction", F.count(page.automatic)) : nil
        ]
        return HistoryCard {
            HistoryNumbers(items: [
                .init(name: TaskColumn.time.name, value: u.runningMS > 0 ? F.duration(u.runningMS) : "—"),
                .init(name: historyLabel("tokens"), value: F.tokens(Double(u.tokens.total))),
                .init(name: historyLabel("value"), value: F.dollars(u.apiDollars), help: TaskColumn.value.help),
                Self.quota(u),
                .init(name: historyLabel("speed"), value: F.rate(row.rate.median), help: historyLabel(many ? "mainMedian" : "rateMedian")),
                .init(name: historyLabel("hit"), value: F.percent(u.tokens.hitPercent))
            ])
            if page.split.total > 0 { timeSplit.padding(.top, 4) }
            FlowRow(spacing: 14, lineSpacing: 5) {
                ForEach(details.indices, id: \.self) { i in
                    if let (key, value) = details[i] { (Text(historyLabel(key) + " ").foregroundStyle(.secondary) + Text(value)).font(.system(size: 11.5)) }
                }
            }
        }
    }
    /// The part of the week's quota a task used, or what a paid service charged.
    static func quota(_ u: HistoryUsage) -> HistoryNumbers.Item {
        let paid = u.cost != nil ? "cost" : u.credits != nil ? "credits" : nil
        return .init(name: paid.map { historyLabel($0) } ?? TaskColumn.quota.name, value: u.cost == nil ? u.credits.map { F.number($0, 2) } ?? F.amount(u) : F.amount(u), help: paid == nil ? TaskColumn.quota.help : "")
    }
    /// Where the time went, as one bar.
    private var timeSplit: some View {
        let s = page.split, tint = HistoryPalette.service(row.provider), reply = s.reply
        let parts: [(String, Int, Color)] = [
            ("model", reply.model, tint), ("generating", reply.generation, tint), ("firstShort", reply.firstOutput, tint.opacity(0.45)),
            ("toolCount", s.tools, HistoryPalette.tool),
            ("subagents", s.subagents, tint),
            ("waitShort", s.backgroundWait, HistoryPalette.background), ("uncategorized", s.other, .primary.opacity(0.14))
        ].filter { $0.1 > 0 && $0.1 * 200 >= s.total }
        return VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(parts.indices, id: \.self) { i in
                        let width = max(1, (geo.size.width - CGFloat(parts.count - 1) * 2) * CGFloat(parts[i].1) / CGFloat(max(1, parts.reduce(0) { $0 + $1.1 })))
                        if parts[i].0 == "subagents" { HistoryHatch(color: parts[i].2).frame(width: width) }
                        else { parts[i].2.frame(width: width) }
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 4))
            }.frame(height: 10)
            FlowRow(spacing: 14) {
                ForEach(parts.indices, id: \.self) { i in
                    HistoryLegendItem(color: parts[i].2, title: historyLabel(parts[i].0) + " " + F.duration(parts[i].1),
                                      hatched: parts[i].0 == "subagents")
                }
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(historyLabel("split"))
    }
    private func stat(_ label: String, _ value: String, _ note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(historyLabel(label)).historyNote()
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value).font(.system(size: 13))
                if let note { Text(note).historyNote() }
            }
        }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
    private func detail(_ r: HistoryRequestDetail) -> some View {
        let next = page.lanes.first { $0.id == r.nextTool }
        let tag = r.compaction ? historyLabel("compaction") : r.afterCompaction ? historyLabel("afterCompact") : nil
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text(historyLabel("request")).font(.system(size: 12.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text(F.count(r.number) + " / " + F.count(page.count)).historyNote()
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
                stat("speed", F.rate(r.rate), r.speedMode.name)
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
    /// The tools that took the most time first.
    private var tools: some View {
        let rows = page.liveTools(commands: state.live.commands), limit = 8
        let shown = allTools || rows.count <= limit + 1 ? rows : Array(rows.prefix(limit))
        let commands = row.isLocal && !state.query.hideProjectNames
        return MainSection(title: historyLabel(row.isLocal ? "tools" : "toolCount"), note: subagents.isEmpty ? nil : focused.map(names.title) ?? historyLabel("mainAgent"),
                           help: commands ? historyLabel("commandHint") : "") {
            toolRow(nil).font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.trailing, TaskTable.inset - 4)
        } content: {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(shown.indices, id: \.self) { i in
                    if i > 0 { RowDivider(leading: TaskTable.inset) }
                    HStack(spacing: 10) {
                        toolName(shown[i].name).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        toolRow(shown[i]).foregroundStyle(.secondary)
                    }.padding(.horizontal, TaskTable.inset).padding(.vertical, 6).frame(minHeight: 36)
                }
                if shown.count < rows.count {
                    RowDivider(leading: TaskTable.inset)
                    Button(historyLabel("showAll", F.count(rows.count))) { allTools = true }.buttonStyle(.link).font(.system(size: 12))
                        .padding(.leading, TaskTable.inset).frame(height: 36)
                }
            }.font(.system(size: 12.5)).mainCardSurface(radius: 14)
        }
    }
    /// An MCP tool by its own name, with its server after it.
    private func toolName(_ name: String?) -> Text {
        guard let name else { return Text("—") }
        let short = OverviewTask.tool(name)
        guard short != name, let server = name.components(separatedBy: "__").dropFirst().first else { return Text(name) }
        return Text(short) + Text("  " + server).font(.system(size: 11.5)).foregroundStyle(.secondary)
    }
    /// A tool's numbers, or their names.
    private func toolRow(_ tool: HistoryLiveTool?) -> some View {
        HStack(spacing: 10) {
            Text(historyLabel(tool?.mode.rawValue ?? "mode")).frame(width: 74, alignment: .leading)
            Text(tool.map { F.count($0.count) } ?? historyLabel("count")).frame(width: 52, alignment: .trailing)
            Text(tool.map { $0.totalMS.map(F.toolDuration) ?? "—" } ?? historyLabel("total")).frame(width: 86, alignment: .trailing)
            Text(tool.map { $0.longestMS.map(F.toolDuration) ?? "—" } ?? historyLabel("longest")).frame(width: 86, alignment: .trailing)
        }.lineLimit(1).monospacedDigit()
    }
}
