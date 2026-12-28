import PacerCore
import SwiftUI

/// The tasks that ended last, newest first. A row opens the task's page; its
/// button opens the conversation.
struct OverviewEndingsCard: View {
    let items: [OverviewEnding]
    let columns: [TaskColumn]
    let now: Date
    let openTask: (OverviewEnding.Page) -> Void
    /// Opens the conversation of the island's task, if it can.
    let chat: (String) -> (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                if item.id != items.first?.id { RowDivider() }
                OverviewEndingRow(item: item, columns: columns, now: now, openTask: item.page.map { page in { openTask(page) } }, openChat: item.activity.flatMap(chat))
            }
        }
        .padding(.vertical, 2)
        .mainCardSurface(radius: 14)
    }
}

private struct OverviewEndingRow: View {
    let item: OverviewEnding
    let columns: [TaskColumn]
    let now: Date
    let openTask: (() -> Void)?
    let openChat: (() -> Void)?
    @State private var hovered = false
    private typealias F = HistoryFormat

    /// Today's time, or the day.
    private var ended: String {
        let calendar = Calendar.current
        if calendar.isDate(item.ended, inSameDayAs: now) { return F.time(HistoryLiveCard.ms(item.ended)) }
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now).map { calendar.isDate(item.ended, inSameDayAs: $0) } == true
        return yesterday ? historyLabel("yesterday") : F.day(HistoryLiveCard.ms(item.ended))
    }

    var body: some View {
        HStack(spacing: TaskTable.gap) {
            OverviewTaskIcon(value: .init(item), side: 20).frame(width: TaskTable.icon)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.title).font(.system(size: 13, weight: item.unread ? .semibold : .regular))
                    Spacer(minLength: 0).layoutPriority(-1)
                    TaskCells(columns: columns) { column in
                        switch column {
                        case .time: column.cell(item.runningMS.map(F.duration) ?? "")
                        case .ended: column.cell(ended)
                        default: column.cell(column.text(item.usage))
                        }
                    }.foregroundStyle(.secondary).layoutPriority(1)
                }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    TaskPlaces(places: item.places).font(.system(size: 11.5))
                    Spacer(minLength: 0).layoutPriority(-1)
                    TaskModel(name: item.model, effort: item.effort, speedMode: item.speedMode, provider: item.provider).opacity(item.unread ? 1 : 0.7)
                }
            }
            OverviewChatButton(open: openChat).frame(width: 22, height: 22).padding(.leading, -2)
        }
        .font(.system(size: 12.5)).monospacedDigit().lineLimit(1)
        .padding(.horizontal, TaskTable.inset).padding(.vertical, 9)
        .background(RowHighlight(hovered: hovered && (openTask ?? openChat) != nil))
        .contentShape(Rectangle())
        .onTapGesture { (openTask ?? openChat)?() }
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAction { (openTask ?? openChat)?() }
    }
}

/// Today's numbers. Stats has the rest.
struct OverviewTodayCard: View {
    /// Nil until the first read. The card stands empty then, so the page keeps its place.
    let usage: HistoryUsage?
    /// How much of each weekly quota today has used.
    let quotas: [HistoryQuotaMeter: Double]
    let open: () -> Void
    @State private var hovered = false
    private typealias F = HistoryFormat

    /// One reading per service: of several quotas, the one used most.
    static func readings(_ quotas: [HistoryQuotaMeter: Double]) -> [(meter: HistoryQuotaMeter, used: Double)] {
        Dictionary(grouping: quotas.sorted { HistoryQuotaMeter.orderedBefore($0.key, $1.key) }, by: \.key.provider)
            .compactMap { _, own in own.max { $0.value < $1.value }.map { ($0.key, $0.value) } }
            .sorted { HistoryQuotaMeter.orderedBefore($0.meter, $1.meter) }
    }
    static func numbers(_ usage: HistoryUsage?) -> [(HistoryMetric, String)] {
        let used = usage.flatMap { $0.tokens.total > 0 ? $0 : nil }, time = usage?.runningMS ?? 0
        return [(.tokens, used.map { F.tokens(Double($0.tokens.total)) } ?? "—"), (.value, F.dollars(used?.apiDollars)),
                (.time, time > 0 ? F.duration(time) : "—"), (.hit, used.map { F.percent($0.tokens.hitPercent) } ?? "—")]
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Self.numbers(usage), id: \.0) { metric, value in
                if metric != .tokens { Spacer(minLength: 12) }
                HistoryNumber(name: historyLabel(metric.rawValue)) { Text(value).historyValue() }
                if metric == .value, !quotas.isEmpty {
                    Spacer(minLength: 12)
                    HistoryNumber(name: L10n.text("overview.quota_used")) {
                        HStack(spacing: 10) {
                            ForEach(Self.readings(quotas), id: \.meter) { meter, used in
                                HStack(spacing: 4) {
                                    ProviderAppIcon(provider: meter.provider, size: 14)
                                    Text(F.percent(used)).historyValue()
                                }.accessibilityElement(children: .combine).accessibilityLabel(meter.name + " " + F.percent(used))
                            }
                        }
                    }
                }
            }
        }
        .opacity(usage == nil ? 0 : 1).accessibilityHidden(usage == nil)
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(RowHighlight(hovered: hovered))
        .mainCardSurface(radius: 14)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onHover { hovered = $0 }
    }
}
