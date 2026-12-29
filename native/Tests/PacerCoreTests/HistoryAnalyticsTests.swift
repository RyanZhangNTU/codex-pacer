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
    /// The seven days that end here start on Monday.
    private var sunday: Date { (monday + 156 * hour).historyDate }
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
    private func source(_ segments: [HistorySegment], _ query: HistoryQuery, now clock: Date? = nil,
                        lost: [AgentProvider: [Range<Int>]] = [:]) throws -> HistoryAnalytics {
        let day = HistoryDay(segments: Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) }))
        return try .init(days: [day], query: query, now: clock ?? now, calendar: calendar, pricing: .bundled(), lost: lost)
    }

    func testWholeTimelineIsIndependentOfRequestPagesAndBreaksTrendAcrossGaps() throws {
        var s = segment("long", 0, 100)
        for i in 0..<898 {
            let id = "r\(i)"
            let at = s.start + i * 4000 + (i >= 600 ? 120_000 : 0)
            let tokens = i >= 600 ? 80 : i.isMultiple(of: 2) ? 300 : 6
            var r = request(id, at, output: tokens)
            // Too short to measure, so it has no speed and no trend point.
            if i == 510 { r.end = at + 200 }
            s.requests[id] = r
        }
        s.compactions = [.init(at: s.start + 300 * 4000 + 3500, trigger: .automatic)]
        let data = try source([s], .init(.day, anchor: monday.historyDate))
        let page = try XCTUnwrap(data.taskPage(s.session))
        XCTAssertEqual(page.requests.count, 256)
        XCTAssertEqual(page.timeline.count, 898)
        XCTAssertEqual(page.timeline[300].compactionAt, s.compactions.first?.at)
        XCTAssertEqual(page.timeline[255].rate, 2)
        XCTAssertEqual(page.timeline[256].rate, 100)
        XCTAssertEqual(page.timeline[255].trend, 51)
        XCTAssertEqual(page.timeline[256].trend, 51)
        XCTAssertNil(page.timeline[510].trend)
        XCTAssertFalse(page.timeline[600].follows(page.timeline[599]))
        XCTAssertEqual(try XCTUnwrap(page.timeline[600].trend), 80.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(page.timeline.last?.read, 9000)
        XCTAssertEqual(page.timeline.last?.output, 80)
        for offset in [256, 512, 768] {
            let other = try XCTUnwrap(data.taskPage(s.session, requestOffset: offset))
            XCTAssertEqual(other.timeline, page.timeline)
            XCTAssertEqual(other.requests.first?.number, page.timeline[offset].number)
            XCTAssertEqual(other.requests.first?.sent, page.timeline[offset].start)
        }
    }

    func testCacheHitUsesOnlyCompleteSplitsAndKeepsIncompleteUsage() throws {
        var s = segment("mixed", 0, 2)
        s.requests["a"] = request("a", s.start, read: 80, write: 20)
        s.requests["b"] = request("b", s.start + 5000, read: 20, write: 80)
        var missing = request("missing", s.start + 10000, read: 300, write: 20)
        missing.tokens.input = nil
        s.requests[missing.id] = missing
        let data = try source([s], .init(.week, anchor: now))
        let page = data.periodPage()
        let usage = try XCTUnwrap(page.summary.usage)
        XCTAssertTrue(usage.partial && usage.tokens.incomplete)
        XCTAssertEqual(usage.tokens.read, 400)
        XCTAssertEqual(usage.tokens.write, 120)
        XCTAssertEqual(usage.tokens.hitPercent, 50)
        XCTAssertEqual(page.projects.first?.usage.tokens.hitPercent, 50)
        XCTAssertEqual(data.taskPage(s.session)?.task.usage.tokens.hitPercent, 50)
        XCTAssertNil(data.taskPage(s.session)?.requests.last?.tokens.hitPercent)
        XCTAssertEqual(data.pricing.weight(missing, provider: .claude).incomplete, 1)
        var empty = HistoryTokenBreakdown()
        empty.add(missing.tokens)
        XCTAssertNil(empty.hitPercent)
        empty.add(.init(input: 0, read: 0, write: 0, output: 10))
        XCTAssertEqual(empty.hitPercent, 0)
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
        var q = HistoryQuery(.week, anchor: now)
        let segments = [a,b,child,resume]
        let period = try source(segments, q).periodPage()
        let summary = try XCTUnwrap(period.summary.usage)
        XCTAssertEqual(period.summary.buckets.count, 7)
        XCTAssertEqual(period.summary.start, monday - 72 * hour)
        XCTAssertEqual(period.summary.through, now.historyMS)
        XCTAssertEqual(summary.peak, 2); XCTAssertEqual(summary.tasks, 2)
        XCTAssertEqual(summary.runningMS, 115 * 60000)
        XCTAssertEqual(summary.requests, 4); XCTAssertEqual(summary.tokens.total, 35700)
        XCTAssertEqual(summary.tokens.newInput, 6000)
        XCTAssertEqual(try XCTUnwrap(summary.tokens.hitPercent), 100 * 29 / 35.0, accuracy: 1e-7)
        XCTAssertEqual(period.projects.map(\.project), ["second","demo"])
        // One speed per model: requests with and without a first-token time.
        XCTAssertEqual(period.speed.count, 1)
        XCTAssertEqual(period.speed.first?.overall.samples, 4)
        XCTAssertEqual(try XCTUnwrap(period.speed.first?.overall.median), 50, accuracy: 1e-9)
        XCTAssertEqual(period.speed.first?.overall.ttftSamples, 3)
        XCTAssertEqual(period.speed.first?.byDate[3]?.ttftMS, 1000)
        XCTAssertEqual(try XCTUnwrap(period.speed.first?.byHour[9]?.median), 100.0 / 3, accuracy: 1e-9)
        XCTAssertNil(period.speed.first?.byHour[11])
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
        XCTAssertEqual(task.requests[0].compactionAt, start + 4000)
        XCTAssertEqual(task.requests[2].rate, 100)
        XCTAssertEqual(task.lanes.filter { $0.kind == .model }.count, 3)
        XCTAssertEqual(task.commandCount, 1)
        let encoded = try JSONEncoder().encode(task)
        XCTAssertEqual(try JSONDecoder().decode(HistoryTaskPage.self, from: encoded).count, 3)
        print("projection sample week ms=\(summary.runningMS) tasks=\(summary.tasks) tokens=\(summary.tokens.total) peak=\(summary.peak) day9ms=\(day.summary.buckets[9].usage!.runningMS) taskMs=\(task.split.total) requests=\(task.requests.count) tools=\(task.toolCount)")
    }

    /// An imported or remote subagent may have no recorded ending. Giving its
    /// result back, with no work after it, ends it.
    func testASubagentThatHandedItsResultBackIsCompleted() throws {
        func result(_ call: String, then state: HistoryState = .gap, resumed: Bool = false, live: Bool = false) throws -> HistoryResult? {
            var main = segment("m", 9 * 60, 300), child = segment("c", 9 * 60 + 1, 8)
            child.parent = "m"
            child.requests["a"] = request("a", child.start + 60_000, output: 300)
            let end = child.start + 240_000
            child.tools["back"] = .init(id: "back", name: call, start: end - 2000, end: end, mode: .foreground)
            if resumed { child.requests["b"] = request("b", end + 120_000, output: 300) }
            child.last = child.start + 3_600_000
            child.marks = [.init(at: child.start, state: .running), .init(at: child.last, state: state)]
            if live { main.marks = [.init(at: main.start, state: .running)] }
            let data = try HistoryAnalytics(days: [HistoryDay(segments: ["m": main, "c": child])], query: .init(.day, anchor: monday.historyDate),
                                            now: live ? main.last.historyDate : now, calendar: calendar, pricing: .bundled())
            let page = try XCTUnwrap(data.taskPage("m"))
            XCTAssertEqual(page.live != nil, live)
            return page.agents.last?.result
        }
        XCTAssertEqual(try result("SubagentHandback"), .completed)
        XCTAssertEqual(try result("StructuredOutput"), .completed, "A Workflow's subagent")
        XCTAssertEqual(try result("Read"), .unconfirmed)
        XCTAssertEqual(try result("SubagentHandback", resumed: true), .unconfirmed, "It worked again later")
        XCTAssertEqual(try result("SubagentHandback", then: .interrupted), .interrupted)
        // A reconnect marks the finished subagent as running again.
        XCTAssertEqual(try result("SubagentHandback", then: .running, live: true), .completed)
        XCTAssertEqual(try result("Read", then: .running, live: true), .running)
    }

    /// Over SSH a subagent's end may only show as a lost connection hours
    /// later. Its bar and times still end with its last work.
    func testALateGapDoesNotStretchASubagent() throws {
        let main = segment("m", 9 * 60, 300)
        var child = segment("c", 9 * 60 + 1, 8)
        child.parent = "m"
        child.requests["a"] = request("a", child.start + 60_000, output: 300)
        let worked = child.start + 240_000
        child.tools["read"] = .init(id: "read", name: "Read", start: worked - 2000, end: worked, mode: .foreground)
        child.last = child.start + 4 * 3_600_000
        child.marks = [.init(at: child.start, state: .running), .init(at: child.last, state: .gap)]
        let page = try XCTUnwrap(source([main, child], .init(.day, anchor: monday.historyDate)).taskPage("m"))
        let agent = try XCTUnwrap(page.agents.last)
        XCTAssertEqual(agent.last, worked)
        XCTAssertEqual(agent.spans, [.init(start: child.start, end: worked)])
        XCTAssertEqual(agent.result, .unconfirmed)
    }

    func testSubagentsGetTheirOwnRowsFocusAndTime() throws {
        var main = segment("m", 9 * 60, 30)
        let start = main.start
        main.requests["m1"] = request("m1", start)
        main.requests["m2"] = request("m2", start + 1_200_000)
        main.tools["call"] = .init(id: "call", name: "Agent", start: start + 3000, end: start + 600_000, mode: .foreground)
        var first = segment("c1", 9 * 60 + 1, 8), second = segment("c2", 9 * 60 + 2, 5)
        first.parent = "m"; second.parent = "m"
        first.requests["c1a"] = request("c1a", first.start, output: 300)
        first.requests["c1b"] = request("c1b", first.start + 60_000, output: 300)
        first.tools["read"] = .init(id: "read", name: "Read", start: first.start + 3000, end: first.start + 5000, mode: .foreground)
        var haiku = request("c2a", second.start, output: 900)
        haiku.model = "claude-haiku-5-5"
        second.requests["c2a"] = haiku
        let data = try source([main, first, second], .init(.day, anchor: monday.historyDate))
        XCTAssertEqual(data.dayPage().tasks.map(\.agents), [2])
        // The task's model stays its own while only a subagent of another model works.
        var waits = main
        waits.requests["m2"] = nil
        XCTAssertEqual(try source([waits, first, second], .init(.day, anchor: monday.historyDate)).dayPage().tasks.map(\.model), [main.requests["m1"]?.model])

        let page = try XCTUnwrap(data.taskPage("m"))
        XCTAssertNil(page.focus)
        XCTAssertEqual(page.agents.map(\.id), ["m", "c1", "c2"])
        XCTAssertEqual(page.agents.map(\.main), [true, false, false])
        XCTAssertEqual(page.agents.map(\.requests), [2, 2, 1])
        XCTAssertEqual(page.agents.map(\.tokens), [20_200, 20_600, 10_900])
        XCTAssertEqual(page.agents.map(\.tools), [1, 1, 0])
        XCTAssertEqual(page.agents[2].model, "claude-haiku-5-5")
        XCTAssertEqual(page.agents[1].result, .completed)
        XCTAssertEqual(page.agents[1].spans, [.init(start: first.start, end: first.last)])
        // The page's requests are the main conversation's; tools count every conversation's.
        XCTAssertEqual(page.count, 2)
        XCTAssertEqual(page.toolCount, 2)
        XCTAssertEqual(page.messages.count, 1)
        XCTAssertEqual(page.userMessages, 1)
        // The call that waits for the subagents is their time, not tool time,
        // and is not the main conversation's own running time.
        XCTAssertEqual(page.split.subagents, 597_000)
        XCTAssertEqual(page.split.tools, 0)
        XCTAssertEqual(page.split.generation, 4000)
        XCTAssertEqual(page.split.total, page.task.usage.runningMS)
        XCTAssertEqual(page.agents[0].runningMS, 1_800_000 - 597_000)
        XCTAssertEqual(page.agents[0].spans, [.init(start: start, end: start + 3000), .init(start: start + 600_000, end: main.last)])

        let focused = try XCTUnwrap(data.taskPage("m", agent: "c1"))
        XCTAssertEqual(focused.focus, "c1")
        XCTAssertEqual(focused.count, 2)
        XCTAssertEqual(focused.requests.map(\.id), ["c1a", "c1b"])
        XCTAssertEqual(focused.timeline.count, 2)
        XCTAssertTrue(focused.messages.isEmpty)
        XCTAssertEqual(focused.userMessages, 1)
        XCTAssertFalse(focused.lanes.contains { $0.kind == .user })
        XCTAssertEqual(focused.tools.map(\.name), ["Read"])
        // The task's own numbers stay.
        XCTAssertEqual(focused.agents, page.agents)
        XCTAssertEqual(focused.split.subagents, page.split.subagents)
        XCTAssertEqual(focused.toolCount, page.toolCount)
        XCTAssertNil(try XCTUnwrap(data.taskPage("m", agent: "elsewhere")).focus)

        // Codex siblings whose parent rollout is gone show the first of them.
        var left = segment("x1", 10 * 60, 5, provider: .codex), right = segment("x2", 10 * 60 + 1, 5, provider: .codex)
        left.parent = "gone"; right.parent = "gone"
        let orphans = try source([left, right], .init(.day, anchor: monday.historyDate))
        let shared = try XCTUnwrap(orphans.taskPage("gone"))
        XCTAssertEqual(shared.focus, "x1")
        XCTAssertEqual(shared.agents.map(\.id), ["x1", "x2"])
        XCTAssertEqual(shared.agents.map(\.main), [false, false])
    }

    func testSpeedRejectsShortOrImplausibleWindowsWithoutClipping() throws {
        func timed(_ id: String, _ offset: Int, _ duration: Int, _ output: Int, ttft: Int? = nil) -> HistoryRequest {
            var r = request(id, monday + offset, output: output, ttft: ttft)
            r.at = monday + offset + duration
            r.end = r.at
            r.imported = ttft == nil
            return r
        }
        // Even a plausible 100 t/s cannot be measured over just 10 ms.
        let short = timed("short", 0, 10, 1)
        XCTAssertNil(short.tokensPerSecond)
        XCTAssertEqual(short.duration, 10)
        let fast = timed("fast", 1000, 300, 601, ttft: 0)
        XCTAssertNil(fast.tokensPerSecond)
        XCTAssertEqual(HistoryRate.Sample(fast)?.ttft, 0)
        let boundary = timed("limit", 2000, 250, 500, ttft: 0)
        XCTAssertEqual(boundary.tokensPerSecond, 2000)
        // A first-token wait counts toward the reply time, so a late burst is no spike.
        let batch = timed("batch", 3000, 1000, 601, ttft: 700)
        XCTAssertEqual(batch.tokensPerSecond, 601)
        let normal = timed("normal", 4000, 2000, 180, ttft: 500)
        XCTAssertEqual(normal.tokensPerSecond, 90)

        var s = segment("codex", 0, 1, provider: .codex)
        let spike = timed("spike", 7000, 10, 1300)
        let valid = timed("ok", 8000, 1000, 95)
        for r in [short, fast, spike, valid] { s.requests[r.id] = r }
        let day = try source([s], .init(.day, anchor: monday.historyDate))
        let row = try XCTUnwrap(day.dayPage().tasks.first)
        XCTAssertEqual(row.rate.samples, 1)
        XCTAssertEqual(row.rate.median, 95)
        let page = try XCTUnwrap(day.taskPage(row.id))
        XCTAssertEqual(page.task.rate.median, 95)
        XCTAssertEqual(page.requests.map(\.rate), [nil, nil, nil, 95])
        XCTAssertEqual(page.timeline.map(\.rate), [nil, nil, nil, 95])
        let period = try source([s], .init(.week, anchor: now)).periodPage()
        let rates = try XCTUnwrap(period.speed.first)
        XCTAssertEqual(period.speed.count, 1)
        XCTAssertEqual(rates.byDate[3]?.median, 95)
        XCTAssertEqual(rates.byHour[0]?.median, 95)
        XCTAssertEqual(rates.byDate[3]?.samples, 1)
    }

    func testStateOnlyTouchesDoNotCreateTasksOrIncreaseConcurrency() throws {
        var prior = segment("prior", -60, 60, project: "yesterday")
        prior.last = monday + 11 * hour
        prior.marks = [.init(at: prior.start, state: .running), .init(at: monday, state: .waitingForUser),
                       .init(at: prior.last, state: .completed)]
        let instant = segment("instant", 90, 0, project: "empty")
        let active = segment("active", 90, 10)
        let items = [prior, instant, active]
        for (period, end) in [(HistoryPeriod.day, monday.historyDate), (.week, sunday)] {
            let data = try source(items, .init(period, anchor: end), now: max(now, end))
            let summary = data.summary()
            XCTAssertEqual(summary.usage?.tasks, 1)
            XCTAssertEqual(summary.usage?.peak, 1)
            XCTAssertEqual(summary.usage?.runningMS, 600_000)
            XCTAssertEqual(data.dayPage().tasks.map(\.id), [active.session])
            XCTAssertNil(data.taskPage(prior.session))
            XCTAssertEqual(data.projects().map(\.project), ["demo"])
            XCTAssertEqual(data.folders.map(\.name), ["demo"])
        }
        let month = try source(items, .init(.month, anchor: monday.historyDate)).summary()
        XCTAssertEqual(month.usage?.tasks, 2)
        XCTAssertEqual(month.buckets[12].usage?.tasks, 1)
        XCTAssertEqual(month.buckets[13].usage?.tasks, 1)
    }

    func testActivityOnlyDaysCountOncePerRootEvenWithoutRunningSpans() throws {
        var sparse = segment("sparse", 0, 10)
        sparse.last = monday + 49 * hour
        sparse.requests["later"] = request("later", monday + 48 * hour)
        var tool = segment("tool", 0, 0)
        tool.last = monday + 25 * hour
        tool.tools["call"] = .init(id: "call", start: monday + 23 * hour, end: tool.last)
        var compact = segment("compact", 0, 0)
        compact.last = monday + 24 * hour
        compact.compactions = [.init(at: compact.last, trigger: .automatic)]
        let items = [sparse, tool, compact]
        for period in [HistoryPeriod.week, .month] {
            let summary = try source(items, .init(period, anchor: now)).summary()
            XCTAssertEqual(summary.usage?.tasks, 5)
            XCTAssertEqual(summary.buckets.compactMap { $0.usage?.tasks }, [2, 2, 1])
            XCTAssertEqual(summary.usage?.peak, 1)
        }
        let day = try source(items, .init(.day, anchor: (monday + 24 * hour).historyDate)).dayPage()
        XCTAssertEqual(Set(day.tasks.map(\.id)), ["tool", "compact"])
        XCTAssertEqual(day.summary.usage?.peak, 0)
        XCTAssertEqual(day.summary.usage?.tasks, 2)
    }

    func testSpeedCountsTheFirstTokenWaitAndNeedsAQuarterSecond() throws {
        func timed(_ duration: Int, ttft: Int?) -> HistoryRequest {
            var r = request("r", monday, output: 50, ttft: ttft)
            r.at = monday + duration
            r.end = r.at
            return r
        }
        // The window is inclusive at 250 ms. A first-token time never changes the speed.
        XCTAssertEqual(timed(250, ttft: nil).tokensPerSecond, 200)
        XCTAssertNil(timed(249, ttft: nil).tokensPerSecond)
        XCTAssertEqual(timed(5000, ttft: 4750).tokensPerSecond, 10)
        XCTAssertEqual(timed(5000, ttft: nil).tokensPerSecond, 10)
    }

    func testBatchedOutputKeepsTimeSplitAndSpeedWithoutSpike() throws {
        var s = segment("batch", 120, 1)
        var r = request("r", s.start, output: 492, ttft: 5147)
        r.at = s.start + 5155
        r.end = r.at
        s.requests[r.id] = r
        let speed = 492_000.0 / 5155
        XCTAssertEqual(r.tokensPerSecond, speed)
        let task = try XCTUnwrap(source([s], .init(.day, anchor: monday.historyDate)).taskPage(s.id))
        XCTAssertEqual(task.split.firstOutput, 5147)
        XCTAssertEqual(task.split.generation, 8)
        XCTAssertEqual(task.split.total, 60_000)
        XCTAssertEqual(task.task.rate.median, speed)
        let detail = try XCTUnwrap(task.requests.first)
        XCTAssertEqual(detail.ttftMS, 5147)
        XCTAssertEqual(detail.durationMS, 5155)
        XCTAssertEqual(detail.rate, speed)

        var normal = segment("normal", 1440 + 180, 1)
        normal.requests["ok"] = request("ok", normal.start)
        let rows = try source([s, normal], .init(.week, anchor: now)).periodPage().speed
        XCTAssertEqual(rows.count, 1)
        let model = try XCTUnwrap(rows.first)
        XCTAssertEqual(model.overall.samples, 2)
        XCTAssertEqual(model.overall.median, (speed + 100.0 / 3) / 2)
        XCTAssertEqual(model.overall.ttftSamples, 2)
        XCTAssertEqual(model.byDate[3]?.median, speed)
        XCTAssertEqual(model.byDate[3]?.ttftMS, 5147)
        XCTAssertEqual(model.byDate[4]?.median, 100.0 / 3)
        XCTAssertEqual(model.byHour[2]?.median, speed)
        XCTAssertEqual(model.byHour[3]?.median, 100.0 / 3)
    }

    func testImportedAndLiveResponsesShareOneSpeed() throws {
        var s = segment("mixed", 120, 20)
        s.requests["a"] = request("a", s.start)
        s.requests["b"] = request("b", s.start + 8000, ttft: nil)
        var imported = request("c", s.start + 16000, output: 600, ttft: nil)
        imported.imported = true
        s.requests["c"] = imported
        let data = try source([s], .init(.week, anchor: now))
        let rows = data.periodPage().speed
        XCTAssertEqual(rows.count, 1)
        let speed = try XCTUnwrap(rows.first)
        XCTAssertEqual(speed.overall.samples, 3)
        XCTAssertEqual(speed.overall.median, 100.0 / 3)
        XCTAssertEqual(speed.overall.ttftSamples, 1)
        XCTAssertEqual(speed.byDate[3]?.samples, 3)
        XCTAssertEqual(speed.byHour[2]?.samples, 3)
        let task = try XCTUnwrap(data.taskPage(s.session))
        XCTAssertEqual(task.task.rate.samples, 3)
        XCTAssertEqual(task.task.rate.median, 100.0 / 3)
        XCTAssertEqual(task.requests.map(\.rate), [100.0 / 3, 100.0 / 3, 200])
        // Imported or live, a reply without a first-token time is still the model's.
        XCTAssertEqual(task.split.model, 6000)
        XCTAssertEqual(task.split.firstOutput, 1000)
        XCTAssertEqual(task.split.generation, 2000)
        XCTAssertEqual(task.split.total, task.task.usage.runningMS)
        // Most of it could not be told apart, so it is shown in one piece.
        XCTAssertEqual(task.split.reply.model, 9000)
        XCTAssertEqual(task.split.reply.generation, 0)
        let mostlyTimed = HistoryTimeSplit(generation: 7000, firstOutput: 2500, model: 500)
        XCTAssertEqual(mostlyTimed.reply.model, 0)
        XCTAssertEqual(mostlyTimed.reply.generation, 7500)
        XCTAssertEqual(mostlyTimed.reply.firstOutput, 2500)
    }

    func testMissingRequestTimingLeavesSpeedAndModelLanesEmpty() throws {
        var s = segment("untimed", 120, 20)
        s.requests["a"] = .init(id: "a", at: s.start + 3000, model: "claude-opus-5-5",
                                tokens: .init(input: 100, output: 20))
        s.tools["tool"] = .init(id: "tool", start: s.start + 3000, end: s.start + 9000)
        s.compactions = [.init(at: s.start + 18000, trigger: .automatic)]
        let data = try source([s], .init(.week, anchor: now))
        XCTAssertTrue(data.periodPage().speed.isEmpty)
        let task = try XCTUnwrap(data.taskPage(s.session))
        XCTAssertFalse(task.lanes.contains { $0.kind == .model })
        XCTAssertNil(task.split.model)
        XCTAssertNil(task.requests.first?.rate)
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
        let page = try source([span], .init(.week, anchor: sunday), now: sunday).periodPage()
        XCTAssertEqual(page.summary.usage?.runningMS, 600000)
        XCTAssertNil(page.summary.next)
        XCTAssertNotNil(try source([span], .init(.day, anchor: monday.historyDate)).dayPage().summary.next)
    }

    func testAWeekIsTheSevenDaysUpToItsLastDay() throws {
        func at(_ day: Int, _ hours: Int = 0) -> Int { monday + (day * 24 + hours) * hour }
        // Thursday 15:00: last Friday to today, against the seven days before
        // up to the same time last Thursday.
        let thursday = at(3, 15).historyDate
        let current = HistoryBounds(.init(.week, anchor: thursday), calendar: calendar, now: thursday)
        XCTAssertEqual(current.bins.map(\.lowerBound), (-3...3).map { at($0) })
        XCTAssertEqual(current.current, at(-3)..<at(3, 15))
        XCTAssertEqual(current.end, at(4))
        XCTAssertEqual(current.previous, at(-10)..<at(-4, 15))
        XCTAssertGreaterThan(current.next.historyDate, thursday, "Nothing follows the seven days that end today")
        // One step back is the whole week before; a step forward returns.
        let before = HistoryBounds(.init(.week, anchor: current.back.historyDate), calendar: calendar, now: thursday)
        XCTAssertEqual(before.current, at(-10)..<at(-3))
        XCTAssertEqual(before.previous, at(-17)..<at(-10))
        XCTAssertEqual(HistoryBounds(.init(.week, anchor: before.next.historyDate), calendar: calendar, now: thursday).current, current.current)
        // Fewer than seven days on, the step stops at today.
        let tuesday = HistoryBounds(.init(.week, anchor: at(1).historyDate), calendar: calendar, now: thursday)
        XCTAssertEqual(tuesday.next, at(3))
        // Clocks that change inside the week keep whole local days.
        var york = Calendar(identifier: .gregorian)
        york.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let noon = try XCTUnwrap(york.date(from: .init(year: 2026, month: 3, day: 10, hour: 12)))
        let spring = HistoryBounds(.init(.week, anchor: noon), calendar: york, now: noon)
        XCTAssertEqual(spring.bins.count, 7)
        XCTAssertEqual(spring.bins.map { $0.count / hour }, [24, 24, 24, 24, 23, 24, 24])
        XCTAssertEqual(york.component(.hour, from: spring.previous.upperBound.historyDate), 12)
        XCTAssertEqual(york.component(.day, from: spring.previous.upperBound.historyDate), 3)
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

    func testClaudeFastCacheRewritesCountWithoutAddingQuotaPoints() throws {
        var s = segment("a", 0, 540)
        func add(_ id: String, _ offset: Int, speed: HistorySpeed, scope: String) {
            var r = request(id, monday + offset * hour, read: 1000, write: 20_000)
            r.speed = speed; r.scope = scope
            s.requests[id] = r
        }
        add("first", 0, speed: .fast, scope: "a")
        add("standard", 2, speed: .standard, scope: "a")
        let samples = (0...2).map { i in
            HistoryQuota(provider: .claude, scope: "a", window: "w", minutes: 10080, reset: monday + 7 * HistoryShard.span,
                         at: monday + 2 * hour + (i - 1) * 60_000, used: Double(i), rollout: true)
        }
        func cache() throws -> HistoryCache {
            let data = try HistoryAnalytics(days: [.init(segments: ["a": s], quota: samples)],
                query: .init(.day, anchor: monday.historyDate), now: now, calendar: calendar, pricing: .bundled())
            return try XCTUnwrap(data.cache(in: data.current))
        }
        let points = try XCTUnwrap(cache().extra.first?.points)
        XCTAssertGreaterThan(points, 0)
        add("fast", 4, speed: .fast, scope: "a")
        let mixed = try cache()
        XCTAssertEqual(mixed.rewrites, 2)
        XCTAssertEqual(mixed.extra.first?.points, points)
        // A rewrite with no matching point still has a known plan cost.
        add("other", 6, speed: .fast, scope: "b")
        add("later", 8, speed: .fast, scope: "b")
        let other = try cache()
        XCTAssertEqual(other.rewrites, 3)
        XCTAssertEqual(other.extra.first?.points, points)
    }

    func testSeparateCNYCreditsServiceRulesAndPrivacy() throws {
        var d = segment("d", 30, 20, provider: .deepseek)
        d.requests["x"] = request("x", d.start)
        d.requests["x"]?.costNanoCNY = 120000000
        d.tools["t"] = .init(id: "t", name: "search", start: d.start + 5000, costNanoCNY: 5000000)
        var c = segment("c", 30, 20, provider: .workbuddy)
        c.requests["y"] = request("y", c.start)
        c.requests["y"]?.creditMicros = 2500000
        var q = HistoryQuery(.week, anchor: monday.historyDate)
        let page = try source([c,d], q).periodPage()
        XCTAssertEqual(page.summary.spending.first { $0.unit == .credits }?.total, 2.5)
        XCTAssertEqual(page.summary.spending.first { $0.unit == .cny }?.total, 0.125)
        d.requests["x"]?.model = "deepseek-v4-pro-2026"
        q.deepseekCurrency = .usd
        let dollars = try source([c,d], q).periodPage()
        XCTAssertEqual(dollars.summary.spending.first { $0.unit == .credits }?.total, 2.5)
        XCTAssertEqual(try XCTUnwrap(dollars.summary.spending.first { $0.unit == .usd }?.total), 0.01835, accuracy: 1e-12)
        XCTAssertNil(dollars.summary.usage?.cny)
        q.deepseekCurrency = .cny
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
        XCTAssertNil(task.requests.last?.rate)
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
        var usd = q
        usd.deepseekCurrency = .usd
        let dollarCache = try source([ds], usd).periodPage().cache
        XCTAssertEqual(try XCTUnwrap(dollarCache?.extra.first?.usd), multiplier * 0.002205, accuracy: 1e-9)
        XCTAssertNil(dollarCache?.extra.first?.cny)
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
        // A detail missing somewhere, as after each restart, doesn't end the
        // comparison. Four hours of the week that were not recorded do.
        a.partial = true
        XCTAssertEqual(try source([a,b], q).periodPage().insights.map(\.kind), [.tokens, .time])
        let hour = 3_600_000, off = [monday - 48 * hour..<monday - 44 * hour]
        XCTAssertTrue(try source([a,b], q, lost: [.claude: off]).periodPage().insights.isEmpty)
        XCTAssertEqual(try source([a,b], q, lost: [.codex: off]).periodPage().insights.count, 2)
        XCTAssertEqual(L10n.text("history.estimator.note", language: .simplifiedChinese), "额度每次上涨时比一次")
        XCTAssertEqual(L10n.text("history.estimator.note", language: .english), "Compared each time quota rises")
        XCTAssertTrue(L10n.text("history.insight.slower", "Opus", "15", "上周同期", language: .simplifiedChinese).contains("15%"))
    }
}

extension HistoryAnalyticsTests {
    func testLateRunnerParentLabelsEarlierChildFragmentsWithoutAddingASecondTask() throws {
        var root = segment("root", 20, 2, project: "worktree", provider: .codex)
        root.origin = .delegated
        var child = segment("child", 21, 2, project: "nested", provider: .codex)
        child.parent = root.session
        var r = request("one", child.start)
        r.model = "gpt-6.3-astra"
        child.requests[r.id] = r
        var correction = child
        correction.marks = []
        correction.requests[r.id]?.ttft = 500
        let parts = [child, correction, root].map { HistoryDay(segments: [$0.id: $0]) }
        let merged = HistoryDay.joinedImports(parts)
        let owned = try XCTUnwrap(merged.segments[child.id])
        XCTAssertEqual(owned.origin, .delegated); XCTAssertEqual(owned.requests[r.id]?.origin, .delegated)
        XCTAssertEqual(owned.requests[r.id]?.ttft, 500)
        let q = HistoryQuery(.day, anchor: monday.historyDate, project: "worktree")
        let a = try HistoryAnalytics(days: parts, query: q, now: now, calendar: calendar, pricing: .bundled())
        let page = a.dayPage()
        XCTAssertEqual(page.count, 1)
        XCTAssertEqual(page.tasks.first?.origin, .delegated)
        XCTAssertEqual(page.tasks.first?.usage.runningMS, 180000)
        XCTAssertEqual(page.tasks.first?.usage.requests, 1)
        XCTAssertEqual(a.taskPage(root.session)?.task.project, "worktree")
    }
}

extension HistoryAnalyticsTests {
    func testDisconnectOnlyCutsItsHostIncludingWaitAndLocalGapOnlyCutsLocal() async throws {
        let start = monday.historyDate, clock = HookTestClock()
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { start.addingTimeInterval(clock.now) })
        let local = recorder.bind(.claude, home: URL(fileURLWithPath: "/fixture"))
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.claude])
        func connect(_ name: String) -> RemoteHistoryConnection {
            factory.connect(.init(id: name, name: name, alias: name, home: ""), id: UUID())
        }
        let connection = connect("first")
        let a = try await connection.ticket(.claude), b = try await connect("second").ticket(.claude)
        func row(_ offset: Int, _ fact: HistoryObservation.Fact, thread: String = "same") -> HistoryObservation {
            .init(thread: thread, turn: "turn", parent: nil, project: "fixture", model: nil,
                  started: monday, continuation: false, at: monday + offset, fact: fact)
        }
        let begin = HistoryBatch(rows: [row(0, .state(.running)), row(3000, .request(request("r", monday)))])
        local.submit(begin); a.submit(begin); b.submit(begin)
        a.submit(.init(rows: [row(0, .state(.running), thread: "wait"), row(4000, .state(.waitingForUser), thread: "wait")]))
        clock.advance(6)
        connection.close()
        let progress = HistoryBatch(rows: [row(9000, .context(1, 100))])
        local.submit(progress); b.submit(progress)
        let query = HistoryQuery(.day, anchor: start)
        let page = try await recorder.analytics(query, now: start.addingTimeInterval(10), calendar: calendar).dayPage()
        XCTAssertEqual(page.count, 4)
        XCTAssertEqual(page.tasks.filter { $0.host == a.host }.map(\.usage.runningMS).sorted(), [3000, 4000])
        XCTAssertTrue(page.tasks.filter { $0.host == a.host }.allSatisfy { $0.usage.partial && $0.result == .unconfirmed })
        XCTAssertTrue(page.tasks.filter { $0.host != a.host }.allSatisfy { $0.result == .running && $0.usage.runningMS == 9000 })
        // Bytes skipped in another local file leave this task followed.
        local.submit(.init(gaps: [monday + 7000]))
        let skipped = try await recorder.analytics(query, now: start.addingTimeInterval(10), calendar: calendar).dayPage()
        XCTAssertEqual(skipped.tasks.first { $0.host == nil }?.result, .running)
        XCTAssertEqual(skipped.tasks.first { $0.host == nil }?.usage.runningMS, 9000)
        // Local recording stops: only local tasks lose what came after.
        clock.advance(1)
        recorder.invalidate(.claude)
        let next = try await recorder.analytics(query, now: start.addingTimeInterval(10), calendar: calendar).dayPage()
        XCTAssertEqual(next.tasks.first { $0.host == nil }?.result, .unconfirmed)
        XCTAssertEqual(next.tasks.first { $0.host == nil }?.usage.runningMS, 3000)
        XCTAssertEqual(next.tasks.first { $0.host == b.host }?.result, .running)
        XCTAssertEqual(next.tasks.first { $0.host == b.host }?.usage.runningMS, 9000)
    }

    func testOnlyUnrecordedTimeOfThisMacsServicesEndsAComparison() throws {
        var current = segment("current", 0, 2), prior = segment("prior", -7 * 1440, 2)
        // Sleep, a restart of Pacer or a lost connection leaves gaps behind.
        current.marks[1].state = .gap
        func previous(_ query: HistoryQuery, lost: [AgentProvider: [Range<Int>]] = [:]) throws -> Int? {
            let day = HistoryDay(segments: ["current": current, "prior": prior], gaps: [.claude: [monday + 1000, monday - 1000]])
            return try HistoryAnalytics(days: [day], query: query, now: now, calendar: calendar, pricing: .bundled(), lost: lost)
                .dayPage().summary.previous?.runningMS
        }
        let query = HistoryQuery(.day, anchor: monday.historyDate, project: "demo"), minute = 60_000
        XCTAssertEqual(try previous(query), 120_000)
        // Up to 2% of either day.
        let week = monday - 7 * HistoryShard.span
        XCTAssertEqual(try previous(query, lost: [.claude: [week..<week + 10 * minute, week + 60 * minute..<week + 70 * minute]]), 120_000)
        XCTAssertNil(try previous(query, lost: [.claude: [week..<week + 20 * minute, week + 60 * minute..<week + 70 * minute]]))
        XCTAssertNil(try previous(query, lost: [.claude: [monday..<monday + 30 * minute]]))
        XCTAssertEqual(try previous(query, lost: [.codex: [monday..<monday + 30 * minute]]), 120_000)
        // An SSH host's logs are read again after every loss.
        current.host = "a"; prior.host = "a"
        var there = query
        there.host = "a"
        XCTAssertEqual(try previous(there, lost: [.claude: [monday..<monday + 30 * minute]]), 120_000)
    }

    func testRemoteChargesPrecedeProjectFiltersAndScopedTasksReceivePoints() throws {
        var local = segment("local", 0, 5), remote = segment("remote", 0, 5)
        remote.host = "a"; remote.transport = .ssh
        var samples: [HistoryQuota] = []
        for i in 0...4 {
            let at = monday + i * 60_000
            samples.append(.init(provider: .claude, scope: "active", window: "w", minutes: 10080,
                                 reset: monday + 7 * HistoryShard.span, at: at, used: Double(i), rollout: true))
            guard i > 0 else { continue }
            var r = request(String(i), at - 3000)
            r.scope = "active"
            if i == 2 { remote.requests[r.id] = r } else { local.requests[r.id] = r }
        }
        func analytics(_ host: String?) throws -> HistoryAnalytics {
            var query = HistoryQuery(.day, anchor: monday.historyDate, provider: .claude, project: "demo")
            query.host = host
            return try HistoryAnalytics(days: [.init(segments: ["local": local, "remote": remote], quota: samples)],
                                        query: query, now: now, calendar: calendar, pricing: .bundled())
        }
        let verified = try analytics("a")
        XCTAssertEqual(verified.dayPage().count, 1)
        XCTAssertEqual(try XCTUnwrap(verified.dayPage().tasks.first?.usage.estimatedPoints), 1, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(analytics(nil).summary().usage?.estimatedPoints), 3, accuracy: 1e-9)
        XCTAssertEqual(verified.weekly(.claude)?.cycles.first?.observations.filter(\.usable).count, 3)
        // A call that reported only its output leaves the task's share as it is.
        // An unpriced one hides it above 2% of the task's tokens.
        let whole = remote
        var extra = request("bare", monday + 118_000)
        extra.scope = "active"; extra.tokens = .init(output: 400)
        remote.requests[extra.id] = extra
        let bare = try XCTUnwrap(analytics("a").dayPage().tasks.first?.usage)
        XCTAssertEqual(try XCTUnwrap(bare.estimatedPoints), 1, accuracy: 1e-9)
        XCTAssertTrue(bare.partial)
        extra.tokens = try XCTUnwrap(whole.requests["2"]?.tokens); extra.model = "unpriced"
        remote.requests[extra.id] = extra
        XCTAssertNil(try analytics("a").dayPage().tasks.first?.usage.estimatedPoints)
        remote = whole
        remote.requests["2"]?.scope = nil
        remote.requests["2"]?.tokens = .init(output: 5)
        let filtered = try analytics(nil)
        XCTAssertEqual(filtered.summary().usage?.requests, 3)
        XCTAssertEqual(filtered.weekly(.claude)?.cycles.first?.observations.filter(\.usable).count, 2)
        // The unverified remote request counts as another device's use.
        let total = try XCTUnwrap(filtered.summary().quota.first?.total)
        XCTAssertEqual(try XCTUnwrap(total.other), 1, accuracy: 1e-9)
        XCTAssertTrue(total.partial)
        let unverified = try analytics("a").dayPage()
        XCTAssertEqual(unverified.tasks.first?.usage.tokens.output, 5)
        XCTAssertNil(unverified.tasks.first?.usage.estimatedPoints)
    }

    func testStreamedDayIncludesNonFinalUnscopedRemoteRequest() async throws {
        let base = monday, start = base.historyDate
        let r = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { start })
        let source = r.bind(.claude, home: URL(fileURLWithPath: "/fixture"))
        let factory = RemoteHistoryFactory(recorder: r, providers: [.claude])
        let c = factory.connect(.init(id: "a", name: "a", alias: "a", home: ""), id: UUID())
        let ticket = try await c.ticket(.claude)
        func observation(_ at: Int, incomplete: Bool) -> HistoryObservation {
            var value = request(String(at), at - 3000)
            value.start = at - 500
            value.ttft = nil
            if incomplete { value.tokens = .init() }
            return .init(thread: "t", turn: "turn", parent: nil, project: incomplete ? "other" : "demo",
                         model: nil, started: base, continuation: false, at: at, fact: .request(value))
        }
        func read(_ used: Int, at seconds: Double) {
            let window = QuotaWindow(id: "weekly", usedPercent: Double(used), durationMinutes: 10080,
                                     resetsAt: start.addingTimeInterval(7 * 86400))
            source.quota(.init(buckets: [.init(id: "claude", name: "fixture", plan: nil, windows: [window], credits: nil)],
                               capturedAt: start.addingTimeInterval(seconds), accountScope: "active", resetCredits: nil))
        }
        read(0, at: 0)
        for i in 1...4 {
            // Read just before and just after each rise.
            read(i - 1, at: Double(i) - 0.3)
            read(i, at: Double(i))
            source.submit(.init(rows: [observation(base + i * 1000 - 500, incomplete: false)]))
        }
        let query = HistoryQuery(.day, anchor: now, provider: .claude, project: "demo")
        let before = try await r.analytics(query, now: now, calendar: calendar)
        XCTAssertEqual(before.weekly(.claude)?.cycles.first?.observations.filter(\.usable).count, 3)
        ticket.submit(.init(rows: [observation(base + 1500, incomplete: true), observation(base + 6000, incomplete: true)]))
        let streamed = try await r.analytics(query, now: now, calendar: calendar)
        let days = await r.records(in: DateInterval(start: start, end: now))
        let full = try HistoryAnalytics(days: days, query: query, now: now, calendar: calendar, pricing: .bundled())
        // Unverified requests of unknown size only lower a stretch's price,
        // so every stretch stays, the same whether streamed or read in full.
        for value in [streamed, full] {
            let spans = try XCTUnwrap(value.weekly(.claude)?.cycles.first?.observations.filter(\.usable))
            XCTAssertEqual(spans.map(\.at), [base + 2000, base + 3000, base + 4000])
        }
    }
}

extension HistoryAnalyticsTests {
    func testTaskPagesSplitTiedStartsAndReuseDayRollups() async throws {
        let files = HistoryMemoryFiles(), clock = now
        let writer = HistoryRecorder(storage: files, clock: { clock })
        let today = monday + 2 * HistoryShard.span
        let utc = HistoryStore.day(today + 10 * hour)
        try writer.queue.sync {
            let key = try XCTUnwrap(writer.store.key)
            for i in 0..<62 {
                let id = key.digest("session", String(i))
                let s = segment(id, (i == 61 ? -20 : 2) * 1440 + 600, 1)
                writer.store.edit(HistoryStore.day(s.start)) { $0.segments[id] = s }
            }
        }
        await writer.flush()
        let reader = HistoryRecorder(storage: files, clock: { clock })
        var query = HistoryTaskQuery()
        query.range = .all
        let first = try await reader.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(first.rows.count, HistoryTaskIndex.pageSize)
        XCTAssertEqual(first.total, 62)
        XCTAssertEqual(first.rows.map(\.id), first.rows.map(\.id).sorted(by: >))
        XCTAssertTrue(first.rows.allSatisfy { $0.day == today && $0.start >= utc })
        let reads = files.shardReads
        let second = try await reader.taskIndex(query, now: now, calendar: calendar, offset: first.rows.count)
        XCTAssertEqual(second.rows.count, 12)
        XCTAssertEqual(second.rows.last?.day, monday - 20 * HistoryShard.span)
        XCTAssertEqual(Set((first.rows + second.rows).map(\.id)).count, 62)
        XCTAssertEqual(files.shardReads, reads, "Later pages reuse the day rollups")
        query.range = .sevenDays
        let lastWeek = try await reader.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(lastWeek.total, 61)
        query.range = .thirtyDays
        let lastMonth = try await reader.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(lastMonth.total, 62)
        XCTAssertEqual(files.shardReads, reads)
        query.range = .span(today + 10 * hour + 10_000, today + 10 * hour + 20_000)
        let window = try await reader.taskIndex(query, now: now, calendar: calendar, offset: HistoryTaskIndex.pageSize)
        XCTAssertEqual(window.total, 61)
        XCTAssertEqual(window.rows.count, 11)
        XCTAssertEqual(window.usage.runningMS, 610_000)
        XCTAssertTrue(window.rows.allSatisfy { $0.usage.runningMS == 10_000 })
    }

    func testTaskListJoinsUTCMidnightAndFiltersSingleLocalDayAndExport() async throws {
        let clock = now
        let reader = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock })
        let midnight = monday + 8 * hour
        let before = segment("root", 479, 1, project: "Studio", provider: .codex)
        var a = before
        a.marks.removeLast()
        a.requests["a"] = request("a", a.start)
        var b = segment("root", 480, 1, project: "Studio", provider: .codex)
        b.marks.removeFirst()
        b.requests["b"] = request("b", b.start)
        b.origin = .delegated
        var r = segment("remote", 540, 1, project: "Studio")
        r.host = "server"
        r.transport = .ssh
        r.marks[1] = .init(at: r.last, state: .failed)
        let local = segment("local", 660, 1, project: "Other")
        let later = segment("next", 1440, 1)
        reader.queue.sync {
            reader.store.edit(HistoryStore.day(midnight - 1)) { $0.segments[a.id] = a }
            reader.store.edit(midnight) { $0.segments = [b.id: b, r.id: r, local.id: local, later.id: later] }
        }
        var q = HistoryTaskQuery()
        var utc = calendar
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        for start in [midnight - HistoryShard.span, midnight] {
            q.range = .day(start)
            let page = try await reader.taskIndex(q, now: now, calendar: utc)
            let part = try XCTUnwrap(page.rows.first { $0.id == "root" })
            XCTAssertEqual(part.usage.runningMS, 60_000)
            XCTAssertEqual(part.usage.requests, 1)
            XCTAssertEqual(part.day, start)
            let query = q.dayQuery(start, calendar: utc)
            let data = try await reader.taskAnalytics(part.id, query: query, now: now, calendar: utc)
            let detail = try XCTUnwrap(data.taskPage(part.id))
            XCTAssertEqual(detail.task.result, .completed)
            XCTAssertEqual(detail.task.usage, part.usage)
            XCTAssertEqual(detail.task.origin, .delegated)
            XCTAssertTrue(data.work.allSatisfy { $0.root == part.id })
        }
        q.range = .day(monday)
        func ids(_ query: HistoryTaskQuery, _ expected: [String], line: UInt = #line) async throws {
            let result = try await reader.taskIndex(query, now: now, calendar: calendar)
            XCTAssertEqual(result.rows.map(\.id), expected, line: line)
        }
        let page = try await reader.taskIndex(q, now: now, calendar: calendar)
        XCTAssertEqual(page.rows.map(\.id), ["local", "remote", "root"])
        XCTAssertTrue(page.rows.allSatisfy { $0.day == monday })
        XCTAssertEqual(page.rows.last?.usage.requests, 2)
        XCTAssertEqual(page.rows.last?.usage.runningMS, 120_000)
        XCTAssertEqual(page.interval.end.historyMS, monday + HistoryShard.span)
        q.provider = .codex
        try await ids(q, ["root"])
        q.provider = nil
        q.source = .collaboration
        try await ids(q, ["root"])
        q.source = .local
        try await ids(q, ["local"])
        q.source = .machine("server")
        q.host = "server"
        q.project = "Studio"
        q.result = .failed
        q.text = "STUD"
        try await ids(q, ["remote"])
        let bytes = try await reader.taskCSV(q, interval: page.interval, calendar: calendar)
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertTrue(text.contains("remote"))
        XCTAssertFalse(text.contains("root") || text.contains("Other") || text.contains("next"))
        q.result = .completed
        try await ids(q, [])
        q.result = nil
        q.source = nil
        q.project = nil
        q.text = ""
        try await ids(q, ["remote"])
        q.host = nil
        q.text = L10n.text("history.viaClaude")
        try await ids(q, ["root"])
        q.text = "OPUS"
        try await ids(q, ["root"])
        q.text = "title"
        q.titleMatches = ["local"]
        try await ids(q, ["local"])
        q.hideProjectNames = true
        try await ids(q, [])
    }

    func testStatsWeekAndMonthKeepDayTotalsIncludingSharedRoots() throws {
        var s = segment("a", 1439, 2)
        s.requests["a"] = request("a", s.start)
        var child = segment("b", 1439, 1)
        child.parent = s.session
        child.requests["b"] = request("b", child.start)
        let lastWeek = segment("last", -60, 5)
        for period in [HistoryPeriod.week, .month] {
            let data = try source([s, child, lastWeek], .init(period, anchor: sunday), now: sunday)
            let summary = data.periodPage().summary
            let total = try XCTUnwrap(summary.usage)
            XCTAssertEqual(total.tasks, period == .week ? 2 : 3)
            XCTAssertEqual(total.runningMS, period == .week ? 120_000 : 420_000)
            XCTAssertEqual(total.requests, 2)
            XCTAssertEqual(total.tokens.total, 20200)
            XCTAssertEqual(total.tokens.hitPercent, 90)
            XCTAssertEqual(total.peak, 1)
            XCTAssertEqual(total.tasks, summary.buckets.compactMap { $0.usage?.tasks }.reduce(0, +))
        }
    }
}

extension HistoryAnalyticsTests {
    func testOverlappingSourcesRootFolderAndTaskCSV() async throws {
        let clock = now, recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock })
        let key = HistoryKey(secret: Data(repeating: 1, count: 32))
        let ssh = key.digest("host", "one"), wsl = key.digest("host", "two")
        func task(_ id: String, _ offset: Int, _ host: String?, _ origin: HistoryOrigin) -> HistorySegment {
            var item = segment(id, offset, 2, provider: .codex)
            item.origin = origin
            item.host = host
            item.transport = host == nil ? .local : host == ssh ? .ssh : .wsl
            item.requests[id] = request(id, item.start)
            return item
        }
        let local = task("localRoot", 500, nil, .direct)
        let via = task("viaRoot", 510, nil, .delegated)
        let direct = task("directRoot", 520, ssh, .direct)
        let linux = task("linuxRoot", 530, wsl, .direct)
        let runner = task("runnerRoot", 540, ssh, .delegated)
        var child = task("child", 541, ssh, .direct)
        child.parent = runner.session
        child.project = "different"
        child.tools["read"] = .init(id: "read", name: "Read", start: child.start, end: child.last)
        var touch = task("touch", 550, nil, .direct)
        touch.marks.removeFirst()
        touch.requests = [:]
        recorder.queue.sync {
            recorder.store.edit(HistoryStore.day(local.start)) { day in
                for item in [local, via, direct, linux, runner, child, touch] { day.segments[item.id] = item }
            }
        }
        var query = HistoryTaskQuery()
        query.range = .day(monday)
        query.names = HistoryMachineNames([ssh: "dev-box", wsl: "Ubuntu"])
        func rows(_ expected: [String], line: UInt = #line) async throws -> HistoryTaskIndex {
            let list = try await recorder.taskIndex(query, now: now, calendar: calendar)
            XCTAssertEqual(list.rows.map(\.id), expected, line: line)
            XCTAssertEqual(list.machines, [ssh: .ssh, wsl: .wsl], line: line)
            return list
        }
        let all = try await rows(["runnerRoot", "linuxRoot", "directRoot", "viaRoot", "localRoot"])
        XCTAssertEqual(Set(all.originals.map(\.session)), ["viaRoot", "localRoot"])
        XCTAssertEqual(all.folders.count, 3)
        let combined = try XCTUnwrap(all.rows.first)
        XCTAssertEqual(combined.origin, .delegated)
        XCTAssertEqual(combined.transport, .ssh)
        XCTAssertEqual(combined.host, ssh)
        XCTAssertEqual(combined.usage.requests, 2)
        func csv() async throws -> String {
            let data = try await recorder.taskCSV(query, interval: all.interval, calendar: calendar)
            let text = String(decoding: data, as: UTF8.self)
            for forbidden in ["dev-box", "Ubuntu", "Via Claude", "协作", "SSH", "WSL", "touch"] {
                XCTAssertFalse(text.contains(forbidden))
            }
            return text
        }
        let plain = try await csv()
        XCTAssertTrue(plain.contains("\"local\"") && plain.contains("\"direct\"") && plain.contains(wsl))
        query.source = .local
        _ = try await rows(["localRoot"])
        query.source = .collaboration
        _ = try await rows(["runnerRoot", "viaRoot"])
        let delegated = try await csv()
        XCTAssertTrue(delegated.contains("viaRoot") && delegated.contains("runnerRoot"))
        XCTAssertFalse(delegated.contains("directRoot") || delegated.contains("linuxRoot"))
        query.source = .machine(ssh)
        _ = try await rows(["runnerRoot", "directRoot"])
        query.text = "DEV-BOX"
        _ = try await rows(["runnerRoot", "directRoot"])
        query.text = L10n.text("history.viaClaude") + " · dev"
        query.project = "demo"
        query.host = ssh
        query.result = .completed
        query.provider = .codex
        _ = try await rows(["runnerRoot"])
        let filtered = try await csv()
        XCTAssertEqual(filtered.components(separatedBy: "tasks,").count - 1, 2)
        XCTAssertEqual(filtered.components(separatedBy: "requests,").count - 1, 2)
        XCTAssertEqual(filtered.components(separatedBy: "\"delegated\"").count - 1, 2)
        XCTAssertTrue(filtered.contains(ssh) && filtered.contains("tools,\"child\""))
        XCTAssertFalse(filtered.contains("viaRoot") || filtered.contains("localRoot") || filtered.contains(wsl))
        query.hideProjectNames = true
        _ = try await rows([])
        query.text = "SSH"
        query.source = .collaboration
        _ = try await rows(["runnerRoot"])
        let hidden = try await csv()
        XCTAssertFalse(hidden.contains("demo") || hidden.contains("different"))
        XCTAssertTrue(hidden.contains(ssh))
    }

    func testTopProjectAndStatsSelectionUseFolderAndMachine() throws {
        var rows = [HistorySegment]()
        for (index, host) in [nil, "a", "b"].enumerated() {
            var row = segment(String(index), 500 + index, 1)
            row.host = host
            row.transport = host == nil ? .local : .ssh
            row.compactions = (0...index).map { .init(at: row.start + $0, trigger: .automatic) }
            rows.append(row)
        }
        var query = HistoryQuery(.week, anchor: now)
        let data = try source(rows, query)
        XCTAssertEqual(data.folders.map(\.host), [nil, "a", "b"])
        let page = data.periodPage()
        XCTAssertEqual(page.projects.map(\.host), [nil, "a", "b"])
        XCTAssertEqual(page.cache?.topProject, "demo")
        XCTAssertEqual(page.cache?.topHost, "b")
        XCTAssertEqual(page.cache?.topCount, 3)
        query.project = "demo"
        for row in rows {
            query.host = row.host
            let filtered = try source(rows, query).periodPage()
            XCTAssertEqual(filtered.projects.map(\.host), [row.host])
            XCTAssertEqual(filtered.cache?.topCount, row.compactions.count)
        }
        query.hideProjectNames = true
        let hidden = try source(rows, query).periodPage()
        XCTAssertTrue(hidden.projects.isEmpty)
        XCTAssertNil(hidden.cache?.topProject)
        XCTAssertNil(hidden.cache?.topHost)
    }

    func testChoicesCoverTheWholeRangeWithoutMatchingOtherFilters() async throws {
        let clock = now, recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { clock })
        recorder.queue.sync {
            for i in 0..<63 {
                var row = segment(String(i), i < 60 ? 3400 : i == 60 ? 510 : -1440 * 12, 1)
                if i >= 60 {
                    row.host = "host-\(i)"
                    row.transport = .wsl
                    row.provider = .codex
                }
                recorder.store.edit(HistoryStore.day(row.start)) { $0.segments[row.id] = row }
            }
        }
        var query = HistoryTaskQuery()
        query.provider = .claude
        query.source = .local
        let first = try await recorder.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(first.rows.count, HistoryTaskIndex.pageSize)
        XCTAssertEqual(first.total, 60)
        // An earlier day's machine is a choice on the first page.
        XCTAssertEqual(first.machines, ["host-60": .wsl])
        XCTAssertEqual(Set(first.providers), [.claude, .codex])
    }

    func testResultKeepsAnEndingPastLaterGapsAndMidnight() throws {
        // Gaps after a known ending, with no work started after it, keep the ending.
        var ended = segment("ended", 60, 30)
        ended.marks += [.init(at: ended.last + 60000, state: .gap), .init(at: ended.last + 120000, state: .gap)]
        var resumed = segment("resumed", 120, 30)
        resumed.marks.append(.init(at: resumed.last + 60000, state: .gap))
        resumed.requests["late"] = request("late", resumed.last + 30000)
        var reopened = segment("reopened", 180, 30)
        reopened.marks += [.init(at: reopened.last + 1000, state: .waitingForBackground), .init(at: reopened.last + 60000, state: .gap)]
        // A task still open at midnight shows how it ended the next day.
        let night = segment("night", 23 * 60, 120)
        let page = try source([ended, resumed, reopened, night], .init(.day, anchor: monday.historyDate)).dayPage()
        let results = Dictionary(uniqueKeysWithValues: page.tasks.map { ($0.id, $0.result) })
        XCTAssertEqual(results, ["ended": .completed, "resumed": .unconfirmed, "reopened": .unconfirmed, "night": .completed])
    }
}
