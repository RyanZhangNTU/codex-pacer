import Charts
import SwiftUI
import PacerCore

struct HistoryQuotaCard: View {
    @ObservedObject var state: HistoryPageState
    let readings: [HistoryAllowance]
    let model: IslandModel?
    private typealias F = HistoryFormat

    /// Services with quota windows, a wallet or credits have a page here.
    static func covers(_ provider: AgentProvider) -> Bool { HarnessRegistry.descriptor(for: provider)?.balance != nil }

    private var providers: [AgentProvider] {
        var choices = Set(readings.map(\.provider))
        choices.formUnion((model?.enabledProviders ?? []).filter(Self.covers))
        return choices.sorted(by: HarnessRegistry.orderedBefore)
    }

    var body: some View {
        let choices = providers
        let selected = state.quotaProvider.flatMap { choices.contains($0) ? $0 : nil } ?? choices.first
        let selection = Binding(get: { selected }, set: { state.quotaProvider = $0; state.resetDetails = false })
        // The whole line has to fit, so the title is never cut.
        ViewThatFits(in: .horizontal) {
            PageHeader(title: SettingsPane.quota.title) { HistoryServiceChoice(providers: choices, selection: selection, all: false) }
            PageHeader(title: SettingsPane.quota.title) { HistoryServiceChoice(providers: choices, selection: selection, all: false, menu: true) }
        }
        if let provider = selected {
            if HarnessRegistry.descriptor(for: provider)?.hasQuotaWindows == true {
                if let groups = provider.quotaGroups, let group = group(provider) {
                    MainSegmented(options: groups.ids.map { ($0, groups.name($0)) },
                                  selection: Binding(get: { group }, set: { state.quotaGroup = $0 }), label: provider.displayName)
                }
                cycles(.init(provider, group: group(provider)))
            } else if let model {
                HistoryBalance(model: model, provider: provider).id(provider)
            }
        }
    }

    /// The quota that the page is about. It starts with the one on the island.
    private func group(_ provider: AgentProvider) -> String? {
        guard let groups = provider.quotaGroups else { return nil }
        if let chosen = state.quotaGroup, groups.ids.contains(chosen) { return chosen }
        return model?.selectedGroup(provider, groups) ?? readings.first { $0.provider == provider }?.group ?? groups.ids.first
    }

    @ViewBuilder private func cycles(_ meter: HistoryQuotaMeter) -> some View {
        let provider = meter.provider
        let weekly = readings.first { $0.meter == meter && $0.minutes == 10080 }
        let short = readings.first { $0.meter == meter && $0.minutes == 300 }
        if let model, model.enabledProviders.contains(provider) {
            HistoryAccount(model: model, meter: meter, showsResetExpiryDetails: $state.resetDetails).id(meter)
        } else if model != nil {
            MainCard { CardRow(title: historyLabel("quotaOff")) }
        }
        if let series = weekly ?? short, series.total.observed != nil {
            MainSection(title: historyLabel("recentHours")) { HistoryCard { HistoryQuotaStrip(allowance: series) } }
        }
        if let short, !short.windows.isEmpty {
            MainSection(title: historyLabel("windows"), note: historyLabel("recentDays", "7")) {
                HistoryCard { HistoryWindows(state: state, allowance: short) }
            }
        }
        if let weekly, !weekly.cycles.isEmpty {
            MainSection(title: historyLabel("pastCycles")) {
                if weekly.cycles.contains(where: { $0.value != nil }) {
                    Text(historyLabel("cycleValueNote")).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            } content: { HistoryCard { HistoryCycles(allowance: weekly) } }
            MainSection(title: historyLabel("weekly"), help: historyLabel("estimator.note")) { HistoryCard {
                if weekly.cycles.contains(where: { !$0.observations.isEmpty }) {
                    HStack(alignment: .top, spacing: 22) {
                        VStack(alignment: .leading, spacing: 8) {
                            HistoryDots(allowance: weekly)
                        }
                        weeklyFacts(weekly, short: short).frame(width: 242)
                    }
                } else {
                    Text(historyLabel("warmup")).historyNote()
                }
            } }
        }
    }

    /// A limit in whole dollars, like the cycle labels beside it.
    private func limit(_ dollars: Double) -> String { dollars >= 10 ? F.wholeDollars(dollars) : F.dollars(dollars) }

    @ViewBuilder
    private func weeklyFacts(_ weekly: HistoryAllowance, short: HistoryAllowance?) -> some View {
        if let current = weekly.cycles.last, let dollars = current.apiDollars {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(historyLabel("api")).historyNote()
                    if current.partial { Text(historyLabel("partial")).historyNote() }
                }
                Text(historyLabel("oneWeek", limit(dollars))).historyValue(20)
                if !weekly.models.isEmpty {
                    Text(historyLabel("basis")).historyNote().padding(.top, 4)
                    ForEach(weekly.models, id: \.model) { HistoryModelLine(cap: $0, provider: weekly.provider) }
                }
                if let value = short?.cycles.last?.apiDollars ?? short?.typicalDollars {
                    HistoryLine("short", historyLabel("estimate", limit(value)))
                }
                if let change = current.changePercent {
                    if current.possibleReduction {
                        Text(historyLabel("limitDown", F.percent(abs(change)))).foregroundStyle(MainPalette.attention)
                    } else {
                        HistoryLine("relative", (change > 0 ? "+" : "") + F.percent(change))
                    }
                }
                HistoryLine("confidenceTitle", historyLabel("confidence", F.count(current.support)))
            }
        } else {
            Text(historyLabel("warmup")).historyNote()
        }
    }
}

/// One of the service's newest models and how many of its tokens the limit
/// holds. A model with extra included usage says so.
private struct HistoryModelLine: View {
    let cap: HistoryModelCap
    let provider: AgentProvider
    var body: some View {
        VStack(spacing: 8) {
            Rectangle().fill(MainPalette.separator).frame(height: 1)
            HStack(spacing: 6) {
                Text(ModelDisplay.name(cap.model, provider: provider))
                if cap.times != 1 {
                    Text(historyLabel("timesUsage", HistoryFormat.number(cap.times, 1))).historyNote()
                }
                Spacer()
                Text(HistoryFormat.tokens(cap.tokens))
            }
        }
    }
}

/// When a window began. One that follows an early reset, a reset card or a
/// plan change can keep the old deadline, so it begins where the last one stopped.
private func historyBegin(_ rows: [HistoryCycle], _ i: Int) -> Int {
    i > 0 && rows[i].start < rows[i - 1].reset ? max(rows[i].start, rows[i - 1].last) : rows[i].start
}

private extension HistoryAllowance {
    /// A line above the plot for "Plan changed", so it never covers a value.
    var planLine: CGFloat { cycles.dropFirst().contains(where: \.planChanged) ? 14 : 0 }
}

private struct HistoryCycles: View {
    let allowance: HistoryAllowance
    private typealias F = HistoryFormat
    var body: some View {
        let rows = allowance.cycles
        let color = HistoryPalette.quota(allowance.meter)
        let average = allowance.averageUsed, ran = rows.last { $0.exhaustedAt != nil }?.exhaustedAt
        HStack(alignment: .center, spacing: 22) {
            chart(rows, color)
            VStack(alignment: .leading, spacing: 7) {
                if let avg = average {
                    let count = allowance.averageCycleCount
                    let label = count == 1 ? historyLabel("oneCycle") : historyLabel("cycles", F.count(count))
                    HistoryFact(title: label, value: F.percent(avg))
                }
                if let ran { HistoryLine("runsOut", historyLabel("earlyTime", F.day(ran)), divided: average != nil) }
                if let current = rows.last, current.provisional {
                    let parts = [historyLabel("quotaUsed", F.percent(current.used)), current.projected.map { historyLabel("projected", F.percent($0)) }]
                    HistoryLine("cycle", parts.compactMap { $0 }.joined(separator: " · "), divided: average != nil || ran != nil)
                }
            }.font(.system(size: 12)).frame(width: 242)
        }
    }
    private func chart(_ rows: [HistoryCycle], _ color: Color) -> some View {
        Chart {
            ForEach(Array(rows.indices), id: \.self) { i in
                let row = rows[i]
                let x = PlottableValue.value(historyLabel("cycle"), String(i))
                let hasProjection = (row.projected ?? 0) > row.used
                if let end = row.projected, hasProjection {
                    BarMark(x: x, yStart: .value("", row.used), yEnd: .value("", end), width: .fixed(28))
                        .clipShape(HistoryBarShape(maximumWidth: 28))
                        .foregroundStyle(color.opacity(HistoryChart.secondaryOpacity))
                }
                BarMark(x: x, yStart: .value("", 0.0), yEnd: .value("", row.used), width: .fixed(28))
                    .clipShape(HistoryBarShape(maximumWidth: 28))
                    .foregroundStyle(color.opacity(row.interrupted || row.coverageGap ? HistoryChart.secondaryOpacity : 1))
                    .annotation(position: .top, spacing: 4) {
                        HistoryChart.label(F.percent(row.used))
                            .offset(x: hasProjection ? 32 : 0)
                    }
            }
        }
        .historyYAxis(top: 100, endPadding: 16 + allowance.planLine) { F.percent($0) }
        .chartXScale(range: .plotDimension(startPadding: 0, endPadding: rows.count > 4 ? 26 : 0))
        .chartXAxis {
            AxisMarks(values: rows.indices.map(String.init)) { v in
                if let key = v.as(String.self), let i = Int(key), rows.indices.contains(i) {
                    let row = rows[i]
                    AxisValueLabel {
                        VStack(spacing: 1) {
                            HistoryChart.label(row.provisional ? historyLabel("cycle") : F.day(historyBegin(rows, i)))
                            if let value = row.value { HistoryChart.label(F.wholeDollars(value)) }
                            if let ended = row.ended, ended != .plan {
                                Text(historyLabel(ended == .redeemed ? "redeemed" : "earlyReset"))
                                    .font(HistoryChart.labelFont).foregroundStyle(MainPalette.attention).lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
        // A plan change sits between two windows, so it is drawn by position.
        .chartBackground { proxy in
            GeometryReader { geo in
                if let anchor = proxy.plotFrame {
                    let rect = geo[anchor]
                    ForEach(rows.indices.filter { $0 > 0 && rows[$0].planChanged }, id: \.self) { i in
                        if let a = proxy.position(forX: String(i - 1)), let b = proxy.position(forX: String(i)) {
                            let x = rect.minX + (a + b) / 2
                            Path { p in
                                p.move(to: CGPoint(x: x, y: rect.minY))
                                p.addLine(to: CGPoint(x: x, y: rect.maxY))
                            }.stroke(HistoryChart.reference, style: HistoryChart.dashed)
                            HistoryChart.label(historyLabel("planChange")).fixedSize()
                                .offset(x: x + 4, y: rect.minY)
                        }
                    }
                }
            }
        }
        .frame(height: 160 + allowance.planLine)
    }
}

private struct HistoryDots: View {
    let allowance: HistoryAllowance
    private typealias F = HistoryFormat
    var body: some View {
        let rows = allowance.cycles
        let color = HistoryPalette.quota(allowance.meter)
        let maximum = rows.map { row in
            max((row.apiDollars ?? 0) / 100, row.observations.map(\.dollarsPerPoint).max() ?? 0)
        }.max() ?? 0
        let ticks = HistoryScale.ticks(to: maximum), top = ticks.last ?? 1
        Text(historyLabel("point")).historyNote()
        Chart {
            ForEach(Array(rows.indices), id: \.self) { i in
                let row = rows[i]
                if row.planChanged, i > 0 {
                    RuleMark(x: .value("", Double(i))).lineStyle(HistoryChart.dashed).foregroundStyle(HistoryChart.reference)
                        .annotation(position: i > rows.count / 2 ? .leading : .trailing, alignment: .top, spacing: 4) {
                            HistoryChart.label(historyLabel("planChange"))
                        }
                }
                if let cap = row.apiDollars {
                    RuleMark(xStart: .value("", Double(i)), xEnd: .value("", Double(i+1)),
                             y: .value("", cap / 100)).foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 2))
                }
                ForEach(row.observations.indices, id: \.self) { index in
                    let dot = row.observations[index]
                    let begin = historyBegin(rows, i)
                    let fraction = Double(dot.at - begin) / Double(max(1, row.reset - begin))
                    PointMark(x: .value(historyLabel("cycle"), Double(i) + min(1, max(0, fraction))),
                              y: .value(historyLabel("point"), dot.dollarsPerPoint))
                        .symbol {
                            if dot.included {
                                Circle().fill(color).frame(width: 6, height: 6)
                                    .overlay(Circle().stroke(MainPalette.card, lineWidth: 0.8))
                            } else if dot.dollarsPerPoint < top * 0.02 {
                                Circle().fill(Color.gray.opacity(0.18)).frame(width: 2, height: 2)
                            } else {
                                Circle().fill(Color.gray.opacity(0.5)).frame(width: 3.5, height: 3.5)
                            }
                        }
                }
            }
        }
        .chartXScale(domain: 0...Double(max(1, rows.count)))
        .chartXAxis {
            // Each label starts where its window starts.
            AxisMarks(values: rows.indices.map(Double.init)) { value in
                if let f = value.as(Double.self), rows.indices.contains(Int(f)) {
                    AxisValueLabel(anchor: .topLeading) { HistoryChart.label(F.day(historyBegin(rows, Int(f)))) }
                }
            }
        }
        .historyYAxis(ticks: ticks, padding: 4, endPadding: 4 + allowance.planLine) { top >= 10 ? F.wholeDollars($0) : "$" + F.number($0, HistoryScale.decimals(ticks)) }
        .frame(height: 154 + allowance.planLine)
        FlowRow(spacing: 14, lineSpacing: 4) {
            HistoryLegendItem(color: color, title: historyLabel("onlyLocal"))
            HistoryLegendItem(color: .gray.opacity(0.5), title: historyLabel("alsoOther"))
        }
    }
}

/// The last week's five-hour windows, one bar each, split at the quota's own
/// reset times. Full windows are bright and say when they ran out; the line
/// above splits the hovered one between this Mac and other devices, and a
/// click opens its tasks.
struct HistoryWindows: View {
    @ObservedObject var state: HistoryPageState
    let allowance: HistoryAllowance
    @State private var focus: Int?
    private typealias F = HistoryFormat
    private static let dim = 0.38

    private func day(_ ms: Int) -> String { L10n.format(F.date(ms), .dateTime.weekday(.abbreviated)) }
    private func ended(_ end: HistoryCycleEnd) -> String? {
        switch end {
        case .redeemed: historyLabel("redeemed")
        case .early: historyLabel("earlyReset")
        case .plan: historyLabel("planChange")
        }
    }

    /// The window under the pointer, or how many ran out.
    private func readout(_ rows: [HistoryWindowUse]) -> HistoryReadout {
        guard let i = focus, rows.indices.contains(i) else {
            return .init(title: historyLabel("shortUsed"), value: F.count(rows.filter { $0.exhaustedAt != nil }.count))
        }
        let w = rows[i]
        return .init(title: day(w.start) + " " + F.time(w.start) + "–" + F.time(w.reset), value: F.percent(w.used),
                     note: [w.exhaustedAt.map { historyLabel("ranOutAt", F.time($0)) },
                            w.local.map { historyLabel("shortLocal") + " " + F.percent($0) },
                            w.other.map { historyLabel("other") + " " + F.percent($0) },
                            w.ended.flatMap(ended)].compactMap { $0 }.joined(separator: " · "))
    }

    var body: some View {
        let rows = allowance.windows
        let color = HistoryPalette.quota(allowance.meter)
        let calendar = Calendar.current
        // Each day's first window carries the day's name.
        let firsts = Set(rows.indices.filter { i in i == 0 || !calendar.isDate(F.date(rows[i].start), inSameDayAs: F.date(rows[i - 1].start)) })
        // Times above full windows keep apart on a narrow chart.
        let spacing = max(1, Int((34 * Double(rows.count) / 600).rounded(.up)))
        var last = -spacing
        let timed = Set(rows.indices.filter { i in
            guard rows[i].exhaustedAt != nil, i - last >= spacing else { return false }
            last = i
            return true
        })
        readout(rows)
        Chart {
            ForEach(rows.indices, id: \.self) { i in
                let w = rows[i]
                BarMark(x: .value(historyLabel("windows"), String(i)), yStart: .value("", 0.0), yEnd: .value("", w.used),
                        width: .ratio(0.62))
                    .clipShape(HistoryBarShape(maximumWidth: 18))
                    .foregroundStyle(color.opacity(w.exhaustedAt != nil ? 1 : Self.dim))
                    .accessibilityLabel(day(w.start) + " " + F.time(w.start))
                    .accessibilityValue(F.percent(w.used))
                    .annotation(position: .top, spacing: 3) {
                        if let at = w.exhaustedAt, timed.contains(i) { HistoryChart.label(F.time(at)) }
                    }
            }
        }
        .historyColumnsAxis(rows.map { day($0.start) }, labeled: firsts, current: nil)
        .historyYAxis(top: 100, endPadding: 16) { F.percent($0) }
        .chartBackground { HistoryFocusBand(proxy: $0, count: rows.count, focus: focus) }
        .chartOverlay { proxy in
            HistoryPointer(proxy: proxy, count: rows.count, focus: $focus) { i in
                let w = rows[i], now = Int(state.now().timeIntervalSince1970 * 1000)
                state.openTasks { $0.range = .span(w.start, max(w.start + 1, min(w.reset, now))); $0.provider = allowance.provider }
            }
        }
        .frame(height: 132)
        HStack(spacing: 14) {
            HistoryLegendItem(color: color, title: historyLabel("fullWindow"))
            HistoryLegendItem(color: color.opacity(Self.dim), title: historyLabel("openWindow"))
        }
    }
}

struct HistoryQuotaStrip: View {
    let allowance: HistoryAllowance
    @State private var focus: Int?
    private typealias F = HistoryFormat

    static func bars(_ allowance: HistoryAllowance, grouped: Bool) -> [HistoryBar] {
        let color = HistoryPalette.quota(allowance.meter)
        let group = grouped ? allowance.provider.rawValue : ""
        var result = [HistoryBar]()
        for (i, bar) in allowance.bars.enumerated() {
            guard let total = bar.observed else { continue }
            let key = grouped || bar.local == nil ? allowance.provider.displayName : historyLabel("local")
            result.append(.init(index: i, key: key, color: color, value: bar.local ?? total, group: group))
            if let other = bar.other {
                result.append(.init(index: i, key: historyLabel("other"),
                                    color: color.opacity(HistoryChart.secondaryOpacity), value: other, group: group))
            }
        }
        return result
    }

    var body: some View {
        let slot = focus.flatMap { allowance.bars.indices.contains($0) ? allowance.bars[$0] : nil }
        let total = slot ?? allowance.total, color = HistoryPalette.quota(allowance.meter)
        HStack(spacing: 12) {
            Text(F.percent(total.observed)).historyValue()
            // A gap can withhold the total split while individual bars still have both shares.
            if total.local != nil || allowance.bars.contains(where: { $0.local != nil }) {
                HistoryLegendItem(color: color, title: historyLabel("shortLocal") + (total.local.map { " " + F.percent($0) } ?? ""))
                HistoryLegendItem(color: color.opacity(HistoryChart.secondaryOpacity),
                                  title: historyLabel("other") + (total.other.map { " " + F.percent($0) } ?? ""))
            }
            Spacer(minLength: 0)
            if let slot { HistoryReadout(title: F.time(slot.start) + "–" + F.time(slot.start + 900_000)) }
        }
        // Label every third whole hour, whatever time the window starts.
        let calendar = Calendar.current
        let hours = Set(allowance.bars.indices.filter { i in
            let time = calendar.dateComponents([.hour, .minute], from: F.date(allowance.bars[i].start))
            return time.minute == 0 && (time.hour ?? 1).isMultiple(of: 3)
        })
        let bars = Self.bars(allowance, grouped: false)
        HistoryColumns(labels: allowance.bars.map { F.time($0.start) }, bars: bars,
                       ticks: HistoryScale.ticks(to: max(4, HistoryColumns.maximum(bars))), axis: { F.percent($0) },
                       focus: $focus, height: 104, axisLabelWidth: 40, labeled: hours)
    }
}

struct HistoryBalance: View {
    @ObservedObject var model: IslandModel
    let provider: AgentProvider
    @State private var showsWallet = false
    var body: some View {
        if provider == .deepseek {
            MainSection(title: L10n.text("deepseek.section.balance")) {
                Text(model.deepseekBalanceFreshness).font(.system(size: 11.5)).foregroundStyle(.secondary)
            } content: { HistoryCard {
                Text(model.deepseekWallet.balance.map { DeepSeekDialPresentation.amount($0.total, currency: $0.currency) } ?? "—").historyValue(20)
                if let week = DeepSeekSoloPresentation.week(model.deepseekWallet) {
                    CardDisclosure(title: historyLabel("wallet"), summary: showsWallet ? nil : week.title, isExpanded: $showsWallet)
                    if showsWallet { WeekBarsChart(value: week, tint: provider.tint, onMainPage: true) }
                }
            } }
        } else {
            if let connection = model.harnessAccount(provider) {
                HistoryCard {
                    HarnessAccountCard(connection: connection, settings: model.creditSettings(provider), now: model.now)
                }
            }
            if let week = model.harnessWeek(provider) {
                HistoryCard { WeekBarsChart(value: week, tint: provider.tint, onMainPage: true) }
            }
        }
    }
}
