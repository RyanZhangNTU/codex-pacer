import Charts
import SwiftUI
import PacerCore

struct HistoryBar {
    let index: Int
    let key: String
    let color: Color
    let value: Double
    var group = ""
}

struct HistoryBars: View {
    let labels: [String]
    let bars: [HistoryBar]
    var average: Double?
    var metric: HistoryMetric?
    var period: HistoryPeriod?
    var height: CGFloat = 164
    // Keep the plot origin fixed across the per-service quarter-hour strips.
    var axisLabelWidth: CGFloat?
    var onPick: ((Int) -> Void)?
    @State private var focus: Int?
    private func label(_ value: Double, digits: Int = 1) -> String {
        switch metric {
        case .tokens: HistoryFormat.tokens(value)
        case .hit, .quota: HistoryFormat.percent(value)
        default: HistoryFormat.number(value, digits)
        }
    }
    private struct Column: Hashable {
        let index: Int
        let group: String
    }
    private struct Segment {
        let bar: HistoryBar
        let base: Double
        var end: Double { base + bar.value }
        var isTop = true
    }
    private var segments: [Segment] {
        var last: [Column: Int] = [:]
        var result: [Segment] = []
        for bar in bars where bar.value > 0 {
            let column = Column(index: bar.index, group: bar.group)
            let previous = last.updateValue(result.count, forKey: column)
            if let previous { result[previous].isTop = false }
            result.append(Segment(bar: bar, base: previous.map { result[$0].end } ?? 0))
        }
        return result
    }
    private var minimumStep: Double {
        switch metric {
        case .tokens: 1
        case .quota: 0.5
        case .time, .hit: 0.1
        case nil: 0.01
        }
    }
    private var columnWidth: MarkDimension {
        if metric == nil { return .ratio(labels.count < 10 ? 0.52 : 0.77) }
        return labels.count < 10 ? HistoryChart.weekWidth : .ratio(0.58)
    }
    private func axisLabel(_ value: Double) -> String {
        if metric == .time {
            return historyLabel(period == .day ? "min" : "hr", HistoryFormat.number(value, 1))
        }
        return label(value, digits: 2)
    }
    var body: some View {
        let parts = segments
        let maximum = max(parts.map(\.end).max() ?? 0, average ?? 0)
        let top = HistoryChart.top(maximum, minimumStep: minimumStep)
        Chart {
            ForEach(parts.indices, id: \.self) { i in
                let part = parts[i]
                let bar = part.bar
                let mark = BarMark(x: .value(historyLabel("date"), String(bar.index)),
                                   yStart: .value(historyLabel("usage"), part.base),
                                   yEnd: .value(historyLabel("usage"), part.end), width: columnWidth)
                    .foregroundStyle(bar.color).opacity(focus == nil || focus == bar.index ? 1 : 0.65)
                    .accessibilityLabel(labels[bar.index] + " " + bar.key)
                    .accessibilityValue(label(bar.value, digits: 2))
                if metric == nil {
                    mark // Spending retains its original columns.
                } else {
                    let column = mark.clipShape(HistoryBarShape(rounded: part.isTop, separated: part.base > 0))
                    if bar.group.isEmpty { column }
                    else { column.position(by: .value(historyLabel("service"), bar.group)) }
                }
            }
            if let average, !parts.isEmpty {
                RuleMark(y: .value(historyLabel("average"), average))
                    .lineStyle(HistoryChart.dashed).foregroundStyle(metric == nil ? Color.secondary : HistoryChart.reference)
            }
        }
        .chartXScale(domain: labels.indices.map(String.init))
        .chartXAxis {
            AxisMarks(values: labels.indices.map(String.init)) { value in
                if let text = value.as(String.self), let i = Int(text), labels.indices.contains(i),
                   i.isMultiple(of: labels.count > 60 ? 12 : max(1, labels.count / 9)) {
                    AxisValueLabel {
                        HistoryChart.label(labels[i]).offset(x: i == 0 && labels.count > 60 ? 11 : 0)
                    }
                }
            }
        }
        .historyYAxis(top: top, width: axisLabelWidth, label: axisLabel)
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geo in
                if let anchor = proxy.plotFrame {
                    let rect = geo[anchor]
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            if case .active(let p) = phase, rect.contains(p) {
                                focus = Int(((p.x - rect.minX) * CGFloat(labels.count) / rect.width).rounded(.down))
                            } else { focus = nil }
                        }
                        .onTapGesture { point in
                            guard rect.contains(point) else { return }
                            let i = Int((point.x - rect.minX) * CGFloat(labels.count) / rect.width)
                            if bars.contains(where: { $0.index == i }) { onPick?(i) }
                        }
                    if let i = focus, labels.indices.contains(i) {
                        let items = bars.filter { $0.index == i }
                        if !items.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(labels[i]).bold()
                                ForEach(items.indices, id: \.self) { j in
                                    Text(items[j].key + "  " + label(items[j].value, digits: 2))
                                }
                            }.font(.caption).padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                                .frame(maxWidth: .infinity, alignment: i < labels.count / 2 ? .trailing : .leading)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
        }.frame(height: height)
    }
}

struct HistoryUsageCard: View {
    @ObservedObject var state: HistoryPageState
    let summary: HistorySummary
    private typealias F = HistoryFormat
    private var metric: HistoryMetric { summary.metric }
    private var split: Bool { metric == .tokens && summary.grouping == .type }
    private var accounts: [HistoryAllowance] {
        summary.quota.filter { $0.minutes == 10080 }.sorted { HarnessRegistry.orderedBefore($0.provider, $1.provider) }
    }
    private var period: HistoryPeriod { summary.period }
    private func value(_ u: HistoryUsage) -> Double? {
        switch metric {
        case .time: return Double(u.runningMS) / (period == .day ? 60000 : 3600000)
        case .tokens: return Double(u.tokens.total)
        case .hit: return u.tokens.hitPercent
        case .quota: return u.estimatedPoints
        }
    }
    private func formatted(_ u: HistoryUsage) -> String {
        switch metric {
        case .time: return F.duration(u.runningMS)
        case .tokens: return F.tokens(Double(u.tokens.total))
        case .hit: return F.percent(u.tokens.hitPercent)
        case .quota: return F.percent(u.estimatedPoints)
        }
    }
    private var times: [Int] {
        if metric == .quota, state.query.project == nil, let first = accounts.first { return first.bars.map(\.start) }
        return summary.buckets.map(\.start)
    }
    private var labels: [String] {
        times.map { t in
            if period == .day { return F.time(t) }
            return L10n.format(F.date(t), period == .week ? .dateTime.weekday(.abbreviated) : .dateTime.day())
        }
    }
    private var bars: [HistoryBar] {
        var result: [HistoryBar] = []
        if metric == .quota && state.query.project == nil {
            for a in accounts {
                let p = a.provider
                for (i, bar) in a.bars.enumerated() {
                    guard let total = bar.observed else { continue }
                    let group = p.rawValue
                    result.append(.init(index: i, key: p.displayName, color: p.tint, value: bar.local ?? total, group: group))
                    if let other = bar.other {
                        result.append(.init(index: i, key: historyLabel("other"), color: p.tint.opacity(HistoryChart.secondaryOpacity), value: other, group: group))
                    }
                }
            }
        } else {
            for (i, bucket) in summary.buckets.enumerated() {
                guard let u = bucket.usage else { continue }
                if split {
                    for (key, color, n) in [("hit", Color.teal, u.tokens.read), ("input", .blue, u.tokens.newInput), ("output", .orange, u.tokens.output)] {
                        result.append(.init(index: i, key: historyLabel(key), color: color, value: Double(n)))
                    }
                } else {
                    for part in bucket.services {
                        guard let v = value(part.usage) else { continue }
                        let p = part.provider
                        result.append(.init(index: i, key: p.displayName, color: p.tint, value: v,
                                            group: metric == .hit || metric == .quota ? p.rawValue : ""))
                    }
                }
            }
        }
        return result
    }
    private func average(_ value: Double) -> String {
        switch metric {
        case .time: F.duration(Int((value * (period == .day ? 60000 : 3600000)).rounded()))
        case .tokens: F.tokens(value)
        case .hit, .quota: F.percent(value)
        }
    }
    var body: some View {
        HistoryCard {
            HStack {
                HistoryHeading("usage", summary.usage?.partial == true ? historyLabel("partial") : nil)
                Spacer()
                if metric == .tokens {
                    MainSegmented(options: [(.service, historyLabel("service")), (.type, historyLabel("type"))],
                                  selection: state.binding(\.grouping), label: historyLabel("tokens"))
                }
                MainSegmented(options: [(.time, historyLabel("time")), (.tokens, historyLabel("tokens")),
                                        (.hit, historyLabel("hit")), (.quota, historyLabel("quota"))],
                              selection: Binding(get: { metric }, set: { new in state.update { $0.metric = new } }),
                              label: historyLabel("usage"), disabledOptions: summary.quotaEnabled ? [] : [.quota])
            }
            if metric == .quota && accounts.isEmpty {
                Text(historyLabel("noQuota")).historyNote()
            } else if metric == .quota && period == .day && state.query.project == nil {
                let data = bars
                ForEach(accounts, id: \.provider) { a in
                    HStack(spacing: 12) {
                        HistoryLegendItem(color: a.provider.tint, title: a.provider.displayName)
                        Text(F.percent(a.total.observed)).historyValue()
                        if let local = a.total.local {
                            Text(historyLabel("shortLocal") + " " + F.percent(local)).historyNote()
                        }
                        if let other = a.total.other {
                            HistoryLegendItem(color: a.provider.tint.opacity(HistoryChart.secondaryOpacity), title: historyLabel("other") + " " + F.percent(other))
                        }
                    }
                    let strip = data.filter { $0.group == a.provider.rawValue }.map { value in
                        var item = value
                        item.group = ""
                        return item
                    }
                    HistoryBars(labels: labels, bars: strip, metric: .quota, height: 82, axisLabelWidth: 40)
                }
            } else {
                numbers
                let data = bars
                let values = summary.buckets.compactMap { $0.usage.flatMap(value) }
                let mean = metric == .quota || values.isEmpty ? nil : values.reduce(0,+) / Double(values.count)
                HistoryBars(labels: labels, bars: data, average: mean, metric: metric, period: period) { index in
                    if period != .day, times.indices.contains(index) { state.openDay(times[index]) }
                }
                HStack(spacing: 14) {
                    if split {
                        HistoryLegendItem(color: .teal, title: historyLabel("read"))
                        HistoryLegendItem(color: .blue, title: historyLabel("input"))
                        HistoryLegendItem(color: .orange, title: historyLabel("output"))
                    } else if metric == .quota {
                        ForEach(accounts, id: \.provider) { a in HistoryLegendItem(color: a.provider.tint, title: a.provider.displayName) }
                        if accounts.contains(where: { $0.total.other != nil }) && state.query.project == nil {
                            HistoryLegendItem(color: .secondary.opacity(HistoryChart.secondaryOpacity), title: historyLabel("other"))
                        }
                    } else {
                        ForEach(summary.services, id: \.provider) { part in
                            HistoryLegendItem(color: part.provider.tint, title: part.provider.displayName + "  " + formatted(part.usage))
                        }
                    }
                    Spacer()
                    if let mean { Text(historyLabel("average") + " " + average(mean)).historyNote() }
                }
            }
        }
    }

    @ViewBuilder private var numbers: some View {
        HStack(alignment: .lastTextBaseline, spacing: 24) {
            if metric == .quota && state.query.project == nil {
                ForEach(accounts, id: \.provider) { a in
                    VStack(alignment: .leading) {
                        Text(a.provider.displayName).historyNote()
                        Text(F.percent(a.total.observed)).historyValue(24)
                    }
                    if let local = a.total.local { HistoryFact("shortLocal", F.percent(local)) }
                }
                Spacer()
                if let a = summary.quota.first(where: { $0.minutes == 300 }) {
                    HistoryFact("shortUsed", F.count(a.exhaustedCount))
                }
            } else if let usage = summary.usage {
                VStack(alignment: .leading, spacing: 4) {
                    Text(formatted(usage)).historyValue(27)
                    if let prev = summary.previous, let diff = F.delta(value(usage), value(prev)) {
                        Text(historyLabel("comparison." + period.rawValue) + "  " + diff).historyNote()
                    }
                }
                Spacer()
                switch metric {
                case .time:
                    HistoryFact("tasks", F.count(usage.tasks))
                    HistoryFact("requests", F.count(usage.requests))
                    HistoryFact("peak", F.count(usage.peak))
                case .tokens:
                    HistoryFact("hit", F.percent(usage.tokens.hitPercent))
                    HistoryFact("output", F.tokens(Double(usage.tokens.output)))
                    HistoryFact("perTask", F.tokens(usage.tokensPerTask))
                case .hit:
                    HistoryFact("hit", F.tokens(Double(usage.tokens.read)))
                    HistoryFact("input", F.tokens(Double(usage.tokens.newInput)))
                    HistoryFact("low", F.percent(summary.buckets.compactMap { $0.usage?.tokens.hitPercent }.min()))
                case .quota:
                    ForEach(summary.services, id: \.provider) { row in
                        Text(row.provider.displayName + " " + F.percent(row.usage.estimatedPoints))
                    }
                }
            }
        }
    }
}
