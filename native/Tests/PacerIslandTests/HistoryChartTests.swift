import AppKit
import SwiftUI
import XCTest
@testable import PacerCore
@testable import PacerIsland

/// The rules behind the History charts: axes, rows and colors.
@MainActor
final class HistoryChartTests: XCTestCase {
    func testAxesUseRoundStepsAndStartAboveZeroOnlyForSteadyReadings() {
        XCTAssertEqual(HistoryScale.ticks(to: 87), [0, 25, 50, 75, 100])
        XCTAssertEqual(HistoryScale.ticks(to: 100), [0, 25, 50, 75, 100])
        XCTAssertEqual(HistoryScale.ticks(to: 1), [0, 0.25, 0.5, 0.75, 1])
        XCTAssertEqual(HistoryScale.ticks(to: 3, hours: true), [0, 1, 2, 3])
        XCTAssertEqual(HistoryScale.ticks(to: 20, hours: true), [0, 6, 12, 18, 24])
        XCTAssertEqual(HistoryScale.ticks(to: 0), [0, 1])
        XCTAssertEqual(HistoryScale.ticks(from: 20, to: 100).first, 0)
        let steady = HistoryScale.ticks(from: 98, to: 131)
        XCTAssertGreaterThan(steady[0], 0)
        XCTAssertLessThanOrEqual(steady[0], 98)
        XCTAssertGreaterThanOrEqual(steady.last ?? 0, 131)
        for high in stride(from: 0.7, through: 9000, by: 37.3) {
            let ticks = HistoryScale.ticks(to: high)
            XCTAssertTrue((3...5).contains(ticks.count), "\(high)")
            XCTAssertGreaterThanOrEqual((ticks.last ?? 0) * (1 + 1e-9), high)
        }
    }

    func testTimeMarksAreRoundAndShowSecondsOnlyWhenClose() {
        let nine = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 9))!.historyMS
        let long = HistoryScale.times(from: nine + 7 * 60_000, to: nine + 97 * 60_000, limit: 8)
        XCTAssertEqual(long.marks.map { ($0 - nine) / 60_000 }, [15, 30, 45, 60, 75, 90])
        XCTAssertEqual(long.label(nine), HistoryFormat.time(nine))
        // A two-minute request timeline would repeat 09:00 without seconds.
        let short = HistoryScale.times(from: nine + 4_000, to: nine + 124_000, limit: 8)
        XCTAssertEqual(short.marks.map { ($0 - nine) / 1000 }, [30, 60, 90, 120])
        XCTAssertEqual(Set(short.marks.map(short.label)).count, 4)
        // Over several days a mark at midnight names its day.
        let days = HistoryScale.times(from: nine, to: nine + 3 * HistoryShard.span, limit: 5)
        XCTAssertEqual(days.label(days.marks[0]), HistoryFormat.day(days.marks[0]))
        XCTAssertTrue(HistoryScale.times(from: nine, to: nine, limit: 5).marks.isEmpty)
    }

    /// A part too thin to see on top of a column would leave it a square end.
    func testAColumnIsRoundedAtTheLastPartOneSees() {
        func tops(_ values: [Double]) -> [Bool] {
            let bars = values.enumerated().map { HistoryBar(index: 0, key: String($0.offset), color: .red, value: $0.element) }
            return HistoryColumns(labels: ["1"], bars: bars, ticks: [0, 50, 100], axis: { String($0) }, focus: .constant(nil),
                                  height: 100).segments.map(\.isTop)
        }
        XCTAssertEqual(tops([40, 30]), [false, true])
        XCTAssertEqual(tops([40, 30, 0.2, 0.1]), [false, true, false, false])
        XCTAssertEqual(tops([0.2, 40]), [false, true])
        XCTAssertEqual(tops([0.2, 0.1]), [true, false])
    }

    /// Titles come first: a column without values is left out, and the model's
    /// goes when the window is narrow.
    func testTheTaskTableFitsItsWindow() {
        func row(_ id: String, cny: Double? = nil) -> HistoryTaskRow {
            var usage = HistoryUsage()
            usage.tokens.output = 4_800_000; usage.runningMS = 45_540_000; usage.cny = cny
            return .init(day: 0, id: id, provider: .claude, project: "sample-app", host: nil, model: "claude-opus-5-6", origin: .direct,
                         transport: .local, start: 0, last: 1, result: .completed, usage: usage,
                         rate: .init(median: 93, samples: 9, ttftMS: nil, ttftSamples: 0))
        }
        let free = HistoryTasks.widths(for: [row("a"), row("b")]), paid = HistoryTasks.widths(for: [row("a"), row("b", cny: 3.2)])
        XCTAssertEqual(free.count, 7)
        XCTAssertEqual(free[6], 0, "No task has an amount")
        XCTAssertGreaterThan(paid[6], 0)
        XCTAssertEqual(Array(free.prefix(5)), Array(paid.prefix(5)))
        XCTAssertEqual(HistoryTasks.widths(for: []).max(), 0, "An empty card brings no column back")
        // The page's narrowest and usual widths, without the card's margins.
        XCTAssertTrue(HistoryTasks.fitsModel(free, in: 659))
        XCTAssertFalse(HistoryTasks.fitsModel(free, in: 420))
    }

    func testLiveChartWindowHoldsTheTurn() {
        let minute = 60_000
        func window(_ minutes: Double) -> Int { HistoryLiveChart.window(turn: 0, now: Int(minutes * Double(minute))) / minute }
        XCTAssertEqual([0.2, 3, 3.1, 5, 9, 12, 90].map(window), [3, 3, 5, 5, 10, 15, 15])
    }

    private func lane(_ kind: HistoryLane.Kind) -> HistoryLane { .init(kind: kind, id: kind.rawValue, start: 0, end: 10) }
    private func agent(_ id: String, _ start: Int, _ last: Int, main: Bool = false) -> HistoryAgent {
        .init(id: id, main: main, model: nil, start: start, last: last, spans: [], runningMS: last - start,
              requests: 1, tools: 0, tokens: 1, rate: nil, result: .completed)
    }

    func testTimelineShowsOnlyRowsThatHoldSomething() {
        XCTAssertEqual(HistoryTimeline.rows(lanes: [lane(.user), lane(.model)], samples: [], agents: false, focused: false), [.user, .model])
        XCTAssertEqual(HistoryTimeline.rows(lanes: [lane(.model), lane(.tool), lane(.background)], samples: [], agents: true, focused: true),
                       [.user, .model, .tools, .background, .agents])
        let bands = HistoryTracks.bands([.model, .tools, .speed, .context], agents: 0, heights: (64, 72, 38))
        XCTAssertEqual(bands.map(\.height), [22, 22, 64, 72])
        XCTAssertEqual(zip(bands, bands.dropFirst()).map { $1.top - $0.bottom }, [5, 16, 16])
    }

    func testFewSubagentsGetThickBarsAndEachBarCanBeClicked() {
        let one = HistoryTracks.AgentStack([agent("m", 0, 100, main: true), agent("a", 0, 50)])
        XCTAssertEqual(one.rows, 1); XCTAssertEqual(one.bar, 6); XCTAssertEqual(one.height, 16)
        XCTAssertEqual(one.y(0), 5)
        let many = HistoryTracks.AgentStack((0..<12).map { agent("a\($0)", 0, 50) })
        XCTAssertEqual(many.rows, HistoryTracks.agentRows)
        XCTAssertEqual(many.bar, 2)
        for stack in [one, many, HistoryTracks.AgentStack((0..<3).map { agent("a\($0)", 0, 50) })] {
            XCTAssertLessThanOrEqual(stack.y(stack.rows - 1) + stack.bar, stack.height)
            for slot in 0..<stack.rows { XCTAssertEqual(stack.slot(at: stack.y(slot) + stack.bar / 2), slot) }
        }
    }

    func testModelsKeepTheirFamilysHueAndOlderVersionsGoDeeper() throws {
        let saved = PacerAccent.current
        defer { PacerAccent.current = saved }
        PacerAccent.current = .multicolor
        let order = ["claude-opus-5-5", "claude-sonnet-5-5", "claude-opus-5-6"].map { HistoryModelChoice(provider: .claude, model: $0) }
        let colors = HistoryModelColors(order)
        func ink(_ model: String, _ provider: AgentProvider = .claude) throws -> NSColor {
            var shown: NSColor?
            NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
                shown = NSColor(colors.color(provider, model)).usingColorSpace(.sRGB)
            }
            return try XCTUnwrap(shown)
        }
        let newest = try ink("claude-opus-5-6"), older = try ink("claude-opus-5-5"), sonnet = try ink("claude-sonnet-5-5")
        XCTAssertEqual(newest.hueComponent, older.hueComponent, accuracy: 0.02)
        XCTAssertLessThan(older.brightnessComponent, newest.brightnessComponent - 0.1)
        XCTAssertGreaterThan(abs(sonnet.hueComponent - newest.hueComponent), 0.1)
        XCTAssertEqual(older.alphaComponent, 1, "Solid, so grid lines never show through")
    }
}
