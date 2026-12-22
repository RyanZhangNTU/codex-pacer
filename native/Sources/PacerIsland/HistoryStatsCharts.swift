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

// MARK: What every chart shares

/// Follows the pointer over a chart's columns and reports clicks. The view
/// around the chart writes what the column holds, so nothing covers the plot.
struct HistoryPointer: View {
    let proxy: ChartProxy
    let count: Int
    @Binding var focus: Int?
    var onPick: ((Int) -> Void)?

    var body: some View {
        GeometryReader { geo in
            if let anchor = proxy.plotFrame {
                let rect = geo[anchor]
                let index = { (p: CGPoint) -> Int? in
                    guard count > 0, rect.width > 0, rect.contains(p) else { return nil }
                    return min(count - 1, Int((p.x - rect.minX) * CGFloat(count) / rect.width))
                }
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        var next: Int?
                        if case .active(let p) = phase { next = index(p) }
                        if next != focus { focus = next }
                    }
                    .onTapGesture { p in if let i = index(p) { onPick?(i) } }
                    .historyLink(onPick != nil)
            }
        }
    }
}

/// The band behind the column under the pointer.
struct HistoryFocusBand: View {
    let proxy: ChartProxy
    let count: Int
    let focus: Int?
    var body: some View {
        GeometryReader { geo in
            if let focus, count > 0, focus < count, let anchor = proxy.plotFrame {
                let rect = geo[anchor], step = rect.width / CGFloat(count)
                RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(0.07))
                    .frame(width: max(step, 3), height: rect.height)
                    .offset(x: rect.minX + step * CGFloat(focus), y: rect.minY)
            }
        }
    }
}

extension View {
    @ViewBuilder func historyLink(_ active: Bool = true) -> some View {
        if #available(macOS 15, *), active { pointerStyle(.link) } else { self }
    }

    /// Labels under a chart's columns, the current one in bold.
    func historyColumnsAxis(_ labels: [String], labeled: Set<Int>?, current: Int?) -> some View {
        chartXScale(domain: labels.indices.map(String.init))
            .chartXAxis {
                AxisMarks(values: labels.indices.map(String.init)) { value in
                    if let text = value.as(String.self), let i = Int(text), labels.indices.contains(i),
                       labeled?.contains(i) ?? i.isMultiple(of: max(1, labels.count / 9)) {
                        AxisValueLabel {
                            if i == current {
                                Text(labels[i]).font(HistoryChart.labelFont.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                            } else {
                                HistoryChart.label(labels[i])
                            }
                        }
                    }
                }
            }
    }
}

/// One entry of a legend. It names a color and says how much it stands for:
/// the period's total, or the hovered column's.
struct HistoryLegendEntry {
    let name: String
    let color: Color
    let value: String?
}

/// Entries in even columns, so numbers change under the pointer without
/// moving anything.
struct HistoryLegend: View {
    let entries: [HistoryLegendEntry]
    var minimum: CGFloat = 150
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: 14, alignment: .leading)], alignment: .leading, spacing: 7) {
            ForEach(entries.indices, id: \.self) { i in
                let entry = entries[i]
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(entry.color).frame(width: 9, height: 9)
                    Text(entry.name).foregroundStyle(.secondary).truncationMode(.middle)
                    Text(entry.value ?? "—").fontWeight(.medium).fixedSize()
                        .foregroundStyle(entry.value == nil ? Color.secondary : .primary)
                }
                .font(.system(size: 11.5)).monospacedDigit().lineLimit(1)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// The line above a chart: what the number is and the number itself, for the
/// whole period or the column under the pointer.
struct HistoryReadout: View {
    let title: String
    var value: String?
    var note: String?
    /// The chart's dashed line stands for this value.
    var dashed = false
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            if dashed {
                Path { p in p.move(to: .init(x: 0, y: 4)); p.addLine(to: .init(x: 16, y: 4)) }
                    .stroke(HistoryChart.reference, style: HistoryChart.dashed).frame(width: 16, height: 8)
                    .accessibilityHidden(true)
            }
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
            if let value { Text(value).font(.system(size: 13, weight: .semibold)) }
            if let note { Text(note).historyNote() }
        }
        .monospacedDigit().lineLimit(1)
    }
}

// MARK: Columns

/// Stacked columns, or side by side when the bars carry a group.
struct HistoryColumns: View {
    let labels: [String]
    let bars: [HistoryBar]
    let ticks: [Double]
    let axis: (Double) -> String
    @Binding var focus: Int?
    var average: Double?
    var height: CGFloat = 176
    /// Keeps the plots of stacked strips aligned.
    var axisLabelWidth: CGFloat?
    /// Columns that carry a label; by default an even spread.
    var labeled: Set<Int>?
    /// The column of today, labeled in bold.
    var current: Int?
    var maximumWidth: CGFloat = 30
    /// A column's value for VoiceOver; by default as on the axis.
    var reading: ((Double) -> String)?
    var onPick: ((Int) -> Void)?

    private struct Column: Hashable {
        let index: Int
        let group: String
    }
    struct Segment {
        let bar: HistoryBar
        let base: Double
        var end: Double { base + bar.value }
        var isTop = true
    }
    var segments: [Segment] {
        // A part too thin to see leaves the column's round end to the one below.
        let point = (ticks.last ?? 0) / Double(height)
        var ends: [Column: Double] = [:], tops: [Column: Int] = [:]
        var result: [Segment] = []
        for bar in bars where bar.value > 0 {
            let column = Column(index: bar.index, group: bar.group), base = ends[column] ?? 0
            let top = tops[column], isTop = top == nil || bar.value >= point
            if isTop {
                if let top { result[top].isTop = false }
                tops[column] = result.count
            }
            result.append(Segment(bar: bar, base: base, isTop: isTop))
            ends[column] = base + bar.value
        }
        return result
    }
    /// The highest column, for the axis.
    static func maximum(_ bars: [HistoryBar]) -> Double {
        var sums: [Column: Double] = [:]
        for bar in bars { sums[Column(index: bar.index, group: bar.group), default: 0] += max(0, bar.value) }
        return sums.values.max() ?? 0
    }

    var body: some View {
        let parts = segments
        Chart {
            ForEach(parts.indices, id: \.self) { i in
                let part = parts[i], bar = part.bar
                let column = BarMark(x: .value(historyLabel("date"), String(bar.index)),
                                     yStart: .value(historyLabel("usage"), part.base),
                                     yEnd: .value(historyLabel("usage"), part.end), width: .ratio(0.62))
                    .foregroundStyle(bar.color)
                    .accessibilityLabel(labels[bar.index] + " " + bar.key)
                    .accessibilityValue((reading ?? axis)(bar.value))
                    .clipShape(HistoryBarShape(rounded: part.isTop, separated: part.base > 0, maximumWidth: maximumWidth))
                if bar.group.isEmpty { column } else { column.position(by: .value(historyLabel("service"), bar.group)) }
            }
            if let average, !parts.isEmpty {
                RuleMark(y: .value(historyLabel("average"), average))
                    .lineStyle(HistoryChart.dashed).foregroundStyle(HistoryChart.reference)
            }
        }
        .historyColumnsAxis(labels, labeled: labeled, current: current)
        .historyYAxis(ticks: ticks, width: axisLabelWidth, label: axis)
        .chartLegend(.hidden)
        .chartBackground { HistoryFocusBand(proxy: $0, count: labels.count, focus: focus) }
        .chartOverlay { proxy in
            HistoryPointer(proxy: proxy, count: labels.count, focus: $focus, onPick: onPick.map { pick in
                { i in if bars.contains(where: { $0.index == i && $0.value > 0 }) { pick(i) } }
            })
        }
        .frame(height: height)
    }
}

// MARK: Ranges

/// One model's readings: a capsule from the 10th to the 90th percentile of
/// each day or hour, a dot at its median, and a line through the medians that
/// breaks where nothing was measured.
struct HistoryRangeChart: View {
    let labels: [String]
    let bands: [HistoryBand?]
    let color: Color
    /// The median of the period before, as a dashed line.
    var reference: Double?
    let axis: (Double) -> String
    let reading: (HistoryBand) -> String
    @Binding var focus: Int?
    var labeled: Set<Int>?
    var current: Int?
    var height: CGFloat = 176

    private struct Point: Identifiable {
        let id: Int
        let band: HistoryBand
        let run: Int
    }
    private var points: [Point] {
        var result: [Point] = [], run = 0
        for (i, band) in bands.enumerated() {
            if let band { result.append(.init(id: i, band: band, run: run)) } else { run += 1 }
        }
        return result
    }
    /// A column of a few odd readings must not flatten the others, so the axis
    /// stops at one and a half times the usual high end.
    static func ticks(_ bands: [HistoryBand?], reference: Double?) -> [Double] {
        let known = bands.compactMap { $0 }
        guard !known.isEmpty else { return [0, 1] }
        let highs = known.map(\.high).sorted()
        let usual = highs[(highs.count - 1) / 2] * 1.5
        let high = max(min(highs[highs.count - 1], usual), known.map(\.median).max() ?? 0, reference ?? 0)
        let low = min(known.map(\.low).min() ?? 0, reference ?? .infinity)
        return HistoryScale.ticks(from: low, to: high)
    }

    var body: some View {
        let data = points
        let ticks = Self.ticks(bands, reference: reference)
        let floor = ticks.first ?? 0, top = ticks.last ?? 1
        let width: CGFloat = labels.count > 24 ? 8 : labels.count > 12 ? 10 : 14
        Chart {
            ForEach(data) { p in
                BarMark(x: .value("", String(p.id)), yStart: .value("", max(floor, p.band.low)),
                        yEnd: .value("", min(top, p.band.high)), width: .fixed(width))
                    .clipShape(Capsule()).foregroundStyle(color.opacity(0.32))
                    .accessibilityLabel(labels[p.id]).accessibilityValue(reading(p.band))
            }
            if let reference {
                RuleMark(y: .value("", reference)).lineStyle(HistoryChart.dashed).foregroundStyle(HistoryChart.reference)
            }
            ForEach(data) { p in
                LineMark(x: .value("", String(p.id)), y: .value("", min(top, p.band.median)), series: .value("", p.run))
                    .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            ForEach(data) { p in
                PointMark(x: .value("", String(p.id)), y: .value("", min(top, p.band.median)))
                    .symbol {
                        Circle().fill(color).frame(width: 8, height: 8)
                            .overlay(Circle().stroke(MainPalette.card, lineWidth: 1.5))
                    }
                    .accessibilityHidden(true)
            }
        }
        .historyColumnsAxis(labels, labeled: labeled, current: current)
        .historyYAxis(ticks: ticks, padding: 4, label: axis)
        .chartLegend(.hidden)
        .chartBackground { HistoryFocusBand(proxy: $0, count: labels.count, focus: focus) }
        .chartOverlay { HistoryPointer(proxy: $0, count: labels.count, focus: $focus) }
        .frame(height: height)
    }
}

/// The same range on one line, for a table: every row shares the scale, so
/// models compare at a glance.
struct HistoryRangeBar: View {
    let band: HistoryBand?
    let top: Double
    let color: Color
    var body: some View {
        Canvas { ctx, size in
            let mid = size.height / 2
            ctx.fill(Path(roundedRect: CGRect(x: 0, y: mid - 1, width: size.width, height: 2), cornerRadius: 1),
                     with: .color(MainPalette.fill))
            guard let band, top > 0 else { return }
            func x(_ value: Double) -> CGFloat { size.width * CGFloat(min(1, max(0, value / top))) }
            let from = x(band.low), to = max(from + 6, x(band.high))
            ctx.fill(Path(roundedRect: CGRect(x: min(from, size.width - 6), y: mid - 3, width: to - from, height: 6), cornerRadius: 3),
                     with: .color(color.opacity(0.36)))
            let center = min(size.width - 4, max(4, x(band.median)))
            ctx.fill(Path(ellipseIn: CGRect(x: center - 4, y: mid - 4, width: 8, height: 8)), with: .color(color))
        }
        .frame(height: 10).accessibilityHidden(true)
    }
}

// MARK: Hours

/// A row per day by hour columns; the stronger a cell, the more that hour held.
struct HistoryHeatMap: View {
    struct Row {
        let label: String
        /// Monday is 0, as in the values' 7 × 24 slots.
        let weekday: Int
        var current = false
    }
    let rows: [Row]
    let values: [Double?]
    let tint: Color
    /// The hovered slot: weekday × 24 + hour.
    @Binding var focus: Int?
    let onPick: (Int) -> Void
    private let labelWidth: CGFloat = 56, pitch: CGFloat = 20, axis: CGFloat = 18

    /// Empty hours stay a plain track; a used one is never fainter than a fifth.
    static func shade(_ value: Double, peak: Double, tint: Color) -> Color {
        value > 0 && peak > 0 ? tint.opacity(0.2 + 0.8 * (value / peak).squareRoot()) : MainPalette.fill
    }

    var body: some View {
        let peak = values.compactMap { $0 }.max() ?? 0
        GeometryReader { geo in
            let cell = (geo.size.width - labelWidth) / 24
            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    for (r, row) in rows.enumerated() {
                        let y = CGFloat(r) * pitch
                        ctx.draw(Text(row.label).font(HistoryChart.labelFont.weight(row.current ? .semibold : .regular))
                            .foregroundStyle(row.current ? Color.primary : .secondary), at: CGPoint(x: 0, y: y + pitch / 2), anchor: .leading)
                        for hour in 0..<24 {
                            let slot = row.weekday * 24 + hour
                            let box = CGRect(x: labelWidth + CGFloat(hour) * cell + 1, y: y + 1, width: cell - 2, height: pitch - 2)
                            let value = values.indices.contains(slot) ? values[slot] ?? 0 : 0
                            ctx.fill(Path(roundedRect: box, cornerRadius: 3.5), with: .color(Self.shade(value, peak: peak, tint: tint)))
                            if slot == focus {
                                ctx.stroke(Path(roundedRect: box, cornerRadius: 3.5), with: .color(.primary), lineWidth: 1.5)
                            }
                        }
                    }
                    for hour in stride(from: 0, to: 24, by: 3) {
                        ctx.draw(Text(String(format: "%02d:00", hour)).font(HistoryChart.labelFont).foregroundStyle(.secondary),
                                 at: CGPoint(x: labelWidth + CGFloat(hour) * cell + 1, y: CGFloat(rows.count) * pitch + 10), anchor: .leading)
                    }
                }
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        var next: Int?
                        if case .active(let p) = phase { next = slot(p, cell: cell) }
                        if next != focus { focus = next }
                    }
                    .onTapGesture { p in if let s = slot(p, cell: cell), (values[s] ?? 0) > 0 { onPick(s) } }
                    .historyLink()
            }
        }
        .frame(height: CGFloat(rows.count) * pitch + axis)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(historyLabel("hour"))
    }

    private func slot(_ p: CGPoint, cell: CGFloat) -> Int? {
        guard p.x >= labelWidth, p.y >= 0, cell > 0 else { return nil }
        let hour = Int((p.x - labelWidth) / cell), row = Int(p.y / pitch)
        guard (0..<24).contains(hour), rows.indices.contains(row) else { return nil }
        let slot = rows[row].weekday * 24 + hour
        return values.indices.contains(slot) ? slot : nil
    }
}

/// From little to much, for charts that shade by amount.
struct HistoryShadeScale: View {
    let shades: [Color]
    var body: some View {
        HStack(spacing: 3) {
            Text(historyLabel("less")).historyNote().padding(.trailing, 2)
            ForEach(shades.indices, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(shades[i]).frame(width: 11, height: 11)
            }
            Text(historyLabel("more")).historyNote().padding(.leading, 2)
        }.accessibilityHidden(true)
    }
}

// MARK: Activity

/// A cell per day, shaded by its task time. It starts with the first week
/// Pacer has records of, so it grows with them, up to a year.
struct HistoryActivityCard: View {
    @ObservedObject var state: HistoryPageState
    let activity: HistoryActivity
    @State private var focus: Int?
    private typealias F = HistoryFormat
    private let labelWidth: CGFloat = 34, top: CGFloat = 16, pitch: CGFloat = 14
    private static let shades: [Double] = [0, 0.28, 0.5, 0.74, 1]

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
    private func shade(_ value: Int, _ steps: [Int]) -> Color {
        guard value > 0 else { return MainPalette.fill }
        return HistoryPalette.amount.opacity(Self.shades[1 + steps.filter { value > $0 }.count])
    }
    private static func ms(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded()) }
    /// The first week drawn: where the records start, and at least twelve weeks.
    private var firstWeek: Int { min(41, (activity.days.firstIndex { ($0 ?? 0) > 0 } ?? 0) / 7) }

    var body: some View {
        let weeks = 53 - firstWeek
        HistoryCard {
            HStack(alignment: .firstTextBaseline) {
                HistoryHeading("activity", note)
                Spacer()
                HistoryShadeScale(shades: [MainPalette.fill] + Self.shades.dropFirst().map { HistoryPalette.amount.opacity($0) })
            }
            // Beside the days while they are few, above them once they fill the card.
            if weeks <= 28 {
                HStack(alignment: .center, spacing: 24) {
                    Grid(alignment: .leading, horizontalSpacing: 26, verticalSpacing: 16) {
                        GridRow { facts[0]; facts[1] }
                        GridRow { facts[2]; facts[3] }
                    }
                    Spacer(minLength: 0)
                    grid.frame(width: labelWidth + CGFloat(weeks) * pitch, height: top + 7 * pitch)
                }
            } else {
                HStack(alignment: .top, spacing: 28) { ForEach(0..<4, id: \.self) { facts[$0] }; Spacer(minLength: 0) }
                grid.frame(height: top + 7 * pitch)
            }
        }
    }

    private var note: String {
        guard let i = focus, let value = activity.days[i] else { return historyLabel("activityNote") }
        return L10n.format(date(i), .dateTime.month().day().weekday()) + "  " + (value > 0 ? F.duration(value) : historyLabel("noTasks"))
    }
    private var facts: [HistoryFact] {
        [HistoryFact("activeDays", historyLabel("days", F.count(activity.activeDays))),
         HistoryFact("longestStreak", historyLabel("days", F.count(activity.longestStreak))),
         HistoryFact("currentStreak", historyLabel("days", F.count(activity.currentStreak))),
         HistoryFact("busiestDay", activity.busiestDay.map {
             L10n.format(F.date($0), .dateTime.month().day()) + " · " + F.duration(activity.busiestMS)
         } ?? "—")]
    }

    private var grid: some View {
        let steps = steps, days = activity.days, first = firstWeek
        let marked = Set(days.indices.filter { i in
            guard let h = activity.highlight, h.count == 2 else { return false }
            let ms = Self.ms(date(i))
            return ms >= h[0] && ms < h[1] && days[i] != nil
        })
        return GeometryReader { geo in
            let cell = min(pitch, (geo.size.width - labelWidth) / CGFloat(53 - first))
            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    func box(_ i: Int) -> CGRect {
                        CGRect(x: labelWidth + CGFloat(i / 7 - first) * cell + 1, y: top + CGFloat(i % 7) * pitch + 1,
                               width: cell - 2, height: pitch - 2)
                    }
                    for i in days.indices {
                        guard i / 7 >= first, let value = days[i] else { continue }
                        ctx.fill(Path(roundedRect: box(i), cornerRadius: 3), with: .color(shade(value, steps)))
                    }
                    // The outline follows the edges of the shown period.
                    var outline = Path()
                    for i in marked where i / 7 >= first {
                        let r = box(i).insetBy(dx: -1, dy: -1)
                        if i % 7 == 0 || !marked.contains(i - 1) { outline.move(to: .init(x: r.minX, y: r.minY)); outline.addLine(to: .init(x: r.maxX, y: r.minY)) }
                        if i % 7 == 6 || !marked.contains(i + 1) { outline.move(to: .init(x: r.minX, y: r.maxY)); outline.addLine(to: .init(x: r.maxX, y: r.maxY)) }
                        if !marked.contains(i - 7) { outline.move(to: .init(x: r.minX, y: r.minY)); outline.addLine(to: .init(x: r.minX, y: r.maxY)) }
                        if !marked.contains(i + 7) { outline.move(to: .init(x: r.maxX, y: r.minY)); outline.addLine(to: .init(x: r.maxX, y: r.maxY)) }
                    }
                    ctx.stroke(outline, with: .color(.primary.opacity(0.42)), lineWidth: 1)
                    if let i = focus { ctx.stroke(Path(roundedRect: box(i), cornerRadius: 3), with: .color(.primary), lineWidth: 1.5) }
                    // A month's name over the week holding its first day.
                    var last = -1
                    for week in first..<53 {
                        let month = calendar.component(.month, from: date(week * 7 + 6))
                        guard month != last else { continue }
                        if last != -1 || calendar.component(.day, from: date(week * 7)) <= 14 {
                            ctx.draw(Text(L10n.format(date(week * 7 + 6), .dateTime.month(.abbreviated)))
                                .font(HistoryChart.labelFont).foregroundStyle(.secondary),
                                     at: CGPoint(x: labelWidth + CGFloat(week - first) * cell + 1, y: 6), anchor: .leading)
                        }
                        last = month
                    }
                    for day in [0, 2, 4, 6] {
                        ctx.draw(Text(L10n.format(date(day), .dateTime.weekday(.abbreviated)))
                            .font(HistoryChart.labelFont).foregroundStyle(.secondary),
                                 at: CGPoint(x: 0, y: top + CGFloat(day) * pitch + pitch / 2), anchor: .leading)
                    }
                }
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        var next: Int?
                        if case .active(let p) = phase { next = index(p, cell: cell, first: first) }
                        if next != focus { focus = next }
                    }
                    .onTapGesture { p in
                        if let i = index(p, cell: cell, first: first), (days[i] ?? 0) > 0 {
                            state.openTasks { $0.range = .day(Self.ms(date(i))) }
                        }
                    }
                    .historyLink()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(historyLabel("activity"))
        .accessibilityValue(historyLabel("activeDays") + " " + historyLabel("days", F.count(activity.activeDays)))
    }

    private func index(_ p: CGPoint, cell: CGFloat, first: Int) -> Int? {
        guard p.x >= labelWidth, p.y >= top, cell > 0 else { return nil }
        let week = first + Int((p.x - labelWidth) / cell), day = Int((p.y - top) / pitch)
        guard (first..<53).contains(week), (0..<7).contains(day) else { return nil }
        let i = week * 7 + day
        return activity.days.indices.contains(i) && activity.days[i] != nil ? i : nil
    }
}

// MARK: Spending

/// Spending in a service's own money: ¥ or credits.
struct HistorySpendCard: View {
    let spend: HistorySpend
    let labels: [String]
    let titles: [String]
    let period: HistoryPeriod
    var labeled: Set<Int>?
    var current: Int?
    let openBin: (Int) -> Void
    @State private var focus: Int?
    private typealias F = HistoryFormat

    var body: some View {
        let color = HistoryPalette.service(spend.provider)
        let bars: [HistoryBar] = spend.values.indices.compactMap { i in
            spend.values[i].map { HistoryBar(index: i, key: spend.provider.displayName, color: color, value: $0) }
        }
        HistoryCard {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                HistoryHeading("cost", spend.provider.displayName)
                Spacer()
                if spend.partial { Text(historyLabel("partial")).historyNote() }
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(amount(spend.total)).historyValue(20)
                if let delta = F.delta(spend.total, spend.previous) {
                    Text(historyLabel("comparison." + period.rawValue) + " " + delta).historyNote()
                }
                Spacer(minLength: 0)
                if let i = focus {
                    HistoryReadout(title: titles[i], value: (spend.values[i] ?? nil).map(amount) ?? "—")
                } else if let average = spend.average {
                    HistoryReadout(title: historyLabel(period == .year ? "monthlyAverage" : "avg"), value: amount(average), dashed: true)
                }
            }
            HistoryColumns(labels: labels, bars: bars,
                           ticks: HistoryScale.ticks(to: max(HistoryColumns.maximum(bars), spend.average ?? 0)),
                           axis: { F.number($0, 2) }, focus: $focus, average: spend.average, height: 120,
                           labeled: labeled, current: current, reading: amount, onPick: openBin)
            if let day = spend.highestAt, let highest = spend.values.compactMap({ $0 }).max() {
                HistoryLine(period == .year ? "highestMonth" : "highest",
                            L10n.format(F.date(day), period == .year ? .dateTime.month(.wide) : .dateTime.month().day())
                                + " · " + amount(highest))
            }
        }
    }

    private func amount(_ value: Double) -> String {
        spend.unit == .cny ? F.money(value) : F.number(value, 2) + " " + historyLabel("credits")
    }
}
