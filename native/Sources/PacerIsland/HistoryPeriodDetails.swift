import SwiftUI
import Charts
import PacerCore

struct HistoryPeriodDetails: View {
    @ObservedObject var state: HistoryPageState
    let page: HistoryPeriodPage
    private typealias F = HistoryFormat
    var body: some View {
        if !page.speed.isEmpty {
            HistorySpeedCard(state: state, page: page)
        }
        if !page.projects.isEmpty {
            HistoryCard {
                HistoryHeading("projects", historyLabel(page.summary.metric.rawValue))
                let maximum = page.projects.flatMap(\.services).map { value($0.usage) }.max() ?? 0
                project(nil, maximum: maximum)
                ForEach(page.projects.indices, id: \.self) { i in
                    Divider()
                    let item = page.projects[i]
                    Button { state.update { $0.project = item.project; $0.host = item.host } } label: {
                        project(item, maximum: maximum).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(item.project == nil)
                }
                if page.projectCount > page.projects.count { Text(historyLabel("partial")).historyNote() }
            }
        }
        if let cache = page.cache {
            HistoryCard {
                HistoryHeading("cache")
                HistoryLine("compaction", F.count(cache.automatic))
                if let name = cache.topProject, let count = cache.topCount {
                    HistoryLine("most", name + " · " + F.count(count))
                }
                HistoryLine("rewrites", F.count(cache.rewrites))
                ForEach(cache.extra, id: \.provider) { row in
                    let amount = row.cny.map(F.money) ?? F.percent(row.points)
                    HistoryLine(row.cny == nil ? "extra" : "extraCost", row.provider.displayName + " · " + historyLabel("estimate", amount))
                }
            }
        }
    }
    private func value(_ u: HistoryUsage) -> Double {
        switch page.summary.metric {
        case .time: Double(u.runningMS)
        case .tokens: Double(u.tokens.total)
        case .quota: u.estimatedPoints ?? 0
        case .hit: u.tokens.hitPercent ?? 0
        }
    }
    private func project(_ item: HistoryProject?, maximum: Double) -> some View {
        HStack(spacing: 8) {
            Text(item.map { $0.project ?? historyLabel("unknown") } ?? historyLabel("project"))
                .frame(maxWidth: .infinity, alignment: .leading)
            if let item {
                VStack(spacing: 2) {
                    ForEach(item.services, id: \.provider) { part in
                        GeometryReader { proxy in
                            Capsule().fill(part.provider.tint).frame(width: proxy.size.width * value(part.usage) / max(1, maximum))
                        }.frame(height: 4).background(MainPalette.fill, in: Capsule())
                    }
                }.frame(width: 74)
            } else { Text(historyLabel("service")).frame(width: 74) }
            Text(item.map { F.duration($0.usage.runningMS) } ?? historyLabel("time")).frame(width: 94, alignment: .leading)
            Text(item.map { F.tokens(Double($0.usage.tokens.total)) } ?? historyLabel("tokens")).frame(width: 68, alignment: .leading)
            Text(item.map { F.percent($0.usage.tokens.hitPercent) } ?? historyLabel("hit")).frame(width: 82, alignment: .leading)
            if let item {
                let rows = item.services.filter { $0.usage.estimatedPoints != nil }
                HStack(spacing: 4) {
                    if rows.isEmpty { Text("—") }
                    ForEach(rows, id: \.provider) { part in
                        Text(F.percent(part.usage.estimatedPoints)).foregroundStyle(part.provider.tint).help(part.provider.displayName)
                    }
                }.frame(width: 100, alignment: .leading)
            } else { Text(historyLabel("share")).frame(width: 100, alignment: .leading) }
        }.historyTableRow().foregroundStyle(item == nil ? Color.secondary : .primary)
    }
}

/// Merge the selected period's spend and the independent account history
/// into one card per service. Either source can have data before the other.
struct HistorySpending: View {
    @ObservedObject var state: HistoryPageState
    let summary: HistorySummary?
    let model: IslandModel?

    private var weeks: [AgentProvider: DeepSeekSoloPresentation.Week] {
        guard let model else { return [:] }
        var result: [AgentProvider: DeepSeekSoloPresentation.Week] = [:]
        for p in model.enabledProviders where state.query.provider == nil || state.query.provider == p {
            if p == .deepseek {
                result[p] = DeepSeekSoloPresentation.week(model.deepseekWallet)
            } else if HarnessRegistry.descriptor(for: p)?.reportsAccountCredits == true {
                result[p] = model.harnessWeek(p)
            }
        }
        return result
    }

    var body: some View {
        let history = weeks
        let recorded = summary?.spending ?? []
        let providers = Set(recorded.map(\.provider)).union(history.keys).sorted(by: HarnessRegistry.orderedBefore)
        ForEach(providers, id: \.self) { provider in
            HistorySpendCard(provider: provider, week: history[provider],
                             spend: recorded.first { $0.provider == provider }, summary: summary, openDay: state.openDay)
        }
    }
}

private struct HistorySpendCard: View {
    let provider: AgentProvider
    let week: DeepSeekSoloPresentation.Week?
    let spend: HistorySpend?
    let summary: HistorySummary?
    let openDay: (Int) -> Void
    @State private var showsWallet = false
    private typealias F = HistoryFormat

    var body: some View {
        HistoryCard {
            HistoryHeading("cost", provider.displayName)
            if let spend, let summary {
                HStack {
                    Text(amount(spend.total, spend.unit)).historyValue(26)
                    if let delta = F.delta(spend.total, spend.previous) {
                        Text(historyLabel("comparison." + summary.period.rawValue) + " " + delta).historyNote()
                    }
                    Spacer()
                    if spend.partial { Text(historyLabel("partial")).historyNote() }
                }
                let bars: [HistoryBar] = spend.values.indices.compactMap { i in
                    spend.values[i].map { HistoryBar(index: i, key: spend.provider.displayName, color: spend.provider.tint, value: $0) }
                }
                HistoryBars(labels: summary.buckets.map(\.label), bars: bars, average: spend.average) {
                    openDay(summary.buckets[$0].start)
                }
                if let avg = spend.average { HistoryLine("avg", amount(avg, spend.unit)) }
                if let day = spend.highestAt, let highest = spend.values.compactMap({ $0 }).max() {
                    HistoryLine("highest", F.day(day) + " · " + amount(highest, spend.unit))
                }
            }
            if let week {
                if spend != nil { Divider() }
                if provider == .deepseek {
                    CardDisclosure(title: historyLabel("wallet"), summary: showsWallet ? nil : week.title, isExpanded: $showsWallet)
                }
                if provider != .deepseek || showsWallet {
                    WeekBarsChart(value: week, tint: provider.tint, onMainPage: true)
                }
            }
        }
    }

    private func amount(_ value: Double, _ unit: HistorySpend.Unit) -> String {
        unit == .cny ? F.money(value) : F.number(value, 2) + " " + historyLabel("credits")
    }
}

private struct HistorySpeedCard: View {
    @ObservedObject var state: HistoryPageState
    let page: HistoryPeriodPage
    @State private var basis = HistoryRateBasis.generation
    private typealias F = HistoryFormat
    private var labels: [String] {
        if page.axis == .hour {
            return (0..<24).map { F.count($0) }
        }
        return page.summary.buckets.map(\.label)
    }
    private struct Point {
        let i: Int
        let speed: Double
        let group: String
        let color: Color
    }
    private func points(_ rows: [HistoryModelSpeed]) -> [Point] {
        var result: [Point] = []
        for (id, row) in rows.enumerated() {
            var run = 0
            for (i, slot) in (page.axis == .hour ? row.byHour : row.byDate).enumerated() {
                guard let value = slot?.median else { run += 1; continue }
                result.append(.init(i: i, speed: value, group: "\(id)-\(run)", color: color(row, id)))
            }
        }
        return result
    }
    private func color(_ row: HistoryModelSpeed, _ i: Int) -> Color {
        let prior = page.speed.filter { $0.basis == row.basis }.prefix(i)
        if !prior.contains(where: { $0.provider == row.provider }) { return row.provider.tint }
        return [Color.purple, .teal, .pink, .indigo][i % 4]
    }
    var body: some View {
        let preferred = page.speed.contains { $0.basis == basis } ? basis : (page.speed.first?.basis ?? .generation)
        let rows = page.speed.filter { $0.basis == preferred }
        let samples = points(rows)
        let axis = labels
        return HistoryCard {
            HStack {
                HistoryHeading("speed", "t/s")
                Spacer()
                if page.speed.contains(where: { $0.basis != preferred }) {
                    OutlineMenu(title: historyLabel("speed"), selection: $basis,
                                options: [(.generation, historyLabel("generation")), (.throughput, historyLabel("requestSpeed"))])
                } else { Text(historyLabel(preferred.rawValue)).historyNote() }
                MainSegmented(options: [(.date, historyLabel("date")), (.hour, historyLabel("hour"))],
                              selection: state.binding(\.axis), label: historyLabel("speed"))
            }
            Chart {
                ForEach(samples.indices, id: \.self) { i in
                    let point = samples[i]
                    LineMark(x: .value("", point.i), y: .value("t/s", point.speed), series: .value("", point.group))
                        .interpolationMethod(.monotone)
                        .lineStyle(HistoryChart.line).foregroundStyle(point.color)
                        .symbol {
                            Circle().fill(point.color).frame(width: HistoryChart.dot, height: HistoryChart.dot)
                        }
                }
            }
            .chartXScale(domain: 0...max(1, axis.count - 1), range: .plotDimension(padding: 3))
            .historyYAxis(top: HistoryChart.top((samples.map(\.speed).max() ?? 0).nextUp), padding: 3) { F.rate($0) }
            .chartXAxis {
                AxisMarks(values: Array(stride(from: 0, to: axis.count, by: max(1, axis.count / 9)))) { value in
                    if let i = value.as(Int.self), axis.indices.contains(i) { AxisValueLabel { HistoryChart.label(axis[i]) } }
                }
            }.frame(height: 146)
            row(nil, 0)
            ForEach(rows.indices, id: \.self) { i in
                Divider()
                row(rows[i], i)
            }
        }
    }
    private func row(_ model: HistoryModelSpeed?, _ i: Int) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                if let model { Circle().fill(color(model, i)).frame(width: 7, height: 7) }
                Text(model?.name ?? historyLabel("model"))
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(model.map { F.rate($0.overall.median) } ?? historyLabel("median")).frame(width: 112, alignment: .leading)
            Text(model.map { F.seconds($0.overall.ttftMS) } ?? "TTFT").frame(width: 84, alignment: .leading)
            Text(model.map { F.delta($0.overall.median, $0.previous?.median) ?? "—" } ?? historyLabel("comparison." + page.summary.period.rawValue))
                .frame(width: 164, alignment: .leading)
        }.historyTableRow().foregroundStyle(model == nil ? Color.secondary : .primary)
            .help(model.map { historyLabel("samples", F.count($0.overall.samples)) } ?? "")
    }
}
