import SwiftUI
import PacerCore

func historyLabel(_ key: String, _ args: CVarArg...) -> String {
    L10n.text("history." + key, arguments: args)
}

enum HistoryFormat {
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
            return number(value / scale, 1) + unit
        }
        return number(value)
    }
    static func percent(_ value: Double?) -> String {
        value.map { ($0 / 100).formatted(.percent.locale(L10n.locale).precision(.fractionLength(0...1))) } ?? "—"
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
    static func money(_ value: Double) -> String {
        value.formatted(.currency(code: "CNY").locale(L10n.locale).precision(.fractionLength(2)))
    }
    static func amount(_ u: HistoryUsage) -> String {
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

struct HistoryCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .font(.system(size: 12.5)).monospacedDigit()
            .padding(.horizontal, 18).padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .mainCardSurface(radius: 14)
    }
}

struct HistoryHeading: View {
    let key: String
    var note: String? = nil
    init(_ key: String, _ note: String? = nil) { self.key = key; self.note = note }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(historyLabel(key)).font(.system(size: 13.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if let note { Text(note).historyNote() }
        }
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

struct HistoryLine: View {
    let key, value: String
    init(_ key: String, _ value: String) { self.key = key; self.value = value }
    var body: some View {
        VStack(spacing: 8) {
            Rectangle().fill(MainPalette.separator).frame(height: 1)
            HStack { Text(historyLabel(key)); Spacer(); Text(value).multilineTextAlignment(.trailing) }
        }
    }
}

struct HistoryLegendItem: View {
    let color: Color
    let title: String
    var outline: StrokeStyle?
    var body: some View {
        HStack(spacing: 5) {
            if let outline {
                RoundedRectangle(cornerRadius: 2).strokeBorder(color, style: outline).frame(width: 16, height: 10)
            } else {
                Circle().fill(color).frame(width: 7, height: 7)
            }
            Text(title).historyNote().lineLimit(1).truncationMode(.tail)
        }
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

struct HistoryChip: View {
    let provider: AgentProvider?
    let selected: Bool
    let pick: () -> Void
    var body: some View {
        Button(action: pick) {
            HStack(spacing: 6) {
                if let provider { Circle().fill(provider.tint).frame(width: 8, height: 8) }
                Text(provider?.displayName ?? historyLabel("all")).font(.system(size: 12)).lineLimit(1)
            }
            .padding(.horizontal, 10).frame(height: 24)
            .background(selected ? MainPalette.selectedFill : .clear, in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? MainPalette.cardBorder : MainPalette.separator)).contentShape(Capsule())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
