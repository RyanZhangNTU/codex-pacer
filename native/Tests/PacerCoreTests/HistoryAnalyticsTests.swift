import XCTest
@testable import PacerCore

final class HistoryAnalyticsTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Singapore")!
        return value
    }
    private var monday: Int {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 14))!.historyMS
    }
    private let hour = 3600000
    private var now: Date { (monday + 72 * hour).historyDate }
    private func segment(_ id: String, _ offset: Int, _ minutes: Int, project: String = "demo",
                         provider: AgentProvider = .claude) -> HistorySegment {
        let start = monday + offset * 60000, end = start + minutes * 60000
        return .init(id: id, session: id, provider: provider, project: project, start: start, last: end,
                     partial: false, marks: [.init(at: start, state: .running), .init(at: end, state: .completed)])
    }
    private func request(_ id: String, _ start: Int, read: Int = 9000, write: Int = 1000,
                         output: Int = 100, ttft: Int? = 1000) -> HistoryRequest {
        .init(id: id, at: start + 3000, model: "claude-opus-5-5",
              tokens: .init(input: 0, read: read, write: write, write5m: 0, write1h: write, output: output),
              start: start, end: start + 3000, ttft: ttft, timing: .reported,
              firstOutput: ttft == nil ? .unavailable : .reported, context: read + write + output, capacity: 200000)
    }
    private func source(_ segments: [HistorySegment], _ query: HistoryQuery) throws -> HistoryAnalytics {
        let day = HistoryDay(segments: Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) }))
        return try .init(days: [day], query: query, now: now, calendar: calendar, pricing: .bundled())
    }

    func testWeekDayTaskProjectionsAndExclusiveIntervals() throws {
        var a = segment("a", 9 * 60, 60), b = segment("b", 9 * 60, 60, project: "second")
        let start = a.start
        a.marks.insert(contentsOf: [.init(at: start + 600_000, state: .waitingForUser),
                                    .init(at: start + 1200_000, state: .running),
                                    .init(at: start + 1800_000, state: .waitingForBackground),
                                    .init(at: start + 1920_000, state: .running)], at: 1)
        a.requests["1"] = request("1", start)
        a.requests["2"] = request("2", start + 1250_000, output: 200)
        a.compactions = [.init(at: start + 4000, trigger: .automatic, before: 190000, after: 21000)]
        a.tools["read"] = .init(id: "read", name: "Read", start: start + 3000, end: start + 11000, mode: .foreground)
        a.tools["edit"] = .init(id: "edit", name: "Edit", start: start + 6000, end: start + 12000, mode: .foreground)
        a.tools["bg"] = .init(id: "bg", name: "Bash", start: start + 6000, end: start + 1920000, mode: .background)
        var resume = segment("resume", 10 * 60 + 15, 5)
        resume.session = a.session; resume.requests["3"] = request("3", resume.start, output: 300)
        b.requests["4"] = request("4", start, read: 2000, write: 3000, ttft: nil)
        var child = segment("child", 9 * 60, 2)
        child.parent = "a"
        var q = HistoryQuery(.week, anchor: monday.historyDate)
        let segments = [a,b,child,resume]
        let period = try source(segments, q).periodPage()
        let summary = try XCTUnwrap(period.summary.usage)
        XCTAssertEqual(period.summary.buckets.count, 7)
        XCTAssertEqual(period.summary.start, monday)
        XCTAssertEqual(period.summary.through, now.historyMS)
        XCTAssertEqual(summary.peak, 2); XCTAssertEqual(summary.tasks, 2)
        XCTAssertEqual(summary.runningMS, 115 * 60000)
        XCTAssertEqual(summary.requests, 4); XCTAssertEqual(summary.tokens.total, 35700)
        XCTAssertEqual(summary.tokens.newInput, 6000)
        XCTAssertEqual(try XCTUnwrap(summary.tokens.hitPercent), 100 * 29 / 35.0, accuracy: 1e-7)
        XCTAssertEqual(period.projects.map(\.project), ["second","demo"])
        XCTAssertEqual(period.speed.first?.overall.samples, 3)
        XCTAssertEqual(period.speed.first?.overall.median, 100)
        XCTAssertEqual(period.speed.first?.byDate[0]?.ttftMS, 1000)
        XCTAssertEqual(period.speed.first?.byHour[9]?.median, 75)
        XCTAssertNil(period.speed.first?.byHour[11]); XCTAssertEqual(period.speed.last?.overall.samples, 4)
        XCTAssertEqual(period.cache?.topProject, "demo")
        q.metric = .tokens
        XCTAssertEqual(try source(segments, q).periodPage().projects.first?.project, "demo")
        q.metric = .hit
        XCTAssertEqual(try source(segments, q).periodPage().projects.first?.project, "second")
        let daySource = try source(segments, .init(.day, anchor: monday.historyDate))
        let day = daySource.dayPage()
        XCTAssertEqual(day.tasks.count, 2)
        XCTAssertEqual(day.summary.buckets[9].usage?.runningMS, 110 * 60000)
        let task = try XCTUnwrap(daySource.taskPage("a"))
        XCTAssertEqual(task.messages.count, 2)
        XCTAssertEqual(task.split.total, task.task.usage.runningMS)
        XCTAssertEqual(task.split.generation, 6000)
        XCTAssertEqual(task.split.firstOutput, 3000)
        XCTAssertEqual(task.split.backgroundWait, 120000)
        XCTAssertEqual(task.split.tools, 9000)
        XCTAssertEqual(task.tools.first?.name, "Bash")
        XCTAssertEqual(task.requests[0].nextTool, "read")
        XCTAssertTrue(task.requests[0].compaction && task.requests[1].afterCompaction)
        XCTAssertEqual(task.requests[2].generationRate, 150)
        XCTAssertEqual(task.requests[2].throughput, 100)
        XCTAssertEqual(task.lanes.filter { $0.kind == .model }.count, 3)
        XCTAssertEqual(task.commandCount, 1)
        let encoded = try JSONEncoder().encode(task)
        XCTAssertEqual(try JSONDecoder().decode(HistoryTaskPage.self, from: encoded).count, 3)
        print("projection sample week ms=\(summary.runningMS) tasks=\(summary.tasks) tokens=\(summary.tokens.total) peak=\(summary.peak) day9ms=\(day.summary.buckets[9].usage!.runningMS) taskMs=\(task.split.total) requests=\(task.requests.count) tools=\(task.toolCount)")
    }

    func testImportedThroughputChangesCurveOnlyAndLiveReportWithoutTTFTStaysLive() throws {
        var s = segment("mixed", 120, 20)
        s.requests["a"] = request("a", s.start)
        s.requests["b"] = request("b", s.start + 8000, ttft: nil)
        var imported = request("c", s.start + 16000, output: 600, ttft: nil)
        imported.imported = true
        s.requests["c"] = imported
        let data = try source([s], .init(.week, anchor: now))
        let rows = data.periodPage().speed
        let throughput = try XCTUnwrap(rows.first { $0.basis == .throughput })
        XCTAssertEqual(throughput.overall.samples, 2)
        XCTAssertEqual(throughput.overall.median, 100.0 / 3)
        XCTAssertEqual(throughput.overall.ttftSamples, 1)
        XCTAssertEqual(throughput.byDate[0]?.samples, 3)
        XCTAssertEqual(throughput.byHour[2]?.samples, 3)
        let generation = try XCTUnwrap(rows.first { $0.basis == .generation })
        XCTAssertEqual(generation.byDate[0]?.samples, 1)
        let task = try XCTUnwrap(data.taskPage(s.session))
        XCTAssertEqual(task.split.model, 3000)
        XCTAssertEqual(task.split.firstOutput, 1000)
        XCTAssertEqual(task.split.generation, 2000)
        XCTAssertEqual(task.split.total, task.task.usage.runningMS)
    }

    func testLegacyImportReconstructsOnlyClaudeWindowsFromRetainedEvidence() throws {
        var s = segment("legacy", 120, 20)
        for (index, id) in ["a", "b", "c"].enumerated() {
            var r = request(id, s.start + index * 10000, ttft: nil)
            r.start = nil; r.end = nil; r.timing = .unavailable
            s.requests[id] = r
        }
        s.tools["tool"] = .init(id: "tool", start: s.start + 3000, end: s.start + 9000)
        s.compactions = [.init(at: s.start + 18000, trigger: .automatic)]
        let original = HistoryDay(segments: [s.id: s])
        let restored = HistoryDay.importedDay([original])
        let requests = try XCTUnwrap(restored.segments[s.id]?.requests)
        XCTAssertEqual(requests["a"]?.duration, 3000)
        XCTAssertEqual(requests["b"]?.duration, 4000)
        XCTAssertEqual(requests["c"]?.duration, 5000)
        XCTAssertEqual(HistoryDay.importedDay([restored]), restored)
        XCTAssertTrue(try source([s], .init(.week, anchor: now)).periodPage().speed.isEmpty)
        s.provider = .codex
        let codex = HistoryDay.importedDay([.init(segments: [s.id: s])])
        XCTAssertNil(codex.segments[s.id]?.requests["a"]?.duration)
    }

    func testCalendarEdgesAndInProgressComparison() throws {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        for (month, day, count) in [(3,8,23),(11,1,25)] {
            let anchor = try XCTUnwrap(cal.date(from: .init(year: 2026, month: month, day: day, hour: 12)))
            let bounds = HistoryBounds(.init(.day, anchor: anchor), calendar: cal, now: anchor)
            XCTAssertEqual(bounds.bins.count, count); XCTAssertEqual(bounds.quarters.count, count * 4)
            XCTAssertEqual(cal.component(.hour, from: bounds.previous.upperBound.historyDate), 12)
        }
        let leap = try XCTUnwrap(cal.date(from: .init(year: 2024, month: 2, day: 15, hour: 15)))
        let month = HistoryBounds(.init(.month, anchor: leap), calendar: cal, now: leap)
        XCTAssertEqual(month.bins.count, 29); XCTAssertEqual(month.previous.count, month.current.count)
        let span = segment("across", -10, 20)
        let page = try source([span], .init(.week, anchor: monday.historyDate)).periodPage()
        XCTAssertEqual(page.summary.usage?.runningMS, 600000)
        XCTAssertNil(page.summary.next)
        XCTAssertNotNil(try source([span], .init(.day, anchor: monday.historyDate)).dayPage().summary.next)
    }

    func testCacheRewriteRequiresStrictClaudeHourAndPriorCache() throws {
        var a = segment("a", 0, 300)
        a.requests["r"] = request("r", monday, read: 20000)
        a.requests["w"] = request("w", monday + hour + 3000, read: 1000, write: 16000)
        a.requests["later"] = request("later", monday + 2 * hour + 6001, read: 1000, write: 16500)
        let q = HistoryQuery(.week, anchor: monday.historyDate)
        let page = try source([a], q).periodPage()
        XCTAssertEqual(page.cache?.rewrites, 1); XCTAssertTrue(page.cache!.extra.isEmpty)
        a.compactions = [.init(at: monday + 2 * hour, trigger: .manual)]
        XCTAssertEqual(try source([a], q).periodPage().cache?.rewrites, 0)
        a.compactions = []
        a.requests["later"]?.tokens.write = 5000
        a.requests["later"]?.tokens.write1h = 5000
        XCTAssertEqual(try source([a], q).periodPage().cache?.rewrites, 0)
    }

    func testSeparateCNYCreditsServiceRulesAndPrivacy() throws {
        var d = segment("d", 30, 20, provider: .deepseek)
        d.requests["x"] = request("x", d.start)
        d.requests["x"]?.costNanoCNY = 120000000
        d.tools["t"] = .init(id: "t", name: "search", start: d.start + 5000, costNanoCNY: 5000000)
        var c = segment("c", 30, 20, provider: .workbuddy)
        c.creditMicros = 2500000
        var q = HistoryQuery(.week, anchor: monday.historyDate)
        let page = try source([c,d], q).periodPage()
        XCTAssertEqual(page.summary.spending.first { $0.unit == .credits }?.total, 2.5)
        XCTAssertEqual(page.summary.spending.first { $0.unit == .cny }?.total, 0.125)
        q.provider = .deepseek; q.metric = .quota; q.hideProjectNames = true
        let filtered = try source([c,d], q).periodPage()
        XCTAssertFalse(filtered.summary.quotaEnabled); XCTAssertEqual(filtered.summary.metric, .time)
        XCTAssertTrue(filtered.projects.isEmpty); XCTAssertEqual(filtered.summary.spending.count, 1)
        q.provider = .claude
        let empty = try source([c,d], q).periodPage()
        XCTAssertNil(empty.summary.usage); XCTAssertTrue(empty.insights.isEmpty)
        XCTAssertTrue(empty.summary.spending.isEmpty); XCTAssertNil(empty.cache)
    }

    func testBoundedPagesAndUnknownSpansHaveNoFabricatedDurations() throws {
        var entries = (0..<70).map { segment("s\($0)", $0, 30) }
        for i in 0..<300 {
            var r = request("r\(i)", monday + i * 4000)
            if i == 299 { r.start = nil; r.timing = .unavailable; r.ttft = nil }
            entries[0].requests[r.id] = r
        }
        let reader = try source(entries, .init(.day, anchor: monday.historyDate))
        XCTAssertEqual(reader.dayPage().tasks.count, 60)
        XCTAssertEqual(reader.dayPage(offset: 60).tasks.count, 10)
        let task = try XCTUnwrap(reader.taskPage("s0", requestOffset: 256))
        XCTAssertEqual(task.count, 300); XCTAssertEqual(task.requests.count, 44)
        XCTAssertEqual(task.requests.last?.number, 300)
        XCTAssertEqual(task.lanes.filter { $0.kind == .model }.count, 299)
        XCTAssertEqual(task.lanes.last(where: { $0.kind == .model })?.requestNumber, 299)
        XCTAssertNil(task.requests.last?.throughput)
        XCTAssertEqual(task.split.total, 1800000)
        XCTAssertNil(reader.taskPage("missing"))
    }

    func testCacheCostAndInsightPriority() throws {
        var current = segment("live", 0, 12 * 60), prior = segment("prior", -7 * 1440, 7 * 60)
        for i in 0..<12 {
            let id = "r\(i)"
            current.requests[id] = request(id, current.start + i * 3700000, read: 500, write: 15000, output: 60)
            prior.requests[id] = request(id, prior.start + i * 1800000, read: 9500, write: 500)
        }
        var samples: [HistoryQuota] = []
        for i in 0...2 {
            samples.append(.init(provider: .claude, scope: "a", window: "weekly", minutes: 10080,
                reset: monday + 7 * 24 * hour, at: monday + i * 60000, used: i == 0 ? 99 : 100))
        }
        let data = HistoryDay(segments: ["live": current, "prior": prior], quota: samples)
        let q = HistoryQuery(.week, anchor: monday.historyDate)
        let report = try HistoryAnalytics(days: [data], query: q, now: now, calendar: calendar, pricing: .bundled()).periodPage()
        XCTAssertEqual(report.cache?.rewrites, 11)
        XCTAssertEqual(report.insights.count, 3)
        XCTAssertEqual(report.insights.map(\.kind), [.exhausted, .slower, .rewrites])
        XCTAssertEqual(report.summary.quota.first?.exhaustedCount, 1)
        XCTAssertEqual(report.insights.first?.severity, .attention)
        XCTAssertEqual(report.insights.first?.windowMinutes, 10080)
        XCTAssertEqual(report.insights[1].model, "claude-opus-5-5")
        XCTAssertEqual(try XCTUnwrap(report.insights[1].changePercent), -40, accuracy: 0.01)
        XCTAssertEqual(report.insights.last?.count, 11)
        var ds = segment("d", 0, 100, provider: .deepseek)
        for i in 0...1 {
            var r = request(String(i), monday + i * 3700000, read: 500, write: 15000)
            r.costNanoCNY = 20000000; r.model = "deepseek-flash"
            ds.requests[r.id] = r
        }
        let cache = try source([ds], q).periodPage().cache
        let multiplier = DeepSeekPricing.isPeak(at: (monday + 3703000).historyDate) ? 2.0 : 1.0
        XCTAssertEqual(try XCTUnwrap(cache?.extra.first?.cny), multiplier * 0.0147, accuracy: 1e-9)
    }

    func testInsightsUseComparableMeasurementsThresholdsAndThreeLineLimit() throws {
        var a = segment("current", 0, 115), b = segment("previous", -7*1440, 100)
        for i in 0..<10 {
            let id = String(i)
            a.requests[id] = request(id, a.start + i * 5000, read: 13000, output: 85)
            b.requests[id] = request(id, b.start + i * 5000, output: 100)
        }
        let q = HistoryQuery(.week, anchor: monday.historyDate)
        let page = try source([a,b], q).periodPage()
        XCTAssertEqual(page.insights.map(\.kind), [.slower,.tokens,.time])
        XCTAssertTrue(page.insights.allSatisfy { !$0.text.contains("history.") })
        a.requests["9"] = nil
        XCTAssertFalse(try source([a,b], q).periodPage().insights.contains { $0.kind == .slower })
        a.partial = true
        XCTAssertTrue(try source([a,b], q).periodPage().insights.isEmpty)
        XCTAssertEqual(L10n.text("history.estimator.note", language: .simplifiedChinese), "额度每涨 1% 比一次")
        XCTAssertEqual(L10n.text("history.estimator.note", language: .english), "Compared each time quota rises 1%")
        XCTAssertTrue(L10n.text("history.insight.slower", "Opus", "15", "上周同期", language: .simplifiedChinese).contains("15%"))
    }
}
