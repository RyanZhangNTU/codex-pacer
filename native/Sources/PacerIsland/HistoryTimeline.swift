import PacerCore
import SwiftUI

/// A task over its own time, or over the span of one message or subagent. The
/// line above reads the request under the pointer; a click shows that request
/// in full below, or the subagent whose bar was clicked.
struct HistoryTimeline: View {
    let page: HistoryTaskPage
    let zoom: HistoryMessage?
    let selection: Int?
    let commands: [String: String]
    let pick: (Int) -> Void
    var focus: (String?) -> Void = { _ in }
    @State private var hover: Int?
    private typealias F = HistoryFormat
    private var focused: HistoryAgent? { page.agents.first { $0.id == page.focus } }

    /// Only rows that hold something; a task without subagents or background
    /// jobs has no empty tracks for them.
    static func rows(lanes: [HistoryLane], samples: [HistoryTimelineSample], agents: Bool, focused: Bool) -> [HistoryTracks.Row] {
        var rows: [HistoryTracks.Row] = []
        if focused || lanes.contains(where: { $0.kind == .user }) { rows.append(.user) }
        rows.append(.model)
        if lanes.contains(where: { $0.kind == .tool }) { rows.append(.tools) }
        if lanes.contains(where: { $0.kind == .background }) { rows.append(.background) }
        if agents { rows.append(.agents) }
        if samples.contains(where: { $0.rate != nil }) { rows.append(.speed) }
        if samples.contains(where: { $0.contextPercent != nil }) { rows.append(.context) }
        if samples.contains(where: { $0.output > 0 }) { rows.append(.output) }
        return rows
    }

    var body: some View {
        let start = zoom?.at ?? focused?.start ?? page.task.start
        let end = zoom?.end ?? focused.map { max($0.last, $0.start + 1) } ?? page.task.last
        let samples = page.timeline.filter { $0.start < end && $0.end >= start }
        let lanes = page.lanes.filter { $0.start <= end && $0.end >= start }
        let color = HistoryPalette.service(page.task.provider)
        let rows = Self.rows(lanes: lanes, samples: samples, agents: !page.agents.isEmpty, focused: focused != nil)
        VStack(alignment: .leading, spacing: 10) {
            if let shown = samples.first(where: { $0.number == hover }) ?? samples.first(where: { $0.number == selection }) ?? samples.first {
                HistoryReadout(title: historyLabel("requests") + " " + F.count(shown.number), value: shown.rate.map { F.rate($0) },
                               note: HistoryTracks.readout(shown, rate: false))
            }
            HistoryTracks(rows: rows, start: start, end: end, color: color, lanes: lanes, samples: samples, agents: page.agents,
                          focus: page.focus, commands: commands, selection: selection, hover: $hover,
                          pick: { pick($0 - 1) }, focusAgent: { focus($0) })
            FlowRow(spacing: 12) {
                if lanes.contains(where: { $0.kind == .model && $0.firstOutput != nil }) {
                    HistoryLegendItem(color: color, title: historyLabel("waitLegend"))
                }
                if lanes.contains(where: { $0.kind == .backgroundWait }) {
                    HistoryLegendItem(color: .secondary, title: historyLabel("waitShort"), outline: HistoryTracks.waitStroke)
                }
                if rows.contains(.agents) { HistoryLegendItem(color: color.opacity(0.65), title: historyLabel("agentsLegend"), bar: true) }
                if rows.contains(.speed) { HistoryLegendItem(color: color, title: historyLabel("speedLegend"), bar: true) }
                HistoryTokenLegend(samples: samples, output: rows.contains(.output))
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(historyLabel("timeline"))
    }
}

/// The token colors a chart uses, for the kinds it holds.
struct HistoryTokenLegend: View {
    let samples: [HistoryTimelineSample]
    var output = false
    var body: some View {
        if samples.contains(where: { $0.read > 0 }) { HistoryLegendItem(color: HistoryPalette.read, title: historyLabel("read")) }
        if samples.contains(where: { $0.write > 0 }) { HistoryLegendItem(color: HistoryPalette.write, title: historyLabel("write")) }
        if samples.contains(where: { $0.input > 0 }) { HistoryLegendItem(color: HistoryPalette.input, title: historyLabel("input")) }
        if output { HistoryLegendItem(color: HistoryPalette.output, title: historyLabel("output")) }
    }
}
