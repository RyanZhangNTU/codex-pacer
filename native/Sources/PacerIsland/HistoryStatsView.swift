import Charts
import PacerCore
import SwiftUI

/// Colors that tell a chart's groups apart. A service keeps its own color, and
/// a service's further models take lighter shades of it.
enum HistoryPalette {
    /// Soft, like the services' own tints, and none of them.
    static let projects: [Color] = [
        Color(red: 0.42, green: 0.62, blue: 0.95), Color(red: 0.95, green: 0.66, blue: 0.38),
        Color(red: 0.5, green: 0.78, blue: 0.48), Color(red: 0.74, green: 0.56, blue: 0.92),
        Color(red: 0.94, green: 0.53, blue: 0.6)
    ]
    static let other = Color.secondary.opacity(0.4)

    static func model(_ provider: AgentProvider, rank: Int) -> Color {
        provider.tint.opacity([1, 0.62, 0.4, 0.26][min(rank, 3)])
    }
    /// Ranks each service's models in the order they are listed.
    static func modelRanks(_ keys: [(AgentProvider, String)]) -> [String: Int] {
        var seen: [AgentProvider: Int] = [:], ranks: [String: Int] = [:]
        for (provider, model) in keys where ranks[provider.rawValue + "/" + model] == nil {
            ranks[provider.rawValue + "/" + model] = seen[provider, default: 0]
            seen[provider, default: 0] += 1
        }
        return ranks
    }
}

/// Stats for a week, month or year, built from each day's rollup: five tiles
/// pick what the chart below shows; activity, models, projects, cache and
/// spending follow. Every chart has a readout, and a click opens the matching
/// tasks.
struct HistoryStatsView: View {
    @ObservedObject var state: HistoryPageState
    let overview: HistoryOverview
    private typealias F = HistoryFormat

    /// Quota needs readings in the period; without them the tiles start at tokens.
    private var metric: HistoryMetric {
        let chosen = state.query.metric
        return chosen == .quota && overview.quota.isEmpty ? .tokens : chosen
    }

    var body: some View {
        if !overview.insights.isEmpty { highlights }
        if overview.usage == nil && overview.quota.isEmpty {
            MainCard { CardRow(title: historyLabel("empty")) }
        } else {
            HistoryStatsUsage(state: state, overview: overview, metric: metric)
        }
        HistoryActivityCard(state: state, activity: overview.activity)
        if overview.models.contains(where: { $0.usage.tokens.total > 0 || $0.generation != nil || $0.throughput != nil }) {
            HistoryModelsCard(state: state, overview: overview)
        }
        if !overview.projects.isEmpty { HistoryProjectsCard(state: state, overview: overview, metric: metric) }
        bottom
    }

    /// The period's own label: "This week" while it runs, its dates after.
    static func periodNote(_ overview: HistoryOverview) -> String {
        guard overview.next == nil else { return overview.title }
        switch overview.period {
        case .week: return historyLabel("thisWeek")
        case .month: return historyLabel("thisMonth")
        case .year: return historyLabel("thisYear")
        case .day: return overview.title
        }
    }

    private var highlights: some View {
        HistoryCard {
            HistoryHeading("insights", Self.periodNote(overview))
            VStack(spacing: 0) {
                ForEach(overview.insights.indices, id: \.self) { index in
                    let item = overview.insights[index]
                    if index > 0 { Divider() }
                    HStack(spacing: 12) {
                        Image(systemName: Self.symbol(item)).foregroundStyle(item.severity == .attention ? MainPalette.attention : .secondary)
                            .frame(width: 26, height: 26).background(MainPalette.fill, in: RoundedRectangle(cornerRadius: 7))
                        Text(item.text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }.frame(minHeight: 42)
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

    @ViewBuilder private var bottom: some View {
        let saved = overview.savings.reduce(0) { $0 + $1.saved }
        let cache = overview.cache
        let spends = overview.spending
        let showsCache = cache != nil || saved > 0
        if showsCache || !spends.isEmpty {
            HStack(alignment: .top, spacing: 14) {
                if showsCache {
                    HistoryCard {
                        HistoryHeading("cache")
                        if saved > 0 { HistoryLine("saved", historyLabel("estimate", F.dollars(saved))) }
                        if let cache {
                            HistoryLine("compaction", F.count(cache.automatic))
                            if let name = cache.topProject, let count = cache.topCount {
                                HistoryLine("most", state.choices.project(name, host: cache.topHost) + " · " + F.count(count))
                            }
                            HistoryLine("rewrites", F.count(cache.rewrites))
                            ForEach(cache.extra, id: \.provider) { row in
                                let amount = row.cny.map(F.money) ?? F.percent(row.points)
                                HistoryLine(row.cny == nil ? "extra" : "extraCost",
                                            row.provider.displayName + " · " + historyLabel("estimate", amount))
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .top)
                }
                if !spends.isEmpty {
                    VStack(spacing: 14) {
                        ForEach(spends, id: \.provider) { spend in
                            HistorySpendCard(spend: spend, labels: overview.bins.map(\.label), period: overview.period) { i in
                                state.openTasks { $0.range = HistoryStatsUsage.range(overview, bin: i) }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .top)
                }
            }
        }
    }
}

/// The five tiles and the chart they drive.
struct HistoryStatsUsage: View {
    @ObservedObject var state: HistoryPageState
    let overview: HistoryOverview
    let metric: HistoryMetric
    private typealias F = HistoryFormat
    private var period: HistoryPeriod { overview.period }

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
        HistoryCard {
            HStack(alignment: .firstTextBaseline) {
                HistoryHeading("usage", facts)
                Spacer()
                if overview.usage?.partial == true { Text(historyLabel("partial")).historyNote() }
            }
            HStack(alignment: .top, spacing: 10) {
                ForEach([HistoryMetric.tokens, .value, .time, .hit, .quota], id: \.self) { tile($0) }
            }
            chartHeader
            if state.query.axis == .hour { heat } else { bars }
        }
    }

    private var facts: String? {
        guard let u = overview.usage else { return nil }
        return [historyLabel("tasks") + " " + F.count(u.tasks), historyLabel("requests") + " " + F.count(u.requests),
                historyLabel("peak") + " " + F.count(u.peak)].joined(separator: " · ")
    }

    // MARK: Tiles

    private func amount(_ m: HistoryMetric, _ value: Double?) -> String {
        switch m {
        case .tokens: F.tokens(value)
        case .value: F.dollars(value)
        case .time: value.map { F.duration(Int($0)) } ?? "—"
        case .hit, .quota: F.percent(value)
        }
    }
    private func title(_ m: HistoryMetric) -> String {
        // The tile names its own measure; a month or year shows weekly quota.
        m == .quota && period != .week ? historyLabel("quotaWeekly") : historyLabel(m.rawValue)
    }
    /// Short, to fit a tile.
    private var comparison: String { historyLabel("versus." + period.rawValue) }

    @ViewBuilder private func tile(_ m: HistoryMetric) -> some View {
        let series = overview.metric(m)
        let enabled = m == .quota ? !overview.quota.isEmpty : series?.total != nil
        let selected = m == metric && enabled
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button { state.update { $0.metric = m } } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(title(m)).historyNote().lineLimit(1)
                if m == .quota {
                    HStack(spacing: 8) {
                        ForEach(overview.quota, id: \.provider) { q in
                            HStack(spacing: 4) {
                                Circle().fill(q.provider.tint).frame(width: 6, height: 6)
                                Text(F.percent(q.total)).historyValue(overview.quota.count > 1 ? 16 : 19).minimumScaleFactor(0.7)
                            }
                        }
                        if overview.quota.isEmpty { Text("—").historyValue(19) }
                    }
                    let prior = overview.quota.compactMap { $0.previous.map(F.percent) }
                    Text(prior.isEmpty ? " " : comparison + " " + prior.joined(separator: " · ")).historyNote().lineLimit(1)
                        .minimumScaleFactor(0.65)
                } else {
                    Text(amount(m, series?.total)).historyValue(19).minimumScaleFactor(0.6)
                    Text(note(m, series)).historyNote().lineLimit(1).minimumScaleFactor(0.8)
                }
                HistoryTrend(lines: trend(m, series), selected: selected).frame(height: 20)
            }
            .padding(.horizontal, 11).padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.primary.opacity(0.07) : Color.clear, in: shape)
            .overlay(shape.strokeBorder(selected ? Color.primary.opacity(0.35) : MainPalette.separator, lineWidth: selected ? 1.2 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.5)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private func note(_ m: HistoryMetric, _ series: HistoryMetricSeries?) -> String {
        guard let series, let previous = series.previous else { return " " }
        if m == .hit { return comparison + " " + F.percent(previous) }
        return F.delta(series.total, previous).map { comparison + " " + $0 } ?? " "
    }
    private func trend(_ m: HistoryMetric, _ series: HistoryMetricSeries?) -> [HistoryTrend.Line] {
        if m == .quota { return overview.quota.map { .init(values: $0.values, color: $0.provider.tint) } }
        return series.map { [.init(values: $0.values, color: .primary)] } ?? []
    }

    // MARK: Chart

    private var chartHeader: some View {
        HStack(spacing: 8) {
            let unit = state.query.axis == .hour ? historyLabel("hour") : historyLabel(period == .year ? "perMonth" : "perDay")
            Text(unit + " · " + title(metric)).font(.system(size: 13, weight: .semibold))
            Spacer()
            if state.query.axis == .date, groupings.count > 1 {
                OutlineMenu(title: historyLabel("groupBy"), selection: Binding(get: { grouping }, set: { g in state.update { $0.grouping = g } }),
                            options: groupings.map { ($0, historyLabel("by." + $0.rawValue)) })
            }
            MainSegmented(options: [(.date, historyLabel("date")), (.hour, historyLabel("hour"))],
                          selection: state.binding(\.axis), label: historyLabel("usage"))
        }
    }

    /// The bin holding today, while the period runs.
    private var today: Int? {
        guard overview.next == nil else { return nil }
        return overview.bins.firstIndex { $0.start <= overview.through && overview.through < $0.end }
    }
    /// An even spread of labels, with today's always shown.
    private var labeled: Set<Int> {
        let count = overview.bins.count, step = max(1, count / 9)
        var result = Set(stride(from: 0, to: count, by: step))
        if let today, !result.contains(today) {
            // Neighbors give way only where labels are spread out.
            result.subtract([today - 1, today + 1])
            result.insert(today)
        }
        return result
    }
    private var labels: [String] {
        let today = today
        return overview.bins.indices.map { i in i == today && period != .year ? historyLabel("today") : overview.bins[i].label }
    }

    /// One shown group of the chart: its name, color and value per bin.
    struct Group {
        let key: String
        let name: String
        let color: Color
        let values: [Double]
        let total: Double
        var column = ""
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
        case .other: return historyLabel("otherGroup")
        }
    }

    var groups: [Group] {
        let bins = overview.bins.count
        if metric == .quota {
            return overview.quota.flatMap { q -> [Group] in
                let locals = q.locals.map { $0 ?? 0 }
                let rest = q.values.indices.map { max(0, (q.values[$0] ?? 0) - (q.locals[$0] ?? 0)) }
                let known = q.locals.contains { $0 != nil }
                var result = [Group(key: q.provider.rawValue + "/local", name: q.provider.displayName + (known ? " · " + historyLabel("local") : ""),
                                    color: q.provider.tint, values: known ? locals : q.values.map { $0 ?? 0 },
                                    total: known ? (q.local ?? 0) : (q.total ?? 0), column: q.provider.rawValue)]
                if known {
                    result.append(Group(key: q.provider.rawValue + "/other", name: q.provider.displayName + " · " + historyLabel("other"),
                                        color: q.provider.tint.opacity(0.42), values: rest,
                                        total: max(0, (q.total ?? 0) - (q.local ?? 0)), column: q.provider.rawValue))
                }
                return result
            }
        }
        guard let series = overview.metric(metric) else { return [] }
        let key = metric == .hit ? HistoryTokenGrouping.service.rawValue : grouping.rawValue
        let rows = series.groups[key] ?? []
        let ranks = HistoryPalette.modelRanks(rows.compactMap { row in row.group.provider.flatMap { p in row.group.model.map { (p, $0) } } })
        var projects = 0, machines = 0
        return rows.map { row in
            let g = row.group
            let color: Color
            switch g.kind {
            case .service: color = g.provider?.tint ?? HistoryPalette.other
            case .read: color = .teal
            case .input: color = .blue
            case .output: color = .orange
            case .model:
                color = g.provider.map { HistoryPalette.model($0, rank: ranks[$0.rawValue + "/" + (g.model ?? "")] ?? 0) } ?? HistoryPalette.other
            case .project:
                color = HistoryPalette.projects[projects % HistoryPalette.projects.count]; projects += 1
            case .local: color = .blue
            case .collaboration: color = .purple
            case .machine:
                color = [Color.teal, .orange, .pink, .green, .indigo][machines % 5]; machines += 1
            case .other: color = HistoryPalette.other
            }
            let values = metric == .time ? row.values.map { $0 / 3_600_000 } : row.values
            return Group(key: name(g) + "/" + g.kind.rawValue + (g.host ?? ""), name: name(g), color: color, values: values,
                         total: row.total, column: metric == .hit ? (g.provider?.rawValue ?? "") : "")
        }.filter { _ in bins > 0 }
    }

    private func readout(_ value: Double) -> String {
        metric == .time ? F.duration(Int((value * 3_600_000).rounded())) : amount(metric, value)
    }

    @ViewBuilder private var bars: some View {
        let shown = groups
        let data = shown.flatMap { g in
            g.values.indices.map { HistoryBar(index: $0, key: g.name, color: g.color, value: g.values[$0], group: g.column) }
        }
        let values = overview.metric(metric)?.values ?? []
        let measured = metric == .time ? values.compactMap { $0.map { $0 / 3_600_000 } } : values.compactMap { $0 }
        let additive = metric == .tokens || metric == .value || metric == .time
        let mean = additive && !measured.isEmpty ? measured.reduce(0, +) / Double(measured.count) : nil
        if data.contains(where: { $0.value > 0 }) {
            HistoryBars(labels: labels, bars: data, average: mean, metric: metric, onPick: { i in
                state.openTasks { $0.range = Self.range(overview, bin: i) }
            }, labeled: labeled, readout: readout, total: additive, current: today)
        } else {
            Text(historyLabel(metric == .quota ? "noQuota" : "empty")).historyNote().frame(height: 120)
        }
        HStack(alignment: .top, spacing: 14) {
            FlowRow(spacing: 14, lineSpacing: 5) {
                ForEach(shown, id: \.key) { g in
                    HistoryLegendItem(color: g.color, title: g.name + "  " + (metric == .time ? F.duration(Int(g.total)) : amount(metric, g.total)))
                        .fixedSize()
                }
            }
            if let mean { Text(historyLabel("average") + " " + readout(mean)).historyNote().fixedSize() }
        }
    }

    @ViewBuilder private var heat: some View {
        let span = HistoryTaskRange.span(overview.start, overview.end)
        if metric == .quota {
            ForEach(overview.quota, id: \.provider) { q in
                HistoryHeatMap(title: overview.quota.count > 1 ? q.provider.displayName : nil, values: q.heat, tint: q.provider.tint,
                               format: { F.percent($0) }) { slot in state.openTasks { $0.range = span; $0.slot = slot } }
            }
        } else {
            HistoryHeatMap(values: overview.metric(metric)?.heat ?? [], tint: .primary,
                           format: { metric == .time ? F.duration(Int($0)) : amount(metric, $0) }) { slot in
                state.openTasks { $0.range = span; $0.slot = slot }
            }
        }
    }
}

/// Small lines of a tile: each bin's value, broken where a bin has none.
struct HistoryTrend: View {
    struct Line {
        let values: [Double?]
        let color: Color
    }
    let lines: [Line]
    var selected = true
    var body: some View {
        Canvas { ctx, size in
            let peak = lines.flatMap { $0.values.compactMap { $0 } }.max() ?? 0
            guard peak > 0 else { return }
            for line in lines {
                let n = max(1, line.values.count - 1)
                var path = Path(), open = false
                for (i, value) in line.values.enumerated() {
                    guard let value else { open = false; continue }
                    let p = CGPoint(x: size.width * CGFloat(i) / CGFloat(n), y: size.height - 2 - (size.height - 4) * CGFloat(value / peak))
                    if open { path.addLine(to: p) } else { path.move(to: p); open = true }
                }
                ctx.stroke(path, with: .color(line.color.opacity(selected ? 0.9 : 0.5)),
                           style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
            }
        }.accessibilityHidden(true)
    }
}

/// Speeds by model: each line is the median, its shade the 10th to 90th
/// percentile; switch to TTFT or the response speed with the first-token wait.
struct HistoryModelsCard: View {
    @ObservedObject var state: HistoryPageState
    let overview: HistoryOverview
    @State private var measure = Measure.generation
    @State private var byHour = false
    @State private var focus: Int?
    private typealias F = HistoryFormat

    enum Measure: String, CaseIterable { case generation, ttft, throughput }

    private var models: [HistoryModelStat] { Array(overview.models.prefix(8)) }
    private var ranks: [String: Int] { HistoryPalette.modelRanks(overview.models.map { ($0.provider, $0.model) }) }
    private func color(_ m: HistoryModelStat) -> Color {
        HistoryPalette.model(m.provider, rank: ranks[m.provider.rawValue + "/" + m.model] ?? 0)
    }

    private func bands(_ m: HistoryModelStat) -> [HistoryBand?] {
        switch measure {
        case .generation: return m.basis == .generation ? (byHour ? m.byHour : m.byDate) : []
        case .ttft: return byHour ? m.ttftByHour : m.ttftByDate
        case .throughput: return byHour ? m.throughputByHour : m.throughputByDate
        }
    }
    private func format(_ value: Double) -> String { measure == .ttft ? F.seconds(value) : F.rate(value) }
    /// Up to four models with a reading, the busiest first.
    private var charted: [HistoryModelStat] {
        Array(models.filter { bands($0).contains { $0 != nil } }.prefix(4))
    }
    private var labels: [String] {
        byHour ? (0..<24).map { F.count($0) } : overview.bins.map(\.label)
    }

    var body: some View {
        let lines = charted
        HistoryCard {
            HStack(spacing: 8) {
                HistoryHeading("model", HistoryStatsView.periodNote(overview))
                Spacer()
                OutlineMenu(title: historyLabel("speed"), selection: $measure,
                            options: Measure.allCases.map { ($0, historyLabel($0.rawValue)) })
                MainSegmented(options: [(false, historyLabel("date")), (true, historyLabel("hour"))],
                              selection: $byHour, label: historyLabel("model"))
            }
            if lines.isEmpty {
                Text(historyLabel("noSpeed")).historyNote().frame(height: 60)
            } else {
                chart(lines)
                HStack(spacing: 14) {
                    ForEach(lines, id: \.model) { m in
                        HStack(spacing: 5) {
                            Capsule().fill(color(m)).frame(width: 14, height: 2.5)
                            Text(m.name).historyNote()
                        }
                    }
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(Color.secondary.opacity(0.3)).frame(width: 14, height: 9)
                        Text(historyLabel("bandNote")).historyNote()
                    }
                    Spacer(minLength: 0)
                }
            }
            table
        }
    }

    private struct Point: Identifiable {
        let id: String
        let x: Int
        let band: HistoryBand
        let series: String
        let color: Color
    }
    private func points(_ lines: [HistoryModelStat]) -> [Point] {
        var result: [Point] = []
        for m in lines {
            var run = 0
            for (i, band) in bands(m).enumerated() {
                guard let band else { run += 1; continue }
                let series = m.provider.rawValue + "/" + m.model + "#\(run)"
                result.append(.init(id: series + "/\(i)", x: i, band: band, series: series, color: color(m)))
            }
        }
        return result
    }

    private func chart(_ lines: [HistoryModelStat]) -> some View {
        let data = points(lines)
        let axis = labels
        let shown = Set(stride(from: 0, to: axis.count, by: byHour ? 3 : max(1, axis.count / 9)))
        let top = HistoryChart.top((data.map(\.band.high).max() ?? 0).nextUp, minimumStep: measure == .ttft ? 100 : 1)
        return Chart {
            ForEach(data) { p in
                AreaMark(x: .value("", String(p.x)), yStart: .value("", min(p.band.low, top)), yEnd: .value("", min(p.band.high, top)),
                         series: .value("", p.series))
                    .foregroundStyle(p.color.opacity(0.16)).interpolationMethod(.monotone)
            }
            ForEach(data) { p in
                LineMark(x: .value("", String(p.x)), y: .value("", min(p.band.median, top)), series: .value("", p.series))
                    .foregroundStyle(p.color).lineStyle(HistoryChart.line).interpolationMethod(.monotone)
                    .symbol { Circle().fill(p.color).frame(width: HistoryChart.dot, height: HistoryChart.dot) }
            }
            if let focus { RuleMark(x: .value("", String(focus))).foregroundStyle(HistoryChart.reference).lineStyle(.init(lineWidth: 1)) }
        }
        // Days and hours are categories, so points and labels share the band centres.
        .chartXScale(domain: axis.indices.map(String.init))
        .historyYAxis(top: top, padding: 3) { format($0) }
        .chartXAxis {
            AxisMarks(values: axis.indices.map(String.init)) { value in
                if let key = value.as(String.self), let i = Int(key), shown.contains(i) { AxisValueLabel { HistoryChart.label(axis[i]) } }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                if let anchor = proxy.plotFrame {
                    let rect = geo[anchor]
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            if case .active(let p) = phase, rect.contains(p) {
                                focus = proxy.value(atX: p.x - rect.minX, as: String.self).flatMap(Int.init)
                            } else { focus = nil }
                        }
                    if let i = focus {
                        let items = data.filter { $0.x == i }
                        if !items.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(byHour ? HistoryFormat.count(i) + ":00" : axis[i]).bold()
                                ForEach(items) { p in
                                    let name = lines.first { p.series.hasPrefix($0.provider.rawValue + "/" + $0.model + "#") }?.name ?? ""
                                    Text(name + "  " + format(p.band.median) + "  (" + format(p.band.low) + "–" + format(p.band.high) + ")")
                                }
                            }.font(.caption).padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                                .frame(maxWidth: .infinity, alignment: i < axis.count / 2 ? .trailing : .leading)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
        }
        .frame(height: 150)
    }

    // MARK: Table

    private enum Column: CaseIterable { case name, tokens, share, value, speed, ttft, change }
    private func width(_ c: Column) -> CGFloat? {
        switch c {
        case .name: nil
        case .tokens: 64
        case .share: 100
        case .value: 76
        case .speed: 86
        case .ttft: 60
        case .change: 100
        }
    }
    private var table: some View {
        VStack(spacing: 0) {
            row(nil).foregroundStyle(.secondary).padding(.bottom, 6)
            ForEach(models, id: \.model) { m in
                Divider()
                Button {
                    state.openTasks { $0.range = .span(overview.start, overview.end); $0.provider = m.provider; $0.model = m.model }
                } label: { row(m).contentShape(Rectangle()).padding(.vertical, 7) }.buttonStyle(.plain)
            }
        }
    }
    private func speed(_ m: HistoryModelStat) -> HistoryBand? { m.basis == .generation ? m.generation : m.throughput }
    private func change(_ m: HistoryModelStat) -> String {
        guard let now = speed(m)?.median, let before = m.previous?.median, before > 0 else { return "—" }
        let diff = now / before - 1
        if abs(diff) < 0.03 { return historyLabel("speedSame") }
        return historyLabel(diff > 0 ? "speedUp" : "speedDown", F.percent(abs(diff) * 100))
    }
    private func row(_ m: HistoryModelStat?) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                if let m { Capsule().fill(color(m)).frame(width: 12, height: 2.5) }
                Text(m?.name ?? historyLabel("model"))
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(m.map { F.tokens(Double($0.usage.tokens.total)) } ?? historyLabel("tokens"))
                .frame(width: width(.tokens), alignment: .trailing)
            Group {
                if let m {
                    HStack(spacing: 8) {
                        GeometryReader { geo in
                            Capsule().fill(color(m)).frame(width: geo.size.width * CGFloat(min(1, m.share ?? 0)))
                        }.frame(width: 48, height: 5).background(MainPalette.fill, in: Capsule())
                        Text(F.percent(m.share.map { $0 * 100 }))
                    }
                } else { Text(historyLabel("tokenShare")) }
            }.frame(width: width(.share), alignment: .leading)
            Text(m.map { F.dollars($0.usage.apiDollars) } ?? historyLabel("value")).frame(width: width(.value), alignment: .trailing)
            Text(m.map { F.rate(speed($0)?.median) } ?? historyLabel("median")).frame(width: width(.speed), alignment: .trailing)
            Text(m.map { F.seconds($0.ttft?.median) } ?? "TTFT").frame(width: width(.ttft), alignment: .trailing)
            Text(m.map(change) ?? historyLabel("versus." + overview.period.rawValue)).frame(width: width(.change), alignment: .trailing)
        }.historyTableRow()
    }
}

/// Folders ranked by the tile in use; that column's header stands out.
struct HistoryProjectsCard: View {
    @ObservedObject var state: HistoryPageState
    let overview: HistoryOverview
    let metric: HistoryMetric
    @State private var expanded = false
    private typealias F = HistoryFormat

    private enum Column { case project, services, trend, time, tokens, value, hit, quota }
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
    private var rows: [HistoryProjectStat] {
        overview.projects.sorted { a, b in
            let x = score(a), y = score(b)
            return x != y ? x > y : (a.project, a.host ?? "") < (b.project, b.host ?? "")
        }
    }
    private func share(_ u: HistoryUsage) -> Double {
        switch metric {
        case .value: u.apiDollars ?? 0
        case .time: Double(u.runningMS)
        default: Double(u.tokens.total)
        }
    }
    private func trend(_ p: HistoryProjectStat) -> [Double?] {
        switch metric {
        case .value: p.value
        case .time: p.time
        default: p.tokens
        }
    }

    var body: some View {
        let all = rows
        let shown = expanded ? all : Array(all.prefix(8))
        HistoryCard {
            HistoryHeading("projects", historyLabel("sortedBy", historyLabel(metric == .quota ? "share" : metric.rawValue)))
            VStack(spacing: 0) {
                row(nil).padding(.bottom, 6)
                ForEach(shown, id: \.project) { p in
                    Divider()
                    Button {
                        state.openTasks { $0.range = .span(overview.start, overview.end); $0.project = p.project; $0.host = p.host }
                    } label: { row(p).contentShape(Rectangle()).padding(.vertical, 7) }.buttonStyle(.plain)
                }
            }
            if all.count > shown.count || overview.projectCount > all.count {
                Button(historyLabel("showAll", F.count(overview.projectCount))) { expanded = true }
                    .buttonStyle(.link).font(.system(size: 12)).disabled(expanded)
            }
        }
    }

    private func header(_ key: String, _ column: Column) -> some View {
        Text(historyLabel(key)).foregroundStyle(column == sorted ? Color.primary : .secondary)
            .fontWeight(column == sorted ? .semibold : .regular)
    }
    private func row(_ p: HistoryProjectStat?) -> some View {
        HStack(spacing: 8) {
            Group {
                if let p { Text(state.choices.project(p.project, host: p.host)).truncationMode(.middle) } else { header("project", .project) }
            }.frame(minWidth: 110, maxWidth: .infinity, alignment: .leading)
            Group {
                if let p {
                    let total = max(1e-9, p.services.reduce(0) { $0 + share($1.usage) })
                    GeometryReader { geo in
                        HStack(spacing: 1) {
                            ForEach(p.services, id: \.provider) { s in
                                s.provider.tint.frame(width: max(0, geo.size.width * CGFloat(share(s.usage) / total) - 1))
                            }
                        }.clipShape(Capsule())
                    }.frame(height: 5)
                } else { header("column.services", .services) }
            }.frame(width: 54)
            Group {
                if let p { HistoryTrend(lines: [.init(values: trend(p), color: .secondary)]).frame(height: 16) }
                else { header("trend", .trend) }
            }.frame(width: 48)
            Group { if let p { Text(F.duration(p.usage.runningMS)) } else { header("time", .time) } }
                .frame(width: 78, alignment: .trailing)
            Group { if let p { Text(F.tokens(Double(p.usage.tokens.total))) } else { header("tokens", .tokens) } }
                .frame(width: 54, alignment: .trailing)
            Group { if let p { Text(F.dollars(p.usage.apiDollars)) } else { header("column.value", .value) } }
                .frame(width: 72, alignment: .trailing)
            Group { if let p { Text(F.percent(p.usage.tokens.hitPercent)) } else { header("column.hit", .hit) } }
                .frame(width: 66, alignment: .trailing)
            Group {
                if let p {
                    let parts = p.services.filter { $0.usage.estimatedPoints != nil }
                    HStack(spacing: 6) {
                        if parts.isEmpty { Text("—") }
                        ForEach(parts, id: \.provider) { s in
                            HStack(spacing: 3) {
                                Circle().fill(s.provider.tint).frame(width: 5, height: 5)
                                Text(F.percent(s.usage.estimatedPoints))
                            }
                        }
                    }
                } else { header("share", .quota) }
            }.frame(width: 96, alignment: .trailing)
        }.historyTableRow()
    }
}
