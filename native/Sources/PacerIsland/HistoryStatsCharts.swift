import Charts
import PacerCore
import SwiftUI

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
    var height: CGFloat = 164
    // Keep the plot origin fixed across the per-service quarter-hour strips.
    var axisLabelWidth: CGFloat?
    var onPick: ((Int) -> Void)?
    /// Columns that carry an x label; by default an even spread.
    var labeled: Set<Int>?
    /// How the readout writes a value; by default like the axis.
    var readout: ((Double) -> String)?
    /// The readout adds up a column's parts.
    var total = false
    /// The column of today, labeled in bold.
    var current: Int?
    @State private var focus: Int?
    private func label(_ value: Double, digits: Int = 1) -> String {
        switch metric {
        case .tokens: HistoryFormat.tokens(value)
        case .value: HistoryFormat.dollars(value)
        case .hit, .quota: HistoryFormat.percent(value)
        default: HistoryFormat.number(value, digits)
        }
    }
    private func reading(_ value: Double) -> String { readout?(value) ?? label(value, digits: 2) }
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
        case .value: 0.01
        case .time, .hit: 0.1
        case nil: 0.01
        }
    }
    private var columnWidth: MarkDimension {
        if metric == nil { return .ratio(labels.count < 10 ? 0.52 : 0.77) }
        return labels.count < 13 ? HistoryChart.weekWidth : .ratio(0.58)
    }
    private func axisLabel(_ value: Double) -> String {
        if metric == .time {
            return historyLabel("hr", HistoryFormat.number(value, 1))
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
                    .accessibilityValue(reading(bar.value))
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
                   labeled?.contains(i) ?? i.isMultiple(of: labels.count > 60 ? 12 : max(1, labels.count / 9)) {
                    AxisValueLabel {
                        if i == current {
                            Text(labels[i]).font(HistoryChart.labelFont.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                        } else {
                            HistoryChart.label(labels[i]).offset(x: i == 0 && labels.count > 60 ? 11 : 0)
                        }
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
                        let items = bars.filter { $0.index == i && $0.value > 0 }
                        if !items.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(labels[i]).bold()
                                ForEach(items.indices, id: \.self) { j in
                                    HStack(spacing: 5) {
                                        Circle().fill(items[j].color).frame(width: 6, height: 6)
                                        Text(items[j].key + "  " + reading(items[j].value))
                                    }
                                }
                                if total && items.count > 1 {
                                    Text(historyLabel("total") + "  " + reading(items.reduce(0) { $0 + $1.value })).bold()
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

/// Weekday rows by hour columns; each cell is that hour's total in the period.
struct HistoryHeatMap: View {
    var title: String?
    let values: [Double?]
    let tint: Color
    let format: (Double) -> String
    let onPick: (Int) -> Void
    @State private var focus: Int?
    private let labelWidth: CGFloat = 34

    private static var weekdays: [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = L10n.locale
        let symbols = calendar.shortWeekdaySymbols
        return (0..<7).map { symbols[($0 + 1) % 7] }
    }

    var body: some View {
        let peak = values.compactMap { $0 }.max() ?? 0
        let names = Self.weekdays
        VStack(alignment: .leading, spacing: 4) {
            if let title { Text(title).historyNote() }
            GeometryReader { geo in
                let cell = (geo.size.width - labelWidth) / 24
                let row = (geo.size.height - 14) / 7
                ZStack(alignment: .topLeading) {
                    Canvas { ctx, _ in
                        for slot in 0..<168 {
                            let x = labelWidth + CGFloat(slot % 24) * cell, y = CGFloat(slot / 24) * row
                            let box = CGRect(x: x + 1, y: y + 1, width: cell - 2, height: row - 2)
                            let value = values.indices.contains(slot) ? values[slot] ?? 0 : 0
                            let color = value > 0 && peak > 0 ? tint.opacity(0.1 + 0.78 * value / peak) : MainPalette.fill
                            ctx.fill(Path(roundedRect: box, cornerRadius: 2.5), with: .color(color))
                            if slot == focus {
                                ctx.stroke(Path(roundedRect: box.insetBy(dx: -0.5, dy: -0.5), cornerRadius: 3),
                                           with: .color(.primary.opacity(0.8)), lineWidth: 1.2)
                            }
                        }
                        for (i, name) in names.enumerated() {
                            ctx.draw(Text(name).font(HistoryChart.labelFont).foregroundStyle(.secondary),
                                     at: CGPoint(x: 0, y: CGFloat(i) * row + row / 2), anchor: .leading)
                        }
                        for hour in stride(from: 0, to: 24, by: 3) {
                            ctx.draw(Text(HistoryFormat.count(hour)).font(HistoryChart.labelFont).foregroundStyle(.secondary),
                                     at: CGPoint(x: labelWidth + CGFloat(hour) * cell + 1, y: 7 * row + 8), anchor: .leading)
                        }
                    }
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            if case .active(let p) = phase { focus = slot(p, cell: cell, row: row) } else { focus = nil }
                        }
                        .onTapGesture { p in if let s = slot(p, cell: cell, row: row) { onPick(s) } }
                    if let s = focus {
                        let value = values.indices.contains(s) ? values[s] ?? 0 : 0
                        VStack(alignment: .leading, spacing: 2) {
                            Text(HistoryScreen.slotLabel(s)).bold()
                            Text(value > 0 ? format(value) : "—")
                        }
                        .font(.caption).padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                        .frame(maxWidth: .infinity, alignment: s % 24 < 12 ? .trailing : .leading)
                        .allowsHitTesting(false)
                    }
                }
            }
            .frame(height: 7 * 17 + 14)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(historyLabel("hour"))
    }

    private func slot(_ p: CGPoint, cell: CGFloat, row: CGFloat) -> Int? {
        guard p.x >= labelWidth, cell > 0, row > 0 else { return nil }
        let hour = Int((p.x - labelWidth) / cell), day = Int(p.y / row)
        guard (0..<24).contains(hour), (0..<7).contains(day) else { return nil }
        return day * 24 + hour
    }
}

/// The past 53 weeks, a cell per day shaded by its task time; the shown
/// week or month is outlined.
struct HistoryActivityCard: View {
    @ObservedObject var state: HistoryPageState
    let activity: HistoryActivity
    @State private var focus: Int?
    private typealias F = HistoryFormat
    private let labelWidth: CGFloat = 30, top: CGFloat = 16

    private var calendar: Calendar {
        var c = Calendar.current
        c.firstWeekday = 2
        return c
    }
    private func date(_ index: Int) -> Date {
        calendar.date(byAdding: .day, value: index, to: F.date(activity.start)) ?? F.date(activity.start)
    }
    /// Quartiles of the active days set the four shades.
    private var steps: [Int] {
        let active = activity.days.compactMap { $0 }.filter { $0 > 0 }.sorted()
        guard !active.isEmpty else { return [] }
        return [0.25, 0.5, 0.75].map { active[min(active.count - 1, Int(Double(active.count) * $0))] }
    }
    private func level(_ value: Int?, _ steps: [Int]) -> Int {
        guard let value, value > 0 else { return 0 }
        return 1 + steps.filter { value > $0 }.count
    }
    private static let shades: [Double] = [0, 0.2, 0.4, 0.62, 0.88]
    /// Task time belongs to no one service, so it takes no service's color.
    private static let shade = Color.primary
    private static func ms(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded()) }

    var body: some View {
        HistoryCard {
            HistoryHeading("activity", historyLabel("activityNote"))
            HStack(alignment: .top, spacing: 28) {
                HistoryFact("activeDays", historyLabel("days", F.count(activity.activeDays)))
                HistoryFact("longestStreak", historyLabel("days", F.count(activity.longestStreak)))
                HistoryFact("currentStreak", historyLabel("days", F.count(activity.currentStreak)))
                HistoryFact("busiestDay", activity.busiestDay.map {
                    L10n.format(F.date($0), .dateTime.month().day()) + " · " + F.duration(activity.busiestMS)
                } ?? "—")
                Spacer(minLength: 0)
            }
            grid.frame(height: top + 7 * 12)
            HStack(spacing: 4) {
                Spacer()
                Text(historyLabel("less")).historyNote()
                ForEach(0..<5, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2).fill(i == 0 ? MainPalette.fill : Self.shade.opacity(Self.shades[i]))
                        .frame(width: 10, height: 10)
                }
                Text(historyLabel("more")).historyNote()
            }
        }
    }

    private var grid: some View {
        let steps = steps
        let days = activity.days
        // Days before recording began are unknown; days after today are not drawn.
        let recorded = days.lastIndex { $0 != nil } ?? -1
        let marked = Set(days.indices.filter { i in
            guard let h = activity.highlight, h.count == 2 else { return false }
            let ms = Self.ms(date(i))
            return ms >= h[0] && ms < h[1]
        })
        return GeometryReader { geo in
            let cell = (geo.size.width - labelWidth) / 53
            let row: CGFloat = 12
            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    func box(_ i: Int) -> CGRect {
                        CGRect(x: labelWidth + CGFloat(i / 7) * cell + 1, y: top + CGFloat(i % 7) * row + 1,
                               width: cell - 2, height: row - 2)
                    }
                    for i in days.indices where i <= recorded {
                        let n = level(days[i], steps)
                        if days[i] == nil {
                            ctx.fill(Path(roundedRect: box(i), cornerRadius: 2), with: .color(MainPalette.fill.opacity(0.45)))
                        } else {
                            ctx.fill(Path(roundedRect: box(i), cornerRadius: 2),
                                     with: .color(n == 0 ? MainPalette.fill : Self.shade.opacity(Self.shades[n])))
                        }
                    }
                    // The outline follows the edges of the shown period.
                    var outline = Path()
                    for i in marked {
                        let r = box(i).insetBy(dx: -1, dy: -1)
                        if i % 7 == 0 || !marked.contains(i - 1) { outline.move(to: .init(x: r.minX, y: r.minY)); outline.addLine(to: .init(x: r.maxX, y: r.minY)) }
                        if i % 7 == 6 || !marked.contains(i + 1) { outline.move(to: .init(x: r.minX, y: r.maxY)); outline.addLine(to: .init(x: r.maxX, y: r.maxY)) }
                        if !marked.contains(i - 7) { outline.move(to: .init(x: r.minX, y: r.minY)); outline.addLine(to: .init(x: r.minX, y: r.maxY)) }
                        if !marked.contains(i + 7) { outline.move(to: .init(x: r.maxX, y: r.minY)); outline.addLine(to: .init(x: r.maxX, y: r.maxY)) }
                    }
                    ctx.stroke(outline, with: .color(.primary.opacity(0.75)), lineWidth: 1.2)
                    if let i = focus { ctx.stroke(Path(roundedRect: box(i).insetBy(dx: -0.5, dy: -0.5), cornerRadius: 2.5),
                                                  with: .color(.primary), lineWidth: 1) }
                    // A month's name over the week holding its first day.
                    var last = -1
                    for week in 0..<53 {
                        let month = calendar.component(.month, from: date(week * 7 + 6))
                        guard month != last else { continue }
                        if last != -1 || calendar.component(.day, from: date(week * 7)) <= 7 {
                            ctx.draw(Text(L10n.format(date(week * 7 + 6), .dateTime.month(.abbreviated)))
                                .font(HistoryChart.labelFont).foregroundStyle(.secondary),
                                     at: CGPoint(x: labelWidth + CGFloat(week) * cell, y: 6), anchor: .leading)
                        }
                        last = month
                    }
                    for (row_, day) in [(0, 0), (2, 2), (4, 4)] {
                        ctx.draw(Text(L10n.format(date(day), .dateTime.weekday(.abbreviated)))
                            .font(HistoryChart.labelFont).foregroundStyle(.secondary),
                                 at: CGPoint(x: 0, y: top + CGFloat(row_) * row + row / 2), anchor: .leading)
                    }
                }
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case .active(let p) = phase { focus = index(p, cell: cell, row: row) } else { focus = nil }
                    }
                    .onTapGesture { p in
                        if let i = index(p, cell: cell, row: row) { state.openTasks { $0.range = .day(Self.ms(date(i))) } }
                    }
                if let i = focus, let value = days[i] {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.format(date(i), .dateTime.month().day().weekday())).bold()
                        Text(value > 0 ? F.duration(value) : historyLabel("noTasks"))
                    }
                    .font(.caption).padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                    .frame(maxWidth: .infinity, alignment: i / 7 < 27 ? .trailing : .leading)
                    .allowsHitTesting(false)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(historyLabel("activity"))
        .accessibilityValue(historyLabel("activeDays") + " " + historyLabel("days", F.count(activity.activeDays)))
    }

    private func index(_ p: CGPoint, cell: CGFloat, row: CGFloat) -> Int? {
        guard p.x >= labelWidth, p.y >= top, cell > 0 else { return nil }
        let week = Int((p.x - labelWidth) / cell), day = Int((p.y - top) / row)
        guard (0..<53).contains(week), (0..<7).contains(day) else { return nil }
        let i = week * 7 + day
        return activity.days.indices.contains(i) && activity.days[i] != nil ? i : nil
    }
}

/// Spending in a service's own money: CN¥ or credits.
struct HistorySpendCard: View {
    let spend: HistorySpend
    let labels: [String]
    let period: HistoryPeriod
    let openBin: (Int) -> Void
    private typealias F = HistoryFormat

    var body: some View {
        HistoryCard {
            HistoryHeading("cost", spend.provider.displayName)
            HStack(alignment: .firstTextBaseline) {
                Text(amount(spend.total, spend.unit)).historyValue(24)
                if let delta = F.delta(spend.total, spend.previous) {
                    Text(historyLabel("comparison." + period.rawValue) + " " + delta).historyNote()
                }
                Spacer()
                if spend.partial { Text(historyLabel("partial")).historyNote() }
            }
            let bars: [HistoryBar] = spend.values.indices.compactMap { i in
                spend.values[i].map { HistoryBar(index: i, key: spend.provider.displayName, color: spend.provider.tint, value: $0) }
            }
            HistoryBars(labels: labels, bars: bars, average: spend.average, height: 96, onPick: openBin,
                        readout: { amount($0, spend.unit) })
            if let avg = spend.average { HistoryLine(period == .year ? "monthlyAverage" : "avg", amount(avg, spend.unit)) }
            if let day = spend.highestAt, let highest = spend.values.compactMap({ $0 }).max() {
                HistoryLine(period == .year ? "highestMonth" : "highest",
                            L10n.format(F.date(day), period == .year ? .dateTime.month(.wide) : .dateTime.month().day())
                                + " · " + amount(highest, spend.unit))
            }
        }
    }

    private func amount(_ value: Double, _ unit: HistorySpend.Unit) -> String {
        unit == .cny ? F.money(value) : F.number(value, 2) + " " + historyLabel("credits")
    }
}
