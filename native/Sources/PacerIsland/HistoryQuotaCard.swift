import Charts
import SwiftUI
import PacerCore

struct HistoryQuotaCard: View {
    @ObservedObject var state: HistoryPageState
    let summary: HistorySummary?
    let model: IslandModel?
    private typealias F = HistoryFormat
    private var providers: [AgentProvider] {
        var choices = Set(summary?.quota.map(\.provider) ?? [])
        for provider in model?.enabledProviders ?? [] where HarnessRegistry.descriptor(for: provider)?.hasQuotaWindows == true {
            choices.insert(provider)
        }
        if let p = state.query.provider {
            return HarnessRegistry.descriptor(for: p)?.hasQuotaWindows == true ? [p] : []
        }
        return choices.sorted(by: HarnessRegistry.orderedBefore)
    }
    var body: some View {
        let choices = providers
        if let provider = state.quotaProvider.flatMap({ choices.contains($0) ? $0 : nil }) ?? choices.first {
            let readings = summary?.quota.filter { $0.provider == provider } ?? []
            let weekly = readings.first { $0.minutes == 10080 }
            let short = readings.first { $0.minutes == 300 }
            let historical = summary?.next != nil
            let showAccount = !historical && model?.enabledProviders.contains(provider) == true
            HistoryCard {
                HStack {
                    HistoryHeading("quota", choices.count == 1 ? provider.displayName : nil)
                    Spacer()
                    if choices.count > 1 {
                        ForEach(choices, id: \.self) { p in
                            HistoryChip(provider: p, selected: provider == p) {
                                state.quotaProvider = p
                                state.resetDetails = false
                            }
                        }
                    }
                }
                if let weekly {
                    HistoryCycles(allowance: weekly, short: short)
                } else if historical {
                    if let short { HistoryLine("shortUsed", F.count(short.exhaustedCount)) }
                    else { Text(historyLabel("noQuota")).historyNote() }
                } else if model?.enabledProviders.contains(provider) == false {
                    Text(historyLabel("quotaOff")).historyNote()
                }
                if showAccount, let model {
                    Divider()
                    HistoryAccount(model: model, provider: provider, showsResetExpiryDetails: $state.resetDetails).id(provider).id("history-current")
                }
                if let weekly {
                    Divider()
                    HistoryHeading("weekly", summary?.estimatorNote)
                    let hasDots = weekly.cycles.contains { cycle in
                        cycle.observations.contains { $0.tokensPerPoint != nil }
                    }
                    if hasDots {
                        HStack(alignment: .top, spacing: 22) {
                            VStack(alignment: .leading, spacing: 8) {
                                HistoryDots(allowance: weekly)
                            }
                            weeklyFacts(weekly.cycles.last, short: short).frame(width: 242)
                        }
                    } else {
                        Text(historyLabel("warmup")).historyNote()
                    }
                }
                if showAccount, let model {
                    HistoryQuotaDetails(model: model, provider: provider).id(provider)
                }
            }
        }
    }

    @ViewBuilder
    private func weeklyFacts(_ current: HistoryCycle?, short: HistoryAllowance?) -> some View {
        if let current, let cap = current.capTokens {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(historyLabel("basis")).historyNote()
                    if current.partial { Text(historyLabel("partial")).historyNote() }
                }
                Text(historyLabel("oneWeek", F.tokens(cap))).historyValue(20)
                if let value = short?.cycles.last?.capTokens ?? short?.typicalTokens {
                    HistoryLine("short", historyLabel("estimate", F.tokens(value)))
                }
                if let change = current.changePercent {
                    if current.possibleReduction {
                        Text(historyLabel("limitDown", F.percent(abs(change)))).foregroundStyle(MainPalette.attention)
                    } else {
                        HistoryLine("relative", (change > 0 ? "+" : "") + F.percent(change))
                    }
                }
                HistoryLine("confidenceTitle", historyLabel("confidence", F.count(current.support)))
                if let text = current.apiText { HistoryLine("api", text) }
            }
        } else {
            Text(historyLabel("warmup")).historyNote()
        }
    }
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
                if let avg = allowance.weeklyAverage { HistoryLine("weekAvg", F.percent(avg)) }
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
        .chartYAxis(.hidden)
        .chartYScale(domain: 0...100, range: .plotDimension(startPadding: 0, endPadding: 16))
        .chartXScale(range: .plotDimension(startPadding: 0, endPadding: rows.count > 4 ? 26 : 0))
        .chartXAxis {
            AxisMarks(values: rows.indices.map(String.init)) { v in
                if let key = v.as(String.self), let i = Int(key), rows.indices.contains(i) {
                    AxisValueLabel { HistoryChart.label(rows[i].provisional ? historyLabel("cycle") : F.day(rows[i].start)) }
                }
            }
        }
        .frame(height: 133)
    }
}

private struct HistoryDots: View {
    let allowance: HistoryAllowance
    private typealias F = HistoryFormat
    var body: some View {
        let rows = allowance.cycles
        let color = allowance.provider.tint
        let maximum = rows.map { row in
            max((row.capTokens ?? 0) / 100, row.observations.compactMap(\.tokensPerPoint).max() ?? 0)
        }.max() ?? 0
        let top = HistoryChart.top(maximum)
        Chart {
            ForEach(Array(rows.indices), id: \.self) { i in
                let row = rows[i]
                if let cap = row.capTokens {
                    RuleMark(xStart: .value("", Double(i)), xEnd: .value("", Double(i+1)),
                             y: .value("", cap / 100)).foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 2))
                }
                ForEach(row.observations.indices, id: \.self) { index in
                    let dot = row.observations[index]
                    if let tokens = dot.tokensPerPoint {
                        let fraction = Double(dot.at - row.start) / Double(max(1, row.reset - row.start))
                        PointMark(x: .value(historyLabel("cycle"), Double(i) + min(1, max(0, fraction))),
                                  y: .value(historyLabel("point"), tokens))
                            .symbol {
                                if dot.included {
                                    Circle().fill(color).frame(width: 6, height: 6)
                                        .overlay(Circle().stroke(MainPalette.card, lineWidth: 0.8))
                                } else if tokens < top * 0.02 {
                                    Circle().fill(Color.gray.opacity(0.18)).frame(width: 2, height: 2)
                                } else {
                                    Circle().fill(Color.gray.opacity(0.5)).frame(width: 3.5, height: 3.5)
                                }
                            }
                    }
                }
            }
        }
        .chartXScale(domain: 0...Double(max(1, rows.count)))
        .chartXAxis {
            AxisMarks(values: rows.indices.map { Double($0) + 0.5 }) { value in
                if let f = value.as(Double.self), rows.indices.contains(Int(f)) {
                    AxisValueLabel { HistoryChart.label(F.day(rows[Int(f)].start)) }
                }
            }
        }
        .historyYAxis(top: top, padding: 4) { F.tokens($0) }
        .frame(height: 154)
        VStack(alignment: .leading, spacing: 4) {
            HistoryLegendItem(color: color, title: historyLabel("onlyLocal"))
            HistoryLegendItem(color: .gray.opacity(0.5), title: historyLabel("alsoOther"))
            Text(historyLabel("point")).historyNote()
        }
    }
}
