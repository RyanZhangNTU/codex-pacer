import XCTest
@testable import PacerCore

final class HistoryOverviewTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Singapore")!
        return value
    }
    private var monday: Int { calendar.date(from: DateComponents(year: 2026, month: 12, day: 14))!.historyMS }
    private let hour = 3_600_000, minute = 60_000
    private var day: Int { HistoryShard.span }
    // Thursday noon.
    private var now: Date { (monday + 3 * HistoryShard.span + 12 * hour).historyDate }

    private func segment(_ id: String, _ start: Int, minutes: Int, project: String = "alpha",
                         provider: AgentProvider = .claude, model: String = "claude-opus-5-5") -> HistorySegment {
        var s = HistorySegment(id: id, session: id, provider: provider, project: project, start: start,
                               last: start + minutes * minute, partial: false,
                               marks: [.init(at: start, state: .running), .init(at: start + minutes * minute, state: .completed)])
        s.model = model
        return s
    }
    private func request(_ id: String, _ start: Int, model: String = "claude-opus-5-5", read: Int = 9000,
                         input: Int = 500, output: Int = 100) -> HistoryRequest {
        .init(id: id, at: start + 3000, model: model,
              tokens: .init(input: input, read: read, write: 0, output: output),
              start: start, end: start + 3000, ttft: 1000, timing: .reported, firstOutput: .reported,
              context: read + input + output, capacity: 200_000)
    }
    private func recorder(_ segments: [HistorySegment]) async throws -> HistoryRecorder {
        let files = HistoryMemoryFiles(), early = (monday - 60 * HistoryShard.span).historyDate, clock = now
        // Recording started long before the compared periods.
        _ = await HistoryRecorder(storage: files, clock: { early }).status()
        let recorder = HistoryRecorder(storage: files, clock: { clock })
        recorder.queue.sync {
            for s in segments { recorder.store.edit(HistoryStore.day(s.start)) { $0.segments[s.id] = s } }
        }
        return recorder
    }

    func testTokensSplitBetweenMainConversationAndSubagents() async throws {
        let start = monday + 9 * hour
        var main = segment("m", start, minutes: 30)
        main.requests["m1"] = request("m1", start, output: 400)
        var child = segment("c", start + minute, minutes: 5)
        child.parent = "m"
        child.requests["c1"] = request("c1", start + minute, output: 600)
        let week = try await recorder([main, child]).overview(.init(.week, anchor: now), now: now, calendar: calendar)
        let agents = try XCTUnwrap(week.metric(.tokens)?.groups[HistoryTokenGrouping.agent.rawValue])
        XCTAssertEqual(agents.map(\.group.kind), [.main, .subagent])
        XCTAssertEqual(agents.map(\.total), [9900, 10_100])
        XCTAssertEqual(try XCTUnwrap(week.metric(.value)?.groups[HistoryTokenGrouping.agent.rawValue]).count, 2)
        // Task time is the task's: no share for subagents, and one task.
        XCTAssertNil(week.metric(.time)?.groups[HistoryTokenGrouping.agent.rawValue])
        XCTAssertEqual(week.usage?.tasks, 1)
        XCTAssertEqual(week.usage?.runningMS, 30 * minute)
    }

    func testValueSplitsPriceCacheSavingsAndDeepSeekSpend() throws {
        let pricing = try HistoryPricing.bundled()
        func value(_ tokens: HistoryTokens, model: String = "claude-opus-5-5", provider: AgentProvider = .claude,
                   cost: Int? = nil) -> HistoryValue {
            var r = HistoryRequest(id: "r", at: monday, model: model, tokens: tokens)
            r.costNanoCNY = cost
            return pricing.value(r, provider: provider)
        }
        let input = value(.init(input: 1_000_000, read: 0, write: 0, output: 0)).total
        let read = value(.init(input: 0, read: 1_000_000, write: 0, output: 0)).total
        let output = value(.init(input: 0, read: 0, write: 0, output: 1_000_000)).total
        XCTAssertGreaterThan(input, read); XCTAssertGreaterThan(output, input); XCTAssertGreaterThan(read, 0)
        let mixed = value(.init(input: 200_000, read: 3_000_000, write: 0, output: 50_000))
        XCTAssertEqual(mixed.read, 3 * read, accuracy: 1e-9)
        XCTAssertEqual(mixed.input, 0.2 * input, accuracy: 1e-9)
        XCTAssertEqual(mixed.output, 0.05 * output, accuracy: 1e-9)
        // Savings: what the cached input would have cost at the input price.
        XCTAssertEqual(mixed.saved, 3 * (input - read), accuracy: 1e-9)
        XCTAssertEqual(mixed.shown(tokens: 3_250_000), mixed.total)

        var total = mixed
        let unknown = value(.init(input: 1000, read: 0, write: 0, output: 0), model: "unlisted-model")
        XCTAssertEqual(unknown.total, 0); XCTAssertEqual(unknown.unpriced, 1000)
        total.add(unknown)
        XCTAssertEqual(total.shown(tokens: 3_251_000), mixed.total, "Up to 2% unpriced tokens still show a value")
        XCTAssertNil(total.shown(tokens: 40_000))
        XCTAssertNil(unknown.shown(tokens: 1000))

        // A stored yuan charge alone cannot identify an unlisted model's dollar rate.
        let spend = value(.init(input: 1000, read: 0, write: 0, output: 0), model: "unlisted", provider: .deepseek,
                          cost: 2_000_000_000)
        XCTAssertEqual(spend.total, 0, accuracy: 1e-12)
        XCTAssertEqual(spend.unpriced, 1000)
        XCTAssertEqual(value(.init(input: 1000, read: 0, write: 0, output: 0), model: "unlisted", provider: .deepseek).unpriced, 1000)
        let listed = value(.init(input: 0, read: 1_000_000, write: 0, output: 0), model: "deepseek-flash", provider: .deepseek)
        let peak = DeepSeekPricing.isPeak(at: monday.historyDate) ? 2.0 : 1.0
        XCTAssertEqual(listed.read, 0.003 * peak, accuracy: 1e-12)
        XCTAssertEqual(listed.saved, (0.15 - 0.003) * peak, accuracy: 1e-12)
    }

    func testWalletChangeRepricesWarmRollupsAndTaskDetails() async throws {
        let start = monday + 3 * day + 8 * hour
        var task = segment("d", start, minutes: 20, provider: .deepseek, model: "deepseek-flash")
        for (model, cost) in [("deepseek-flash", 1_000_000_000), ("deepseek-v4-pro", 4_500_000_000)] {
            var r = request(model, start, model: model, read: 0, input: 1_000_000, output: 0)
            r.costNanoCNY = cost
            task.requests[model] = r
        }
        task.tools["t"] = .init(id: "t", name: "fetch", start: start + 5000, costNanoCNY: 5_000_000)
        let recorder = try await recorder([task])
        for currency in [DeepSeekCurrency.cny, .usd, .cny] {
            recorder.setDeepSeekCurrency(currency)
            let today = try await recorder.today(now: now, calendar: calendar)
            let stats = try await recorder.overview(.init(.week, anchor: now), now: now, calendar: calendar)
            let analytics = try await recorder.analytics(.init(.day, anchor: now), now: now, calendar: calendar)
            let expected = currency == .usd ? 0.81075 : 5.505
            let detail = try XCTUnwrap(analytics.taskPage(task.id))
            for usage in [today.usage, try XCTUnwrap(today.ended.first?.usage), try XCTUnwrap(stats.usage), detail.task.usage] {
                XCTAssertEqual(try XCTUnwrap(usage.cost), expected, accuracy: 1e-12)
                XCTAssertNil(currency == .usd ? usage.cny : usage.usd)
                XCTAssertEqual(usage.api.total, 0.81, accuracy: 1e-12)
            }
            let spend = try XCTUnwrap(stats.spending.first)
            XCTAssertEqual(spend.unit, currency == .usd ? .usd : .cny)
            XCTAssertEqual(spend.total, expected, accuracy: 1e-12)
        }
    }

    func testSearchCalledBeforeMidnightIsPaidOnTheDayOfItsResult() throws {
        var task = segment("d", monday + day, minutes: 1, provider: .deepseek, model: "deepseek-flash")
        task.tools["search"] = .init(id: "search", end: monday + day + 1000, costNanoCNY: 5_000_000)
        let data = try HistoryAnalytics(days: [.init(segments: [task.id: task])], query: .init(.day, anchor: (monday + day).historyDate),
                                        now: now, calendar: calendar, pricing: .bundled())
        XCTAssertEqual(data.dayPage().summary.usage?.cost, 0.005)
        XCTAssertEqual(data.rollup().cells.compactMap(\.usage.cost), [0.005])
    }

    func testRollupSplitsTimeAtLocalHoursAndMatchesTheDay() throws {
        var a = segment("a", monday + 9 * hour, minutes: 90)
        a.requests = ["a1": request("a1", monday + 9 * hour + 10 * minute), "a2": request("a2", monday + 10 * hour + 20 * minute)]
        var b = segment("b", monday + 10 * hour + 30 * minute, minutes: 30, project: "beta", provider: .codex, model: "gpt-6.3-astra")
        b.requests = ["b1": request("b1", monday + 10 * hour + 40 * minute, model: "gpt-6.3-astra", output: 400)]
        let data = try HistoryAnalytics(days: [HistoryDay(segments: [a.id: a, b.id: b])],
                                         query: .init(.day, anchor: monday.historyDate), now: now,
                                         calendar: calendar, pricing: .bundled())
        let rollup = data.rollup()
        let summary = try XCTUnwrap(data.dayPage().summary.usage)
        var sum = HistoryUsage()
        for cell in rollup.cells { sum.add(cell.usage) }
        XCTAssertEqual(sum.runningMS, summary.runningMS)
        XCTAssertEqual(sum.runningMS, 120 * minute)
        XCTAssertEqual(sum.tokens.total, summary.tokens.total)
        XCTAssertEqual(sum.requests, 3)
        XCTAssertEqual(sum.tasks, 2)
        XCTAssertGreaterThan(sum.api.total, 0)
        func time(_ provider: AgentProvider, _ h: Int) -> Int {
            rollup.cells.filter { $0.key.provider == provider && $0.hour == h }.reduce(0) { $0 + $1.usage.runningMS }
        }
        XCTAssertEqual(time(.claude, 9), 60 * minute)
        XCTAssertEqual(time(.claude, 10), 30 * minute)
        XCTAssertEqual(time(.codex, 10), 30 * minute)
        XCTAssertEqual(rollup.peak, 1)
        XCTAssertEqual(Set(rollup.tasks.map(\.id)), ["a", "b"])
        XCTAssertTrue(rollup.complete)
        let speeds = try XCTUnwrap(rollup.speeds[HistoryModelKey(provider: .claude, model: "claude-opus-5-5", speedMode: .standard)])
        XCTAssertEqual(speeds.map(\.hour), [9, 10].map(UInt8.init))
    }

    func testOverviewMatchesPeriodSummaryAcrossWeekMonthAndYear() async throws {
        var a = segment("a", monday + 9 * hour, minutes: 90)
        a.requests = ["a1": request("a1", monday + 9 * hour + 10 * minute), "a2": request("a2", monday + 10 * hour + 20 * minute)]
        var b = segment("b", monday + day + 14 * hour, minutes: 30, project: "beta", provider: .codex, model: "gpt-6.3-astra")
        b.requests = ["b1": request("b1", monday + day + 14 * hour + 5 * minute, model: "gpt-6.3-astra", output: 400)]
        // Runs past midnight into Thursday.
        var c = segment("c", monday + 2 * day + 23 * hour + 30 * minute, minutes: 60)
        c.requests = ["c1": request("c1", monday + 2 * day + 23 * hour + 40 * minute)]
        var d = segment("d", monday - 7 * day + 9 * hour, minutes: 60)
        d.requests = ["d1": request("d1", monday - 7 * day + 9 * hour + 5 * minute)]
        let e = segment("e", monday - 4 * day + 20 * hour, minutes: 30)
        let all = [a, b, c, d, e]
        let recorder = try await recorder(all)
        let days = HistoryDay(segments: Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) }))

        for period in [HistoryPeriod.week, .month] {
            let query = HistoryQuery(period, anchor: now)
            let overview = try await recorder.overview(query, now: now, calendar: calendar)
            let summary = try HistoryAnalytics(days: [days], query: query, now: now, calendar: calendar,
                                               pricing: .bundled()).periodPage().summary
            let usage = try XCTUnwrap(overview.usage), expected = try XCTUnwrap(summary.usage)
            XCTAssertEqual(usage.runningMS, expected.runningMS, "\(period)")
            XCTAssertEqual(usage.tokens.total, expected.tokens.total)
            XCTAssertEqual(usage.requests, expected.requests)
            XCTAssertEqual(usage.tasks, expected.tasks)
            XCTAssertEqual(usage.peak, expected.peak)
            XCTAssertEqual(overview.previous?.runningMS, summary.previous?.runningMS)
            XCTAssertEqual(overview.bins.count, summary.buckets.count)
            let time = try XCTUnwrap(overview.metric(.time))
            for (bin, bucket) in zip(time.values, summary.buckets) where bucket.usage != nil {
                XCTAssertEqual(bin ?? 0, Double(bucket.usage?.runningMS ?? 0), "\(period)")
            }
            XCTAssertEqual(time.total, Double(expected.runningMS))
        }

        let week = try await recorder.overview(.init(.week, anchor: now), now: now, calendar: calendar)
        XCTAssertEqual(week.usage?.runningMS, 180 * minute)
        XCTAssertEqual(week.usage?.tasks, 4, "A task counts once on each day it ran")
        XCTAssertEqual(week.previous?.runningMS, 60 * minute, "The seven days before, up to this time")
        let time = try XCTUnwrap(week.metric(.time))
        XCTAssertEqual(time.previous, Double(60 * minute))
        XCTAssertEqual(time.heat.count, 168)
        XCTAssertEqual(time.heat[9], Double(60 * minute), "Monday 09:00")
        XCTAssertEqual(time.heat[10], Double(30 * minute))
        XCTAssertEqual(time.heat[2 * 24 + 23], Double(30 * minute), "Wednesday 23:00")
        XCTAssertEqual(time.heat[3 * 24], Double(30 * minute), "Thursday 00:00")
        let projects = try XCTUnwrap(time.groups[HistoryTokenGrouping.project.rawValue])
        XCTAssertEqual(projects.map(\.group.name), ["alpha", "beta"])
        XCTAssertEqual(projects.map(\.total), [Double(150 * minute), Double(30 * minute)])
        let services = try XCTUnwrap(time.groups[HistoryTokenGrouping.service.rawValue])
        XCTAssertEqual(Set(services.map(\.group.provider)), [.claude, .codex])
        XCTAssertEqual(week.projects.map(\.project), ["alpha", "beta"])
        XCTAssertEqual(week.models.map(\.model).sorted(), ["claude-opus-5-5", "gpt-6.3-astra"])
        let value = try XCTUnwrap(week.metric(.value))
        XCTAssertEqual(try XCTUnwrap(value.total), try XCTUnwrap(week.usage?.apiDollars), accuracy: 1e-9)

        // The calendar covers 53 weeks; the last seven days are framed.
        let activity = week.activity
        XCTAssertEqual(activity.days.count, 371)
        XCTAssertEqual(activity.activeDays, 6)
        XCTAssertEqual(activity.highlight, [monday - 3 * day, monday + 4 * day])

        let year = try await recorder.overview(.init(.year, anchor: now), now: now, calendar: calendar)
        XCTAssertEqual(year.bins.count, 12)
        XCTAssertNil(year.activity.highlight)
        XCTAssertEqual(year.metric(.time)?.values[11], Double(270 * minute))
        XCTAssertEqual(year.usage?.runningMS, 270 * minute)

        // Filters narrow every figure.
        var beta = HistoryQuery(.week, anchor: now)
        beta.project = "beta"
        let filtered = try await recorder.overview(beta, now: now, calendar: calendar)
        XCTAssertEqual(filtered.usage?.runningMS, 30 * minute)
        XCTAssertEqual(filtered.models.map(\.model), ["gpt-6.3-astra"])
        XCTAssertTrue(filtered.quota.isEmpty)
    }

    func testStatsSpeedCountsImportedAndLiveRepliesAlike() async throws {
        func reply(_ id: String, _ start: Int, output: Int, imported: Bool) -> HistoryRequest {
            var r = request(id, start, output: output)
            if imported { r.imported = true; r.ttft = nil; r.firstOutput = .unavailable }
            return r
        }
        var past = segment("past", monday - 7 * day + 9 * hour, minutes: 60)
        past.requests = ["p1": reply("p1", monday - 7 * day + 9 * hour + 5 * minute, output: 150, imported: true)]
        var old = segment("old", monday + 9 * hour, minutes: 60)
        old.requests = ["o1": reply("o1", monday + 9 * hour + 5 * minute, output: 150, imported: true)]
        var live = segment("live", monday + day + 9 * hour, minutes: 60)
        live.requests = ["l1": reply("l1", monday + day + 9 * hour + 5 * minute, output: 300, imported: false),
                         "l2": reply("l2", monday + day + 9 * hour + 9 * minute, output: 300, imported: false)]
        let recorder = try await recorder([past, old, live])
        let week = try await recorder.overview(.init(.week, anchor: now), now: now, calendar: calendar)
        let model = try XCTUnwrap(week.models.first { $0.model == "claude-opus-5-5" })
        // An imported reply has no first-token time but counts toward speed like a live one.
        XCTAssertEqual(model.speed?.samples, 3)
        XCTAssertEqual(model.speed?.median, 100)
        XCTAssertEqual(model.ttft?.samples, 2)
        XCTAssertEqual(model.byDate[3]?.median, 50)
        XCTAssertEqual(model.byDate[4]?.median, 100)
        XCTAssertNil(model.ttftByDate[3])
        XCTAssertEqual(model.ttftByDate[4]?.median, 1000)
        XCTAssertEqual(model.previous?.median, 50)
    }

    func testBusyModelKeepsItsRequestCountAndOneAnswer() throws {
        // 2,000 replies in one day are thinned for the store, each kept one
        // standing for several; two replies the day before weigh as two.
        var busy = segment("busy", monday + day, minutes: 600)
        for i in 0..<2000 {
            busy.requests["r\(i)"] = request("r\(i)", monday + day + i * 17_000, output: i < 1500 ? 300 : 600)
        }
        var quiet = segment("quiet", monday, minutes: 60)
        quiet.requests = ["q1": request("q1", monday + minute, output: 30), "q2": request("q2", monday + 5 * minute, output: 30)]
        let records = [HistoryDay(segments: ["busy": busy, "quiet": quiet])]
        func overview() throws -> HistoryOverview {
            try .make(days: records, query: .init(.week, anchor: now), now: now, calendar: calendar, pricing: .bundled())
        }
        let kept = try HistoryAnalytics(days: records, query: .init(.day, anchor: (monday + day).historyDate), now: now,
                                        calendar: calendar, pricing: .bundled()).rollup().speeds.values.first
        XCTAssertLessThanOrEqual(kept?.count ?? .max, 512)
        let model = try XCTUnwrap(overview().models.first)
        XCTAssertEqual(model.speed?.samples, 2002)
        XCTAssertEqual(model.speed?.median, 100)
        XCTAssertEqual(model.speed?.high, 200)
        XCTAssertEqual(model.byDate.compactMap { $0?.samples }, [2, 2000])
        // The same records always give the same numbers.
        for _ in 0..<3 {
            let again = try XCTUnwrap(overview().models.first)
            XCTAssertEqual(again.speed?.median, model.speed?.median)
            XCTAssertEqual(again.byHour.map { $0?.median }, model.byHour.map { $0?.median })
        }
        var rare = segment("rare", monday + day, minutes: 1, project: "small")
        rare.requests["only"] = request("only", rare.start, output: 30)
        var sameDay = records[0]
        sameDay.segments[rare.id] = rare
        let filtered = try HistoryOverview.make(days: [sameDay], query: .init(.week, anchor: now, project: rare.project),
                                                now: now, calendar: calendar, pricing: .bundled())
        XCTAssertEqual(filtered.models.first?.speed?.samples, 1)
        XCTAssertEqual(filtered.models.first?.speed?.median, 10)
        XCTAssertEqual(filtered.models.first?.ttft?.samples, 1)

        // Equal weights interpolate as plain percentiles do.
        let band = try XCTUnwrap(HistoryBand([(10, 1), (20, 1), (30, 1), (40, 1), (50, 1)]))
        XCTAssertEqual([band.low, band.median, band.high], [14, 30, 46])
        XCTAssertNil(HistoryBand([]))
    }

    func testComparisonEndsAtTheSameMillisecondAndCountsPartialLocalDays() async throws {
        let clock = now.addingTimeInterval(300.123)
        let cutoff = clock.historyMS - 7 * day
        var past = segment("past", cutoff - 5 * minute, minutes: 60)
        past.requests = ["in": request("in", cutoff - 3001, output: 30), "out": request("out", cutoff - 3000, output: 300)]
        var present = segment("present", clock.historyMS - 5 * minute, minutes: 5)
        present.requests["now"] = request("now", present.start, output: 30)
        let recorder = try await recorder([past, present])
        let week = try await recorder.overview(.init(.week, anchor: clock), now: clock, calendar: calendar)
        XCTAssertEqual(week.previous?.runningMS, 5 * minute)
        XCTAssertEqual(week.previous?.tokens.total, week.usage?.tokens.total)
        XCTAssertEqual(week.models.first?.previous?.median, 10)
        XCTAssertTrue(week.activity.days.contains(60 * minute))
        let second = calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 12, minute: 5))!
        let previous = calendar.date(byAdding: .month, value: -1, to: second)!
        var readings: [HistoryQuota] = []
        for end in [previous, second] {
            for (offset, used) in [(-10, 0), (-1, 2), (5, 6)] {
                readings.append(.init(provider: .claude, scope: "a", window: "w", minutes: 10080,
                                      reset: end.historyMS + day, at: end.historyMS + offset * minute, used: Double(used)))
            }
        }
        let month = try HistoryOverview.make(days: [.init(quota: readings)], query: .init(.month, anchor: second),
                                             now: second, calendar: calendar, pricing: .bundled())
        XCTAssertEqual(month.quota.first?.total, 7)
        XCTAssertEqual(month.quota.first?.previous, 7)
    }

    func testWarmComparisonsReadOnlyTheCutoffDay() async throws {
        var utc = calendar
        utc.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let files = HistoryMemoryFiles(), clock = now, early = now.addingTimeInterval(-700 * 86400)
        _ = await HistoryRecorder(storage: files, clock: { early }).status()
        let writer = HistoryRecorder(storage: files, clock: { clock })
        try writer.queue.sync {
            let key = try XCTUnwrap(writer.store.key)
            for offset in [0, 1, 2, 3, 7, 8, 10, 20, 30, 40, 70, 180, 330, 364] {
                let start = HistoryStore.day(clock.historyMS) - offset * day
                let task = segment(key.digest("session", String(offset)), start + hour, minutes: 10)
                writer.store.edit(start) { $0.segments[task.id] = task }
            }
        }
        await writer.flush()
        let reader = HistoryRecorder(storage: files, clock: { clock })
        for period in [HistoryPeriod.week, .month, .year] {
            let query = HistoryQuery(period, anchor: clock)
            let cold = try await reader.overview(query, now: clock, calendar: utc)
            let reads = files.shardReads
            let warm = try await reader.overview(query, now: clock.addingTimeInterval(15), calendar: utc)
            XCTAssertGreaterThan(reads, 3)
            XCTAssertLessThanOrEqual(files.shardReads - reads, 1)
            XCTAssertEqual(cold.usage?.runningMS, warm.usage?.runningMS)
        }
    }

    func testSpeedAndFirstOutputFollowFolderAndHost() async throws {
        var segments = [HistorySegment]()
        for (id, folder, host, speed) in [("a", "alpha", "remote", 30), ("b", "beta", "remote", 60), ("c", "alpha", "", 180)] {
            for offset in [0, -7] {
                let key = id + String(offset)
                var s = segment(key, monday + offset * day + 9 * hour, minutes: 30, project: folder)
                if !host.isEmpty { s.host = host; s.transport = .ssh }
                for (n, mode) in [HistorySpeed.standard, .fast, .ultrafast].enumerated() {
                    var r = request(key + String(n), s.start + n * minute, output: (speed + n) * 3)
                    r.speed = mode
                    r.ttft = speed + n
                    s.requests[r.id] = r
                }
                segments.append(s)
            }
        }
        let recorder = try await recorder(segments)
        var query = HistoryQuery(.week, anchor: now, project: "alpha")
        for (folder, host, expected) in [("alpha", "remote", 30), ("", "remote", 45), ("alpha", "", 180)] {
            query.host = host.isEmpty ? nil : host
            query.project = folder.isEmpty ? nil : folder
            query.hideProjectNames = folder.isEmpty
            let week = try await recorder.overview(query, now: now, calendar: calendar)
            XCTAssertEqual(week.models.count, 3)
            if query.hideProjectNames { XCTAssertTrue(week.folders.isEmpty && week.projects.isEmpty) }
            for model in week.models {
                let speed = Double(expected + model.speedMode.rawValue - 1)
                XCTAssertEqual(model.speed?.median, speed)
                XCTAssertEqual(model.ttft?.median, speed)
                XCTAssertEqual(model.previous?.median, speed)
                XCTAssertEqual(model.byDate.compactMap { $0?.median }, [speed])
                XCTAssertEqual(model.ttftByHour[9]?.median, speed)
            }
        }
        XCTAssertEqual(MemoryLayout<HistorySpeedSample>.stride, 16)
    }

    func testOverviewHighlightsMatchThePeriodSummary() async throws {
        // Twice last week's tokens and time.
        var past = segment("past", monday - 7 * day + 9 * hour, minutes: 60)
        past.requests = ["p1": request("p1", monday - 7 * day + 9 * hour + 5 * minute, read: 20000)]
        var a = segment("a", monday + 9 * hour, minutes: 60)
        a.requests = ["a1": request("a1", monday + 9 * hour + 5 * minute, read: 20000)]
        var b = segment("b", monday + day + 9 * hour, minutes: 60)
        b.requests = ["b1": request("b1", monday + day + 9 * hour + 5 * minute, read: 20000)]
        // Tuesday's five-hour window rises to 100%; Wednesday's starts full and
        // does not count again.
        func reading(_ at: Int, used: Double, reset: Int) -> HistoryQuota {
            .init(provider: .claude, scope: "a", window: "five_hour", minutes: 300, reset: reset, at: at, used: used)
        }
        let tuesday = monday + day, wednesday = monday + 2 * day
        var readings = (0...4).map { reading(tuesday + 9 * hour + $0 * 15 * minute, used: Double(20 + 20 * $0), reset: tuesday + 13 * hour) }
        readings += (0...2).map { reading(wednesday + 9 * hour + $0 * 15 * minute, used: 100, reset: wednesday + 12 * hour) }
        // Readings count only for verified accounts, so this builds the
        // rollups straight from the records.
        let records = [HistoryDay(segments: Dictionary(uniqueKeysWithValues: [past, a, b].map { ($0.id, $0) }), quota: readings)]
        func overview(_ change: (inout HistoryQuery) -> Void = { _ in }) throws -> HistoryOverview {
            var query = HistoryQuery(.week, anchor: now)
            change(&query)
            return try HistoryOverview.make(days: records, query: query, now: now, calendar: calendar, pricing: .bundled())
        }
        let week = try overview()
        let summary = try HistoryAnalytics(days: records, query: .init(.week, anchor: now), now: now, calendar: calendar,
                                           pricing: .bundled()).periodPage()
        XCTAssertEqual(week.insights.map(\.kind), [.exhausted, .tokens, .time])
        XCTAssertEqual(week.insights.map(\.text), summary.insights.map(\.text))
        let full = try XCTUnwrap(week.insights.first)
        XCTAssertEqual(full.windowMinutes, 300)
        XCTAssertEqual(full.count, 1)
        XCTAssertEqual(full.provider, .claude)
        XCTAssertEqual(week.insights[1].changePercent ?? 0, 100, accuracy: 1e-6)

        // Quota follows the account: a folder or another service has no such line.
        XCTAssertFalse(try overview { $0.project = "alpha" }.insights.contains { $0.kind == .exhausted })
        XCTAssertFalse(try overview { $0.provider = .codex }.insights.contains { $0.kind == .exhausted })
        XCTAssertEqual(try overview { $0.provider = .claude }.insights.first?.kind, .exhausted)
    }

    func testFirstQuotaRiseOfADayCountsTheEveningBefore() async throws {
        // In UTC the evening before is another stored day. This Mac's last
        // point is used at 23:50 and reported at 00:05; the next one, at
        // 02:05, comes from another device.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let midnight = HistoryStore.day(now.historyMS)
        let uses = (1...4).map { midnight - $0 * hour + 50 * minute }.sorted()
        var evening = segment("evening", uses[0] - minute, minutes: 200)
        for at in uses {
            evening.requests[String(at)] = .init(id: String(at), at: at, model: "claude-opus-5-5",
                                                 tokens: .init(input: 0, read: 0, write: 0, output: 1000))
        }
        let recorder = try await recorder([evening])
        recorder.bind(.claude, home: URL(fileURLWithPath: "/sample")).quota(
            .init(buckets: [], capturedAt: now, accountScope: "demo", resetCredits: nil))
        recorder.queue.sync {
            let scope = recorder.verifiedAccount(.claude)!.scope
            for at in stride(from: midnight - 4 * hour, through: midnight + 3 * hour, by: 5 * minute) {
                let used = uses.filter { $0 + 15 * minute <= at }.count + (at >= midnight + 125 * minute ? 1 : 0)
                recorder.store.edit(HistoryStore.day(at)) {
                    $0.quota.append(.init(provider: .claude, scope: scope, window: "w", minutes: 10080,
                                          reset: midnight + 3 * day, at: at, used: Double(used)))
                }
            }
        }
        let week = try await recorder.overview(.init(.week, anchor: now), now: now, calendar: utc)
        let series = try XCTUnwrap(week.quota.first)
        let today = try XCTUnwrap(week.bins.firstIndex { $0.start == midnight })
        XCTAssertEqual(series.values[today - 1], 3)
        XCTAssertEqual(try XCTUnwrap(series.locals[today - 1]), 3, accuracy: 0.01)
        XCTAssertEqual(series.values[today], 2)
        XCTAssertEqual(try XCTUnwrap(series.locals[today]), 1, accuracy: 0.01)
    }

    func testNightsWithoutReadingsAreDividedAtMidnight() async throws {
        // The lid closes at 22:00 and opens at 03:00, that night or two days
        // later. The server used a point at 23:30 and two at 01:30 before the
        // lid opened, and another device used one. No task ran across midnight.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let midnight = HistoryStore.day(now.historyMS)
        for away in [0, 2] {
            let first = midnight - away * day, asleep = Double(5 + 24 * away)
            var evening = segment("evening", first - 6 * hour, minutes: 5 * 60 + 40), night = segment("night", midnight + hour, minutes: 60)
            for at in [-5 * hour, -4 * hour, -3 * hour, -30 * minute] {
                evening.requests[String(at)] = .init(id: String(at), at: first + at, model: "claude-opus-5-5",
                                                     tokens: .init(input: 0, read: 0, write: 0, output: 1000))
            }
            night.requests["night"] = .init(id: "night", at: midnight + 90 * minute, model: "claude-opus-5-5",
                                            tokens: .init(input: 0, read: 0, write: 0, output: 2000))
            let recorder = try await recorder([evening, night])
            recorder.bind(.claude, home: URL(fileURLWithPath: "/sample")).quota(
                .init(buckets: [], capturedAt: now, accountScope: "demo", resetCredits: nil))
            let scope = recorder.queue.sync { recorder.verifiedAccount(.claude)!.scope }
            func read(_ at: Int, _ used: Int) {
                recorder.queue.sync {
                    recorder.store.edit(HistoryStore.day(at)) {
                        $0.quota.append(.init(provider: .claude, scope: scope, window: "w", minutes: 10080,
                                              reset: midnight + 3 * day, at: at, used: Double(used)))
                    }
                }
            }
            for at in stride(from: -6 * hour, through: -2 * hour, by: 5 * minute) { read(first + at, [-5, -4, -3].filter { $0 * hour < at }.count) }
            func series() async throws -> (all: [Double?], local: [Double?]) {
                let week = try await recorder.overview(.init(.week, anchor: now), now: now, calendar: utc)
                let today = try XCTUnwrap(week.bins.firstIndex { $0.start == midnight }), days = today - 1 - away...today
                let series = try XCTUnwrap(week.quota.first)
                return (Array(series.values[days]), Array(series.locals[days]))
            }
            let before = try await series()
            XCTAssertEqual(before.all.first, 3)
            // Days that were already shown take their part when the lid opens.
            read(midnight + 3 * hour, 7)
            let after = try await series()
            let mine = [4.0] + Array(repeating: 0, count: away) + [2]
            let others = [2 / asleep] + Array(repeating: 24 / asleep, count: away) + [3 / asleep]
            for i in mine.indices {
                XCTAssertEqual(try XCTUnwrap(after.local[i]), mine[i], accuracy: 0.01)
                XCTAssertEqual(try XCTUnwrap(after.all[i]), mine[i] + others[i], accuracy: 0.01)
            }
        }
    }

    /// It takes weeks of readings to tell what a point is worth. Every page
    /// uses the same estimate, so a task has one share wherever it is shown.
    func testATaskHasOneShareOnEveryPage() async throws {
        let recorder = try await recorder([]), today = monday + 3 * day
        func points(_ now: Date) async throws -> [HistoryQuotaMeter: HistoryQuotaPoint] {
            try await recorder.today(now: now, calendar: calendar).points
        }
        let unknown = try await points(now)
        XCTAssertTrue(unknown.isEmpty, "There is no account yet")
        recorder.bind(.claude, home: URL(fileURLWithPath: "/sample")).quota(
            .init(buckets: [], capturedAt: now, accountScope: "demo", resetCredits: nil))
        let scope = recorder.queue.sync { recorder.verifiedAccount(.claude)!.scope }
        // A point every quarter hour. Opus input costs $4 per million tokens.
        func use(_ id: String, _ start: Int, points: Int, dollars: Double, reset: Int) {
            var s = segment(id, start, minutes: 15 * points)
            for i in 0...points {
                let at = start + 15 * i * minute
                recorder.queue.sync {
                    recorder.store.edit(HistoryStore.day(at)) {
                        $0.quota.append(.init(provider: .claude, scope: scope, window: "w", minutes: 10080, reset: reset,
                                              at: at, used: Double(i), rollout: true))
                    }
                }
                guard i > 1 else { continue }
                s.requests[id + String(i)] = .init(id: id + String(i), at: at, model: s.model,
                                                   tokens: .init(input: Int(dollars * 250_000), read: 0, write: 0, output: 0), scope: scope)
            }
            recorder.queue.sync { recorder.store.edit(HistoryStore.day(start)) { $0.segments[id] = s } }
        }
        use("then", monday - 14 * day, points: 20, dollars: 1, reset: monday - 7 * day)
        // Another device uses more than half of each of today's points, so
        // today alone would make a point worth $0.4 and the share 2 %.
        use("task", today + 9 * hour, points: 3, dollars: 0.4, reset: monday + 7 * day)
        var open = segment("open", now.historyMS - 20 * minute, minutes: 20)
        open.marks.removeLast()
        open.tools["call"] = .init(id: "call", name: "Read", start: now.historyMS)
        open.requests["open"] = .init(id: "open", at: now.historyMS - 10 * minute, model: open.model,
                                      tokens: .init(input: 50_000, read: 0, write: 0, output: 0), scope: scope)
        recorder.queue.sync { recorder.store.edit(HistoryStore.day(open.start)) { $0.segments["open"] = open } }

        func shares(_ now: Date) async throws -> [Double] {
            let list = try await recorder.taskIndex(.init(), now: now, calendar: calendar)
            let page = try await recorder.analytics(.init(.day, anchor: now), now: now, calendar: calendar, shared: true).taskPage("task")
            let detail = try await recorder.taskAnalytics("task", query: .init(.day, anchor: now), now: now, calendar: calendar)
            let overview = try await recorder.today(now: now, calendar: calendar)
            let week = try await recorder.overview(.init(.week, anchor: now), now: now, calendar: calendar)
            return [try XCTUnwrap(list.rows.first { $0.id == "task" }?.usage.estimatedPoints), try XCTUnwrap(page?.task.usage.estimatedPoints),
                    try XCTUnwrap(detail.taskPage("task")?.task.usage.estimatedPoints),
                    try XCTUnwrap(overview.ended.first { $0.id == "task" }?.usage.estimatedPoints),
                    try XCTUnwrap(week.quota.first?.locals.compactMap { $0 }.last)]
        }
        for share in try await shares(now) { XCTAssertEqual(share, 0.8, accuracy: 0.001) }
        // A running task's page is read without the meter's weeks.
        let known = try await points(now)
        XCTAssertEqual(known, [.claude: .init(scope: scope, dollars: 1)])
        let meter = try await recorder.today(now: now, calendar: calendar).quota
        XCTAssertEqual(meter, [.claude: 3])
        func running(_ points: [HistoryQuotaMeter: HistoryQuotaPoint]) async throws -> Double? {
            try await recorder.liveTasks(["open"], points: points, now: now, calendar: calendar).pages["open"]?.live?.turn.estimatedPoints
        }
        let share = try await running(known), without = try await running([:])
        XCTAssertEqual(try XCTUnwrap(share), 0.2, accuracy: 0.001)
        XCTAssertNil(without)
        let other = try await running([.claude: .init(scope: "other", dollars: 1)])
        XCTAssertNil(other, "The point belongs to another account")

        var window = HistoryTaskQuery()
        window.range = .span(today + 9 * hour + 30 * minute, today + 9 * hour + 45 * minute)
        let clipped = try await recorder.taskIndex(window, now: now, calendar: calendar)
        XCTAssertEqual(try XCTUnwrap(clipped.usage.estimatedPoints), 0.4, accuracy: 0.001)

        // Refresh the open page before a list can renew the shared estimate.
        let query = HistoryQuery(.day, anchor: now)
        let initial = try await recorder.taskAnalytics("open", query: query, now: now, calendar: calendar)
        let context = HistoryRollupCache.Context(await recorder.currentEpoch(), calendar: calendar, pricing: initial.pricing)
        use("since", monday - 7 * day, points: 20, dollars: 1.6, reset: monday)
        let cached = try await recorder.taskAnalytics("open", query: query, now: now + 3_000, calendar: calendar, previous: initial)
        XCTAssertEqual(recorder.rollupCache.prices(context)?.at, now.historyMS)
        XCTAssertEqual(cached.taskPage("open")?.live?.turn.estimatedPoints, share)
        let soon = try await points(now + 3_000)
        XCTAssertEqual(soon, known)

        let refreshed = try await recorder.taskAnalytics("open", query: query, now: now + 3_700, calendar: calendar, previous: cached)
        let list = try await recorder.taskIndex(.init(), now: now + 3_700, calendar: calendar)
        let listed = try XCTUnwrap(list.running.first { $0.id == "open" }?.usage.estimatedPoints)
        XCTAssertEqual(listed, 0.125, accuracy: 0.001)
        XCTAssertEqual(refreshed.taskPage("open")?.live?.turn.estimatedPoints, listed)
        let later = try await points(now + 3_700)
        XCTAssertEqual(try XCTUnwrap(later[.claude]?.dollars), 1.6, accuracy: 0.001)
        for share in try await shares(now + 3_700) { XCTAssertEqual(share, 0.5, accuracy: 0.001) }

        let at = today + 9 * hour + 50 * minute
        var unpriced = segment("unknown", at, minutes: 2)
        unpriced.requests["u"] = request("u", at, model: "unlisted")
        unpriced.requests["u"]?.scope = scope
        recorder.queue.sync {
            recorder.store.edit(HistoryStore.day(at)) {
                $0.segments[unpriced.id] = unpriced
                $0.quota.append(.init(provider: .claude, scope: scope, window: "w", minutes: 10080,
                                      reset: monday + 7 * day, at: at + 5 * minute, used: 6, rollout: true))
            }
        }
        let mixed = try await recorder.overview(.init(.week, anchor: now), now: now, calendar: calendar)
        let series = try XCTUnwrap(mixed.quota.first)
        XCTAssertEqual(series.total, 6)
        XCTAssertEqual(try XCTUnwrap(series.local), 0.5, accuracy: 0.001)
        XCTAssertEqual(series.undivided, 3)
        XCTAssertEqual(series.undividedValues?.compactMap { $0 }, [3])
        XCTAssertEqual(series.locals.last ?? nil, series.local)
    }

    func testTaskShareFollowsEachWeeklyWindowAcrossAReset() async throws {
        let recorder = try await recorder([]), reset = monday + 3 * day + 4 * hour
        recorder.bind(.claude, home: URL(fileURLWithPath: "/sample")).quota(
            .init(buckets: [], capturedAt: now, accountScope: "demo", resetCredits: nil))
        let scope = recorder.queue.sync { recorder.verifiedAccount(.claude)!.scope }
        let start = reset - 6 * hour
        recorder.queue.sync {
            recorder.store.edit(HistoryStore.day(now.historyMS)) { $0.gaps = [:] }
            for window in 0...1 {
                let from = window == 0 ? start : reset
                for i in 0...20 {
                    let at = from + 15 * i * minute
                    let base = HistoryStore.day(at)
                    recorder.store.edit(base) { part in
                        part.quota.append(.init(provider: .claude, scope: scope, window: "week", minutes: 10080,
                                                reset: reset + window * 7 * day, at: at, used: Double(i), rollout: true))
                        if part.segments["task"] == nil {
                            part.segments["task"] = HistorySegment(id: "task", session: "task", provider: .claude,
                                model: "claude-opus-5-5", start: max(start, base), last: at, partial: false,
                                marks: start >= base ? [.init(at: start, state: .running)] : [])
                        }
                        part.segments["task"]?.last = at
                        guard i > 1 else { return }
                        let id = String(at)
                        part.segments["task"]?.requests[id] = .init(id: id, at: at, model: "claude-opus-5-5",
                            tokens: .init(input: (window + 1) * 250_000, read: 0, write: 0, output: 0), scope: scope)
                    }
                }
            }
        }
        var filter = HistoryTaskQuery()
        filter.sort = .tokens
        let list = try await recorder.taskIndex(filter, now: now, calendar: calendar)
        let row = try XCTUnwrap(list.rows.first)
        let query = filter.dayQuery(row.day, through: row.last, calendar: calendar)
        let old = try await recorder.analytics(query, now: now, calendar: calendar, shared: true)
        let data = try await recorder.taskAnalytics(row.id, query: query, now: now, calendar: calendar)
        let today = try await recorder.today(now: now, calendar: calendar)
        let live = try await recorder.liveTasks([row.id], points: today.points, now: now, calendar: calendar)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let page = try XCTUnwrap(data.taskPage(row.id))
        XCTAssertEqual(try encoder.encode(page), try encoder.encode(XCTUnwrap(old.taskPage(row.id))))
        XCTAssertEqual(try XCTUnwrap(row.usage.estimatedPoints), 38, accuracy: 0.001)
        XCTAssertEqual(page.task.usage.estimatedPoints, row.usage.estimatedPoints)
        XCTAssertEqual(live.pages[row.id]?.live?.turn.estimatedPoints, row.usage.estimatedPoints)
        recorder.queue.sync { recorder.store.edit(HistoryStore.day(now.historyMS)) { $0.segments["task"]?.last = now.historyMS - 1 } }
        let refreshed = try await recorder.taskAnalytics(row.id, query: query, now: now, calendar: calendar, previous: data)
        XCTAssertEqual(refreshed.taskPage(row.id)?.task.usage.estimatedPoints, row.usage.estimatedPoints)
    }

    /// A task can take from both of Antigravity's quotas. Each share counts
    /// against its own weekly limit and they are never added up.
    func testATaskCanTakeFromTwoQuotas() async throws {
        let recorder = try await recorder([]), today = monday + 3 * day
        recorder.bind(.antigravity, home: URL(fileURLWithPath: "/sample")).quota(
            .init(buckets: [], capturedAt: now, accountScope: "demo", resetCredits: nil))
        let scope = recorder.queue.sync { recorder.verifiedAccount(.antigravity)!.scope }
        let gemini = HistoryQuotaMeter(.antigravity, group: "gemini"), other = HistoryQuotaMeter(.antigravity, group: "3p")
        XCTAssertEqual(gemini.name, "Antigravity · Gemini")
        XCTAssertNotEqual(gemini.phrase, gemini.name, "Within a sentence the quota stands in brackets")
        XCTAssertEqual(HistoryQuotaMeter(.codex, group: nil).phrase, AgentProvider.codex.displayName)
        // Neon input costs $3 per million tokens and Opus $4. A point of the
        // first quota is worth $0.6 and one of the second $1.
        func use(_ id: String, _ start: Int, _ counts: [(meter: HistoryQuotaMeter, points: Int)], reset: Int) {
            var s = segment(id, start, minutes: 15 * 20, provider: .antigravity, model: "gemini-4-neon")
            for (meter, points) in counts {
                for i in 0...points {
                    let at = start + 15 * i * minute, model = meter == gemini ? "gemini-4-neon" : "claude-opus-5-5"
                    recorder.queue.sync {
                        recorder.store.edit(HistoryStore.day(at)) {
                            $0.quota.append(.init(provider: .antigravity, scope: scope, window: "w" + meter.group!, minutes: 10080, reset: reset,
                                                  at: at, used: Double(i), group: meter.group, rollout: true))
                        }
                    }
                    guard i > 0 else { continue }
                    let key = id + meter.group! + String(i)
                    s.requests[key] = .init(id: key, at: at, model: model,
                                            tokens: .init(input: meter == gemini ? 200_000 : 250_000, read: 0, write: 0, output: 0), scope: scope)
                }
            }
            recorder.queue.sync { recorder.store.edit(HistoryStore.day(start)) { $0.segments[id] = s } }
        }
        use("then", monday - 14 * day, [(gemini, 20), (other, 20)], reset: monday - 7 * day)
        use("task", today + 6 * hour, [(gemini, 3), (other, 5)], reset: monday + 7 * day)

        let page = try await recorder.today(now: now, calendar: calendar)
        XCTAssertEqual(Set(page.points.keys), [gemini, other])
        XCTAssertEqual(try XCTUnwrap(page.points[gemini]?.dollars), 0.6, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(page.points[other]?.dollars), 1, accuracy: 0.001)
        XCTAssertEqual(page.quota, [gemini: 3, other: 5])
        let list = try await recorder.taskIndex(.init(), now: now, calendar: calendar)
        for usage in [page.ended.first?.usage, list.rows.first { $0.id == "task" }?.usage] {
            let parts = Dictionary(uniqueKeysWithValues: try XCTUnwrap(usage).share.parts.map { ($0.group, $0.points) })
            XCTAssertEqual(parts.count, 2)
            XCTAssertEqual(try XCTUnwrap(parts["gemini"]), 3, accuracy: 0.001)
            XCTAssertEqual(try XCTUnwrap(parts["3p"]), 5, accuracy: 0.001)
            // Where one number fits, it is the larger share.
            XCTAssertEqual(try XCTUnwrap(usage?.estimatedPoints), 5, accuracy: 0.001)
        }
        let week = try await recorder.overview(.init(.week, anchor: now), now: now, calendar: calendar)
        XCTAssertEqual(week.quota.map(\.meter), [gemini, other])
        XCTAssertEqual(try week.quota.map { try XCTUnwrap($0.locals.compactMap { $0 }.last) }, [3, 5])
        // Alone, the service shows both. Beside another, the one used most.
        XCTAssertEqual(HistoryQuotaSeries.summary(week.quota).map(\.meter), [gemini, other])
        let codex = HistoryQuotaSeries(provider: .codex, total: nil, previous: nil, local: nil, values: [], locals: [], heat: [], partial: true)
        XCTAssertEqual(HistoryQuotaSeries.summary(week.quota + [codex]).map(\.meter), [.codex, other])
    }

    func testSharesOfTwoQuotasStayApart() throws {
        var total = HistoryShare()
        total.add(.init(points: 2, tokens: 100, group: "gemini"))
        total.add(.init(points: 1, tokens: 50, group: "3p"))
        var more = HistoryShare(points: 4, tokens: 100, group: "3p")
        more.add(.init(points: 1, tokens: 10, group: "gemini"))
        total.add(more)
        XCTAssertEqual(total.parts, [.init(points: 3, tokens: 110, group: "gemini"), .init(points: 5, tokens: 150, group: "3p")])
        XCTAssertEqual(total.shown, 5)
        // Too many unpriced tokens hide only their own quota's share.
        total.add(.init(tokens: 50, unpriced: 50, group: "3p"))
        XCTAssertEqual(total.shown, 3)
        XCTAssertEqual(try JSONDecoder().decode(HistoryShare.self, from: JSONEncoder().encode(total)), total)
    }

    func testTheCacheCardFollowsItsFilters() async throws {
        var a = segment("a", monday + 9 * hour, minutes: 30)
        a.compactions = (1...4).map { .init(at: a.start + $0 * minute, trigger: .automatic, before: 150_000, after: 20_000) }
        a.compactions.append(.init(at: a.start, trigger: .manual, before: 150_000, after: 20_000))
        a.requests["a"] = request("a", a.start)
        // The cache ran out twice in this folder.
        var b = segment("b", monday + 12 * hour, minutes: 300, project: "beta")
        for i in 0..<3 {
            b.requests["b\(i)"] = .init(id: "b\(i)", at: b.start + i * 2 * hour, model: b.model,
                                        tokens: .init(input: 100, read: i == 0 ? 0 : 500, write: 40_000, output: 100))
        }
        var c = segment("c", monday + 10 * hour, minutes: 30, project: "beta", provider: .codex, model: "gpt-6.3-astra")
        c.requests["c"] = request("c", c.start, model: "gpt-6.3-astra")
        let recorder = try await recorder([a, b, c])
        func card(_ provider: AgentProvider? = nil, _ project: String? = nil) async throws -> [String] {
            let query = HistoryQuery(.week, anchor: now, provider: provider, project: project)
            guard let cache = try await recorder.overview(query, now: now, calendar: calendar).cache else { return [] }
            return [cache.topProject ?? "", String(cache.topCount ?? 0), String(cache.automatic), String(cache.rewrites), String(cache.eligible)]
        }
        var found = try await card()
        XCTAssertEqual(found, ["alpha", "4", "4", "2", "5"])
        found = try await card(nil, "alpha"); XCTAssertEqual(found, ["alpha", "4", "4", "0", "1"])
        found = try await card(nil, "beta"); XCTAssertEqual(found, ["", "0", "0", "2", "4"])
        found = try await card(.codex); XCTAssertEqual(found, ["", "0", "0", "0", "1"])
        found = try await card(.claude, "beta"); XCTAssertEqual(found, ["", "0", "0", "2", "3"])
        found = try await card(.deepseek); XCTAssertEqual(found, [])
    }

    func testAFolderWithUnpricedUsageHasNoShareLikeItsTasks() async throws {
        let recorder = try await recorder([]), start = monday + 9 * hour
        recorder.bind(.claude, home: URL(fileURLWithPath: "/sample")).quota(
            .init(buckets: [], capturedAt: now, accountScope: "demo", resetCredits: nil))
        let scope = recorder.queue.sync { recorder.verifiedAccount(.claude)!.scope }
        let opus = "claude-opus-5-5", other = "someone-elses-model"
        // Each folder's requests as (quarter hour, model, input tokens). The
        // first reading comes at the start, then a point each quarter hour.
        let folders: [String: [(Int, String, Int)]] = [
            "whole": (2...6).map { ($0, opus, 200_000) }, "unpriced": [(3, other, 9000)],
            "mixed": [(3, opus, 9000), (4, other, 9000)], "almost": [(3, opus, 9000), (4, other, 90)],
            "earlier": [(-1, opus, 90_000), (4, opus, 9000)]]
        recorder.queue.sync {
            recorder.store.edit(HistoryStore.day(start)) { day in
                for (id, requests) in folders {
                    var s = segment(id, start - 30 * minute, minutes: 120, project: id)
                    for (i, model, input) in requests {
                        let name = id + String(i)
                        s.requests[name] = .init(id: name, at: start + 15 * i * minute - 1000, model: model,
                                                 tokens: .init(input: input, read: 0, write: 0, output: 0), scope: i < 0 ? nil : scope)
                    }
                    day.segments[id] = s
                }
                day.quota = (0...6).map {
                    .init(provider: .claude, scope: scope, window: "w", minutes: 10080, reset: monday + 7 * HistoryShard.span,
                          at: start + 15 * $0 * minute, used: Double($0), rollout: true)
                }
            }
        }
        let list = try await recorder.taskIndex(.init(), now: now, calendar: calendar).rows
        let shown = try await recorder.overview(.init(.week, anchor: now, provider: .claude), now: now, calendar: calendar).projects
        for id in folders.keys {
            let task = try XCTUnwrap(list.first { $0.id == id }).usage.estimatedPoints
            let folder = try XCTUnwrap(shown.first { $0.project == id }).usage.estimatedPoints
            XCTAssertEqual(folder == nil, ["unpriced", "mixed"].contains(id), id)
            // A folder can hold tasks from before the first reading, too.
            if id == "earlier" { XCTAssertNil(task) }
            else { XCTAssertEqual(task ?? -1, folder ?? -1, accuracy: 1e-6, id) }
        }
    }

    func testClaudeFastKeepsItsUsageButAddsNoShareToTasksProjectsOrDays() throws {
        let start = monday + 9 * hour
        let samples = (0...4).map { i in
            HistoryQuota(provider: .claude, scope: "a", window: "w", minutes: 10080, reset: monday + 7 * day,
                         at: start + i * 15 * minute, used: Double(i), rollout: true)
        }
        func work(_ id: String, _ offset: Int, _ speeds: [HistorySpeed]) -> HistorySegment {
            var s = segment(id, start + offset * minute, minutes: 10, project: id)
            for (i, speed) in speeds.enumerated() {
                var r = request(id + String(i), s.start + i * minute)
                r.speed = speed; r.scope = "a"
                if i == 2 { r.model = "unknown" }
                s.requests[r.id] = r
            }
            return s
        }
        let records = [HistoryDay(segments: [
            "standard": work("standard", 20, [.standard]),
            "mixed": work("mixed", 35, [.fast, .standard, .fast]),
            "fast": work("fast", 50, [.fast])
        ], quota: samples)]
        let page = try HistoryAnalytics(days: records, query: .init(.day, anchor: start.historyDate), now: now,
                                        calendar: calendar, pricing: .bundled()).dayPage()
        let week = try HistoryOverview.make(days: records, query: .init(.week, anchor: now), now: now,
                                            calendar: calendar, pricing: .bundled())
        let standard = try XCTUnwrap(page.tasks.first { $0.id == "standard" }?.usage)
        XCTAssertEqual(try XCTUnwrap(standard.estimatedPoints), 1, accuracy: 1e-9)
        for usage in [page.tasks.first { $0.id == "mixed" }?.usage, week.projects.first { $0.project == "mixed" }?.usage] {
            XCTAssertEqual(usage?.share, standard.share)
            XCTAssertEqual(usage?.api.unpriced, standard.tokens.total)
        }
        for usage in [page.tasks.first { $0.id == "fast" }?.usage, week.projects.first { $0.project == "fast" }?.usage] {
            let fast = try XCTUnwrap(usage)
            XCTAssertNil(fast.estimatedPoints)
            XCTAssertEqual(fast.tokens, standard.tokens)
            XCTAssertEqual(fast.api.total, 2 * standard.api.total, accuracy: 1e-9)
            XCTAssertEqual(fast.api.saved, 2 * standard.api.saved, accuracy: 1e-9)
        }
        XCTAssertEqual(week.models.filter { $0.speedMode == .fast }.map(\.usage.requests).reduce(0, +), 3)
        for usage in [page.summary.usage, week.usage] {
            XCTAssertEqual(usage?.requests, 5)
            XCTAssertEqual(usage?.tokens.total, 5 * standard.tokens.total)
            XCTAssertEqual(try XCTUnwrap(usage?.estimatedPoints), 2, accuracy: 1e-9)
        }
    }

    func testFastRepliesHaveTheirOwnSpeedInStatsAndTasks() async throws {
        let model = "gpt-6.1-sol", last = monday - 7 * day + 9 * hour, start = monday + 9 * hour
        // Fast writes 100 tokens a second and Standard 40, last week only in Fast.
        func work(_ id: String, _ start: Int, _ replies: [HistorySpeed]) -> HistorySegment {
            var s = segment(id, start, minutes: 30, provider: .codex, model: model)
            for (i, speed) in replies.enumerated() {
                var r = request(id + "\(i)", start + (i + 1) * minute, model: model, output: speed == .fast ? 300 : 120)
                r.speed = speed
                s.requests[r.id] = r
            }
            return s
        }
        let fast = Array(repeating: HistorySpeed.fast, count: 12)
        let segments = [work("past", last, fast), work("fast", start, fast),
                        work("standard", start + hour, Array(repeating: .standard, count: 10) + Array(repeating: .unspecified, count: 5)),
                        work("both", start + 2 * hour, [.standard, .standard, .standard, .fast])]
        let recorder = try await recorder(segments)
        let week = try await recorder.overview(.init(.week, anchor: now), now: now, calendar: calendar)
        XCTAssertEqual(week.models.map(\.speedMode), [.standard, .fast], "One row for each speed, the busier one first")
        XCTAssertEqual(week.models.compactMap { $0.speed?.median }, [40, 100])
        XCTAssertEqual(week.models.compactMap { $0.speed?.samples }, [18, 13])
        XCTAssertEqual(week.models.map(\.usage.requests), [18, 13])
        XCTAssertEqual(week.models.map { $0.previous?.median }, [nil, 100], "Fast compares with Fast only")
        XCTAssertEqual(week.models.reduce(0) { $0 + $1.usage.tokens.total }, week.usage?.tokens.total)
        XCTAssertEqual(week.modelOrder.count, 1, "Both speeds share the model's color")
        XCTAssertFalse(week.insights.contains { $0.kind == .slower }, "A week in Standard is no slower model")
        let summary = try HistoryAnalytics(days: [HistoryDay(segments: Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) }))],
                                           query: .init(.week, anchor: now), now: now, calendar: calendar, pricing: .bundled()).periodPage()
        XCTAssertEqual(summary.speed.map(\.speedMode), [.standard, .fast])
        XCTAssertEqual(summary.speed.map(\.overall.median), [40, 100])
        XCTAssertFalse(summary.insights.contains { $0.kind == .slower })

        // A task goes by its latest reply, and so does its speed.
        var query = HistoryTaskQuery()
        query.range = .sevenDays; query.model = model
        let all = try await recorder.taskIndex(query, now: now, calendar: calendar).rows
        XCTAssertEqual(all.map(\.id), ["both", "standard", "fast"])
        XCTAssertEqual(all.map(\.speedMode), [.fast, .standard, .fast])
        XCTAssertEqual(all.map(\.rate.median), [100, 40, 100])
        XCTAssertEqual(all.first?.rate.samples, 1)
        query.speedMode = .fast
        let filtered = try await recorder.taskIndex(query, now: now, calendar: calendar).rows
        XCTAssertEqual(filtered.map(\.id), ["both", "fast"])
    }

    func testASlowerFastModeIsNamed() {
        var list = HistoryInsightList(period: .week)
        list.speed(.codex, model: "gpt-6.1-sol", mode: .fast, name: "GPT-6.1 Sol", rate: 60, earlier: 100)
        list.speed(.codex, model: "gpt-6.1-sol", mode: .standard, name: "GPT-6.1 Sol", rate: 30, earlier: 40)
        XCTAssertEqual(list.result.count, 2)
        XCTAssertTrue(list.result[0].text.contains("GPT-6.1 Sol " + L10n.text("collab.fast")))
        XCTAssertFalse(list.result[1].text.contains(L10n.text("collab.fast")))
    }

    func testExactWindowClipsBothDaysAndKeepsTaskPageAndCSVInStep() async throws {
        let midnight = monday + 3 * day, from = midnight - 2 * hour, to = midnight + 3 * hour
        var task = segment("spanning", from - minute, minutes: 302)
        for (id, at) in [("early", from - 1), ("lower", from), ("upper", to - 1), ("late", to)] {
            task.requests[id] = request(id, at - 3000, output: 300)
        }
        let before = segment("before", from - minute, minutes: 1, project: "outside")
        let after = segment("after", to, minutes: 2, project: "outside")
        var waiting = segment("waiting", from - minute, minutes: 302)
        waiting.marks.insert(.init(at: from, state: .waitingForUser), at: 1)
        var open = segment("open", now.historyMS - 10 * minute, minutes: 5)
        open.marks.removeLast()
        open.requests["progress"] = request("progress", open.start)
        let recorder = try await recorder([task, before, after, waiting, open])
        var query = HistoryTaskQuery()
        query.range = .span(from, to)
        let newest = try await recorder.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(newest.interval.start.historyMS, from)
        XCTAssertEqual(newest.interval.end.historyMS, to)
        XCTAssertEqual(newest.rows.map(\.id), ["spanning", "spanning"])
        XCTAssertEqual(newest.rows.map(\.usage.runningMS), [3 * hour, 2 * hour])
        XCTAssertEqual(newest.folders.map(\.name), ["alpha"])
        XCTAssertEqual(newest.usage.tokens.total, 19_600)
        XCTAssertEqual(newest.usage.requests, 2)
        XCTAssertEqual(newest.count, 1)
        for row in newest.rows {
            let day = query.dayQuery(row.day, calendar: calendar)
            let data = try await recorder.analytics(day, now: now, calendar: calendar, shared: true)
            XCTAssertEqual(data.taskPage(row.id)?.task.usage, row.usage)
        }
        query.sort = .tokens
        query.project = "alpha"
        let page = try await recorder.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(page.total, 1)
        let row = try XCTUnwrap(page.rows.first { $0.id == task.id })
        XCTAssertEqual(row.start, from)
        XCTAssertEqual(row.last, to)
        XCTAssertEqual(row.usage.runningMS, 5 * hour)
        XCTAssertEqual(row.usage.api.total, 2 * (try HistoryPricing.bundled()).value(task.requests["lower"]!, provider: .claude).total, accuracy: 1e-9)
        let data = try await recorder.analytics(query.dayQuery(row.day, through: row.last, calendar: calendar),
                                                now: now, calendar: calendar, shared: true)
        let detail = try XCTUnwrap(data.taskPage(row.id))
        XCTAssertEqual(detail.task.usage.tokens.total, 19_600)
        XCTAssertEqual(detail.task.usage.runningMS, 5 * hour)
        XCTAssertEqual(detail.count, 2)
        let bytes = try await recorder.taskCSV(query, interval: page.interval, calendar: calendar)
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertEqual(text.components(separatedBy: "requests,").count - 1, 2)
        XCTAssertTrue(text.contains("lower") && text.contains("upper"))
        XCTAssertFalse(text.contains("early") || text.contains("late") || text.contains("waiting"))
        query.range = .day(midnight)
        let full = try await recorder.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(full.rows.first { $0.id == task.id }?.usage.runningMS, 3 * hour + minute)
        query.result = .running
        let runningList = try await recorder.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(runningList.rows.map(\.id), ["open"])
        let exported = try await recorder.taskCSV(query, interval: runningList.interval, calendar: calendar)
        XCTAssertTrue(String(decoding: exported, as: UTF8.self).contains("progress"))
    }

    func testClosedQuotaWindowKeepsTheLocalDaysTaskState() async throws {
        for (daysAgo, expected) in [(0, HistoryResult.running), (1, .unconfirmed)] {
            let end = now.historyMS - daysAgo * day - 10 * minute
            var task = segment("long", end - 30 * minute, minutes: 25)
            task.marks.removeLast()
            task.tools["command"] = .init(id: "command", name: "Bash", start: task.last)
            let recorder = try await recorder([task])
            var query = HistoryTaskQuery()
            for range in [HistoryTaskRange.day(task.start), .span(end - 5 * hour, end)] {
                query.range = range
                let list = try await recorder.taskIndex(query, now: now, calendar: calendar)
                let row = try XCTUnwrap(list.rows.first)
                XCTAssertEqual(row.result, expected)
                XCTAssertEqual(list.running.count, daysAgo == 0 ? 1 : 0)
                let data = try await recorder.analytics(query.dayQuery(row.day, calendar: calendar),
                                                        now: now, calendar: calendar, shared: true)
                XCTAssertEqual(data.taskPage(row.id)?.task.result, expected)
                var filter = query
                filter.result = expected
                let csv = try await recorder.taskCSV(filter, interval: list.interval, calendar: calendar)
                XCTAssertTrue(String(decoding: csv, as: UTF8.self).contains("command"))
                filter.result = daysAgo == 0 ? .unconfirmed : .running
                let excluded = try await recorder.taskCSV(filter, interval: list.interval, calendar: calendar)
                XCTAssertFalse(String(decoding: excluded, as: UTF8.self).contains("command"))
            }
        }
    }

    func testTaskWindowsOnShortAndLongDays() async throws {
        var cal = calendar
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        for (month, day, hours) in [(3, 8, 23), (11, 1, 25)] {
            let start = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: month, day: day))).historyMS
            let task = segment("overnight", start, minutes: 6 * 60)
            let recorder = try await recorder([task])
            var query = HistoryTaskQuery()
            query.range = .day(start)
            let full = try await recorder.taskIndex(query, now: now, calendar: cal)
            XCTAssertEqual(full.interval.duration, Double(hours * 3600))
            query.range = .span(start + 90 * minute, start + 190 * minute)
            let partial = try await recorder.taskIndex(query, now: now, calendar: cal)
            XCTAssertEqual(partial.usage.runningMS, 100 * minute)
            XCTAssertEqual(partial.rows.first?.start, start + 90 * minute)
            XCTAssertEqual(partial.rows.first?.last, start + 190 * minute)
        }
    }

    func testRetentionStartsPartwayThroughALocalDay() async throws {
        let floor = HistoryStore.day(now.historyMS) - (HistoryRetention.year.rawValue - 1) * day
        let first = segment("first", floor + hour, minutes: 1)
        let recorder = try await recorder([first])
        for zone in ["Asia/Singapore", "America/New_York", "UTC"] {
            var cal = calendar
            cal.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            var query = HistoryTaskQuery()
            for range in [HistoryTaskRange.all, .day(first.start)] {
                query.range = range
                let page = try await recorder.taskIndex(query, now: now, calendar: cal)
                XCTAssertEqual(page.rows.map(\.id), ["first"], zone)
                XCTAssertEqual(page.interval.start.historyMS, floor)
                let csv = try await recorder.taskCSV(query, interval: page.interval, calendar: cal)
                XCTAssertTrue(String(decoding: csv, as: UTF8.self).contains("first"))
            }
        }
    }

    func testRollupStoresOnlyMeasurementsMissingFromTheTaskRow() throws {
        var one = segment("one", monday, minutes: 5)
        one.requests["a"] = request("a", monday)
        var mixed = segment("mixed", monday, minutes: 5)
        for (i, output) in [101, 150, 301].enumerated() {
            var r = request(String(i), monday + i * minute, output: output)
            r.ttft = i == 0 ? 700 : 900
            mixed.requests[r.id] = r
        }
        let data = try HistoryAnalytics(days: [.init(segments: [one.id: one, mixed.id: mixed])],
                                        query: .init(.day, anchor: monday.historyDate), now: now,
                                        calendar: calendar, pricing: .bundled()).rollup()
        XCTAssertNil(data.replies[one.id])
        let sample = try XCTUnwrap(data.replies[mixed.id]?.samples.first)
        XCTAssertEqual(sample.speeds.withUnsafeBytes { $0.count }, 2 * MemoryLayout<Float>.stride)
        XCTAssertEqual(sample.times.withUnsafeBytes { $0.count }, MemoryLayout<Float>.stride)
    }

    func testOvernightAndSingleDaySpeedsKeepTheSameSortOrder() async throws {
        let midnight = monday + 3 * day
        var across = segment("across", midnight - 30 * minute, minutes: 60)
        across.requests = ["a": request("a", midnight - 10 * minute, output: 120),
                           "b": request("b", midnight - 5 * minute, output: 242),
                           "c": request("c", midnight + minute, output: 400)]
        var same = segment("same", midnight, minutes: 5)
        same.requests["d"] = request("d", midnight, output: 242)
        var slower = segment("slower", midnight + minute, minutes: 5)
        slower.requests["e"] = request("e", slower.start, output: 241)
        let recorder = try await recorder([across, same, slower])
        var query = HistoryTaskQuery()
        query.sort = .slowest
        let list = try await recorder.taskIndex(query, now: now, calendar: calendar)
        var details = [HistoryTaskRow]()
        for row in list.rows {
            let data = try await recorder.analytics(query.dayQuery(row.day, through: row.last, calendar: calendar),
                                                    now: now, calendar: calendar, shared: true)
            let detail = try XCTUnwrap(data.taskPage(row.id)?.task)
            details.append(detail)
            let speed = try XCTUnwrap(row.rate.median), full = try XCTUnwrap(detail.rate.median)
            XCTAssertEqual(speed, full, accuracy: 0.00001)
            XCTAssertEqual(speed.rounded(.toNearestOrEven), full.rounded(.toNearestOrEven))
            XCTAssertEqual(row.rate.ttftMS, detail.rate.ttftMS)
            XCTAssertEqual(row.rate.ttftSamples, detail.rate.ttftSamples)
        }
        XCTAssertEqual(list.rows.map(\.id), ["slower", "same", "across"])
        XCTAssertEqual(list.rows.map(\.id), HistoryTaskIndex.sorted(details, by: .slowest).map(\.id))
    }

    func testOvernightSlowestUsesEveryReplyOfTheLatestMainMode() async throws {
        let midnight = monday + 3 * day
        var task = segment("mixed", midnight - 30 * minute, minutes: 60)
        func reply(_ id: String, _ offset: Int, _ mode: HistorySpeed, _ speed: Int) -> HistoryRequest {
            var r = request(id, midnight + offset * minute, model: offset < 0 ? "old" : "new", output: 3 * speed)
            r.speed = mode
            r.ttft = 10 * speed
            return r
        }
        task.requests = ["a": reply("a", -25, .ultrafast, 10), "b": reply("b", -15, .standard, 30),
                         "c": reply("c", 5, .ultrafast, 100), "d": reply("d", 10, .ultrafast, 100)]
        var stable = segment("stable", midnight - 30 * minute, minutes: 60)
        stable.requests = ["one": reply("one", -10, .fast, 10), "two": reply("two", 5, .fast, 100),
                           "three": reply("three", 10, .fast, 100)]
        var middle = segment("middle", midnight, minutes: 30)
        middle.requests["mid"] = reply("mid", 1, .standard, 80)
        var child = segment("child", midnight, minutes: 25)
        child.parent = task.id
        child.requests["sub"] = reply("sub", 20, .fast, 300)
        let recorder = try await recorder([task, stable, middle, child])
        var query = HistoryTaskQuery()
        query.sort = .slowest
        let page = try await recorder.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(page.rows.first?.id, "middle")
        let today = try await recorder.today(now: now, calendar: calendar)
        for row in (page.rows + today.ended) where row.id != "middle" {
            let data = try await recorder.analytics(query.dayQuery(row.day, through: row.last, calendar: calendar),
                                                    now: now, calendar: calendar, shared: true)
            let task = try XCTUnwrap(data.taskPage(row.id)?.task)
            XCTAssertEqual(row.model, task.model)
            XCTAssertEqual(row.speedMode, task.speedMode)
            XCTAssertEqual(row.rate.samples, 3)
            XCTAssertEqual(row.rate.median, task.rate.median)
            XCTAssertEqual(row.rate.ttftMS, task.rate.ttftMS)
        }
    }

    func testTaskIndexSortsFiltersAndPagesEveryTask() async throws {
        var segments: [HistorySegment] = []
        for i in 0..<120 {
            let start = monday + (i % 3) * day + 8 * hour + (i / 3) * 5 * minute
            let model = i.isMultiple(of: 2) ? "claude-opus-5-5" : "claude-sonnet-5-5"
            var s = segment("t\(i)", start, minutes: i % 4 + 1, model: model)
            // Speeds vary; every eleventh task has no timing.
            var r = request("r\(i)", start, model: model, output: 100 + (i * 37) % 900)
            if i.isMultiple(of: 11) { r.timing = .unavailable }
            s.requests = [r.id: r]
            segments.append(s)
        }
        var x = segment("x", monday + 2 * day + 23 * hour + 50 * minute, minutes: 30)
        x.requests = ["x1": request("x1", monday + 2 * day + 23 * hour + 55 * minute, output: 5000),
                      "x2": request("x2", monday + 3 * day + 10 * minute, output: 5000)]
        segments.append(x)
        let recorder = try await recorder(segments)
        var query = HistoryTaskQuery()
        query.range = .sevenDays

        let newest = try await recorder.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(newest.count, 121)
        XCTAssertEqual(newest.total, 122, "Newest lists a task under each day it ran")
        XCTAssertEqual(newest.pages, 3)
        XCTAssertEqual(newest.rows.count, 50)
        XCTAssertEqual(newest.rows.first?.id, "x")
        XCTAssertEqual(newest.rows.first?.day, monday + 3 * day)
        XCTAssertEqual(newest.rows.map(\.day), newest.rows.map(\.day).sorted(by: >))
        XCTAssertEqual(newest.usage.runningMS, segments.reduce(0) { $0 + $1.last - $1.start })
        let last = try await recorder.taskIndex(query, now: now, calendar: calendar, offset: 100)
        XCTAssertEqual(last.offset, 100); XCTAssertEqual(last.rows.count, 22)
        let clamped = try await recorder.taskIndex(query, now: now, calendar: calendar, offset: 999)
        XCTAssertEqual(clamped.offset, 100)
        XCTAssertEqual(newest.rows.prefix(2).map(\.id), ["x", "x"])
        XCTAssertEqual(Set((newest.rows + last.rows).map(\.id)).count, 71)

        func all(_ sort: HistoryTaskSort) async throws -> [HistoryTaskRow] {
            query.sort = sort
            var rows: [HistoryTaskRow] = [], offset = 0
            while true {
                let page = try await recorder.taskIndex(query, now: now, calendar: calendar, offset: offset)
                rows += page.rows
                offset += HistoryTaskIndex.pageSize
                if offset >= page.total { return rows }
            }
        }
        let tokens = try await all(.tokens)
        XCTAssertEqual(tokens.count, 121, "Other sorts list each task once")
        XCTAssertEqual(tokens.map(\.usage.tokens.total), tokens.map(\.usage.tokens.total).sorted(by: >))
        let merged = try XCTUnwrap(tokens.first)
        XCTAssertEqual(merged.id, "x")
        XCTAssertEqual(merged.day, monday + 2 * day)
        XCTAssertEqual(merged.usage.requests, 2)
        XCTAssertEqual(merged.usage.runningMS, 30 * minute)
        XCTAssertEqual(merged.usage.tasks, 1)
        XCTAssertEqual(merged.start, x.start); XCTAssertEqual(merged.last, x.last)
        XCTAssertEqual(merged.rate.samples, 2)

        let duration = try await all(.duration)
        XCTAssertEqual(duration.map(\.usage.runningMS), duration.map(\.usage.runningMS).sorted(by: >))
        let value = try await all(.value)
        XCTAssertEqual(value.map(\.usage.api.total), value.map(\.usage.api.total).sorted(by: >))
        let slowest = try await all(.slowest)
        let medians = slowest.map(\.rate.median)
        let timed = medians.prefix { $0 != nil }.map { $0! }
        XCTAssertEqual(timed, timed.sorted())
        XCTAssertEqual(medians.count - timed.count, 11, "Tasks without a speed come last")

        query.sort = .newest
        query.model = "claude-sonnet-5-5"
        let sonnet = try await recorder.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(sonnet.count, 60)
        XCTAssertEqual(Set(sonnet.models.map(\.model)), ["claude-opus-5-5", "claude-sonnet-5-5"])
        query.model = nil
        // Tuesday 08:00 from the Stats heat map.
        query.slot = 24 + 8
        let slot = try await recorder.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(slot.count, 12)
        XCTAssertTrue(slot.rows.allSatisfy { $0.day == monday + day })
        query.slot = nil
        query.range = .span(monday + 3 * day, monday + 3 * day + day)
        let thursday = try await recorder.taskIndex(query, now: now, calendar: calendar)
        XCTAssertEqual(thursday.rows.map(\.id), ["x"])
        XCTAssertEqual(thursday.rows.first?.usage.runningMS, 20 * minute)
    }
}
