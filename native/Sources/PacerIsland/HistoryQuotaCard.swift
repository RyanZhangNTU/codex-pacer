import Charts
import SwiftUI
import PacerCore

struct HistoryQuotaCard: View {
    @ObservedObject var state: HistoryPageState
    let readings: [HistoryAllowance]
    let model: IslandModel?
    private typealias F = HistoryFormat

    private var providers: [AgentProvider] {
        var choices = Set(readings.map(\.provider))
        for p in model?.enabledProviders ?? [] where HarnessRegistry.descriptor(for: p)?.balance != nil {
            choices.insert(p)
        }
        return choices.sorted(by: HarnessRegistry.orderedBefore)
    }

    var body: some View {
        let choices = providers
        let selected = state.quotaProvider.flatMap { choices.contains($0) ? $0 : nil } ?? choices.first
        PageHeader(title: SettingsPane.quota.title) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(choices, id: \.self) { p in
                        HistoryChip(provider: p, selected: selected == p) {
                            state.quotaProvider = p
                            state.resetDetails = false
                        }
                    }
                }
            }.fixedSize(horizontal: choices.count < 4, vertical: true)
        }
        if let provider = selected {
            if HarnessRegistry.descriptor(for: provider)?.hasQuotaWindows == true {
                cycles(provider)
            } else if let model {
                HistoryBalance(model: model, provider: provider).id(provider)
            }
        }
    }

    @ViewBuilder private func cycles(_ provider: AgentProvider) -> some View {
        let weekly = readings.first { $0.provider == provider && $0.minutes == 10080 }
        let short = readings.first { $0.provider == provider && $0.minutes == 300 }
        if let model, model.enabledProviders.contains(provider) {
            HistoryCard {
                HistoryAccount(model: model, provider: provider, showsResetExpiryDetails: $state.resetDetails)
                HistoryQuotaDetails(model: model, provider: provider)
            }.id(provider)
        } else if model != nil {
            MainCard { CardRow(title: historyLabel("quotaOff")) }
        }
        if let series = weekly ?? short, series.total.observed != nil {
            HistoryCard {
                HistoryHeading("recentHours")
                HistoryQuotaStrip(allowance: series)
            }
        }
        if let short, !short.windows.isEmpty {
            HistoryCard {
                HistoryHeading("windows", historyLabel("windowsNote"))
                HistoryWindows(state: state, allowance: short)
            }
        }
        if let weekly, !weekly.cycles.isEmpty {
            HistoryCard {
                HistoryHeading("pastCycles", weekly.cycles.contains { $0.value != nil } ? historyLabel("cycleValueNote") : nil)
                HistoryCycles(allowance: weekly, short: short)
            }
            HistoryCard {
                HistoryHeading("weekly", historyLabel("estimator.note"))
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
            }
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

private struct HistoryCycles: View {
    let allowance: HistoryAllowance
    let short: HistoryAllowance?
    private typealias F = HistoryFormat
    var body: some View {
        let rows = allowance.cycles
        let color = allowance.provider.tint
        HStack(alignment: .center, spacing: 22) {
            chart(rows, color)
            VStack(alignment: .leading, spacing: 7) {
                if let avg = allowance.averageUsed {
                    let count = allowance.averageCycleCount
                    let label = count == 1 ? historyLabel("oneCycle") : historyLabel("cycles", F.count(count))
                    HistoryFact(title: label, value: F.percent(avg))
                }
                if let ran = rows.last(where: { $0.exhaustedAt != nil })?.exhaustedAt {
                    HistoryLine("runsOut", historyLabel("earlyTime", F.day(ran)))
                }
                if let current = rows.last, current.provisional {
                    let parts = [historyLabel("quotaUsed", F.percent(current.used)), current.projected.map { historyLabel("projected", F.percent($0)) }]
                    HistoryLine("cycle", parts.compactMap { $0 }.joined(separator: " · "))
                }
                if let short { HistoryLine("shortUsed", F.count(short.exhaustedCount)) }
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
        .historyYAxis(top: 100, endPadding: 16) { F.percent($0) }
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
        .frame(height: 160)
    }
}

private struct HistoryDots: View {
    let allowance: HistoryAllowance
    private typealias F = HistoryFormat
    var body: some View {
        let rows = allowance.cycles
        let color = allowance.provider.tint
        let maximum = rows.map { row in
            max((row.apiDollars ?? 0) / 100, row.observations.map(\.dollarsPerPoint).max() ?? 0)
        }.max() ?? 0
        let top = HistoryChart.top(maximum)
        Chart {
            ForEach(Array(rows.indices), id: \.self) { i in
                let row = rows[i]
                if row.planChanged, i > 0 {
                    RuleMark(x: .value("", Double(i))).lineStyle(HistoryChart.dashed).foregroundStyle(HistoryChart.reference)
                        .annotation(position: .trailing, alignment: .top, spacing: 4) {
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
        .historyYAxis(top: top, padding: 4) { top >= 10 ? F.wholeDollars($0) : "$" + F.number($0, 2) }
        .frame(height: 154)
        VStack(alignment: .leading, spacing: 4) {
            HistoryLegendItem(color: color, title: historyLabel("onlyLocal"))
            HistoryLegendItem(color: .gray.opacity(0.5), title: historyLabel("alsoOther"))
            Text(historyLabel("point")).historyNote()
        }
    }
}

/// The last week's five-hour windows, one bar each, split at the quota's own
/// reset times. Full windows are bright and say when they ran out; the
/// readout splits this Mac from other devices, and a click opens the tasks.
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

    var body: some View {
        let rows = allowance.windows
        let tint = allowance.provider.tint
        let calendar = Calendar.current
        // Each day's first window carries the day's name.
        let firsts = rows.indices.filter { i in i == 0 || !calendar.isDate(F.date(rows[i].start), inSameDayAs: F.date(rows[i - 1].start)) }
        // Times above full windows keep apart on a narrow chart.
        let spacing = max(1, Int((34 * Double(rows.count) / 600).rounded(.up)))
        var last = -spacing
        let timed = Set(rows.indices.filter { i in
            guard rows[i].exhaustedAt != nil, i - last >= spacing else { return false }
            last = i
            return true
        })
        Chart {
            ForEach(rows.indices, id: \.self) { i in
                let w = rows[i]
                BarMark(x: .value(historyLabel("windows"), String(i)), yStart: .value("", 0.0), yEnd: .value("", w.used),
                        width: .ratio(0.62))
                    .clipShape(HistoryBarShape(maximumWidth: 18))
                    .foregroundStyle(tint.opacity(w.exhaustedAt != nil ? 1 : Self.dim))
                    .opacity(focus == nil || focus == i ? 1 : 0.7)
                    .accessibilityLabel(day(w.start) + " " + F.time(w.start))
                    .accessibilityValue(F.percent(w.used))
                    .annotation(position: .top, spacing: 3) {
                        if let at = w.exhaustedAt, timed.contains(i) { HistoryChart.label(F.time(at)) }
                    }
            }
        }
        .chartXAxis {
            AxisMarks(values: firsts.map(String.init)) { v in
                if let key = v.as(String.self), let i = Int(key), firsts.contains(i) {
                    AxisValueLabel { HistoryChart.label(day(rows[i].start)) }
                }
            }
        }
        .historyYAxis(top: 100, endPadding: 16) { F.percent($0) }
        .chartOverlay { proxy in
            GeometryReader { geo in
                if let anchor = proxy.plotFrame {
                    let rect = geo[anchor]
                    let index = { (p: CGPoint) -> Int? in
                        guard rect.contains(p) else { return nil }
                        return proxy.value(atX: p.x - rect.minX, as: String.self).flatMap(Int.init).flatMap { rows.indices.contains($0) ? $0 : nil }
                    }
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            if case .active(let p) = phase { focus = index(p) } else { focus = nil }
                        }
                        .onTapGesture { p in
                            guard let i = index(p) else { return }
                            let w = rows[i], now = Int(state.now().timeIntervalSince1970 * 1000)
                            state.openTasks { $0.range = .span(w.start, max(w.start + 1, min(w.reset, now))); $0.provider = allowance.provider }
                        }
                    if let i = focus, rows.indices.contains(i) {
                        let w = rows[i]
                        VStack(alignment: .leading, spacing: 2) {
                            Text(day(w.start) + " " + F.time(w.start) + "–" + F.time(w.reset)).bold()
                            Text(historyLabel("quotaUsed", F.percent(w.used)))
                            if let at = w.exhaustedAt { Text(historyLabel("ranOutAt", F.time(at))) }
                            if let local = w.local { Text(historyLabel("shortLocal") + " " + F.percent(local)) }
                            if let other = w.other { Text(historyLabel("other") + " " + F.percent(other)) }
                            if let end = w.ended.flatMap(ended) { Text(end).foregroundStyle(MainPalette.attention) }
                        }
                        .font(.caption).padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                        .frame(maxWidth: .infinity, alignment: i < rows.count / 2 ? .trailing : .leading)
                        .allowsHitTesting(false)
                    }
                }
            }
        }
        .frame(height: 124)
        HStack(spacing: 14) {
            HistoryLegendItem(color: tint, title: historyLabel("fullWindow"))
            HistoryLegendItem(color: tint.opacity(Self.dim), title: historyLabel("openWindow"))
            Spacer()
            Text(historyLabel("shortUsed") + " " + F.count(rows.filter { $0.exhaustedAt != nil }.count)).historyNote()
        }
    }
}

struct HistoryQuotaStrip: View {
    let allowance: HistoryAllowance
    private typealias F = HistoryFormat

    static func bars(_ allowance: HistoryAllowance, grouped: Bool) -> [HistoryBar] {
        let p = allowance.provider
        let group = grouped ? p.rawValue : ""
        var result = [HistoryBar]()
        for (i, bar) in allowance.bars.enumerated() {
            guard let total = bar.observed else { continue }
            let key = grouped || bar.local == nil ? p.displayName : historyLabel("local")
            result.append(.init(index: i, key: key, color: p.tint, value: bar.local ?? total, group: group))
            if let other = bar.other {
                result.append(.init(index: i, key: historyLabel("other"),
                                    color: p.tint.opacity(HistoryChart.secondaryOpacity), value: other, group: group))
            }
        }
        return result
    }

    var body: some View {
        let total = allowance.total
        HStack(spacing: 12) {
            Text(F.percent(total.observed)).historyValue()
            // A gap can withhold the total split while individual bars still have both shares.
            if total.local != nil || allowance.bars.contains(where: { $0.local != nil }) {
                HistoryLegendItem(color: allowance.provider.tint,
                                  title: historyLabel("shortLocal") + (total.local.map { " " + F.percent($0) } ?? ""))
                HistoryLegendItem(color: allowance.provider.tint.opacity(HistoryChart.secondaryOpacity),
                                  title: historyLabel("other") + (total.other.map { " " + F.percent($0) } ?? ""))
            }
        }
        // Label every third whole hour, whatever time the window starts.
        let calendar = Calendar.current
        let hours = Set(allowance.bars.indices.filter { i in
            let time = calendar.dateComponents([.hour, .minute], from: F.date(allowance.bars[i].start))
            return time.minute == 0 && (time.hour ?? 1).isMultiple(of: 3)
        })
        HistoryBars(labels: allowance.bars.map { F.time($0.start) }, bars: Self.bars(allowance, grouped: false),
                    metric: .quota, height: 82, axisLabelWidth: 40, labeled: hours)
    }
}

struct HistoryBalance: View {
    @ObservedObject var model: IslandModel
    let provider: AgentProvider
    @State private var showsWallet = false
    var body: some View {
        if provider == .deepseek {
            HistoryCard {
                HStack {
                    Text(L10n.text("deepseek.section.balance")).font(.headline)
                    Spacer()
                    if let balance = model.deepseekWallet.balance {
                        Text(DeepSeekDayDial.amount(balance.total)).historyValue(20)
                    }
                    Text(model.deepseekBalanceFreshness).historyNote()
                }
                if let week = DeepSeekSoloPresentation.week(model.deepseekWallet) {
                    CardDisclosure(title: historyLabel("wallet"), summary: showsWallet ? nil : week.title, isExpanded: $showsWallet)
                    if showsWallet { WeekBarsChart(value: week, tint: provider.tint, onMainPage: true) }
                }
            }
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
