import Charts
import PacerCore
import SwiftUI

/// The tasks that ended last, newest first. A row opens the task's page; its
/// button opens the conversation.
struct OverviewEndingsCard: View {
    let items: [OverviewEnding]
    let now: Date
    let openTask: (OverviewEnding.Page) -> Void
    /// Opens the conversation of the island's task, if it can.
    let chat: (String) -> (() -> Void)?

    var body: some View {
        // A narrow window needs the models' column for the titles.
        ViewThatFits(in: .horizontal) {
            table(models: true)
            table(models: false)
        }
        .padding(.horizontal, 16).padding(.bottom, 4)
        .mainCardSurface(radius: 14)
    }

    private func table(models: Bool) -> some View {
        VStack(spacing: 0) {
            OverviewEndingCells(models: models) {
                Text(historyLabel("tasks")).padding(.leading, OverviewEndingRow.icon + 10)
            } model: { Text(historyLabel("model")) } time: { Text(historyLabel("run")) } tokens: { Text(historyLabel("tokens")) }
                ended: { Text(L10n.text("overview.ended_at")) } button: { Color.clear }
                .foregroundStyle(.secondary).frame(height: 32).accessibilityHidden(true)
            ForEach(items) { item in
                Rectangle().fill(MainPalette.separator).frame(height: 1)
                OverviewEndingRow(item: item, models: models, now: now, openTask: item.page.map { page in { openTask(page) } },
                                  openChat: item.activity.flatMap(chat))
            }
        }
    }
}

/// The columns of the list, which its header shares.
private struct OverviewEndingCells<Title: View, Model: View, Time: View, Tokens: View, Ended: View, Trailing: View>: View {
    let models: Bool
    @ViewBuilder let title: Title
    @ViewBuilder let model: Model
    @ViewBuilder let time: Time
    @ViewBuilder let tokens: Tokens
    @ViewBuilder let ended: Ended
    @ViewBuilder let button: Trailing

    var body: some View {
        HStack(spacing: 12) {
            title.frame(minWidth: 0, idealWidth: 160, maxWidth: .infinity, alignment: .leading)
            if models { model.frame(width: 104, alignment: .leading) }
            time.frame(width: 80, alignment: .trailing)
            tokens.frame(width: 54, alignment: .trailing)
            ended.frame(width: 100, alignment: .trailing)
            button.frame(width: 24, height: 24)
        }.font(.system(size: 12)).monospacedDigit().lineLimit(1)
    }
}

private struct OverviewEndingRow: View {
    static let icon: CGFloat = 22
    let item: OverviewEnding
    /// The model has its own column; else it follows the project.
    let models: Bool
    let now: Date
    let openTask: (() -> Void)?
    let openChat: (() -> Void)?
    @State private var hovered = false
    private typealias F = HistoryFormat

    /// With the day unless it was today.
    private var ended: String {
        let time = F.time(HistoryLiveCard.ms(item.ended)), calendar = Calendar.current
        if calendar.isDate(item.ended, inSameDayAs: now) { return time }
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now).map { calendar.isDate(item.ended, inSameDayAs: $0) } == true
        return (yesterday ? historyLabel("yesterday") : F.day(HistoryLiveCard.ms(item.ended))) + " " + time
    }

    private var place: String { [item.place, models ? nil : item.model].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ") }

    var body: some View {
        OverviewEndingCells(models: models) {
            HStack(spacing: 10) {
                OverviewTaskIcon(value: .init(item), side: Self.icon)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).fontWeight(item.unread ? .semibold : .regular).truncationMode(.tail)
                    if !place.isEmpty { Text(place).font(.system(size: 11)).foregroundStyle(.secondary).truncationMode(.middle) }
                }
            }
        } model: {
            Text(item.model ?? "—").foregroundStyle(.secondary)
        } time: {
            Text(item.runningMS.map(F.duration) ?? "—")
        } tokens: {
            Text(item.tokens.map { F.tokensCell(Double($0)) } ?? "—")
        } ended: {
            Text(ended).foregroundStyle(.secondary)
        } button: {
            if let openChat {
                Button(action: openChat) {
                    Image(systemName: "arrow.up.forward.app").font(.system(size: 13)).foregroundStyle(.secondary)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.buttonStyle(.plain).help(L10n.text("common.open_chat")).accessibilityLabel(L10n.text("common.open_chat"))
            } else { Color.clear }
        }
        .frame(minHeight: 46)
        .background(Color.primary.opacity(hovered && (openTask ?? openChat) != nil ? 0.03 : 0).padding(.horizontal, -16))
        .contentShape(Rectangle())
        .onTapGesture { (openTask ?? openChat)?() }
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAction { (openTask ?? openChat)?() }
    }
}

/// Today's numbers beside yesterday's; the picked one is charted by the hour.
struct OverviewTodayCard: View {
    let today: HistoryToday
    @State private var metric = HistoryMetric.tokens
    @State private var focus: Int?
    private typealias F = HistoryFormat
    static let metrics = [HistoryMetric.tokens, .value, .time, .hit]

    static func amount(_ metric: HistoryMetric, _ usage: HistoryUsage) -> Double? {
        switch metric {
        case .tokens: usage.tokens.total > 0 ? Double(usage.tokens.total) : nil
        case .value: usage.apiDollars
        case .time: usage.runningMS > 0 ? Double(usage.runningMS) / 3_600_000 : nil
        case .hit, .quota: usage.tokens.total > 0 ? usage.tokens.hitPercent : nil
        }
    }
    private func text(_ metric: HistoryMetric, _ value: Double?) -> String {
        guard let value else { return "—" }
        return switch metric {
        case .tokens: F.tokens(value)
        case .value: F.dollars(value)
        case .time: F.duration(Int((value * 3_600_000).rounded()))
        case .hit, .quota: F.percent(value)
        }
    }
    private func tick(_ value: Double) -> String {
        switch metric {
        case .tokens: F.tokens(value)
        case .value: value >= 10 || value == value.rounded() ? F.wholeDollars(value) : F.dollars(value)
        case .time: value < 1 ? historyLabel("min", F.number(value * 60)) : historyLabel("hr", F.number(value, 1))
        case .hit, .quota: F.percent(value)
        }
    }

    private var bars: [HistoryBar] {
        // Cache hits don't add up by service.
        if metric == .hit {
            return today.hours.enumerated().map { .init(index: $0, key: historyLabel("hit"), color: HistoryPalette.read, value: Self.amount(.hit, $1) ?? 0) }
        }
        return today.services.flatMap { service in
            service.hours.enumerated().map {
                .init(index: $0, key: service.provider.displayName, color: HistoryPalette.service(service.provider), value: Self.amount(metric, $1) ?? 0)
            }
        }
    }

    var body: some View {
        let bars = bars, shown = today.services.filter { service in service.hours.contains { Self.amount(metric, $0) != nil } }
        HistoryCard {
            HStack(alignment: .top, spacing: 4) { ForEach(Self.metrics, id: \.self) { tile($0) } }.padding(.horizontal, -10)
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                if let focus {
                    HistoryReadout(title: Self.hour(focus) + "–" + Self.hour(focus + 1), value: text(metric, Self.amount(metric, today.hours[focus])))
                } else {
                    HistoryReadout(title: historyLabel("hour"))
                }
                Spacer(minLength: 8)
                if metric != .hit, shown.count > 1 {
                    ForEach(shown, id: \.provider) { service in
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(HistoryPalette.service(service.provider)).frame(width: 9, height: 9)
                            Text(service.provider.displayName).foregroundStyle(.secondary)
                            Text(text(metric, Self.amount(metric, focus.map { service.hours[$0] } ?? service.usage))).fontWeight(.medium)
                        }.font(.system(size: 11.5)).lineLimit(1).fixedSize()
                    }
                }
            }
            HistoryColumns(labels: (0..<24).map(Self.hour), bars: bars,
                           ticks: metric == .hit ? [0, 50, 100] : HistoryScale.ticks(to: HistoryColumns.maximum(bars), hours: metric == .time),
                           axis: tick, focus: $focus, height: 132, labeled: Self.labeled(today.hour), current: today.hour,
                           maximumWidth: 20, reading: { text(metric, $0) })
        }
    }

    static func hour(_ hour: Int) -> String { String(format: "%02d:00", hour % 25) }
    /// Every third hour, and the current one instead of its neighbors.
    static func labeled(_ now: Int) -> Set<Int> {
        Set(stride(from: 0, to: 24, by: 3).filter { abs($0 - now) > 1 }).union([now])
    }

    private func tile(_ item: HistoryMetric) -> some View {
        let value = Self.amount(item, today.usage), selected = item == metric
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Button { metric = item } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(historyLabel(item.rawValue)).font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : .secondary).minimumScaleFactor(0.85)
                Text(text(item, value)).historyValue(20).minimumScaleFactor(0.6).frame(height: 24)
                if let yesterday = today.yesterday {
                    Text(historyLabel("yesterday") + " " + text(item, Self.amount(item, yesterday))).historyNote().minimumScaleFactor(0.8)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.primary.opacity(0.08) : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain).disabled(value == nil).opacity(value == nil ? 0.5 : 1)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
