import PacerCore
import SwiftUI

/// One model's speed over the period, and the table that picks the model and
/// compares them all on one scale. A model's Fast replies are a row of their own.
struct HistoryModelsCard: View {
    @ObservedObject var state: HistoryPageState
    let overview: HistoryOverview
    @State private var chosen: Row?
    @State private var measure = Measure.speed
    @State private var focus: Int?
    private typealias F = HistoryFormat

    private struct Row: Equatable {
        let provider: AgentProvider, model: String, mode: HistorySpeed
        init(_ m: HistoryModelStat) { provider = m.provider; model = m.model; mode = m.speedMode }
    }

    /// Only live measurements carry a time to first token.
    enum Measure: String, CaseIterable { case speed, ttft }

    private var byHour: Bool { state.query.axis == .hour }
    private var models: [HistoryModelStat] { Array(overview.models.prefix(10)) }
    private func bands(_ m: HistoryModelStat) -> [HistoryBand?] {
        switch measure {
        case .speed: byHour ? m.byHour : m.byDate
        case .ttft: byHour ? m.ttftByHour : m.ttftByDate
        }
    }
    private func overall(_ m: HistoryModelStat) -> HistoryBand? { measure == .ttft ? m.ttft : m.speed }
    /// The chosen model, or the busiest one with a reading.
    private var model: HistoryModelStat? {
        models.first { Row($0) == chosen } ?? models.first { overall($0) != nil } ?? models.first
    }
    private func format(_ value: Double) -> String { measure == .ttft ? F.secondsCell(value) : F.rate(value) }
    private func tick(_ value: Double) -> String { value == 0 ? "0" : measure == .ttft ? F.seconds(value) : F.rate(value) }
    private func most(_ band: HistoryBand) -> String {
        historyLabel("mostIn", historyLabel("range", measure == .ttft ? F.number(band.low / 1000, 1) : F.number(band.low), format(band.high)))
    }
    private func count(_ band: HistoryBand) -> String {
        band.samples == 1 ? historyLabel("singleRequest") : historyLabel("requestCount", F.count(band.samples))
    }
    /// How the speed compares with the period before.
    private func change(_ m: HistoryModelStat) -> String? {
        guard measure == .speed, let now = m.speed?.median, let before = m.previous?.median, before > 0 else { return nil }
        let diff = now / before - 1, other = historyLabel("compare." + overview.period.rawValue)
        if abs(diff) < 0.03 { return historyLabel("sameAs", other) }
        return historyLabel(diff > 0 ? "fasterThan" : "slowerThan", F.percent((abs(diff) * 100).rounded()), other)
    }

    var body: some View {
        let colors = HistoryModelColors(overview.modelOrder)
        MainSection(title: historyLabel("models")) {
            MainSegmented(options: Measure.allCases.map { ($0, historyLabel($0.rawValue)) }, selection: $measure, label: historyLabel("models"))
                .padding(.trailing, -4)
        } content: {
            HistoryCard {
                if let model { chart(model, colors.color(model.provider, model.model)) }
                table(colors)
            }
        }
    }

    @ViewBuilder private func chart(_ m: HistoryModelStat, _ color: Color) -> some View {
        let axis = HistoryStatsAxis(overview), bands = bands(m)
        let titles = byHour ? (0..<24).map { String(format: "%02d:00–%02d:00", $0, $0 + 1) } : axis.titles
        let band = focus.flatMap { bands.indices.contains($0) ? bands[$0] : nil }
        let shown = focus == nil ? overall(m) : band
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            HStack(spacing: 7) {
                Circle().fill(color).frame(width: 9, height: 9)
                Text(m.name).font(.system(size: 13, weight: .semibold))
                SpeedMark(mode: m.speedMode, size: 13).foregroundStyle(color)
            }
            Text(shown.map { format($0.median) } ?? "—").historyValue(20)
            Text(shown.map { [most($0), count($0), focus == nil ? change(m) : nil].compactMap { $0 }.joined(separator: " · ") }
                 ?? historyLabel("noSpeed")).historyNote().lineLimit(1)
            Spacer(minLength: 8)
            if let focus, titles.indices.contains(focus) { Text(titles[focus]).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize() }
        }.frame(height: 26)
        if bands.contains(where: { $0 != nil }) {
            let before = measure == .speed && !byHour ? m.previous?.median : nil
            HistoryRangeChart(labels: byHour ? (0..<24).map { String(format: "%02d", $0) } : axis.labels, bands: bands, color: color,
                              reference: before, axis: tick, reading: { format($0.median) + ", " + most($0) },
                              focus: $focus, labeled: byHour ? Set(stride(from: 0, to: 24, by: 3)) : axis.labeled,
                              current: byHour ? nil : axis.current)
            HStack(spacing: 16) {
                HistoryLegendItem(color: color, title: historyLabel("rateMedian"))
                HStack(spacing: 5) {
                    Capsule().fill(color.opacity(0.32)).frame(width: 7, height: 13)
                    Text(historyLabel("bandNote")).historyNote()
                }
                if let before {
                    HistoryReadout(title: historyLabel("before." + overview.period.rawValue), value: nil, note: format(before), dashed: true)
                }
                Spacer(minLength: 0)
            }
        } else {
            Text(historyLabel("noSpeed")).historyNote().frame(maxWidth: .infinity, minHeight: 90)
        }
    }

    // MARK: Table

    private func table(_ colors: HistoryModelColors) -> some View {
        let top = HistoryScale.ticks(to: models.compactMap { $0.speed?.high }.max() ?? 0).last ?? 1
        return VStack(spacing: 0) {
            row(nil, colors, top: top).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.bottom, 5)
            ForEach(models.indices, id: \.self) { i in
                let m = models[i], selected = Row(m) == model.map(Row.init)
                HStack(spacing: 0) {
                    Button { chosen = Row(m); focus = nil } label: {
                        row(m, colors, top: top).padding(.leading, 10).frame(height: 34).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                    Button {
                        let split = models.contains { $0.provider == m.provider && $0.model == m.model && $0.speedMode != m.speedMode }
                        state.openTasks {
                            $0.range = .span(overview.start, overview.end); $0.provider = m.provider; $0.model = m.model
                            $0.speedMode = split ? m.speedMode : nil
                        }
                    } label: {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                            .frame(width: 26, height: 34).contentShape(Rectangle())
                    }.buttonStyle(.plain).historyLink().accessibilityLabel([historyLabel("openTasks"), m.name, m.speedMode.name].compactMap { $0 }.joined(separator: " "))
                }
                .background(selected ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }.padding(.horizontal, -10).padding(.top, 4)
    }

    private func row(_ m: HistoryModelStat?, _ colors: HistoryModelColors, top: Double) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                if let m { Circle().fill(colors.color(m.provider, m.model)).frame(width: 8, height: 8) }
                Text(m?.name ?? historyLabel("model"))
                if let m { SpeedMark(mode: m.speedMode, size: 12.5).foregroundStyle(colors.color(m.provider, m.model)) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(m.map { F.tokensCell(Double($0.usage.tokens.total)) } ?? historyLabel("tokens")).frame(width: 62, alignment: .trailing)
            Text(m.map { F.dollars($0.usage.apiDollars) } ?? historyLabel("value")).frame(width: 78, alignment: .trailing)
            HStack(spacing: 8) {
                if let m {
                    HistoryRangeBar(band: m.speed, top: top, color: colors.color(m.provider, m.model)).frame(width: 96)
                    Text(F.rate(m.speed?.median)).frame(width: 62, alignment: .trailing)
                } else {
                    Text(historyLabel("speed")).frame(width: 166, alignment: .leading)
                }
            }.padding(.leading, 10)
            Text(m.map { F.secondsCell($0.ttft?.median) } ?? historyLabel("ttft")).frame(width: 60, alignment: .trailing)
            if m == nil { Color.clear.frame(width: 6, height: 1) }
        }.historyTableRow()
    }
}
