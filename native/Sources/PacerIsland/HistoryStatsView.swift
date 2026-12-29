import PacerCore
import SwiftUI

extension HistoryFormat {
    static func wholePercent(_ value: Double?) -> String {
        if let value, value > 0, value < 0.5 { return "<" + percent(1) }
        return percent(value?.rounded())
    }
}

/// Stats for the last seven days, a month or a year, built from each day's
/// rollup: usage, models and their speed, projects, active days with context
/// and cache, and spending, in that order. The control above switches the
/// first two between days and hours. Hovering a chart writes its numbers above
/// and below it; a click opens the matching tasks.
struct HistoryStatsView: View {
    @ObservedObject var state: HistoryPageState
    let overview: HistoryOverview
    private typealias F = HistoryFormat

    /// Quota needs readings in the period; without them the numbers start at tokens.
    private var metric: HistoryMetric {
        let chosen = state.query.metric
        return chosen == .quota && overview.quota.isEmpty ? .tokens : chosen
    }

    var body: some View {
        let axis = HistoryStatsAxis(overview)
        if !overview.insights.isEmpty { highlights }
        if overview.usage == nil && overview.quota.isEmpty {
            HistoryNothing()
        } else {
            HistoryStatsUsage(state: state, overview: overview, metric: metric)
        }
        if overview.models.contains(where: { $0.usage.tokens.total > 0 || $0.speed != nil || $0.ttft != nil }) {
            HistoryModelsCard(state: state, overview: overview)
        }
        if !overview.projects.isEmpty { HistoryProjectsCard(state: state, overview: overview, metric: metric) }
        habits
        ForEach(overview.spending, id: \.provider) { spend in
            HistorySpendCard(spend: spend, labels: axis.labels, titles: axis.titles, period: overview.period,
                             labeled: axis.labeled, current: axis.current) { i in
                state.openTasks { $0.range = HistoryStatsUsage.range(overview, bin: i) }
            }
        }
    }

    private var highlights: some View {
        MainSection(title: historyLabel("insights")) {
            HistoryCard {
                ForEach(overview.insights.indices, id: \.self) { index in
                    let item = overview.insights[index]
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: Self.symbol(item)).font(.system(size: 12, weight: .medium))
                            .foregroundStyle(item.severity == .attention ? MainPalette.attention : .secondary).frame(width: 18)
                        Text(item.text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
    static func symbol(_ item: HistoryInsight) -> String {
        switch item.kind {
        case .exhausted, .allowance: "gauge.with.dots.needle.33percent"
        case .slower: "speedometer"
        case .rewrites: "arrow.clockwise"
        case .time: "clock"
        case .tokens: "chart.bar"
        }
    }

    /// Active days beside what the cache and compactions did, while both fit.
    @ViewBuilder private var habits: some View {
        let facts = facts
        if facts.isEmpty || HistoryActivityCard.weeks(overview.activity) > 20 {
            HistoryActivityCard(state: state, activity: overview.activity)
            if !facts.isEmpty { context(facts) }
        } else {
            HStack(alignment: .top, spacing: 16) {
                HistoryActivityCard(state: state, activity: overview.activity, fills: true)
                context(facts, fills: true)
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    private var facts: [(name: String, value: String)] {
        let saved = overview.savings.reduce(0) { $0 + $1.saved }
        var rows: [(name: String, value: String)] = []
        if saved > 0 { rows.append((historyLabel("saved"), historyLabel("estimate", F.dollars(saved)))) }
        if let cache = overview.cache {
            rows.append((historyLabel("compaction"), F.count(cache.automatic)))
            if let name = cache.topProject, let count = cache.topCount {
                rows.append((historyLabel("most"), state.choices.project(name, host: cache.topHost) + " · " + F.count(count)))
            }
            rows.append((historyLabel("rewrites"), F.count(cache.rewrites)))
            for row in cache.extra {
                rows.append((HistoryQuotaMeter(row.provider, group: row.group).name + " · " + historyLabel(row.cost == nil ? "extra" : "extraCost"),
                             historyLabel("estimate", row.cost.map { F.money($0, currency: row.usd == nil ? .cny : .usd) } ?? F.percent(row.points))))
            }
        }
        return rows
    }
    private func context(_ facts: [(name: String, value: String)], fills: Bool = false) -> some View {
        MainSection(title: historyLabel("cache")) {
            HistoryCard(fills: fills) {
                ForEach(facts.indices, id: \.self) { i in
                    HStack(spacing: 12) {
                        Text(facts[i].name).foregroundStyle(.secondary).layoutPriority(1)
                        Spacer(minLength: 0)
                        // A long project name gives way, a number doesn't.
                        Text(facts[i].value).truncationMode(.middle).frame(minWidth: 76, alignment: .trailing)
                    }.lineLimit(1)
                }
            }
        }
    }
}

/// The columns every Stats chart shares: their labels, which of them show,
/// their full names and the one that holds today.
struct HistoryStatsAxis {
    let labels: [String]
    let titles: [String]
    let labeled: Set<Int>
    let current: Int?

    init(_ overview: HistoryOverview) {
        let bins = overview.bins, year = overview.period == .year
        let current = overview.next == nil ? bins.firstIndex { $0.start <= overview.through && overview.through < $0.end } : nil
        self.current = current
        labels = bins.indices.map { $0 == current && !year ? historyLabel("today") : bins[$0].label }
        titles = bins.map { L10n.format(HistoryFormat.date($0.start), year ? .dateTime.year().month(.wide) : .dateTime.month().day().weekday()) }
        let step = max(1, bins.count / 9)
        var shown = Set(stride(from: 0, to: bins.count, by: step))
        if let current, !shown.contains(current) {
            // Neighbors give way only where labels are spread out.
            shown.subtract([current - 1, current + 1])
            shown.insert(current)
        }
        labeled = shown
    }
}

/// Five numbers for the period; the chosen one is charted below, by day or by
/// hour of the day.
struct HistoryStatsUsage: View {
    @ObservedObject var state: HistoryPageState
    let overview: HistoryOverview
    let metric: HistoryMetric
    @State private var focus: Int?
    @State private var slot: Int?
    private typealias F = HistoryFormat
    private var period: HistoryPeriod { overview.period }
    /// In the order of the task tables.
    private static let metrics: [HistoryMetric] = [.tokens, .value, .quota, .time, .hit]

    /// A bar's tasks: its day, or its month in a year.
    static func range(_ overview: HistoryOverview, bin: Int) -> HistoryTaskRange {
        guard overview.bins.indices.contains(bin) else { return .span(overview.start, overview.end) }
        let b = overview.bins[bin]
        return overview.period == .year ? .span(b.start, b.end) : .day(b.start)
    }

    private var groupings: [HistoryTokenGrouping] {
        switch metric {
        case .hit, .quota: return []
        case .time: return [.service, .model, .project, .source].filter { $0 != .project || !state.query.hideProjectNames }
        case .tokens, .value: return HistoryTokenGrouping.allCases.filter { $0 != .project || !state.query.hideProjectNames }
        }
    }
    private var grouping: HistoryTokenGrouping {
        groupings.contains(state.query.grouping) ? state.query.grouping : .service
    }

    var body: some View {
        MainSection(title: historyLabel("usage"), note: overview.usage?.partial == true ? historyLabel("partial") : nil) {
            if compares { Text(historyLabel("versus." + period.rawValue)).font(.system(size: 11.5)).foregroundStyle(.secondary) }
        } content: {
            HistoryCard {
                HStack(alignment: .top, spacing: 4) {
                    ForEach(Self.metrics, id: \.self) { number($0) }
                }.padding(.horizontal, -10)
                if state.query.axis == .hour { hours } else { days }
            }
        }
    }

    // MARK: Numbers

    private func amount(_ m: HistoryMetric, _ value: Double?) -> String {
        switch m {
        case .tokens: F.tokens(value)
        case .value: F.dollars(value)
        case .time: value.map { F.duration(Int($0)) } ?? "—"
        case .hit, .quota: F.percent(value)
        }
    }
    @ViewBuilder private func title(_ m: HistoryMetric) -> some View {
        if m == .quota, period != .week {
            ViewThatFits(in: .horizontal) {
                Text(historyLabel("quotaWeekly")).fixedSize()
                Text(historyLabel("oneWeek", historyLabel("quota")))
            }
        } else {
            Text(m == .quota ? L10n.text("overview.quota_used") : historyLabel(m.rawValue))
        }
    }
    /// Whether any number has a period before it to compare with.
    private var compares: Bool {
        Self.metrics.contains { change($0) != nil }
    }
    private func change(_ m: HistoryMetric) -> String? {
        if m == .quota {
            let prior = HistoryQuotaSeries.summary(overview.quota).compactMap { $0.previous.map(F.percent) }
            return prior.isEmpty ? nil : historyLabel("was", prior.joined(separator: " · "))
        }
        guard let series = overview.metric(m), let previous = series.previous else { return nil }
        return m == .hit ? historyLabel("was", F.percent(previous)) : F.delta(series.total, previous)
    }

    @ViewBuilder private func number(_ m: HistoryMetric) -> some View {
        let enabled = m == .quota ? !overview.quota.isEmpty : overview.metric(m)?.total != nil
        let selected = m == metric && enabled
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button { state.update { $0.metric = m } } label: {
            VStack(alignment: .leading, spacing: 3) {
                title(m).font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : .secondary).lineLimit(1).minimumScaleFactor(0.85)
                Group {
                    if m == .quota, !overview.quota.isEmpty {
                        let quotas = HistoryQuotaSeries.summary(overview.quota)
                        ViewThatFits(in: .horizontal) {
                            if quotas.count <= 2 {
                                HStack(spacing: 9) {
                                    ForEach(quotas, id: \.meter) { q in
                                        HStack(spacing: 4) {
                                            Circle().fill(HistoryPalette.quota(q.meter)).frame(width: 7, height: 7)
                                            Text(F.percent(q.total)).historyValue(quotas.count > 1 ? 16 : 20)
                                        }
                                    }
                                }
                            }
                            if quotas.count > 1 { line(quotas[...]).historyValue(quotas.count == 2 ? 16 : 13) }
                            if quotas.count > 2 {
                                line(quotas[...]).historyValue(11)
                                VStack(alignment: .leading, spacing: 0) { line(quotas.prefix(2)); line(quotas.dropFirst(2)) }.historyValue(10)
                            }
                        }
                    } else {
                        Text(amount(m, overview.metric(m)?.total)).historyValue(20)
                    }
                }.minimumScaleFactor(0.6).frame(height: 24)
                if compares { Text(change(m) ?? " ").historyNote().lineLimit(1).minimumScaleFactor(0.8) }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.primary.opacity(0.08) : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.5)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Several quotas in one text, so all of them shrink alike.
    private func line(_ quotas: ArraySlice<HistoryQuotaSeries>) -> some View {
        quotas.reduce(Text("")) { text, q in
            text + Text(q.meter == quotas.first?.meter ? "" : "  ")
                + Text(Image(systemName: "circle.fill")).font(.system(size: 6.5)).baselineOffset(1.5).foregroundStyle(HistoryPalette.quota(q.meter))
                + Text(" " + F.wholePercent(q.total))
        }
    }

    // MARK: Chart

    /// One shown group of the chart: its name, color and value per bin.
    struct Part: Identifiable {
        let id: String
        let name: String
        let color: Color
        let values: [Double?]
        let total: Double
        var column = ""
        /// Its name in the legend, right after the part it belongs to.
        var short: String?
    }

    private func name(_ group: HistoryGroup) -> String {
        switch group.kind {
        case .service: return group.provider?.displayName ?? "—"
        case .read: return historyLabel("read")
        case .input: return historyLabel("input")
        case .output: return historyLabel("output")
        case .model: return group.name ?? group.model ?? "—"
        case .project: return group.name.map { state.choices.project($0, host: group.host) } ?? historyLabel("unknown")
        case .local: return historyLabel("onDevice")
        case .collaboration: return historyLabel("viaClaude")
        case .machine: return group.host.flatMap { state.choices.source(.machine($0)) } ?? historyLabel("remote")
        case .main: return historyLabel("mainAgent")
        case .subagent: return historyLabel("subagents")
        case .other: return historyLabel("otherGroup")
        }
    }

    var groups: [Part] {
        if metric == .quota {
            // Two entries a row, so the second needs no name of its own.
            let paired = overview.quota.allSatisfy { $0.undivided == nil && $0.local != nil }
            return overview.quota.flatMap { q -> [Part] in
                let color = HistoryPalette.quota(q.meter), name = q.meter.name, key = q.provider.rawValue + (q.group.map { "/" + $0 } ?? "")
                let divided = (q.total ?? 0) - (q.undivided ?? 0)
                guard let local = q.local, divided > 0 else {
                    return [Part(id: key, name: name, color: color, values: q.values, total: q.total ?? 0, column: key)]
                }
                let rest = q.locals.indices.map { i in
                    q.locals[i].map { max(0, (q.values[i] ?? 0) - (q.undividedValues?[i] ?? 0) - $0) }
                }
                var parts = [Part(id: key + "/local", name: name + " · " + historyLabel("local"), color: color,
                                  values: q.locals, total: local, column: key),
                             Part(id: key + "/other", name: name + " · " + historyLabel("other"), color: color.opacity(0.42),
                                  values: rest, total: max(0, divided - local), column: key, short: paired ? historyLabel("other") : nil)]
                if let amount = q.undivided, amount > 0, let values = q.undividedValues {
                    parts.append(Part(id: key, name: name, color: color, values: values, total: amount, column: key))
                }
                return parts
            }
        }
        guard let series = overview.metric(metric) else { return [] }
        let models = HistoryModelColors(overview.modelOrder)
        var listed = 0
        return (series.groups[metric == .hit ? HistoryTokenGrouping.service.rawValue : grouping.rawValue] ?? []).map { row in
            let g = row.group
            let color: Color
            switch g.kind {
            case .service: color = g.provider.map(HistoryPalette.service) ?? HistoryPalette.other
            case .read: color = HistoryPalette.read
            case .input: color = HistoryPalette.input
            case .output: color = HistoryPalette.output
            case .model: color = g.provider.map { models.color($0, g.model ?? "") } ?? HistoryPalette.other
            case .project, .local, .collaboration, .machine, .main, .subagent:
                color = HistoryPalette.groups[listed % HistoryPalette.groups.count]; listed += 1
            case .other: color = HistoryPalette.other
            }
            let values = metric == .time ? row.values.map { $0 / 3_600_000 } : row.values
            return Part(id: name(g) + "/" + g.kind.rawValue + (g.host ?? "") + (g.provider?.rawValue ?? ""), name: name(g), color: color,
                         values: values, total: metric == .time ? row.total / 3_600_000 : row.total,
                         column: metric == .hit ? (g.provider?.rawValue ?? "") : "")
        }
    }

    /// Time is charted in hours.
    private func reading(_ value: Double) -> String {
        metric == .time ? F.duration(Int((value * 3_600_000).rounded())) : amount(metric, value)
    }
    private func tick(_ value: Double) -> String {
        switch metric {
        case .tokens: F.tokens(value)
        case .value: value >= 10 || value == value.rounded() ? F.wholeDollars(value) : F.dollars(value)
        case .time: value < 1 ? historyLabel("min", F.number(value * 60)) : historyLabel("hr", F.number(value, 1))
        case .hit, .quota: F.percent(value)
        }
    }
    /// Tokens, value and time add up across groups and days.
    private var additive: Bool { metric == .tokens || metric == .value || metric == .time }

    private func controls(_ readout: HistoryReadout) -> some View {
        HStack(spacing: 8) {
            readout
            Spacer(minLength: 8)
            if state.query.axis == .date, groupings.count > 1 {
                OutlineMenu(title: historyLabel("groupBy"), selection: Binding(get: { grouping }, set: { g in state.update { $0.grouping = g } }),
                            options: groupings.map { ($0, historyLabel("by." + $0.rawValue)) })
            }
        }.frame(minHeight: 26).padding(.top, 2)
    }

    @ViewBuilder private var days: some View {
        let axis = HistoryStatsAxis(overview), shown = groups
        let data = shown.flatMap { g in
            g.values.indices.map { HistoryBar(index: $0, key: g.name, color: g.color, value: g.values[$0] ?? 0, group: g.column) }
        }
        let scale = metric == .time ? 3_600_000.0 : 1
        let values = (overview.metric(metric)?.values ?? []).map { $0.map { $0 / scale } }
        let measured = values.compactMap { $0 }
        let mean = additive && !measured.isEmpty ? measured.reduce(0, +) / Double(measured.count) : nil
        controls({
            if let i = focus, axis.titles.indices.contains(i) {
                return .init(title: axis.titles[i], value: values.indices.contains(i) ? values[i].map(reading) : nil)
            }
            if let mean {
                return .init(title: historyLabel(period == .year ? "monthlyAverage" : "avg"), value: reading(mean), dashed: true)
            }
            return .init(title: " ")
        }())
        if data.contains(where: { $0.value > 0 }) {
            HistoryColumns(labels: axis.labels, bars: data,
                           ticks: metric == .hit ? [0, 25, 50, 75, 100]
                               : HistoryScale.ticks(to: max(HistoryColumns.maximum(data), mean ?? 0), hours: metric == .time),
                           axis: tick, focus: $focus, average: mean, height: 184, labeled: axis.labeled, current: axis.current,
                           reading: reading) { i in state.openTasks { $0.range = Self.range(overview, bin: i) } }
            HistoryLegend(entries: shown.map { g in
                let value = focus.flatMap { g.values.indices.contains($0) ? g.values[$0] : nil }
                return .init(name: g.short ?? g.name, color: g.color,
                             value: focus == nil ? reading(g.total) : value.flatMap { $0 > 0 || !additive ? reading($0) : nil }, spoken: g.name)
            }, minimum: metric == .quota ? 300 : grouping == .project ? 200 : 150)
        } else {
            Text(historyLabel(metric == .quota ? "noQuota" : "empty")).historyNote().frame(maxWidth: .infinity, minHeight: 120)
        }
    }

    // MARK: Hours

    /// Seven days in order, today last; a month or year by weekday.
    private var rows: [HistoryHeatMap.Row] {
        var calendar = Calendar.current
        calendar.firstWeekday = 2
        func weekday(_ ms: Int) -> Int { (calendar.component(.weekday, from: F.date(ms)) + 5) % 7 }
        if period == .week {
            let axis = HistoryStatsAxis(overview)
            return overview.bins.indices.map { .init(label: axis.labels[$0], weekday: weekday(overview.bins[$0].start), current: $0 == axis.current) }
        }
        let monday = calendar.dateInterval(of: .weekOfYear, for: F.date(overview.start))?.start ?? F.date(overview.start)
        return (0..<7).map { i in
            let day = calendar.date(byAdding: .day, value: i, to: monday) ?? monday
            return .init(label: L10n.format(day, .dateTime.weekday(.abbreviated)), weekday: i)
        }
    }

    @ViewBuilder private var hours: some View {
        let span = HistoryTaskRange.span(overview.start, overview.end)
        let open = { (slot: Int) in state.openTasks { $0.range = span; $0.slot = slot } }
        let maps: [(id: String, name: String?, values: [Double?], tint: Color)] = metric == .quota
            ? overview.quota.map { ($0.meter.name, overview.quota.count > 1 ? $0.meter.name : nil, $0.heat, HistoryPalette.quota($0.meter)) }
            : [("all", nil, overview.metric(metric)?.heat ?? [], HistoryPalette.amount)]
        controls({
            guard let slot else {
                guard additive || metric == .quota, maps.count == 1,
                      let top = maps[0].values.indices.max(by: { (maps[0].values[$0] ?? 0) < (maps[0].values[$1] ?? 0) }),
                      let most = maps[0].values[top], most > 0 else { return .init(title: " ") }
                return .init(title: historyLabel("busiestHour"), value: HistoryScreen.slotLabel(top), note: amount(metric, most))
            }
            let values = maps.compactMap { map in map.values.indices.contains(slot) ? map.values[slot] : nil }
            return .init(title: HistoryScreen.slotLabel(slot), value: values.isEmpty ? "—" : values.map { amount(metric, $0) }.joined(separator: " · "))
        }())
        ForEach(maps, id: \.id) { map in
            VStack(alignment: .leading, spacing: 6) {
                if let name = map.name { HistoryLegendItem(color: map.tint, title: name) }
                HistoryHeatMap(rows: rows, values: map.values, tint: map.tint, focus: $slot, onPick: open)
            }
        }
        HStack {
            Spacer()
            HistoryShadeScale(shades: [MainPalette.fill] + [0.05, 0.25, 0.55, 1].map {
                HistoryHeatMap.shade($0, peak: 1, tint: maps.first?.tint ?? HistoryPalette.amount)
            })
        }
    }
}

/// Folders ranked by the number chosen above, which also sets the bar beside
/// each name.
struct HistoryProjectsCard: View {
    @ObservedObject var state: HistoryPageState
    let overview: HistoryOverview
    let metric: HistoryMetric
    @State private var expanded = false
    private typealias F = HistoryFormat

    enum Column: Hashable {
        case tokens, value, quota, time, hit
        /// The quota column holds a share for each service that has one, up to `services` in a row.
        func width(services: Int) -> CGFloat {
            switch self {
            case .tokens: 58
            case .value: 62
            case .quota: services > 2 ? 150 : services > 1 ? 100 : 92
            case .time: 84
            case .hit: 62
            }
        }
        var name: String {
            switch self {
            case .tokens: historyLabel("tokens")
            case .value: historyLabel("value")
            case .quota: L10n.text("overview.quota_used")
            case .time: historyLabel("time")
            case .hit: historyLabel("column.hit")
            }
        }
    }
    /// A column nobody has a number for is left out. Cache hits show when they are charted;
    /// in a narrow window they take the place of the task time, so project names stay readable.
    static func columns(_ metric: HistoryMetric, shares: Int, width: CGFloat) -> [Column] {
        [.tokens, .value] + (shares > 0 ? [.quota] : []) + (metric != .hit ? [.time] : width < 640 ? [.hit] : [.time, .hit])
    }
    private var sorted: Column {
        switch metric {
        case .tokens: .tokens
        case .value: .value
        case .time: .time
        case .hit: .hit
        case .quota: .quota
        }
    }
    private func score(_ p: HistoryProjectStat) -> Double {
        switch metric {
        case .tokens: Double(p.usage.tokens.total)
        case .value: p.usage.apiDollars ?? 0
        case .time: Double(p.usage.runningMS)
        case .hit: p.usage.tokens.hitPercent ?? -1
        case .quota: p.services.reduce(0) { $0 + ($1.usage.estimatedPoints ?? 0) }
        }
    }

    var body: some View {
        let all = overview.projects.sorted { a, b in
            let x = score(a), y = score(b)
            return x != y ? x > y : (a.project, a.host ?? "") < (b.project, b.host ?? "")
        }
        let shown = expanded ? all : Array(all.prefix(8))
        let shares = all.map { $0.services.filter { $0.usage.estimatedPoints != nil }.count }.max() ?? 0
        let peak = metric == .hit ? 100 : all.map(score).max() ?? 0
        WidthReader { width in
            let columns = Self.columns(metric, shares: shares, width: width)
            MainSection(title: historyLabel("projects")) {
                HStack(spacing: 10) {
                    ForEach(columns, id: \.self) { column in
                        Text(column.name).foregroundStyle(column == sorted ? .primary : .secondary).fixedSize()
                            .frame(width: column.width(services: shares), alignment: .trailing)
                    }
                }.font(.system(size: 11.5)).padding(.trailing, TaskTable.inset - 4).accessibilityHidden(true)
            } content: {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(shown.indices, id: \.self) { i in
                        let p = shown[i]
                        if i > 0 { RowDivider(leading: TaskTable.inset) }
                        HistoryProjectLine(stat: p, name: state.choices.project(p.project, host: p.host), columns: columns, sorted: sorted, services: shares,
                                           share: width < 640 || columns.contains(.hit) ? nil : peak > 0 ? max(0, score(p)) / peak : 0) {
                            state.openTasks { $0.range = .span(overview.start, overview.end); $0.project = p.project; $0.host = p.host }
                        }
                    }
                    if !expanded, all.count > shown.count {
                        RowDivider(leading: TaskTable.inset)
                        Button(historyLabel("showAll", F.count(overview.projectCount))) { expanded = true }.buttonStyle(.link).font(.system(size: 12))
                            .padding(.leading, TaskTable.inset).frame(height: 36)
                    }
                }.mainCardSurface(radius: 14)
            }
        }
    }
}

/// A click opens the project's tasks.
private struct HistoryProjectLine: View {
    let stat: HistoryProjectStat
    let name: String
    let columns: [HistoryProjectsCard.Column]
    let sorted: HistoryProjectsCard.Column
    /// The most shares one row of the table shows.
    let services: Int
    /// Of the first project's, where there is room for the bar.
    let share: Double?
    let open: () -> Void
    @State private var hovered = false
    private typealias F = HistoryFormat

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                HStack(spacing: 7) {
                    Text(name).font(.system(size: 12.5)).truncationMode(.middle)
                    HStack(spacing: 3) {
                        ForEach(stat.services, id: \.provider) { s in
                            Circle().fill(HistoryPalette.service(s.provider)).frame(width: 6, height: 6).accessibilityLabel(s.provider.displayName)
                        }
                    }
                }
                Spacer(minLength: 0)
                if let share { HistoryMeter(fraction: share, color: HistoryPalette.amount).frame(width: 72) }
                ForEach(columns, id: \.self) { column in
                    cell(column).foregroundStyle(column == sorted ? .primary : .secondary).fixedSize()
                        .frame(width: column.width(services: services), alignment: .trailing)
                        .accessibilityElement(children: .combine).accessibilityLabel(column.name + " " + spoken(column))
                }
            }
            .historyTableRow().padding(.horizontal, TaskTable.inset).frame(height: 36)
            .background(RowHighlight(hovered: hovered))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }
    }

    private var parts: [HistoryServiceUsage] { stat.services.filter { $0.usage.estimatedPoints != nil } }
    private func spoken(_ column: HistoryProjectsCard.Column) -> String {
        column == .quota ? parts.map { $0.provider.displayName + " " + F.percent($0.usage.estimatedPoints) }.joined(separator: ", ") : text(column)
    }
    private func text(_ column: HistoryProjectsCard.Column) -> String {
        switch column {
        case .tokens: F.tokensCell(Double(stat.usage.tokens.total))
        case .value: F.dollars(stat.usage.apiDollars)
        case .time: F.duration(stat.usage.runningMS)
        case .hit: F.percentCell(stat.usage.tokens.hitPercent)
        case .quota: "—"
        }
    }
    @ViewBuilder private func cell(_ column: HistoryProjectsCard.Column) -> some View {
        let parts = parts
        if column == .quota, !parts.isEmpty {
            HStack(spacing: 6) {
                ForEach(parts, id: \.provider) { s in
                    HStack(spacing: 3) {
                        // One service's share needs no dot; the row shows whose it is.
                        if stat.services.count > 1 { Circle().fill(HistoryPalette.service(s.provider)).frame(width: 5, height: 5) }
                        Text(F.percent(s.usage.estimatedPoints))
                    }
                }
            }
        } else { Text(text(column)) }
    }
}

/// A thin bar on a track, for a share beside its number.
struct HistoryMeter: View {
    /// Without one only the space is kept, for a header row.
    let fraction: Double?
    let color: Color
    var height: CGFloat = 6
    var body: some View {
        GeometryReader { geo in
            if let fraction {
                Capsule().fill(MainPalette.fill)
                if fraction > 0 { Capsule().fill(color).frame(width: max(height, geo.size.width * CGFloat(min(1, fraction)))) }
            }
        }.frame(height: height).accessibilityHidden(true)
    }
}
