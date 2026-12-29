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
        XCTAssertEqual(HistoryScale.decimals([0, 0.25, 0.5, 0.75, 1]), 2)
        XCTAssertEqual(HistoryScale.decimals([0, 0.025, 0.05, 0.075, 0.1]), 3, "Never two ticks that read as uneven steps")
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

    func testTaskWindowLabelShowsBothTimes() {
        let midnight = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 14))!.historyMS
        for start in [midnight - 3_600_000, midnight, midnight + 3_600_000] {
            let end = start + 5 * 3_600_000
            let label = HistoryScreen.label(.span(start, end))
            XCTAssertTrue(label.contains(HistoryFormat.time(start)))
            XCTAssertTrue(label.contains(HistoryFormat.time(end)))
        }
        XCTAssertFalse(HistoryScreen.label(.span(midnight, midnight + HistoryShard.span)).contains(":"))
    }

    func testOvernightTaskSubtitleIncludesBothDates() throws {
        let midnight = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 14))!.historyMS
        var task = HistorySegment(id: "t", session: "t", provider: .claude, start: midnight - 60_000, last: midnight + 60_000,
                                  partial: false, marks: [.init(at: midnight - 60_000, state: .running),
                                                          .init(at: midnight + 60_000, state: .completed)])
        // The two middle replies average exactly 46.5 t/s.
        for (i, output) in [10, 35, 244, 500].enumerated() {
            let start = midnight + (i - 2) * 10_000
            task.requests[String(i)] = .init(id: String(i), at: start + 3000, tokens: .init(output: output),
                                             start: start, end: start + 3000, timing: .reported)
        }
        var query = HistoryQuery(.day, anchor: task.start.historyDate)
        query.days = 2
        let data = try HistoryAnalytics(days: [.init(segments: [task.id: task])], query: query,
                                        now: (task.last + 1000).historyDate, pricing: .bundled())
        let row = try XCTUnwrap(data.taskPage(task.id)?.task)
        let subtitle = HistoryTaskView.subtitle(row)
        XCTAssertTrue(subtitle.contains(HistoryFormat.day(task.start) + " " + HistoryFormat.time(task.start)))
        XCTAssertTrue(subtitle.contains(HistoryFormat.day(task.last) + " " + HistoryFormat.time(task.last)))
        let rollups = try [task.start, task.last].map { at in
            try HistoryAnalytics(days: [.init(segments: [task.id: task])], query: .init(.day, anchor: at.historyDate),
                                 now: (task.last + 1000).historyDate, pricing: .bundled()).rollup()
        }
        let listed = try XCTUnwrap(HistoryTaskIndex.merged(rollups.flatMap(\.tasks), rollups: rollups).first)
        XCTAssertEqual(row.rate.median, 46.5)
        XCTAssertEqual(HistoryFormat.rate(listed.rate.median), HistoryFormat.rate(row.rate.median))
    }

    func testQuotaLegendKeepsUnsplittableRisesUnderTheServiceName() throws {
        let midnight = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 14))!.historyMS
        let now = (midnight + 3_600_000).historyDate
        var task = HistorySegment(id: "t", session: "t", provider: .claude, start: midnight, last: midnight + 3_000_000, partial: false)
        var readings: [HistoryQuota] = []
        for i in 0...10 {
            let at = midnight + i * 300_000
            readings.append(.init(provider: .claude, scope: "s", window: "w", minutes: 10080,
                                  reset: midnight + HistoryShard.span, at: at, used: Double(i), rollout: true))
            if i > 1 {
                task.requests[String(i)] = .init(id: String(i), at: at, model: i == 10 ? "unpriced" : "claude-opus-5-5",
                                                  tokens: .init(input: 250_000, read: 0, write: 0, output: 0), scope: "s")
            }
        }
        let data = try HistoryOverview.make(days: [.init(segments: ["t": task], quota: readings)],
                                            query: .init(.week, anchor: now), now: now, pricing: .bundled())
        let parts = HistoryStatsUsage(state: HistoryPageState(), overview: data, metric: .quota).groups
        let name = HistoryQuotaMeter.claude.name
        XCTAssertEqual(parts.map(\.name), [name + " · " + historyLabel("local"), name + " · " + historyLabel("other"), name])
        XCTAssertEqual(parts.map(\.total), [8, 1, 1])
        XCTAssertEqual(parts.compactMap { $0.values.last ?? nil }, [8, 1, 1])
        let known = try HistoryOverview.make(days: [.init(segments: ["t": task], quota: Array(readings.dropLast()))],
                                             query: .init(.week, anchor: now), now: now, pricing: .bundled())
        let divided = HistoryStatsUsage(state: HistoryPageState(), overview: known, metric: .quota).groups
        XCTAssertEqual(divided.map(\.total), [8, 1])
        let unknown = try HistoryOverview.make(days: [.init(quota: readings)], query: .init(.week, anchor: now),
                                               now: now, pricing: .bundled())
        let single = HistoryStatsUsage(state: HistoryPageState(), overview: unknown, metric: .quota).groups
        XCTAssertEqual(single.map(\.name), [name])
        XCTAssertEqual(single.map(\.total), [10])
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

    /// Every table of tasks has the same numbers in the same order. A narrow
    /// window leaves one out, but never the one the rows are sorted by.
    func testTaskTablesFitTheirWindow() {
        XCTAssertEqual(TaskColumn.running(695), [.turn, .tokens, .value, .quota, .speed])
        XCTAssertEqual(TaskColumn.endings(695), [.time, .tokens, .value, .quota, .ended])
        XCTAssertEqual(TaskColumn.all(695), [.time, .tokens, .value, .quota, .speed])
        XCTAssertEqual(TaskColumn.running(575), [.turn, .value, .quota, .speed])
        XCTAssertEqual(TaskColumn.endings(575), [.time, .value, .quota, .ended])
        for sort in HistoryTaskSort.allCases {
            for width in [575.0, 695] {
                let columns = TaskColumn.all(width, sorted: sort.column)
                XCTAssertEqual(columns.count, width == 575 ? 4 : 5)
                if let column = sort.column { XCTAssertTrue(columns.contains(column), sort.rawValue) }
            }
        }
    }

    /// A quota is a share of the week's; a paid service shows what it charged.
    func testTaskNumbersWithoutAReading() {
        var usage = HistoryUsage()
        XCTAssertEqual([TaskColumn.time, .value, .quota].map { $0.text(usage) }, ["—", "—", "—"])
        XCTAssertEqual([TaskColumn.time, .tokens, .value, .quota].map { $0.text(nil) }, ["", "", "", ""])
        usage.runningMS = 60_000; usage.share = .init(points: 0.4)
        XCTAssertEqual([TaskColumn.time, .quota].map { $0.text(usage) }, [HistoryFormat.duration(60_000), HistoryFormat.percentCell(0.4)])
        usage.cny = 3.2
        XCTAssertEqual(TaskColumn.quota.text(usage), HistoryFormat.money(3.2))
        usage.cny = nil
        usage.usd = 0.006
        XCTAssertEqual(TaskColumn.quota.text(usage), "$0.006")
        usage.usd = 0
        XCTAssertEqual(HistoryFormat.amount(usage), "$0.00")
        usage.usd = 0.00075
        XCTAssertEqual(HistoryFormat.amount(usage), "<$0.001")
        usage.usd = 8.4
        XCTAssertEqual(HistoryFormat.amount(usage), "$8.40")
    }

    func testCreditsFitTheTaskTableAtMinimumWidth() {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        var usage = HistoryUsage()
        usage.credits = 18.59
        let credits = TaskColumn.quota(for: [.workbuddy, .workbuddyAI])
        XCTAssertEqual(credits.name, historyLabel("credits"))
        XCTAssertEqual(credits.text(usage), HistoryFormat.number(18.59, 2))
        let mixed = TaskColumn.quota(for: [.workbuddy, .deepseek, .codex])
        XCTAssertEqual(TaskColumn.quota(for: [.deepseek, .codex]), .quota)
        XCTAssertEqual(TaskColumn.running(575, quota: mixed).dropFirst().dropLast(),
                       TaskColumn.endings(575, quota: mixed).dropFirst().dropLast())
        XCTAssertEqual(mixed.text(usage), HistoryFormat.amount(usage))
        for language in AppLanguage.allCases {
            let amount = "1,234.56 " + L10n.text("history.credits", language: language)
            XCTAssertLessThanOrEqual((amount as NSString).size(withAttributes: [.font: font]).width, mixed.width)
        }
        for sort in HistoryTaskSort.allCases {
            let columns = TaskColumn.all(575, sorted: sort.column, quota: mixed)
            XCTAssertTrue(columns.contains(mixed))
            let measures = columns.reduce(CGFloat.zero) { $0 + $1.width } + CGFloat(columns.count - 1) * 10
            let margins = TaskTable.inset * 2 + TaskTable.dot + TaskTable.dotGap + 14
            XCTAssertGreaterThan(575 - margins - measures, 160)
        }
    }

    func testProjectSharesOfThreeServicesStayInTheirColumn() {
        let share = (HistoryFormat.percent(88.8) as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)]).width
        for services in 1...3 {
            // A dot leads each share as soon as there are two, with a gap between them.
            let row = CGFloat(services) * (share + (services > 1 ? 8 : 0)) + CGFloat(services - 1) * 6
            XCTAssertLessThanOrEqual(row, HistoryProjectsCard.Column.quota.width(services: services), "\(services)")
        }
    }

    func testProjectNamesKeepRoomInTheNarrowestWindow() {
        // The page's width in the smallest window, without the row's margins.
        let row = 576 - 2 * TaskTable.inset
        for metric in HistoryMetric.allCases {
            let columns = HistoryProjectsCard.columns(metric, shares: 3, width: 576)
            let taken = columns.reduce(0) { $0 + $1.width(services: 3) + 10 }
            XCTAssertGreaterThanOrEqual(row - taken, 130, "\(metric)")
        }
        XCTAssertEqual(HistoryProjectsCard.columns(.hit, shares: 3, width: 576), [.tokens, .value, .quota, .hit])
        XCTAssertEqual(HistoryProjectsCard.columns(.hit, shares: 3, width: 696), [.tokens, .value, .quota, .time, .hit])
    }

    func testWeeklyQuotasFitAtMinimumWidth() throws {
        _ = NSApplication.shared
        let now = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 20)))
        var day = HistoryDay()
        for (provider, points) in [(AgentProvider.codex, 93.4), (.claude, 77.7)] {
            for (minutes, used) in [(120, 0.0), (60, points)] {
                day.quota.append(.init(provider: provider, scope: "demo", window: "w", minutes: 10080,
                                       reset: now.historyMS + 86400000, at: now.historyMS - minutes * 60000, used: used))
            }
        }
        let overview = try HistoryOverview.make(days: [day], query: .init(.month, anchor: now), now: now, pricing: .bundled())
        XCTAssertEqual(overview.quota.count, 2)
        let state = HistoryPageState()
        func usage(_ overview: HistoryOverview) -> some View {
            HistoryStatsUsage(state: state, overview: overview, metric: .quota).frame(width: 575).environment(\.accessibilityEnabled, true)
        }
        let host = NSHostingView(rootView: usage(overview))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func labels(_ node: AnyObject) -> [String] {
            if node.accessibilityRole?() == .button, let label = node.accessibilityLabel?() { return [label] }
            return (node.accessibilityChildren?() ?? []).flatMap { labels($0 as AnyObject) }
        }
        let buttons = labels(host)
        let tile = try XCTUnwrap(buttons.first { $0.contains(HistoryFormat.percent(93)) && $0.contains(HistoryFormat.percent(78)) },
                                 "\(buttons)")
        let shortTitle = historyLabel("oneWeek", historyLabel("quota"))
        XCTAssertTrue(tile.contains(shortTitle) || (L10n.language == .simplifiedChinese && tile.contains(historyLabel("quotaWeekly"))), tile)

        // Three no longer fit in one line, so the last moves to a second one.
        for (minutes, used) in [(120, 0.0), (60, 45.0)] {
            day.quota.append(.init(provider: .antigravity, scope: "demo", window: "g", minutes: 10080, reset: now.historyMS + 86400000,
                                   at: now.historyMS - minutes * 60000, used: used, group: "gemini"))
        }
        let three = try HistoryOverview.make(days: [day], query: .init(.month, anchor: now), now: now, pricing: .bundled())
        host.rootView = usage(three)
        host.layoutSubtreeIfNeeded()
        let last = HistoryFormat.percent(45)
        let wrapped = try XCTUnwrap(labels(host).first { $0.contains(HistoryFormat.percent(93)) && $0.contains(last) })
        XCTAssertFalse(wrapped.contains(HistoryFormat.percent(78) + "  "), wrapped)
    }

    func testSubagentsAtWorkComeFirstThenTheCostliest() {
        func conversation(_ id: String, main: Bool = false, _ result: HistoryResult = .completed, dollars: Double? = nil) -> HistoryAgent {
            HistoryAgent(id: id, main: main, model: nil, speedMode: .standard, start: 0, last: 1, spans: [], runningMS: 1, requests: 1, tools: 0, tokens: 1,
                         rate: nil, result: result, usage: dollars.map { var usage = HistoryUsage(); usage.api.output = $0; return usage })
        }
        let agents = [conversation("cheap", dollars: 1), conversation("new", .running), conversation("unknown"),
                      conversation("main", main: true, dollars: 2), conversation("costly", dollars: 9), conversation("newer", .running, dollars: 5)]
        XCTAssertEqual(HistoryAgentsCard.order(agents).map(\.id), ["main", "new", "newer", "costly", "cheap", "unknown"])
    }

    /// New records fill twelve weeks; a longer history grows to a year.
    func testActivityStartsWithTheRecords() {
        func weeks(_ first: Int?) -> Int {
            var days = [Int?](repeating: 0, count: 53 * 7)
            if let first { days[first * 7 + 3] = 60_000 }
            return HistoryActivityCard.weeks(.init(start: 0, days: days, activeDays: 1, highlight: nil))
        }
        XCTAssertEqual([52, 41, 40, 10, 0].map(weeks), [12, 12, 13, 43, 53])
        XCTAssertEqual(weeks(nil), 53)
    }

    func testLiveChartWindowHoldsTheTurn() {
        let minute = 60_000
        func window(_ minutes: Double) -> Int { HistoryLiveChart.window(turn: 0, now: Int(minutes * Double(minute))) / minute }
        XCTAssertEqual([0.2, 3, 3.1, 5, 9, 12, 90].map(window), [3, 3, 5, 5, 10, 15, 15])
    }

    private func lane(_ kind: HistoryLane.Kind) -> HistoryLane { .init(kind: kind, id: kind.rawValue, start: 0, end: 10) }
    private func agent(_ id: String, _ start: Int, _ last: Int, main: Bool = false) -> HistoryAgent {
        .init(id: id, main: main, model: nil, speedMode: .standard, start: start, last: last, spans: [], runningMS: last - start,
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

    /// Antigravity and WorkBuddy offer several vendors' models, which are no
    /// versions of one another.
    func testModelsOfSeveralVendorsGetHuesOfTheirOwn() throws {
        let saved = PacerAccent.current
        defer { PacerAccent.current = saved }
        func inks(_ colors: [Color], _ name: NSAppearance.Name) -> [NSColor] {
            colors.compactMap { color in
                var shown: NSColor?
                NSAppearance(named: name)?.performAsCurrentDrawingAppearance { shown = NSColor(color).usingColorSpace(.sRGB) }
                return shown
            }
        }
        func far(_ a: NSColor, _ b: NSColor) -> Bool {
            abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent)
                + abs(a.alphaComponent - b.alphaComponent) > 0.1
        }
        let models = ["gemini-4-neon", "claude-opus-5-5", "gemini-4-carbon", "gemini-4-hydrogen", "gemini-3.8-flash"]
        for accent in [PacerAccent.multicolor, .blue] {
            PacerAccent.current = accent
            for provider in [AgentProvider.antigravity, .workbuddy] {
                let count = accent == .multicolor ? 5 : 4
                let order = models.prefix(count).map { HistoryModelChoice(provider: provider, model: $0) }, colors = HistoryModelColors(order)
                for appearance in [NSAppearance.Name.darkAqua, .aqua] {
                    let shown = inks(order.map { colors.color(provider, $0.model) }, appearance)
                    XCTAssertEqual(shown.count, count)
                    for i in shown.indices { for j in shown.indices.dropFirst(i + 1) { XCTAssertTrue(far(shown[i], shown[j]), "\(accent) \(provider) \(i) \(j)") } }
                }
                // A model used later leaves the earlier ones as they are.
                let more = HistoryModelColors(order + [.init(provider: provider, model: "new")])
                XCTAssertEqual(inks([more.color(provider, models[0])], .aqua), inks([colors.color(provider, models[0])], .aqua))
            }
            let quotas = ["gemini", "3p"].map { HistoryPalette.quota(.init(.antigravity, group: $0)) }
            for appearance in [NSAppearance.Name.darkAqua, .aqua] {
                let shown = inks(quotas, appearance)
                XCTAssertTrue(far(shown[0], shown[1]))
            }
        }
    }
}
