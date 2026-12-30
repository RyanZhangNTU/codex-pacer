import PacerCore
import SwiftUI

/// The measures every table of tasks shares.
enum TaskTable {
    static let icon: CGFloat = 30, inset: CGFloat = 16, gap: CGFloat = 12
    /// The button at the end of a row and the space before it.
    static let button: CGFloat = 32
    /// A service's dot and the space after it, in tables without icons.
    static let dot: CGFloat = 8, dotGap: CGFloat = 10
}

/// A number of a task. Its name stands once, over the card: first the time,
/// then what was used in it.
enum TaskColumn: Hashable {
    case turn, time, tokens, value, quota, credits, mixedQuota, speed, ended

    /// Choose once for all groups, even before a running task has a charge.
    static func quota(for providers: Set<AgentProvider>) -> Self {
        let credits = providers.filter { HarnessRegistry.descriptor(for: $0)?.reportsAccountCredits == true }
        if credits.isEmpty { return .quota }
        return credits == providers ? .credits : .mixedQuota
    }

    static func running(_ width: CGFloat, quota: Self = .quota) -> [Self] { [.turn] + used(width, quota) + [.speed] }
    static func endings(_ width: CGFloat, quota: Self = .quota) -> [Self] { [.time] + used(width, quota) + [.ended] }
    /// For the task list and a task's subagents. The column they are sorted by stays.
    static func all(_ width: CGFloat, sorted: Self? = nil, quota: Self = .quota) -> [Self] {
        sorted == .tokens && width < narrow ? [.time, .tokens, .value, quota] : [.time] + used(width, quota) + [.speed]
    }
    /// The window's smallest width has no room for all of them.
    private static func used(_ width: CGFloat, _ quota: Self) -> [Self] { width < narrow ? [.value, quota] : [.tokens, .value, quota] }
    private static let narrow: CGFloat = 660

    var name: String {
        switch self {
        case .turn: L10n.text("overview.turn")
        case .time: L10n.text("overview.took")
        case .tokens: historyLabel("tokens")
        case .value: historyLabel("value")
        case .credits: historyLabel("credits")
        case .quota, .mixedQuota: L10n.text("overview.quota_used")
        case .speed: historyLabel("speed")
        case .ended: L10n.text("overview.ended_at")
        }
    }
    var help: String {
        switch self {
        case .turn: L10n.text("overview.turn.help")
        case .value: L10n.text("overview.value.help")
        case .quota, .mixedQuota: L10n.text("overview.quota_used.help")
        default: ""
        }
    }
    var width: CGFloat {
        switch self {
        case .turn: 60
        case .time: 74
        case .tokens: 52
        case .value: 56
        case .quota, .credits: 62
        case .mixedQuota: 104
        case .speed, .ended: 58
        }
    }
    /// A quota is a share of the week's; a paid service shows what it charged.
    /// Without records there is nothing to say.
    func text(_ usage: HistoryUsage?) -> String {
        guard let usage else { return "" }
        return switch self {
        case .time: usage.runningMS > 0 ? HistoryFormat.duration(usage.runningMS) : "—"
        case .tokens: HistoryFormat.tokensCell(Double(usage.tokens.total))
        case .value: HistoryFormat.dollars(usage.apiDollars)
        case .credits: usage.credits.map { HistoryFormat.number($0, 2) } ?? "—"
        case .quota, .mixedQuota: usage.cost == nil && usage.credits == nil ? HistoryFormat.percentCell(usage.estimatedPoints) : HistoryFormat.amount(usage)
        default: ""
        }
    }
    /// A number, spoken with its name.
    func cell(_ text: String) -> Text { Text(text).accessibilityLabel(text.isEmpty ? "" : name + " " + text) }
}

/// The cells of a row, at the same place in every row.
struct TaskCells<Cell: View>: View {
    let columns: [TaskColumn]
    @ViewBuilder let cell: (TaskColumn) -> Cell
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            ForEach(columns, id: \.self) { column in
                cell(column).fixedSize(horizontal: column != .credits && column != .mixedQuota, vertical: true)
                    .minimumScaleFactor(0.75).frame(width: column.width, alignment: .trailing)
            }
        }.lineLimit(1).monospacedDigit()
    }
}

/// The names of a card's columns, at the end of the line above it.
struct TaskColumnNames: View {
    let columns: [TaskColumn]
    /// The column the rows are ordered by.
    var sorted: TaskColumn?
    /// What each row keeps after its numbers.
    var end = TaskTable.button
    var body: some View {
        TaskCells(columns: columns) { Text($0.name).foregroundStyle($0 == sorted ? .primary : .secondary).help($0.help) }
            .font(.system(size: 11.5)).padding(.trailing, TaskTable.inset + end - 4).accessibilityHidden(true)
    }
}

/// Where a task runs or ran, with the glyphs of the island's rows. An app goes
/// by its name alone.
struct TaskPlaces: View {
    let places: [TaskPlace]
    private static let nameLimit = 32
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            ForEach(places, id: \.self) { place in
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if let symbol = place.kind.symbol { Image(systemName: symbol).font(.system(size: 9.5, weight: .medium)).accessibilityHidden(true) }
                    Text(ActivityTaskRowPresentation.middleTruncated(place.name, limit: Self.nameLimit)).truncationMode(.middle)
                }
                // In a narrow window the project's name is cut first.
                .layoutPriority(place.kind == .project ? 0 : 1)
            }
        }.foregroundStyle(.secondary).lineLimit(1)
    }
}
extension TaskPlace.Kind {
    var symbol: String? {
        switch self {
        case .server: "server.rack"
        case .cloud: "cloud"
        case .collaboration: SettingsPane.collaboration.symbol
        case .project: "folder"
        case .application: nil
        }
    }
}

/// A model, its speed and its effort as on the island: in the service's color,
/// at the end of the line below a task's numbers.
struct TaskModel: View {
    let name: String
    var effort: String?
    var speedMode = HistorySpeed.unspecified
    let provider: AgentProvider
    var size: CGFloat = 11.5
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            SpeedMark(mode: speedMode, size: size)
            Text(name)
            if let effort { Text(effort).opacity(0.62) }
        }
        .font(.system(size: size, weight: .medium)).foregroundStyle(HistoryPalette.service(provider)).lineLimit(1).fixedSize()
    }
}

/// The part of a card under one row, colored while the row needs the user.
struct RowHighlight: View {
    var tint: Color?
    let hovered: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(tint.map { $0.opacity(hovered ? 0.13 : 0.09) } ?? Color.primary.opacity(hovered ? 0.04 : 0)).padding(5)
    }
}

/// Between two rows, from where their text starts.
struct RowDivider: View {
    var leading = TaskTable.inset + TaskTable.icon + TaskTable.gap
    var body: some View { Rectangle().fill(MainPalette.separator).frame(height: 1).padding(.leading, leading) }
}

/// Tells its content how much room it has.
struct WidthReader<Content: View>: View {
    @ViewBuilder let content: (CGFloat) -> Content
    @State private var width = CGFloat.infinity
    var body: some View {
        VStack(alignment: .leading, spacing: 22) { content(width) }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}
