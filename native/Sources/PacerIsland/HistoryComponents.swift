import Charts
import SwiftUI
import PacerCore

func historyLabel(_ key: String, _ args: CVarArg...) -> String {
    L10n.text("history." + key, arguments: args)
}

/// Labels are scoped to the available choices, never used as identities.
struct HistoryChoices {
    let names: HistoryMachineNames
    let sources: [(HistoryTaskSource?, String)]
    private let machines: [String: String]
    private let repeated: Set<String>

    init(names: HistoryMachineNames = .init(), transports: [String: HistoryTransport] = [:],
         folders: [HistoryFolder] = []) {
        self.names = names
        repeated = Set(Dictionary(grouping: folders, by: \.name).filter { $0.value.count > 1 }.keys)
        let fixed: [(HistoryTaskSource?, String)] = [
            (nil, historyLabel("all")), (.local, historyLabel("onDevice")), (.collaboration, historyLabel("viaClaude"))
        ]
        // The same words as the row tag, so a WSL distro never reads like an SSH host.
        let groups = Dictionary(grouping: transports.keys) { host -> String in
            let transport = transports[host] ?? .ssh, name = names.name(host, transport: transport)
            return transport == .wsl && name != "WSL" ? "WSL · " + name : name
        }
        var labels = [String: String]()
        for (label, hosts) in groups {
            let ambiguous = hosts.count > 1 || fixed.contains { $0.1 == label }
            // Host keys are opaque digests. Extend the suffix if the first
            // four characters happen to collide.
            var length = 4
            while Set(hosts.map { $0.prefix(length) }).count < hosts.count { length += 1 }
            for host in hosts {
                labels[host] = ambiguous ? label + " · " + host.prefix(length) : label
            }
        }
        machines = labels
        sources = fixed + labels.sorted { $0.value.localizedStandardCompare($1.value) == .orderedAscending }
            .map { (.machine($0.key), $0.value) }
    }

    func source(_ key: HistoryTaskSource?) -> String? {
        guard let key else { return nil }
        return sources.first { $0.0 == key }?.1
    }

    func project(_ name: String, host: String?) -> String {
        guard let host, repeated.contains(name), let machine = machines[host] else { return name }
        return name + " · " + machine
    }
}

enum HistoryFormat {
    /// When a task ran: "09:03–09:05", or "05:40–now" while it runs.
    static func times(_ row: HistoryTaskRow) -> String {
        time(row.start) + "–" + (row.result == .running ? historyLabel("liveNowMark").lowercased(with: L10n.locale) : time(row.last))
    }
    static func date(_ ms: Int) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
    static func time(_ ms: Int, seconds: Bool = false) -> String {
        L10n.historyTime(date(ms), seconds: seconds)
    }
    static func day(_ ms: Int) -> String { L10n.format(date(ms), .dateTime.month(.defaultDigits).day()) }
    static func number(_ value: Double, _ precision: Int = 0) -> String {
        value.formatted(.number.locale(L10n.locale).precision(.fractionLength(0...precision)))
    }
    static func count(_ value: Int) -> String { number(Double(value)) }
    static func tokens(_ value: Double?) -> String {
        guard let value else { return "—" }
        for (scale, unit) in [(1e9,"B"),(1e6,"M"),(1e3,"K")] where value >= scale {
            return number(value / scale, unit == "B" ? 2 : 1) + unit
        }
        return number(value)
    }
    /// In a column every number keeps its decimals, so they line up.
    static func tokensCell(_ value: Double?) -> String {
        guard let value, let (scale, unit) = [(1e9, "B"), (1e6, "M"), (1e3, "K")].first(where: { value >= $0.0 }) else { return tokens(value) }
        return fixed(value / scale, unit == "B" ? 2 : 1) + unit
    }
    private static func fixed(_ value: Double, _ precision: Int) -> String {
        value.formatted(.number.locale(L10n.locale).precision(.fractionLength(precision)))
    }
    static func percent(_ value: Double?) -> String {
        guard let value else { return "—" }
        if value > 0, value < 0.05 { return "<" + percent(0.1) }
        return (value / 100).formatted(.percent.locale(L10n.locale).precision(.fractionLength(0...1)))
    }
    static func percentCell(_ value: Double?) -> String {
        guard let value, value == 0 || value >= 0.05 else { return percent(value) }
        return (value / 100).formatted(.percent.locale(L10n.locale).precision(.fractionLength(1)))
    }
    static func secondsCell(_ value: Double?) -> String {
        value.map { historyLabel("sec", fixed($0 / 1000, 1)) } ?? "—"
    }
    static func seconds(_ value: Double?) -> String {
        value.map { historyLabel("sec", number($0 / 1000, 2)) } ?? "—"
    }
    static func toolDuration(_ ms: Int) -> String {
        ms < 60000 ? seconds(Double(ms)) : duration(ms)
    }
    static func duration(_ ms: Int) -> String {
        if ms < 60000 {
            let unit = ms < 10000 ? 100.0 : 1000.0
            let shown = (Double(ms) / unit).rounded() * unit / 1000
            return historyLabel("sec", number(shown, 1))
        }
        let minutes = ms / 60000
        let h = minutes / 60, m = minutes % 60
        return [h > 0 ? historyLabel("hr", count(h)) : nil, m > 0 ? historyLabel("min", count(m)) : nil]
            .compactMap { $0 }.joined(separator: " ")
    }
    static func rate(_ value: Double?) -> String { value.map { number($0) + " t/s" } ?? "—" }
    /// API value in US dollars: whole dollars from $100, cents below.
    static func dollars(_ value: Double?) -> String {
        guard let value else { return "—" }
        let digits = value >= 100 ? 0 : value >= 0.1 ? 2 : value > 0 ? 3 : 0
        return value.formatted(.currency(code: "USD").presentation(.narrow).locale(L10n.locale).precision(.fractionLength(digits)))
    }
    /// A short API value for chart labels: "$49".
    static func wholeDollars(_ value: Double) -> String { "$" + String(format: "%.0f", locale: L10n.locale, value) }
    static func money(_ value: Double, currency: DeepSeekCurrency = .cny) -> String {
        if currency == .usd { return currency.symbol + fixed(value, 2) }
        return value.formatted(.currency(code: "CNY").presentation(.narrow).locale(L10n.locale).precision(.fractionLength(2)))
    }
    static func amount(_ u: HistoryUsage) -> String {
        if let cost = u.usd {
            return cost < 0.10 ? DeepSeekDialPresentation.fineAmount(cost, currency: .usd) : money(cost, currency: .usd)
        }
        if let cost = u.cny { return money(cost) }
        if let credits = u.credits { return number(credits, 2) + " " + historyLabel("credits") }
        return percent(u.estimatedPoints)
    }
    static func delta(_ current: Double?, _ prior: Double?) -> String? {
        guard let current, let prior, prior > 0 else { return nil }
        let diff = current / prior - 1
        return (diff > 0 ? "+" : "") + percent(100 * diff)
    }
}

/// Round steps for a y axis, three or four of them, so a value reads without
/// counting lines.
enum HistoryScale {
    /// The axis covers `low` to `high`. Readings that stay in the upper part of
    /// their range, such as a model's speeds, start above zero.
    static func ticks(from low: Double = 0, to high: Double, hours: Bool = false) -> [Double] {
        guard high.isFinite, high > 0 else { return [0, 1] }
        let base = low > 0.4 * high ? low : 0
        let clock: [Double] = [1 / 12, 1 / 6, 0.25, 0.5, 1, 2, 3, 4, 6, 8, 12, 24, 48, 72, 120, 168, 240]
        let unit = pow(10, floor(log10((high - base) / 4)))
        let plain = [1, 2, 2.5, 5, 10, 20].map { $0 * (unit.isFinite && unit > 0 ? unit : high / 4) }
        for step in (hours && high <= 960 ? clock : plain) {
            let first = (base / step + 1e-9).rounded(.down), last = max(first + 2, (high / step - 1e-9).rounded(.up))
            if last - first <= 4 { return stride(from: first, through: last, by: 1).map { $0 * step } }
        }
        return [0, high / 2, high]
    }

    /// The decimals that tell an axis's amounts of money apart.
    static func decimals(_ ticks: [Double]) -> Int {
        ticks.allSatisfy { abs(($0 * 100).rounded() - $0 * 100) < 1e-6 } ? 2 : 3
    }

    /// Round clock times inside a range, counted from local midnight.
    struct Times {
        let marks: [Int]
        let step: Int
        func label(_ at: Int) -> String {
            let midnight = Calendar.current.startOfDay(for: HistoryFormat.date(at))
            return midnight == HistoryFormat.date(at) ? HistoryFormat.day(at) : HistoryFormat.time(at, seconds: step < 60_000)
        }
    }
    static func times(from start: Int, to end: Int, limit: Int) -> Times {
        let steps = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10_800, 21_600, 43_200, 86_400, 172_800, 604_800]
            .map { $0 * 1000 }
        let step = steps.first { (end - start) / $0 < limit } ?? steps[steps.count - 1]
        guard end > start else { return Times(marks: [], step: step) }
        let midnight = Int(Calendar.current.startOfDay(for: HistoryFormat.date(start)).timeIntervalSince1970 * 1000)
        let first = midnight + (start - midnight + step - 1) / step * step
        return Times(marks: Array(stride(from: first, through: end, by: step).prefix(limit + 1)), step: step)
    }
}

enum HistoryChart {
    static let labelFont = Font.system(size: 10).monospacedDigit()
    static let grid = MainPalette.separator.opacity(0.8)
    static let hairline: CGFloat = 0.5
    static let secondaryOpacity = 0.32
    static let reference = Color.secondary.opacity(0.55)
    static let dashed = StrokeStyle(lineWidth: 1, dash: [4, 4])
    static let line = StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
    static let dot: CGFloat = 4

    // Round the half-step so both nonzero labels are easy to read.
    static func top(_ maximum: Double, minimumStep: Double = 1) -> Double {
        let half = max(minimumStep, maximum / 2)
        let unit = pow(10, floor(log10(half)))
        var step = ceil(half / unit) * unit
        if unit > 1 {
            for factor in [1.2, 1.5, 2.5] where factor * unit >= half {
                step = min(step, factor * unit)
            }
        }
        return 2 * step
    }

    static func label(_ text: String) -> some View {
        Text(text).font(labelFont).foregroundStyle(Color.secondary).lineLimit(1)
    }
}

extension View {
    func historyYAxis(top: Double, width: CGFloat? = nil, padding: CGFloat = 0, endPadding: CGFloat? = nil,
                      label: @escaping (Double) -> String) -> some View {
        historyYAxis(ticks: [0, top / 2, top], width: width, padding: padding, endPadding: endPadding, label: label)
    }
    func historyYAxis(ticks: [Double], width: CGFloat? = nil, padding: CGFloat = 0, endPadding: CGFloat? = nil,
                      label: @escaping (Double) -> String) -> some View {
        chartYScale(domain: (ticks.first ?? 0)...(ticks.last ?? 1),
                    range: .plotDimension(startPadding: padding, endPadding: endPadding ?? padding))
            .chartYAxis {
                AxisMarks(position: .trailing, values: ticks) { tick in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: HistoryChart.hairline))
                        .foregroundStyle(tick.as(Double.self) == 0 ? Color.primary.opacity(0.2) : HistoryChart.grid)
                    if let value = tick.as(Double.self) {
                        AxisValueLabel(horizontalSpacing: 6) {
                            HistoryChart.label(value == 0 ? "0" : label(value)).frame(width: width, alignment: .leading)
                        }
                    }
                }
            }
    }
}

/// Clip only the exposed end of a stack. Keep thin segments visible even
/// when a full separator would be taller than the segment itself.
struct HistoryBarShape: Shape {
    var rounded = true
    var separated = false
    var maximumWidth: CGFloat = 26

    func path(in rect: CGRect) -> Path {
        let width = min(maximumWidth, rect.width)
        let gap = separated ? min(1, rect.height / 2) : 0
        let box = CGRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: rect.height - gap)
        let radius = rounded ? min(3.5, width / 2, box.height) : 0
        return UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius, style: .continuous)
            .path(in: box)
    }
}

struct HistoryCard<Content: View>: View {
    /// As tall as the card beside it.
    var fills = false
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .font(.system(size: 12.5)).monospacedDigit()
            .padding(.horizontal, 18).padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: fills ? .infinity : nil, alignment: .topLeading)
            .mainCardSurface(radius: 14)
    }
}

extension View {
    /// Keep headers and cells aligned, even when a cell's content is wider than its column.
    func historyTableRow() -> some View {
        font(.system(size: 12)).monospacedDigit().lineLimit(1).truncationMode(.tail)
    }
    func historyNote() -> some View { font(.system(size: 11.5)).foregroundStyle(.secondary) }
    func historyValue(_ size: CGFloat = 16) -> some View {
        font(.system(size: size, weight: .semibold, design: .rounded)).monospacedDigit().lineLimit(1).truncationMode(.tail)
    }
}

struct HistoryFact: View {
    let title, value: String
    init(_ key: String, _ value: String) { self.init(title: historyLabel(key), value: value) }
    init(title: String, value: String) { self.title = title; self.value = value }
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).historyNote().lineLimit(1).truncationMode(.tail)
            Text(value).historyValue()
        }
    }
}

/// A number under its name, side by side with others at the top of a card.
struct HistoryNumber<Value: View>: View {
    let name: String
    @ViewBuilder let value: Value
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.system(size: 12)).foregroundStyle(.secondary)
            value
        }
        .lineLimit(1).fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// Numbers spread over the width of a card.
struct HistoryNumbers: View {
    struct Item {
        let name, value: String
        /// Beside the value, smaller.
        var note: String?
        /// A reading that is no longer live.
        var faint = false
        var help = ""
    }
    let items: [Item]
    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(items.indices, id: \.self) { i in
                let item = items[i]
                if i > 0 { Spacer(minLength: 10) }
                HistoryNumber(name: item.name) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(item.value).historyValue().foregroundStyle(item.faint ? .secondary : .primary)
                        if let note = item.note { Text(note).historyNote() }
                    }
                }.help(item.help)
            }
        }
    }
}

struct HistoryLine: View {
    let key, value: String
    /// Off for a line with nothing above it.
    let divided: Bool
    init(_ key: String, _ value: String, divided: Bool = true) { self.key = key; self.value = value; self.divided = divided }
    var body: some View {
        VStack(spacing: 8) {
            if divided { Rectangle().fill(MainPalette.separator).frame(height: 1) }
            HStack { Text(historyLabel(key)); Spacer(); Text(value).multilineTextAlignment(.trailing) }
        }
    }
}

/// A page or list with nothing to show.
struct HistoryNothing: View {
    var filtered = false
    var clear: () -> Void = {}
    var body: some View {
        VStack(spacing: 12) {
            Text(historyLabel(filtered ? "noMatch" : "empty")).font(.system(size: 13)).foregroundStyle(.secondary)
            if filtered { Button(historyLabel("clearFilters"), action: clear).buttonStyle(.main) }
        }.frame(maxWidth: .infinity).padding(.vertical, 56)
    }
}

struct HistoryLegendItem: View {
    let color: Color
    let title: String
    var outline: StrokeStyle?
    /// A thin bar, like the timeline's subagents.
    var bar = false
    var hatched = false
    var body: some View {
        HStack(spacing: 5) {
            if let outline {
                RoundedRectangle(cornerRadius: 2).strokeBorder(color, style: outline).frame(width: 16, height: 10)
            } else if hatched {
                HistoryHatch(color: color, gap: 3).frame(width: 10, height: 8).clipShape(RoundedRectangle(cornerRadius: 2))
            } else if bar {
                RoundedRectangle(cornerRadius: 1).fill(color).frame(width: 10, height: 3)
            } else {
                Circle().fill(color).frame(width: 7, height: 7)
            }
            Text(title).historyNote().lineLimit(1).truncationMode(.tail)
        }
    }
}

/// Diagonal stripes, for time the task handed to its subagents.
struct HistoryHatch: View {
    let color: Color
    var gap: CGFloat = 4.5
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(color.opacity(0.16)))
            var x = -size.height
            while x < size.width {
                var line = Path()
                line.move(to: CGPoint(x: x, y: size.height)); line.addLine(to: CGPoint(x: x + size.height, y: 0))
                context.stroke(line, with: .color(color.opacity(0.8)), lineWidth: 1.3)
                x += gap
            }
        }.accessibilityHidden(true)
    }
}

struct HistoryArrow: View {
    var next = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: next ? "chevron.right" : "chevron.left").font(.system(size: 11, weight: .semibold))
                .frame(width: 27, height: 26).background(MainPalette.button, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(historyLabel(next ? "next" : "prev"))
    }
}

/// A filter that Stats added, such as an hour of the week, with a button
/// that removes it.
struct HistoryFilterTag: View {
    let title: String
    let remove: () -> Void
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        HStack(spacing: 6) {
            Text(title).font(.system(size: 12.5)).lineLimit(1)
            Button(action: remove) {
                Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold)).foregroundStyle(.secondary)
                    .frame(width: 14, height: 14).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(historyLabel("clearFilter"))
        }
        .padding(.leading, 10).padding(.trailing, 6).frame(height: 26)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.16)))
        .accessibilityElement(children: .contain)
    }
}

/// A page's services as buttons, or as a menu where those have no room.
struct HistoryServiceChoice: View {
    let providers: [AgentProvider]
    @Binding var selection: AgentProvider?
    /// Whether the page can show every service together.
    var all = true
    var menu = false
    var body: some View {
        Group {
            if menu {
                OutlineMenu(title: L10n.text("layout.quota_component.service"), selection: $selection,
                            options: (all ? [(nil, historyLabel("allServices"))] : []) + providers.map { ($0, $0.displayName) })
            } else {
                HStack(spacing: 6) {
                    if all { HistoryChip(provider: nil, selected: selection == nil) { selection = nil } }
                    ForEach(providers, id: \.self) { p in HistoryChip(provider: p, selected: p == selection) { selection = p } }
                }
            }
        }.frame(height: 26)
    }
}

struct HistoryChip: View {
    let provider: AgentProvider?
    let selected: Bool
    let pick: () -> Void
    var body: some View {
        Button(action: pick) {
            HStack(spacing: 6) {
                if let provider { Circle().fill(HistoryPalette.service(provider)).frame(width: 8, height: 8) }
                Text(provider?.displayName ?? historyLabel("all")).font(.system(size: 12)).lineLimit(1)
            }
            .padding(.horizontal, 10).frame(height: 24)
            .background(selected ? MainPalette.selectedFill : .clear, in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? MainPalette.cardBorder : MainPalette.separator)).contentShape(Capsule())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
