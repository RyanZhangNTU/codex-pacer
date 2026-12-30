import AppKit
import Combine
import SwiftUI
import XCTest
import PacerTestSupport
import PacerMacSupport
@testable import PacerCore
@testable import PacerIsland

private struct HistoryExample: Sendable {
    let day: HistoryDay
    let anchor: Date
    let now: Date
    let task = "landing"
    static let projects = ["codex-pacer", "notes-app", "landing-page", "data-pipeline", "research-scripts"]

    /// `live` stops the clock at 16:42:30 on Friday, while a Claude task works;
    /// `finished` ends that task just before.
    init(full: Bool = false, live: Bool = false, finished: Bool = false) {
        let monday = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 14))!.historyMS
        let span = HistoryShard.span
        anchor = (monday + 2 * span).historyDate
        let clock = live ? monday + 4 * span + (16 * 60 + 42) * 60_000 + 30_000 : monday + 5 * span - 1
        now = clock.historyDate
        var result = HistoryDay()
        for d in (full ? -49 : 2)...(full ? 4 : 2) {
            let date = monday + d * span
            let cycle = (d + 49) % 7
            let reset = date + (7 - cycle) * span
            for provider in [AgentProvider.codex, .claude, .deepseek] {
                let codex = provider == .codex, wallet = provider == .deepseek
                let model = codex ? "gpt-6.3-astra" : wallet ? "deepseek-v4-pro" : "claude-opus-5-5"
                let sessions = (d < 0 ? 2 : 3) + (d + 49) % 2
                let hour = codex ? 8 : wallet ? 10 : 9
                let start = date + hour * 3_600_000
                var used = cycle * 10
                var steps: [Int] = []
                for j in 0..<sessions {
                    let at = start + j * 10_800_000
                    let id = "\(d)-\(provider.rawValue)-\(j)"
                    let project = Self.projects[(d + j + hour + 50) % 5]
                    let count = (j + hour + d + 50) % 4 * 8 + 24
                    let length = count * 55_000
                    if at + length > clock { continue }
                    var s = HistorySegment(id: id, session: id, provider: provider, project: project, model: model,
                        start: at, last: at + length, partial: false,
                        marks: [.init(at: at, state: .running), .init(at: at + length, state: .completed)])
                    for i in 0..<count {
                        let t = at + 55_000 * i
                        let tokens = HistoryTokens(input: 2000, read: 47000, write: 1000, write1h: 1000, output: 970 + d % 7 * 16)
                        s.requests["\(id)-\(i)"] = .init(id: "\(id)-\(i)", at: t + 18000, model: model, tokens: tokens,
                            start: t, end: t + (codex ? 11000 : wallet ? 27100 : 15200), ttft: 1250, timing: .reported,
                            firstOutput: .reported, costNanoCNY: wallet ? 45000000 : nil, scope: "demo")
                        if i % 12 == 11 { steps.append(t + 18000) }
                    }
                    result.segments[id] = s
                }
                guard !wallet else { continue }
                // Three weeks back Codex resets early (OpenAI's way) and two
                // weeks back Claude uses a reset card; the last week Codex
                // moves to another plan.
                let restart = date - (d + 49) % 7 * span + 3 * span + 12 * 3_600_000
                let early = full && codex && (-21 ... -15).contains(d), card = full && !codex && (-14 ... -8).contains(d)
                for q in 0..<96 {
                    let at = date + q * 900000
                    if at > clock { break }
                    let rise = min(10, steps.filter { $0 < at }.count)
                    let restarted = (early || card) && at >= restart
                    used = cycle * 10 + rise - (restarted ? 30 : 0)
                    result.quota.append(.init(provider: provider, scope: "demo", window: "w", minutes: 10080, reset: reset,
                                              at: at, used: Double(used), rollout: true, redeemed: card && at == restart,
                                              plan: codex ? (d >= -7 ? "pro" : "plus") : nil))
                }
                // Five-hour windows of the last week: mornings fill up every third day.
                guard full, d >= -2 else { continue }
                for (from, peak) in [(8, (d + 3) % 3 == 0 ? 100 : 55 + (d + 3) * 6), (13, 25 + (d + 3) * 5)] {
                    let start = date + from * 3_600_000, end = start + 5 * 3_600_000
                    for k in 1..<20 {
                        let at = start + k * 900_000
                        if at > clock { break }
                        let level = min(peak, Int(Double(peak) * Double(k) / 14 + 0.5))
                        result.quota.append(.init(provider: provider, scope: "demo", window: "five_hour", minutes: 300, reset: end,
                                                  at: at, used: Double(level), rollout: true))
                    }
                }
            }
        }
        let first = anchor.historyMS + (16 * 60 + 20) * 60000
        let starts = [0,1200,2700,3660,4500], lengths = [1080,1080,840,720,600], counts = [30,30,22,20,16]
        var n = 0
        for j in starts.indices {
            let start = first + starts[j] * 1000, end = start + lengths[j] * 1000
            let id = "segment-\(j)"
            var segment = HistorySegment(id: id, session: task, provider: .claude, project: "landing-page", model: "claude-opus-5-5",
                start: start, last: end, partial: false, marks: [.init(at: start, state: .running), .init(at: end, state: .completed)])
            let step = (end - start) / counts[j]
            for i in 0..<counts[j] {
                let t = start + i * step, latency = 1200 + n % 5 * 110
                let key = "\(n)"
                let usage = HistoryTokens(input: 250, read: 18000 + n % 70 * 2100, write: 1850, write1h: 1850,
                                          output: 750 + n * 71 % 590)
                segment.requests[key] = .init(id: key, at: t + 16000, model: segment.model, tokens: usage, start: t,
                    end: t + 16000, ttft: latency, timing: .reported, firstOutput: .reported,
                    context: 21200 + n % 70 * 2100, capacity: 200000, scope: "demo")
                let tool = "tool-" + key
                segment.tools[tool] = .init(id: tool, name: ["Bash","Read","Edit","Grep"][n % 4],
                    start: t + 16000, end: t + 18000 + (n * 841 % 13000), mode: .foreground)
                if n == 69 { segment.compactions = [.init(at: t + 16001, trigger: .automatic)] }
                n += 1
            }
            if j == 0 { segment.tools["server"] = .init(id: "server", name: "Bash", start: start + 120000, end: first + 5040000, mode: .background) }
            if j == 2 {
                segment.marks.insert(contentsOf: [.init(at: start + 180000, state: .waitingForBackground),
                                                  .init(at: start + 360000, state: .running)], at: 1)
            }
            result.segments[id] = segment
        }
        if live { Self.addRunningTask(to: &result, now: clock, finished: finished) }
        day = result
    }

    /// Two turns of a Claude task: the latest started 30 minutes ago, compacted
    /// once, and now runs a test while a dev server keeps running.
    private static func addRunningTask(to day: inout HistoryDay, now: Int, finished: Bool) {
        let first = now - 50 * 60_000, second = now - 30 * 60_000
        var turns = [HistorySegment(id: "live-0", session: "live", provider: .claude, project: "notes-app", model: "claude-opus-5-5",
                                    start: first, last: first + 13 * 60_000, partial: false,
                                    marks: [.init(at: first, state: .running), .init(at: first + 13 * 60_000, state: .completed)]),
                     HistorySegment(id: "live-1", session: "live", provider: .claude, project: "notes-app", model: "claude-opus-5-5",
                                    start: second, last: now - 8_000, partial: false, marks: [.init(at: second, state: .running)])]
        var n = 0
        for (k, (from, until)) in [(first, first + 12 * 60_000), (second, now - 50_000)].enumerated() {
            var t = from
            while t + 15_000 <= until {
                let key = "live-\(n)", ttft = 1100 + n % 6 * 90
                let output = 620 + n * 137 % 780, generation = 9_000 + n * 53 % 6_000
                let end = t + ttft + generation
                // Context climbs, drops at the compaction 18 minutes ago, then climbs again.
                let compacted = k == 1 && t >= now - 18 * 60_000
                let context = compacted ? 61_000 + (t - (now - 18 * 60_000)) / 15_000 * 1_150 : 64_000 + n * 1_350
                let tokens = HistoryTokens(input: 300 + n % 5 * 90, read: context - 2_600, write: 2_300, write1h: 2_300, output: output)
                turns[k].requests[key] = .init(id: key, at: end, model: "claude-opus-5-5", tokens: tokens, start: t, end: end,
                    ttft: ttft, timing: .reported, firstOutput: .reported, context: context, capacity: 200_000, scope: "demo")
                let tool = "live-tool-\(n)", name = ["Read", "Edit", "Bash", "Grep"][n % 4]
                let next = end + 4_000 + n * 911 % 18_000
                turns[k].tools[tool] = .init(id: tool, name: name, start: end + 300, end: next - 400, mode: .foreground)
                t = next
                n += 1
            }
        }
        turns[1].compactions = [.init(at: now - 18 * 60_000, trigger: .automatic)]
        turns[1].tools["live-server"] = .init(id: "live-server", name: "Bash", start: second + 120_000, end: nil, mode: .background)
        turns[1].tools["live-test"] = .init(id: "live-test", name: "Bash", start: now - 47_000, end: nil, mode: .foreground)
        let last = turns[1].requests.values.max { ($0.start ?? 0) < ($1.start ?? 0) }
        turns[1].context = last?.context; turns[1].capacity = 200_000; turns[1].contextAt = last?.end
        if finished {
            turns[1].tools["live-server"]?.end = now - 9_000
            turns[1].tools["live-test"]?.end = now - 9_000
            turns[1].marks.append(.init(at: now - 8_000, state: .completed))
        }
        for turn in turns { day.segments[turn.id] = turn }
    }
    func actions(empty: Bool = false) -> HistorySourceActions {
        let first = Calendar.current.startOfDay(for: day.segments.values.map(\.start).min()?.historyDate ?? now).historyMS
        var actions = HistorySourceActions(load: { route in
            if route.task == nil && !route.isQuota {
                return try HistoryDisplay(overview: .make(days: empty ? [] : [day], query: route.query, now: now,
                                                      pricing: .bundled(), since: first))
            }
            let source = try HistoryAnalytics(days: empty ? [] : [day], query: route.query, now: now, pricing: .bundled())
            return HistoryDisplay(source, route: route)
        }, lookup: { records, id in
            let zh = L10n.language == .simplifiedChinese
            let names = zh ? ["补充单元测试", "修正版本号", "落地页首屏改版", "同步冲突处理", "汇总实验结果"] :
                ["Add unit tests", "Fix version number", "Redesign landing page", "Resolve sync conflicts", "Summarize results"]
            var live = HistoryText()
            for row in records {
                let project = Self.projects.firstIndex(of: row.project ?? "") ?? 0
                live.titles[row.session] = names[project]
                if id != nil {
                    for tool in row.tools.values where tool.name == "Bash" {
                        live.commands[tool.id] = tool.mode == .background ? "npm run dev" : "npm test"
                    }
                }
            }
            return live
        }, retention: { .init(retention: $0 ?? .year) }, clear: {}, tasks: { query, offset in
            // Day rows as the recorder's rollups list them.
            let interval = query.range.interval(now: now, retention: .year, calendar: .current)
            var rollups: [HistoryDayRollup] = [], start = Calendar.current.startOfDay(for: interval.start)
            while !empty, start < interval.end {
                var daily = HistoryQuery(.day, anchor: start)
                daily.clip = interval.start.historyMS..<interval.end.historyMS
                let data = try HistoryAnalytics(days: [day], query: daily, now: now, pricing: .bundled())
                rollups.append(data.rollup())
                start = Calendar.current.date(byAdding: .day, value: 1, to: start) ?? interval.end
            }
            return HistoryTaskIndex(rollups: rollups, query: query, interval: interval, now: now, offset: offset, calendar: .current)
        }, export: { _,_ in Data() })
        let clock = now
        actions.now = { clock }
        return actions
    }
}

extension HistoryExample {
    /// The island's row for the running task: its stage, live speed and estimate.
    func liveActivity() -> SessionActivity {
        let thread = "00000000-0000-4000-8000-0000000000aa", turn = "live-turn"
        var activity = SessionActivity(id: AgentProvider.claude.activityID(sessionID: thread, sourceHostID: nil),
                                       sourceHost: nil, sourceHostID: nil, provider: .claude, sessionID: thread)
        activity.applyObservedTitle(L10n.text("demo.review_notes"), project: nil)
        activity.applyObservedTurn(.working(.tool), id: turn, started: now.addingTimeInterval(-1800),
                                   at: now.addingTimeInterval(-8), live: true, model: "claude-opus-5-5", effort: "high")
        let last = day.segments["live-1"]?.requests.values.max { ($0.start ?? 0) < ($1.start ?? 0) }
        activity.context.measure(TaskContextLevel(used: last?.context ?? 0, capacity: 200_000,
                                                  at: (last?.end ?? now.historyMS).historyDate))
        activity.reportProgress(64, at: now.addingTimeInterval(-60), turnID: turn)
        let response = ResponsePerformance(responseID: "live-response", turnID: turn, outputTokens: 1_020,
            startedAt: now.addingTimeInterval(-62), completedAt: now.addingTimeInterval(-50), source: .requestUsage)
        SessionPerformanceUpdate(id: activity.id, turnID: turn, response: response,
                                 firstTokenLatency: nil, firstTokenReportedAt: nil)?.apply(to: &activity)
        return activity
    }
}

@MainActor
final class HistoryPageTests: XCTestCase {
    func testTaskDurationAndToolPrecision() {
        XCTAssertEqual(HistoryFormat.duration(46950), historyLabel("sec", "47"))
        XCTAssertEqual(HistoryFormat.duration(31540), historyLabel("sec", "32"))
        XCTAssertEqual(HistoryFormat.duration(10500), historyLabel("sec", "11"))
        XCTAssertEqual(HistoryFormat.duration(6720), historyLabel("sec", HistoryFormat.number(6.7, 1)))
        XCTAssertEqual(HistoryFormat.duration(0), historyLabel("sec", "0"))
        XCTAssertEqual(HistoryFormat.toolDuration(46950), historyLabel("sec", HistoryFormat.number(46.95, 2)))
        XCTAssertEqual(HistoryFormat.seconds(6720), historyLabel("sec", HistoryFormat.number(6.72, 2)))
        // Numbers under each other keep their decimals.
        XCTAssertEqual([640, 64_000, 3_000_000, 1_200_000_000].map { HistoryFormat.tokensCell($0) }, ["640", "64.0K", "3.0M", "1.20B"])
        XCTAssertEqual([nil, 0, 0.01, 64, 99.34].map { HistoryFormat.percentCell($0) }, ["—", "0.0%", "<0.1%", "64.0%", "99.3%"])
        XCTAssertEqual([nil, 0, 0.01, 0.4, 0.5, 95.6].map { HistoryFormat.wholePercent($0) },
                       ["—", HistoryFormat.percent(0), "<" + HistoryFormat.percent(1), "<" + HistoryFormat.percent(1),
                        HistoryFormat.percent(1), HistoryFormat.percent(96)])
        XCTAssertEqual([900, 3990].map { HistoryFormat.secondsCell($0) }, ["0.9", "4.0"].map { historyLabel("sec", $0) })
    }

    private func labels(_ node: AnyObject) -> [String] {
        if node.accessibilityRole?() == .staticText, let value: String = node.accessibilityValue?() { return [value] }
        return (node.accessibilityChildren?() ?? []).flatMap { labels($0 as AnyObject) }
    }

    private func speedTask(_ rates: [Int], gapAt: Int? = nil) throws -> HistoryTaskPage {
        let base = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 9))!.historyMS
        let end = base + 600_000
        var s = HistorySegment(id: "s", session: "s", provider: .claude, start: base, last: end, partial: false,
                               marks: [.init(at: base, state: .running), .init(at: end, state: .completed)])
        for (i, rate) in rates.enumerated() {
            let start = base + i * 2000 + (i >= (gapAt ?? rates.count) ? 120_000 : 0)
            var r = HistoryRequest(id: String(i), at: start + 1000, tokens: .init(input: 20, read: 0, write: 0, output: rate))
            r.setImportWindow(from: start, after: nil, through: r.at)
            s.requests[r.id] = r
        }
        let data = try HistoryAnalytics(days: [.init(segments: [s.id: s])], query: .init(.day, anchor: base.historyDate),
                                        now: end.historyDate, pricing: .bundled())
        return try XCTUnwrap(data.taskPage(s.session))
    }

    func testTimelineClampsOneFastDotButKeepsTheRequestCardRate() throws {
        _ = NSApplication.shared
        let page = try speedTask([1700] + Array(repeating: 100, count: 39))
        let scale = HistorySpeedScale(page.timeline)
        XCTAssertEqual(scale.ticks, [0, 50, 100, 150])
        let fast = try XCTUnwrap(page.timeline.first?.rate)
        XCTAssertEqual(fast, 1700)
        XCTAssertTrue(scale.clips(fast))
        XCTAssertEqual(scale.share(fast), 1)
        XCTAssertFalse(scale.clips(scale.top))
        XCTAssertEqual(scale.share(100), 100.0 / 150)
        XCTAssertEqual(page.requests.first?.rate, 1700)

        let host = NSHostingView(rootView: VStack { HistoryTaskView(state: HistoryPageState(), page: page) }
            .frame(width: 695).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(labels(host).contains(HistoryFormat.rate(1700)))
    }

    func testTimelineScaleUsesVisiblePercentileAndKeepsTheWholeTrend() throws {
        let rates = (0..<60).map { $0.isMultiple(of: 10) ? 145 : 100 }
        let page = try speedTask(rates + [340, 340], gapAt: 60)
        let visible = page.timeline.filter { $0.number <= 60 }
        XCTAssertEqual(visible.compactMap(\.trend).max(), 100)
        XCTAssertEqual(HistorySpeedScale(visible).top, 150)
        XCTAssertEqual(HistorySpeedScale(page.timeline).top, 400)
        XCTAssertEqual(HistorySpeedScale([]).top, 0)
    }

    func testUnsplitModelLegendAndWeeklyReadingsWithoutEstimate() throws {
        _ = NSApplication.shared
        let state = HistoryPageState()
        state.update { $0.provider = .codex }
        let base = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 14))!.historyMS
        let now = (base + 2 * HistoryShard.span).historyDate
        let samples = (0...192).map { i in
            HistoryQuota(provider: .codex, scope: "scope", window: "w", minutes: 10080,
                         reset: base + 7 * HistoryShard.span, at: base + i * 900000, used: Double(i / 10))
        }
        var segment = HistorySegment(id: "s", session: "s", provider: .codex, start: base, last: base + 12000,
                                     partial: false, marks: [.init(at: base, state: .running)])
        // A priced request before the first rise supplies the token mix, but no usable span.
        var request = HistoryRequest(id: "r", at: segment.last, model: "gpt-6.3-astra",
                                     tokens: .init(input: 1000, read: 0, write: 0, output: 120), scope: "scope")
        request.setImportWindow(from: base, after: nil, through: segment.last)
        segment.requests[request.id] = request
        func analytics(_ quota: [HistoryQuota]) throws -> HistoryAnalytics {
            try HistoryAnalytics(days: [.init(segments: [segment.id: segment], quota: quota)],
                                 query: .init(.week, anchor: now), now: now, pricing: .bundled())
        }
        let data = try analytics(samples)
        let series = try XCTUnwrap(data.recentQuota().first)
        XCTAssertEqual(series.bars.count, 96)
        XCTAssertEqual(series.bars.first?.start, now.historyMS - 86_400_000)
        XCTAssertEqual(series.bars.last?.start, now.historyMS - 900_000)
        // Off a quarter hour, the bars still start on the clock and end with the running one.
        let offset = now.addingTimeInterval(300)
        let shifted = try XCTUnwrap(HistoryAnalytics(days: [.init(segments: [segment.id: segment], quota: samples)],
                                                     query: .init(.week, anchor: offset), now: offset, pricing: .bundled())
            .recentQuota().first)
        XCTAssertEqual(shifted.bars.count, 96)
        XCTAssertEqual(shifted.bars.first?.start, now.historyMS - 86_400_000 + 900_000)
        XCTAssertEqual(shifted.bars.last?.start, now.historyMS)
        let page = try XCTUnwrap(data.taskPage(segment.session))
        let summary = data.periodPage().summary
        let cycle = try XCTUnwrap(summary.quota.first?.cycles.last)
        XCTAssertNil(cycle.apiDollars)
        XCTAssertTrue(cycle.observations.contains { $0.dollarsPerPoint == 0 })
        func contents(_ summary: HistorySummary) -> some View {
            VStack {
                HistoryTaskView(state: state, page: page)
                HistoryQuotaCard(state: state, readings: summary.quota, model: nil)
            }.frame(width: 695).environment(\.accessibilityEnabled, true)
        }
        let host = NSHostingView(rootView: contents(summary))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let texts = labels(host)
        XCTAssertTrue(texts.contains(historyLabel("model") + " " + HistoryFormat.duration(12000)))
        XCTAssertFalse(texts.contains(historyLabel("generating") + " " + HistoryFormat.duration(0)))
        XCTAssertFalse(texts.contains(historyLabel("firstShort") + " " + HistoryFormat.duration(0)))
        XCTAssertFalse(texts.contains(historyLabel("waitShort")))
        XCTAssertTrue(texts.contains(historyLabel("onlyLocal")))
        XCTAssertTrue(texts.contains(historyLabel("warmup")))
        XCTAssertEqual(L10n.text("history.warmup", language: .simplifiedChinese),
                       "这台 Mac 上的用量还不够估算每周上限。")

        host.rootView = contents(try analytics([samples[0]]).periodPage().summary)
        host.layoutSubtreeIfNeeded()
        let empty = labels(host)
        XCTAssertFalse(empty.contains(historyLabel("onlyLocal")))
        XCTAssertTrue(empty.contains(historyLabel("warmup")))
    }

    func testCompactTokensAndSeparateComparisonLabels() {
        XCTAssertEqual(HistoryFormat.tokens(15_800_000), HistoryFormat.number(15.8, 1) + "M")
        XCTAssertEqual(L10n.text("history.comparison.week", language: .english), "vs previous 7 days")
        XCTAssertEqual(L10n.text("history.compare.week", language: .english), "the previous 7 days")
        XCTAssertEqual(L10n.text("history.cycles", "3", language: .simplifiedChinese), "近 3 个周期平均用了")
    }

    private func demo(at now: Date) throws -> (IslandModel, UserDefaults, URL) {
        _ = NSApplication.shared
        let name = testDefaultsName("history-pages")
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = URL(fileURLWithPath: name).deletingLastPathComponent()
        for key in ["codexHome", "claudeHome", "deepseekHome"] { suite.set(root.path, forKey: key) }
        let model = IslandModel(demo: true, demoClock: { now }, demoArguments: [], defaults: suite,
                                historyDirectory: root.appendingPathComponent("cycles"))
        addTeardownBlock {
            await model.shutdown()
            removeTestDefaults(name)
        }
        return (model, suite, root)
    }

    func testActiveWindowAndReappearingPaneReloadTemporaryHistory() async throws {
        let (model, _, root) = try demo(at: Date())
        let start = Date()
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { start })
        model.historyRecorder = recorder
        let source = recorder.bind(.codex, home: root)
        var state = HistoryPageState()
        let size = CGSize(width: 759, height: 660)
        func pane(active: Bool, visible: Bool = true) -> some View {
            VStack {
                if visible { HistoryPane(model: model, state: state).environment(\.appearsActive, active) }
            }.frame(width: size.width, height: size.height)
        }
        let host = NSHostingView(rootView: pane(active: false))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func loaded() async throws -> HistoryOverview {
            host.layoutSubtreeIfNeeded()
            await Task.yield()
            await state.work?.value
            return try XCTUnwrap(state.page?.overview)
        }
        let empty = try await loaded()
        XCTAssertNil(empty.usage)
        XCTAssertTrue(empty.spending.isEmpty)

        let at = start.historyMS
        let request = HistoryRequest(id: "request", at: at, tokens: .init(input: 20, read: 0, write: 0, output: 10))
        source.submit(.init(rows: [.init(thread: "test", turn: "one", parent: nil, project: "notes-app", model: nil,
                                         started: at, continuation: false, at: at, fact: .request(request))]))
        await recorder.flush()
        XCTAssertNil(state.page?.overview?.usage)
        host.rootView = pane(active: true)
        let refreshed = try await loaded()
        XCTAssertEqual(refreshed.usage?.tasks, 1)

        state.update { $0.metric = .tokens; $0.grouping = .model; $0.axis = .hour }
        host.rootView = pane(active: true, visible: false)
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        XCTAssertNil(state.page)
        try await recorder.clear()
        state = HistoryPageState()
        host.rootView = pane(active: true)
        let reopened = try await loaded()
        XCTAssertNil(reopened.usage)
        XCTAssertEqual(state.query.metric, .tokens)
        XCTAssertEqual(state.query.grouping, .model)
        XCTAssertEqual(state.query.axis, .hour)
    }

    func testActivatingTheWindowKeepsTheTaskListPage() async throws {
        let (model, _, root) = try demo(at: Date())
        let start = Date()
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { start })
        model.historyRecorder = recorder
        let source = recorder.bind(.codex, home: root)
        func add(_ tasks: Range<Int>) async {
            let at = start.historyMS
            source.submit(.init(rows: tasks.map { n in
                .init(thread: "thread-\(n)", turn: "one", parent: nil, project: "notes-app", model: nil, started: at, continuation: false,
                      at: at, fact: .request(HistoryRequest(id: "request-\(n)", at: at, tokens: .init(input: 20, read: 0, write: 0, output: 10))))
            }))
            await recorder.flush()
        }
        await add(0..<60)
        let state = HistoryPageState(pane: .tasks)
        func pane(active: Bool) -> some View {
            HistoryPane(model: model, state: state).environment(\.appearsActive, active).frame(width: 759, height: 660)
        }
        let host = NSHostingView(rootView: pane(active: true))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 759, height: 660), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let opened = try await TestWait.until { state.list?.total == 60 }
        XCTAssertTrue(opened)
        state.page(HistoryTaskIndex.pageSize)
        await state.work?.value
        XCTAssertEqual(state.rows.count, 10)

        host.rootView = pane(active: false)
        host.layoutSubtreeIfNeeded()
        await add(60..<62)
        host.rootView = pane(active: true)
        host.layoutSubtreeIfNeeded()
        let refreshed = try await TestWait.until { state.list?.total == 62 }
        XCTAssertTrue(refreshed)
        XCTAssertEqual(state.list?.offset, HistoryTaskIndex.pageSize)
        XCTAssertEqual(state.rows.count, 12)
    }

    func testAQuietReadKeepsATasksTextsAndTheNewestListPage() async throws {
        actor Reads {
            var loads = 0, held = false, lists: [Int] = []
            func load() { loads += 1 }
            func hold(_ value: Bool) { held = value }
            func list(_ offset: Int) { lists.append(offset) }
        }
        let reads = Reads()
        var actions = HistoryExample(full: true).actions()
        let tasks = actions.tasks, load = actions.load
        actions.load = { route in await reads.load(); return try await load(route) }
        actions.tasks = { query, offset in
            while offset == 0, await reads.held { try await Task.sleep(for: .milliseconds(5)) }
            await reads.list(offset)
            return try await tasks(query, offset)
        }
        var query = HistoryTaskQuery()
        query.range = .thirtyDays
        let state = HistoryPageState(pane: .tasks, tasks: query)
        state.connect(actions, hidden: false)
        defer { state.leave() }
        await state.work?.value

        // The next page opens while the first one is still being read again.
        await reads.hold(true)
        state.page(HistoryTaskIndex.pageSize)
        state.refresh()
        await state.work?.value
        XCTAssertEqual(state.list?.offset, HistoryTaskIndex.pageSize)
        let quiet = try XCTUnwrap(state.liveWork)
        await reads.hold(false)
        await quiet.value
        let offsets = await reads.lists
        XCTAssertEqual(offsets, [0, HistoryTaskIndex.pageSize, 0])
        XCTAssertEqual(state.list?.offset, HistoryTaskIndex.pageSize)

        state.openTask(try XCTUnwrap(state.rows.first))
        await state.work?.value
        let titles = state.live.titles, before = await reads.loads
        XCTAssertFalse(titles.isEmpty)
        state.refresh()
        XCTAssertNotNil(state.page?.task)
        XCTAssertEqual(state.live.titles, titles)
        await state.liveWork?.value
        let after = await reads.loads
        XCTAssertEqual(after, before + 1)
        XCTAssertEqual(state.live.titles, titles)
    }

    func testPastStatsExcludesOutsideReadingsAndQuotaRemainsLiveWithoutStore() throws {
        let now = Date(), (model, _, _) = try demo(at: now)
        XCTAssertTrue(model.enabledProviders.contains(.codex))
        let state = HistoryPageState()
        for period in [HistoryPeriod.week, .month] {
            state.update {
                $0.period = period
                $0.anchor = now.addingTimeInterval(-45 * 86400)
                $0.provider = .codex
            }
            let bounds = HistoryBounds(state.query, calendar: .current, now: now)
            let before = bounds.current.lowerBound - 60000
            // Earlier and later readings can inform attribution. Neither
            // belongs in this card, including the instant at the upper edge.
            func point(_ at: Int) -> HistoryQuota {
                .init(provider: .codex, scope: "a", window: "weekly", minutes: 10080,
                      reset: at + 86400000, at: at, used: 40)
            }
            func summary(_ samples: [HistoryQuota]) throws -> HistorySummary {
                try HistoryAnalytics(days: [.init(quota: samples)], query: state.query,
                                     now: now, pricing: .bundled()).periodPage().summary
            }
            let past = try summary([point(before), point(bounds.end)])
            XCTAssertNotNil(past.next)
            XCTAssertTrue(past.quota.isEmpty)
            XCTAssertEqual(try summary([point(bounds.current.lowerBound)]).quota.count, 1)
            XCTAssertEqual(past.period, period)
            let card = HistoryQuotaCard(state: HistoryPageState(pane: .quota), readings: [], model: model)
            let host = NSHostingView(rootView: VStack { card }.frame(width: 695).environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 695, height: 650), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            func elements(_ node: AnyObject) -> [AnyObject] {
                [node] + (node.accessibilityChildren?() ?? []).flatMap { elements($0 as AnyObject) }
            }
            let items = elements(host)
            XCTAssertTrue(items.contains { $0.accessibilityLabel?() == historyLabel("remaining") })
            XCTAssertTrue(items.contains { $0.accessibilityRole?() == .button &&
                $0.accessibilityLabel?() == L10n.text("common.refresh") })
        }
    }

    /// Antigravity's page is about one of its quotas at a time.
    func testQuotaPageShowsOneOfAServicesQuotas() async throws {
        let now = Date(), at = now.historyMS
        // Two past weeks of each quota, the second one's twice as large.
        var days = HistoryDay()
        for (group, model, tokens) in [("gemini", "gemini-4-neon", 200_000), ("3p", "claude-opus-5-5", 500_000)] {
            var s = HistorySegment(id: group, session: group, provider: .antigravity, start: at - 40 * 900_000, last: at, partial: false)
            for i in 0...30 {
                let time = at - (32 - i) * 900_000
                days.quota.append(.init(provider: .antigravity, scope: "a", window: group, minutes: 10080, reset: at + 3 * HistoryShard.span,
                                        at: time, used: Double(i), group: group, rollout: true))
                s.requests[String(i)] = .init(id: String(i), at: time, model: model, tokens: .init(input: tokens, read: 0, write: 0, output: 0), scope: "a")
            }
            days.segments[group] = s
        }
        let readings = try HistoryAnalytics(days: [days], query: .init(.week, anchor: now), now: now, pricing: .bundled()).periodPage().summary.quota
        XCTAssertEqual(readings.map(\.group), ["gemini", "3p"])
        let state = HistoryPageState(pane: .quota)
        let host = NSHostingView(rootView: VStack { HistoryQuotaCard(state: state, readings: readings, model: nil) }
            .frame(width: 695).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 695, height: 900), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func limit() -> [String] {
            host.layoutSubtreeIfNeeded()
            return labels(host).filter { ["60", "200"].map { historyLabel("oneWeek", "$" + $0) }.contains($0) }
        }
        XCTAssertEqual(limit(), [historyLabel("oneWeek", "$60")])
        state.quotaGroup = "3p"
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(limit(), [historyLabel("oneWeek", "$200")])
    }

    func testWalletOnlyDisclosureExpandsWithoutRecordedSpend() async throws {
        let (model, _, _) = try demo(at: Date())
        let week = try XCTUnwrap(DeepSeekSoloPresentation.week(model.deepseekWallet))
        let pane = HistoryBalance(model: model, provider: .deepseek)
        let host = NSHostingView(rootView: VStack { pane }.frame(width: 695, height: 360).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 695, height: 360), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func elements(_ node: AnyObject) -> [AnyObject] {
            [node] + (node.accessibilityChildren?() ?? []).flatMap { elements($0 as AnyObject) }
        }
        host.layoutSubtreeIfNeeded()
        let items = elements(host)
        let buttons = items.filter { $0.accessibilityRole?() == .button }
        XCTAssertEqual(buttons.count, 1)
        let disclosure = try XCTUnwrap(buttons.first)
        XCTAssertTrue(disclosure.accessibilityLabel?()?.contains(historyLabel("wallet")) == true)
        XCTAssertFalse(items.contains { $0.accessibilityLabel?() == week.accessibilityLabel })
        XCTAssertEqual(disclosure.accessibilityPerformPress?(), true)
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(elements(host).contains { $0.accessibilityLabel?() == week.accessibilityLabel })
    }

    func testStatsDisplayChoicesSurvivePendingReadsAndReopening() async throws {
        actor Reads {
            var count = 0
            func record() { count += 1 }
        }
        let reads = Reads(), sample = HistoryExample(), state = HistoryPageState()
        var actions = sample.actions()
        let load = actions.load
        actions.load = { route in
            await reads.record()
            return try await load(route)
        }
        func check(_ expected: Int, line: UInt = #line) async {
            await state.work?.value
            let count = await reads.count
            XCTAssertEqual(count, expected, line: line)
            XCTAssertNotNil(state.page?.overview, line: line)
        }
        state.connect(actions, hidden: false)
        defer { state.leave() }
        await check(1)
        state.update { $0.metric = .tokens }
        await check(1)
        state.update { $0.grouping = .model }
        await check(1)
        state.update { $0.axis = .hour }
        await check(1)
        state.update { $0.period = .month }
        let pending = state.work
        state.update { $0.metric = .value }
        XCTAssertFalse(try XCTUnwrap(pending).isCancelled)
        await check(2)
        state.update { $0.provider = .claude }
        await check(3)
        state.update { $0.project = "landing-page" }
        await check(4)
        state.update { $0.host = "machine" }
        await check(5)
        state.jump(try XCTUnwrap(state.page?.overview?.back))
        await check(6)
        state.refresh()
        await check(7)
        state.leave()
        state.connect(actions, hidden: false)
        await check(8)
        XCTAssertEqual(state.query.metric, .value)
        XCTAssertEqual(state.query.grouping, .model)
        XCTAssertEqual(state.query.axis, .hour)
    }

    func testNavigationLookupLifetimeAndPrivacy() async throws {
        let sample = HistoryExample(), stats = HistoryPageState()
        stats.connect(sample.actions(), hidden: false)
        stats.update { $0.anchor = sample.anchor }
        await stats.work?.value
        let summary = try XCTUnwrap(stats.page?.overview)
        XCTAssertEqual(summary.period, .week)
        stats.jump(summary.back)
        await stats.work?.value
        let previous = try XCTUnwrap(stats.page?.overview)
        XCTAssertEqual(previous.end, summary.start)
        stats.jump(try XCTUnwrap(previous.next))
        await stats.work?.value
        XCTAssertEqual(stats.page?.overview?.start, summary.start)
        var selected: HistoryTaskQuery?
        stats.openTasks = { selected = $0 }
        stats.update { $0.provider = .claude }
        stats.update { $0.project = "landing-page" }
        stats.openTasks { $0.range = .day(sample.anchor.historyMS) }
        XCTAssertEqual(stats.query.period, .week)
        var filter = try XCTUnwrap(selected)
        XCTAssertEqual(filter.range, .day(sample.anchor.historyMS))
        XCTAssertEqual(filter.project, "landing-page")
        XCTAssertEqual(filter.provider, .claude)
        stats.leave()
        filter.source = .local
        let state = HistoryPageState(pane: .tasks, tasks: filter)
        state.connect(sample.actions(), hidden: false)
        await state.work?.value
        XCTAssertNotNil(state.listTitles[sample.task])
        XCTAssertTrue(state.live.commands.isEmpty)
        let title = try XCTUnwrap(state.listTitles[sample.task])
        state.filter { $0.text = title }
        await state.work?.value
        let row = try XCTUnwrap(state.rows.first { $0.id == sample.task })
        state.filter { $0.result = row.result }
        await state.work?.value
        let ids = state.rows.map(\.id)
        state.openTask(row)
        XCTAssertTrue(state.live.titles.isEmpty)
        await state.work?.value
        XCTAssertEqual(state.page?.task?.count, 118)
        XCTAssertEqual(state.live.commands["server"], "npm run dev")
        let task = try XCTUnwrap(state.page?.task)
        var labels = state.live.commands
        labels["tool-0"] = "npm run build"
        let groups = task.liveTools(commands: labels)
        XCTAssertEqual(groups.first { $0.name == "npm run build" }?.count, 1)
        XCTAssertEqual(groups.reduce(0) { $0 + $1.count }, task.toolCount)
        XCTAssertTrue(task.liveTools(commands: [:]).contains { $0.name == "Bash" })
        XCTAssertEqual(HistoryFormat.time(task.task.start), "16:20")
        state.back()
        XCTAssertTrue(state.live.commands.isEmpty)
        await state.work?.value
        XCTAssertEqual(state.rows.map(\.id), ids)
        XCTAssertEqual(state.taskQuery.range, filter.range)
        XCTAssertEqual(state.taskQuery.project, filter.project)
        XCTAssertEqual(state.taskQuery.provider, filter.provider)
        XCTAssertEqual(state.taskQuery.source, .local)
        XCTAssertEqual(state.taskQuery.text, title)
        XCTAssertEqual(state.taskQuery.result, row.result)
        state.filter { $0.range = .sevenDays }
        XCTAssertEqual(state.taskQuery.project, filter.project)
        XCTAssertEqual(state.taskQuery.result, row.result)
        XCTAssertEqual(state.taskQuery.text, title)
        state.filter { $0.text = "" }
        state.connect(sample.actions(), hidden: true)
        await state.work?.value
        XCTAssertTrue(state.live.titles.isEmpty)
        XCTAssertFalse(state.rows.isEmpty)
        XCTAssertTrue(state.rows.allSatisfy { $0.project == nil })
        XCTAssertTrue(state.listTitles.isEmpty)
        state.leave()
        XCTAssertNil(state.page)
    }

    func testObsoleteListLookupCannotPublishAfterLeaving() async {
        let sample = HistoryExample(), state = HistoryPageState(pane: .tasks)
        let started = expectation(description: "lookup")
        var actions = sample.actions()
        actions.lookup = { _,_ in
            started.fulfill()
            try? await Task.sleep(for: .seconds(5))
            return HistoryText(titles: ["late":"old"])
        }
        state.connect(actions, hidden: false)
        let old = state.work
        await fulfillment(of: [started], timeout: 3)
        state.leave()
        await old?.value
        await state.work?.value
        XCTAssertTrue(state.live.titles.isEmpty)
        XCTAssertTrue(state.listTitles.isEmpty)
        XCTAssertTrue(state.rows.isEmpty)
    }

    func testFilteredExportAndClear() async throws {
        let sample = HistoryExample(), state = HistoryPageState(pane: .tasks)
        var actions = sample.actions()
        let cleared = expectation(description: "clear")
        let saved = expectation(description: "saved")
        let changed = expectation(description: "retention")
        actions.retention = { value in
            if value == .quarter { changed.fulfill() }
            return .init(retention: .quarter)
        }
        actions.clear = { cleared.fulfill() }
        actions.export = { q, interval in
            XCTAssertEqual(q.provider, .claude); XCTAssertEqual(q.project, "landing-page")
            XCTAssertEqual(interval.start, sample.anchor)
            var bytes = Data()
            try HistoryCSV.export([sample.day], in: interval, provider: q.provider, project: q.project, combined: true) {
                _,data in bytes.append(data)
            }
            return bytes
        }
        state.connect(actions, hidden: false)
        state.filter { $0.range = .day(sample.anchor.historyMS); $0.provider = .claude }
        state.filter { $0.project = "landing-page" }
        await state.work?.value

        await state.export { data in
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertTrue(text.hasPrefix("record,segment,session"))
            XCTAssertTrue(text.contains("landing-page")); XCTAssertTrue(text.contains("requests,"))
            XCTAssertFalse(text.contains("notes-app")); XCTAssertFalse(text.contains("npm test"))
            XCTAssertFalse(text.contains("quota,"))
            saved.fulfill()
        }
        state.leave()
        let general = HistoryPageState(pane: .general)
        general.connect(actions, hidden: false)
        await general.setRetention(.quarter)
        await general.work?.value
        XCTAssertEqual(general.retention, .quarter)
        await general.clear()
        await fulfillment(of: [cleared,saved,changed], timeout: 1)
        XCTAssertTrue(state.live.titles.isEmpty)
        XCTAssertNil(general.query.project)
        general.leave()
    }
}

/// Opt-in only. Run this test alone once per language so L10n starts in that
/// language. No app, local account or history file is needed.
extension HistoryPageTests {
    func testImportButtonReloadsAndClearOffersItAgain() async throws {
        let (_, _, root) = try demo(at: Date())
        let folder = root.appendingPathComponent("projects/example")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let timestamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
        let end = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-55))
        let lines = [
            #"{"type":"user","timestamp":"\#(timestamp)","promptId":"turn","message":{"role":"user"}}"#,
            #"{"type":"assistant","timestamp":"\#(end)","requestId":"r","message":{"id":"m","model":"claude-opus-5-5","usage":{"input_tokens":20,"output_tokens":10}}}"#
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: folder.appendingPathComponent("test.jsonl"))
        let observation = Date().addingTimeInterval(1)
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { observation })
        let state = HistoryPageState(pane: .general)
        let ready = expectation(description: "size"), done = expectation(description: "done")
        let again = expectation(description: "cleared")
        var hasRun = false
        let changes = state.importStatus.$row.sink { row in
            if case .idle = row { (hasRun ? again : ready).fulfill() }
            if case .done = row { hasRun = true; done.fulfill() }
        }
        defer { changes.cancel(); state.leave() }
        state.connect(.local(recorder, lookup: nil, sources: .init(homes: [.claude: [root]], files: MacFileSystem())), hidden: false)
        await fulfillment(of: [ready], timeout: 3)
        let host = NSHostingView(rootView: HistoryScreen(state: state).records.frame(width: 695, height: 360)
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 695, height: 360), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func elements(_ node: AnyObject) -> [AnyObject] {
            [node] + (node.accessibilityChildren?() ?? []).flatMap { elements($0 as AnyObject) }
        }
        let button = try XCTUnwrap(elements(host).first {
            $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == historyLabel("importStart")
        })
        XCTAssertEqual(button.accessibilityPerformPress?(), true)
        await fulfillment(of: [done], timeout: 3)
        await state.work?.value
        let imported = try await recorder.taskIndex(.init(), now: observation)
        XCTAssertEqual(imported.rows.count, 1)
        await state.clear()
        await fulfillment(of: [again], timeout: 3)
        await state.work?.value
        let empty = try await recorder.taskIndex(.init(), now: observation)
        XCTAssertTrue(empty.rows.isEmpty)
    }

    func testRecordingCardShowsOnlyTheHighestPriorityIssueAndClearsOnRefresh() async {
        let general = HistoryPageState(pane: .general)
        defer { general.leave() }
        var actions = HistoryExample().actions()
        let messages = ["unsaved", "newer", "damaged"].map { historyLabel($0) }
        let host = NSHostingView(rootView: HistoryScreen(state: general).records.frame(width: 695, height: 320)
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        for (status, issue) in [(HistoryStatus(damaged: 1, newer: true, unsaved: true), "unsaved"),
                                (.init(damaged: 1, newer: true), "newer"), (.init(damaged: 1), "damaged"), (.init(), nil)] {
            actions.retention = { _ in status }
            general.connect(actions, hidden: false)
            await general.work?.value
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(labels(host).filter(messages.contains), issue.map { [historyLabel($0)] } ?? [])
        }
    }

    func testHistoryImportRowStates() throws {
        XCTAssertNil(HistoryImportRow(.init()))
        var estimate = HistoryImportEstimate()
        estimate.bytes = 8_200_000_000; estimate.files = 2; estimate.providers = [.codex, .claude]
        let idle = try XCTUnwrap(HistoryImportRow(estimate))
        XCTAssertEqual(idle.action, "importStart")
        XCTAssertTrue(idle.detail.contains("Codex") && idle.detail.contains("Claude Code"))
        XCTAssertEqual(HistoryImportRow.providerNames(estimate.providers, language: .simplifiedChinese), "Codex 和 Claude Code")
        XCTAssertEqual(HistoryImportRow.providerNames(estimate.providers, language: .english), "Codex and Claude Code")
        let three = estimate.providers.union([.deepseek])
        XCTAssertEqual(HistoryImportRow.providerNames(three, language: .simplifiedChinese), "Codex、Claude Code 和 DeepSeek")
        XCTAssertEqual(HistoryImportRow.providerNames(three, language: .english), "Codex, Claude Code and DeepSeek")
        let five = three.union([.antigravity, .workbuddy])
        XCTAssertEqual(HistoryImportRow.providerNames(five, language: .simplifiedChinese), "Codex、Claude Code、DeepSeek、WorkBuddy 和 Antigravity")
        XCTAssertEqual(HistoryImportRow.providerNames(five, language: .english), "Codex, Claude Code, DeepSeek, WorkBuddy and Antigravity")
        let reading = HistoryImportRow.running(3100, 8200)
        XCTAssertEqual(reading.action, "importStop")
        XCTAssertEqual(try XCTUnwrap(reading.fraction), 31.0 / 82, accuracy: 0.001)
        estimate.stopped = true
        XCTAssertEqual(HistoryImportRow(estimate)?.action, "importResume")
        var result = HistoryImportResult()
        result.first = 1800000000000; result.last = 1800100000000
        result.skippedFiles = ["unreadable": 3]
        estimate.interrupted = result
        let interrupted = try XCTUnwrap(HistoryImportRow(estimate))
        XCTAssertEqual(interrupted.action, "importResume")
        XCTAssertTrue(interrupted.detail.hasSuffix(historyLabel("importMiss", "3")))
        let done = HistoryImportRow.done(result)
        XCTAssertNil(done.action); XCTAssertNil(done.fraction)
        XCTAssertTrue(done.detail.contains("3"))
    }

    func testRenderHistoryExamples() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PACER_HISTORY_RENDERS"], let language = env["PACER_HISTORY_LANGUAGE"] else { return }
        let defaults = UserDefaults.standard
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments[LanguagePreference.defaultsKey] = language
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        XCTAssertEqual(L10n.language.rawValue, language)
        let sample = HistoryExample(full: true)
        var state = HistoryPageState()
        let (model, suite, _) = try demo(at: sample.now)
        var selection = SettingsSelection(from: suite)
        selection.open(.page(.stats))
        state.connect(sample.actions(), hidden: false)
        let size = SettingsWindow.defaultContentSize
        let folder = URL(fileURLWithPath: path)
        let providers: [AgentProvider] = [.codex, .claude, .deepseek]
        func render(_ page: String, confirmation: Bool = false, full: Bool = false) async throws {
            await state.work?.value
            XCTAssertNil(state.failure)
            selection.open(.page(state.pane))
            for dark in [false, true] {
                let detail = HistoryScreen(state: state, model: model)
                let contents = VStack(alignment: .leading, spacing: 22) { detail.content }
                    .frame(width: size.width - MainWindowSidebar.width - 65).padding(.vertical, 24)
                let height = full ? ceil(NSHostingView(rootView: contents).fittingSize.height) : size.height
                let frame = CGRect(origin: .zero, size: CGSize(width: size.width, height: height))
                let shell = HStack(spacing: 0) {
                    MainWindowSidebar(selection: selection, open: { _ in }, services: providers, searchable: providers,
                                      isDisabled: { _ in false }, needsAttention: { _ in false })
                        .background(MainPalette.fill)
                    Divider()
                    if page.hasPrefix("import-") {
                        contents.fixedSize(horizontal: false, vertical: true).frame(height: height, alignment: .bottom).clipped()
                            .frame(maxWidth: .infinity)
                    } else if full { contents.frame(maxWidth: .infinity) } else { detail }
                }
                .frame(width: size.width, height: height)
                .background(MainPalette.page)
                .overlay {
                    if confirmation {
                        Color.black.opacity(0.3)
                        HistoryClearConfirmation(state: state).clipShape(RoundedRectangle(cornerRadius: 14)).shadow(radius: 18)
                    }
                }
                .environment(\.locale, L10n.locale)
                .environment(\.colorScheme, dark ? .dark : .light)
                let host = NSHostingView(rootView: shell)
                let window = NSWindow(contentRect: frame, styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                host.frame = frame
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(120))
                host.layoutSubtreeIfNeeded()
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                let name = "\(page)-\(language)-\(dark ? "dark" : "light").png"
                try data.write(to: folder.appendingPathComponent(name))
                print("rendered \(name) \(image.pixelsWide)x\(image.pixelsHigh)")
                window.contentView = nil
                window.close()
            }
        }
        state.update { $0.anchor = sample.anchor }
        if env["PACER_HISTORY_IMPORT_ONLY"] == "1" {
            state.leave()
            state = HistoryPageState(pane: .general)
            state.connect(sample.actions(empty: true), hidden: false)
            var result = HistoryImportResult()
            result.first = Calendar.current.date(from: DateComponents(year: 2026, month: 10, day: 10))!.historyMS
            result.last = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 17))!.historyMS
            let states: [(String, HistoryImportRow)] = [
                ("idle", .idle(8_200_000_000, [.codex, .claude])),
                ("idle-three", .idle(8_200_000_000, [.codex, .claude, .deepseek])),
                ("running", .running(3_100_000_000, 8_200_000_000)),
                ("stopped", .stopped(5_100_000_000)), ("done", .done(result))]
            for (name, row) in states {
                state.importRow = row
                try await render("import-" + name)
            }
            state.leave()
            return
        }
        try await render("Stats-week", full: true)
        state.update { $0.metric = .tokens; $0.grouping = .model }
        try await render("Stats-week-models", full: true)
        state.update { $0.axis = .hour }
        try await render("Stats-week-hours")
        state.update { $0.axis = .date; $0.metric = .quota }
        try await render("Stats-week-quota")
        state.update { $0.period = .month; $0.metric = .tokens; $0.grouping = .type }
        try await render("Stats-month", full: true)
        state.update { $0.period = .year; $0.metric = .value; $0.grouping = .project }
        try await render("Stats-year", full: true)
        state.leave()
        state = HistoryPageState(pane: .tasks)
        state.connect(sample.actions(), hidden: false)
        state.importRow = .idle(8_200_000_000, [.codex, .claude])
        try await render("Tasks")
        state.filter { $0.provider = .claude }
        try await render("Tasks-filter")
        state.filter { $0.provider = nil; $0.sort = .value }
        try await render("Tasks-sorted")
        state.page(HistoryTaskIndex.pageSize)
        try await render("Tasks-sorted-page2", full: true)
        state.filter { $0.sort = .newest; $0.model = "gpt-6.3-astra"; $0.slot = 24 + 8 }
        try await render("Tasks-narrowed")
        state.filter { $0.model = nil; $0.slot = nil; $0.range = .day(sample.anchor.historyMS) }
        try await render("Tasks-day")
        state.openTask(try XCTUnwrap(state.rows.first { $0.id == sample.task }))
        try await render("Task", full: true)
        state.back()
        state.leave()
        // A running task: the list keeps it on top, and its page reads live.
        let running = HistoryExample(full: true, live: true)
        let activity = running.liveActivity()
        model.activities = [activity]
        var liveActions = running.actions()
        liveActions.liveIDs = { _ in ["live": activity.id] }
        state = HistoryPageState(pane: .tasks)
        state.connect(liveActions, hidden: false)
        try await render("Tasks-running")
        state.openTask(try XCTUnwrap(state.list?.running.first))
        try await render("Task-live", full: true)
        state.leave()
        model.activities = []
        state = HistoryPageState(pane: .quota)
        state.connect(sample.actions(), hidden: false)
        state.quotaProvider = .codex
        try await render("Quota-Codex", full: true)
        state.quotaProvider = .claude
        try await render("Quota-Claude", full: true)
        state.leave()
        state = HistoryPageState(pane: .general)
        state.connect(sample.actions(), hidden: false)
        state.importRow = .idle(8_200_000_000, [.codex, .claude])
        try await render("General", full: true)
        state.leave()
    }
}

extension HistoryPageTests {
    func testLocalCollaborationTagSurvivesHiddenProjectsInDayAndTaskHeader() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var query = HistoryQuery(.day, anchor: now)
        query.hideProjectNames = true
        var day = HistoryDay()
        for origin in [HistoryOrigin.direct, .delegated] {
            let id = origin.rawValue, at = now.historyMS
            day.segments[id] = HistorySegment(id: id, session: id, provider: .codex, project: "demo",
                start: at, last: at + 2000, partial: false,
                marks: [.init(at: at, state: .running), .init(at: at + 2000, state: .completed)], origin: origin)
        }
        let a = try HistoryAnalytics(days: [day], query: query, now: now.addingTimeInterval(3), pricing: .bundled())
        let row = try XCTUnwrap(a.dayPage().tasks.first { $0.id == "delegated" })
        let page = try XCTUnwrap(a.taskPage(row.id))
        XCTAssertNil(row.project)
        XCTAssertEqual(row.places(.init(), title: ""), [.init(.collaboration, historyLabel("viaClaude"))])
        XCTAssertEqual(page.task.places(.init(), title: ""), row.places(.init(), title: ""))
        XCTAssertEqual(L10n.text("history.viaClaude", language: .english), "Via Claude")
        XCTAssertEqual(L10n.text("history.viaClaude", language: .simplifiedChinese), "协作")
        let direct = try XCTUnwrap(a.dayPage().tasks.first { $0.id == "direct" })
        XCTAssertFalse(direct.places(.init(), title: "").contains { $0.kind != .project })
    }
}

extension HistoryPageTests {
    func testStatsBarOpensTasksForThatDay() async throws {
        _ = NSApplication.shared
        let sample = HistoryExample(), state = HistoryPageState()
        state.update { $0.anchor = sample.anchor }
        state.connect(sample.actions(), hidden: false)
        defer { state.leave() }
        await state.work?.value
        var selection: HistoryTaskQuery?
        state.openTasks = { selection = $0 }
        let overview = try XCTUnwrap(state.page?.overview)
        XCTAssertEqual(overview.bins.count, 7)
        let view = HistoryStatsUsage(state: state, overview: overview, metric: state.query.metric).frame(width: 660)
        let host = NSHostingView(rootView: AnyView(view))
        let size = host.fittingSize
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(.init(x: -16000, y: 0))
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        func click(_ x: CGFloat, _ y: CGFloat) async throws {
            host.layoutSubtreeIfNeeded()
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(e)
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        // The last column is the anchor's day; click from the legend upward
        // until the plot takes it.
        var y: CGFloat = 30
        while selection == nil, y < size.height / 2 {
            try await click(560, y)
            y += 12
        }
        let query = try XCTUnwrap(selection)
        XCTAssertEqual(query.range, .day(sample.anchor.historyMS))
        XCTAssertEqual(state.query.period, .week)
        let list = HistoryPageState(pane: .tasks, tasks: query)
        list.connect(sample.actions(), hidden: false)
        defer { list.leave() }
        await list.work?.value
        XCTAssertFalse(list.rows.isEmpty)
        XCTAssertTrue(list.rows.allSatisfy { $0.day == sample.anchor.historyMS })
        // A month of a year opens that month.
        let year = try HistoryOverview.make(days: [sample.day], query: .init(.year, anchor: sample.anchor), now: sample.now,
                                        pricing: .bundled())
        XCTAssertEqual(year.bins.count, 12)
        let december = try XCTUnwrap(year.bins.last)
        XCTAssertEqual(HistoryStatsUsage.range(year, bin: 11), .span(december.start, december.end))
    }

    func testFiveHourWindowBarOpensThatWindowsTasks() async throws {
        _ = NSApplication.shared
        let sample = HistoryExample(full: true), state = HistoryPageState(pane: .quota)
        state.connect(sample.actions(), hidden: false)
        defer { state.leave() }
        await state.work?.value
        var selection: HistoryTaskQuery?
        state.openTasks = { selection = $0 }
        let readings = try HistoryAnalytics(days: [sample.day], query: .init(.week, anchor: sample.anchor), now: sample.now,
                                            pricing: .bundled()).recentQuota()
        let allowance = try XCTUnwrap(readings.first { $0.minutes == 300 && $0.windows.count > 1 })
        XCTAssertTrue(allowance.windows.contains { $0.exhaustedAt != nil })
        let host = NSHostingView(rootView: AnyView(VStack(alignment: .leading, spacing: 8) {
            HistoryWindows(state: state, allowance: allowance)
        }.frame(width: 660)))
        let size = host.fittingSize
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(.init(x: -16000, y: 0))
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        // The first column, in the middle of the plot.
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 12, y: size.height - 70), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(e)
        }
        try await Task.sleep(for: .milliseconds(60))
        let query = try XCTUnwrap(selection)
        let first = allowance.windows[0], now = Int((sample.now.timeIntervalSince1970 * 1000).rounded())
        XCTAssertEqual(query.range, .span(first.start, max(first.start + 1, min(first.reset, now))))
        XCTAssertEqual(query.provider, allowance.provider)
    }

    func testLiveReviewUsesTheIslandReviewer() async throws {
        var sample = OverviewExample()
        sample.addReview("local", to: "page")
        sample.addReview("away", to: "remote")
        let (model, _, root) = try demo(at: sample.now)
        model.activities = sample.activities.filter { $0.id != sample.ids["away"] }
        let actions = sample.actions(sample.recorder(in: root))
        for id in ["local", "away"] {
            let link = HistoryTaskLink(id: id, day: sample.now.historyMS, last: sample.now.historyMS)
            let state = HistoryPageState(pane: .tasks, task: link)
            state.connect(actions, hidden: false)
            defer { state.leave() }
            await state.work?.value
            let page = try XCTUnwrap(state.page?.task), live = try XCTUnwrap(page.live)
            let host = NSHostingView(rootView: HistoryLiveSection(state: state, page: page, live: live, model: model).frame(width: 700))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.layoutSubtreeIfNeeded()
            try await TestWait.until { !state.liveIDs.isEmpty }
            XCTAssertEqual(state.liveIDs[id], sample.ids[id + "-reviewer"], id)
        }
    }

    func testRunningTasksReadAgainWhileShownAndStopWhenHiddenOrDone() async throws {
        actor Reads {
            var revision: UInt64 = 1, lists = 0, loads = 0, done = false
            func bump() { revision += 1 }
            func list() { lists += 1 }
            func load() { loads += 1 }
            func finish() { done = true }
        }
        let reads = Reads(), running = HistoryExample(full: true, live: true)
        let ended = HistoryExample(full: true, live: true, finished: true).actions()
        var actions = running.actions()
        let tasks = actions.tasks, load = actions.load
        actions.tasks = { query, offset in
            await reads.list()
            return await reads.done ? try await ended.tasks(query, offset) : try await tasks(query, offset)
        }
        actions.load = { route in
            await reads.load()
            return await reads.done ? try await ended.load(route) : try await load(route)
        }
        actions.revision = { _ in await reads.revision }
        HistoryPageState.livePeriod = .milliseconds(20)
        defer { HistoryPageState.livePeriod = .seconds(2) }
        /// Whether a write makes the page read again within the wait.
        func readsAfterWrite(_ count: @escaping () async -> Int) async throws -> Bool {
            let before = await count()
            await reads.bump()
            return try await TestWait.until { await count() > before }
        }
        /// Whether the page stays put after a write.
        func idleAfterWrite(_ count: () async -> Int) async throws -> Bool {
            let before = await count()
            await reads.bump()
            try await Task.sleep(for: .milliseconds(120))
            return await count() == before
        }
        let lists = { await reads.lists }, loads = { await reads.loads }

        let state = HistoryPageState(pane: .tasks)
        state.connect(actions, hidden: false)
        defer { state.leave() }
        await state.work?.value
        let row = try XCTUnwrap(state.list?.running.first)
        XCTAssertEqual(state.list?.running.map(\.id), ["live"])
        let list = try XCTUnwrap(state.list), days = HistoryTaskTables.days(list.rows, above: list.running)
        XCTAssertTrue(list.rows.contains { $0.id == "live" })
        XCTAssertEqual(days.flatMap(\.rows).count, list.rows.count - 1, "A running task is listed once")
        XCTAssertEqual(days.map(\.day), days.map(\.day).sorted(by: >))
        XCTAssertTrue(state.rows.contains { $0.id == row.id }, "a running task also keeps its place in the list")

        // The list reads again only after a write, and keeps its rows while it does.
        let quiet = await lists()
        try await Task.sleep(for: .milliseconds(120))
        let unchanged = await lists()
        XCTAssertEqual(unchanged, quiet)
        let listed = try await readsAfterWrite(lists)
        XCTAssertTrue(listed)
        XCTAssertNotNil(state.list)

        // The running task's page reads again after each write.
        state.openTask(row)
        await state.work?.value
        XCTAssertNotNil(state.page?.task?.live)
        let loaded = try await readsAfterWrite(loads)
        XCTAssertTrue(loaded)
        XCTAssertNotNil(state.page?.task?.live)

        // Hidden, it does not read; shown again, it catches up at once.
        state.setLiveVisible(false)
        let hidden = try await idleAfterWrite(loads)
        XCTAssertTrue(hidden)
        let before = await loads()
        state.setLiveVisible(true)
        let caughtUp = try await TestWait.until { await loads() > before }
        XCTAssertTrue(caughtUp)

        // Once the task ends, the page shows it ended and stops reading.
        await reads.finish()
        await reads.bump()
        let closed = try await TestWait.until { state.page?.task?.live == nil }
        XCTAssertTrue(closed)
        XCTAssertEqual(state.page?.task?.task.result, .completed)
        let stopped = try await idleAfterWrite(loads)
        XCTAssertTrue(stopped)

        // Back on the list, the ended task leaves the running card at once
        // and keeps its place in the list; nothing reads after that.
        state.back()
        let left = try await TestWait.until { state.list?.running.isEmpty == true }
        XCTAssertTrue(left)
        XCTAssertTrue(state.rows.contains { $0.id == row.id })
        let settled = try await idleAfterWrite(lists)
        XCTAssertTrue(settled)
    }

    func testPagesAndBackKeepThePageAndViewport() async throws {
        _ = NSApplication.shared
        let sample = HistoryExample(full: true)
        var query = HistoryTaskQuery()
        query.range = .thirtyDays
        let state = HistoryPageState(pane: .tasks, tasks: query)
        state.connect(sample.actions(), hidden: false)
        defer { state.leave() }
        await state.work?.value
        let total = try XCTUnwrap(state.list?.total)
        XCTAssertGreaterThan(total, 100)
        XCTAssertEqual(state.rows.count, HistoryTaskIndex.pageSize)
        let size = CGSize(width: 759, height: 660)
        let host = NSHostingView(rootView: HistoryScreen(state: state).frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(.init(x: -16000, y: 0))
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func firstScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap(firstScroll).first
        }
        func layout() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded()
        }
        try await layout()
        let scroll = try XCTUnwrap(firstScroll(host))
        let document = try XCTUnwrap(scroll.documentView)
        // The next page opens at its top.
        document.scroll(NSPoint(x: 0, y: document.bounds.maxY - scroll.contentSize.height))
        try await layout()
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        state.page(HistoryTaskIndex.pageSize)
        await state.work?.value
        try await layout()
        XCTAssertEqual(state.list?.offset, HistoryTaskIndex.pageSize)
        XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 1)
        let ids = state.rows.map(\.id)
        XCTAssertEqual(ids.count, min(HistoryTaskIndex.pageSize, total - HistoryTaskIndex.pageSize))
        document.scroll(NSPoint(x: 0, y: document.bounds.maxY - scroll.contentSize.height))
        try await layout()
        let position = scroll.contentView.bounds.minY
        XCTAssertGreaterThan(position, 0)
        state.openTask(try XCTUnwrap(state.rows.last))
        await state.work?.value
        try await layout()
        XCTAssertNotNil(state.page?.task)
        state.back()
        try await layout()
        XCTAssertEqual(state.rows.map(\.id), ids)
        XCTAssertEqual(state.taskQuery.range, .thirtyDays)
        XCTAssertEqual(scroll.contentView.bounds.minY, position, accuracy: 1)
        // A filter starts again from the first page.
        state.filter { $0.sort = .tokens }
        await state.work?.value
        XCTAssertEqual(state.list?.offset, 0)
        let tokens = state.rows.map(\.usage.tokens.total)
        XCTAssertEqual(tokens, tokens.sorted(by: >))
    }
}

extension HistoryPageTests {
    func testTaskTagsInBothLanguagesAndMachineChoices() throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let cases: [(HistoryTransport, String?, HistoryOrigin, String?, String?)] = [
            (.local, nil, .direct, nil, nil),
            (.local, nil, .delegated, "Via Claude", "协作"),
            (.ssh, "one", .direct, "dev-box", "dev-box"),
            (.wsl, "two", .direct, "WSL · Ubuntu", "WSL · Ubuntu"),
            (.ssh, "one", .delegated, "Via Claude · dev-box", "协作 · dev-box")
        ]
        var day = HistoryDay()
        for (index, (transport, host, origin, _, _)) in cases.enumerated() {
            let id = String(index), at = base.historyMS + index * 1000
            day.segments[id] = .init(id: id, session: id, provider: .codex, host: host, project: "sample-app",
                start: at, last: at + 1000, partial: false, marks: [.init(at: at, state: .running)],
                origin: origin, transport: transport)
        }
        let data = try HistoryAnalytics(days: [day], query: .init(.day, anchor: base),
                                        now: base.addingTimeInterval(10), pricing: .bundled())
        let names = HistoryMachineNames(["one": "dev-box", "two": "Ubuntu"])
        for (index, (transport, host, origin, en, zh)) in cases.enumerated() {
            let list = try XCTUnwrap(data.dayPage().tasks.first { $0.id == String(index) })
            let detail = try XCTUnwrap(data.taskPage(list.id))
            for row in [list, detail.task] {
                XCTAssertEqual(row.sourceTag(names, language: .english), en)
                XCTAssertEqual(row.sourceTag(names, language: .simplifiedChinese), zh)
                // As parts: the machine, then the collaboration, then the project.
                let machine = (transport == .local ? nil : names.name(host ?? "", transport: transport)).map { (transport == .wsl ? "WSL · " : "") + $0 }
                XCTAssertEqual(row.places(names, title: "Fix the tests"), [machine.map { .init(.server, $0) },
                    origin == .delegated ? .init(.collaboration, historyLabel("viaClaude")) : nil, .init(.project, "sample-app")].compactMap { $0 })
                XCTAssertFalse(row.places(names, title: "sample-app").contains { $0.kind == .project })
            }
        }
        let combined = try XCTUnwrap(data.taskPage("4")?.task)
        let linux = try XCTUnwrap(data.taskPage("3")?.task)
        for map in [HistoryMachineNames(), .init(["one": "user@host", "two": "/invalid"]),
                    .init(["one": String(repeating: "x", count: 65), "two": "WSL"])] {
            XCTAssertEqual(combined.sourceTag(map, language: .english), "Via Claude · SSH")
            XCTAssertEqual(combined.sourceTag(map, language: .simplifiedChinese), "协作 · SSH")
            XCTAssertEqual(linux.sourceTag(map), "WSL")
        }
        let duplicate = HistoryChoices(names: .init(["abcd1": "Box", "abcd2": "Box"]),
            transports: ["abcd1": .ssh, "abcd2": .ssh, "wxyz": .wsl, "pqrs": .ssh, "rstu": .ssh])
        XCTAssertEqual(duplicate.sources.prefix(3).map(\.0), [nil, .local, .collaboration])
        XCTAssertEqual(duplicate.sources.dropFirst(3).map(\.1),
                       ["Box · abcd1", "Box · abcd2", "SSH · pqrs", "SSH · rstu", "WSL"])
        XCTAssertEqual(L10n.text("history.importTitle", language: .english), "Import earlier records from this Mac")
        XCTAssertEqual(L10n.text("history.importTitle", language: .simplifiedChinese), "导入本机以前的记录")
    }

    func testSourceAndProjectPagingBackRemoteDetailAndPrivacy() async throws {
        let clock = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 13))!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { clock })
        let base = clock.historyMS - 600_000
        let hosts: [String?] = [nil, nil, "first", "second"]
        recorder.queue.sync {
            recorder.store.edit(HistoryStore.day(base)) { day in
                for (j, host) in hosts.enumerated() {
                    for i in 0...60 {
                        let at = base + (j * 61 + i) * 2000
                        let id = String(at)
                        var row = HistorySegment(id: id, session: id, provider: .codex, host: host, project: "sample-app",
                            start: at, last: at + 1500, partial: false,
                            marks: [.init(at: at, state: .running), .init(at: at + 1500, state: .completed)],
                            origin: j == 1 || j == 2 ? .delegated : .direct,
                            transport: host == nil ? .local : j == 2 ? .ssh : .wsl)
                        row.requests[id] = .init(id: id, at: at + 500, tokens: .init(output: 20))
                        row.tools[id] = .init(id: id, name: "Read", start: at + 500, end: at + 1000)
                        day.segments[id] = row
                    }
                }
            }
        }
        let longName = String(repeating: "dev-", count: 16)
        var actions = HistorySourceActions.local(recorder, lookup: nil, now: { clock })
        actions.names = { HistoryMachineNames(["first": longName, "second": "Ubuntu"]) }
        actions.lookup = { items, _ in
            XCTAssertTrue(items.allSatisfy { $0.host == nil && $0.transport == .local })
            return HistoryText()
        }
        let stats = HistoryPageState()
        stats.connect(actions, hidden: false)
        stats.update { $0.anchor = clock }
        await stats.work?.value
        XCTAssertEqual(stats.choices.project("sample-app", host: nil), "sample-app")
        XCTAssertEqual(stats.choices.project("sample-app", host: "second"), "sample-app · WSL · Ubuntu")
        stats.update { $0.project = "sample-app"; $0.host = "first" }
        await stats.work?.value
        XCTAssertEqual(stats.page?.overview?.projects.map(\.host), ["first"])
        stats.update { $0.host = "second" }
        XCTAssertNil(stats.page)
        await stats.work?.value
        XCTAssertEqual(stats.page?.overview?.projects.map(\.host), ["second"])
        var selection: HistoryTaskQuery?
        stats.openTasks = { selection = $0 }
        stats.openTasks { $0.range = .day(base) }
        stats.leave()
        let state = HistoryPageState(pane: .tasks, tasks: try XCTUnwrap(selection))
        defer { state.leave() }
        state.connect(actions, hidden: false)
        await state.work?.value
        XCTAssertEqual(state.taskQuery.host, "second")
        XCTAssertEqual(state.choices.project("sample-app", host: "second"), "sample-app · WSL · Ubuntu")
        XCTAssertEqual(state.choices.source(.machine("first")), longName)
        XCTAssertEqual(state.choices.source(.machine("second")), "WSL · Ubuntu")
        func pageAndBack(_ expected: Int) async throws {
            XCTAssertEqual(state.rows.count, HistoryTaskIndex.pageSize)
            XCTAssertEqual(state.list?.total, expected)
            state.page(HistoryTaskIndex.pageSize)
            await state.work?.value
            XCTAssertEqual(state.rows.count, min(HistoryTaskIndex.pageSize, expected - HistoryTaskIndex.pageSize))
            let ids = state.rows.map(\.id), offset = state.list?.offset, filter = state.taskQuery
            let row = try XCTUnwrap(state.rows.last)
            state.openTask(row)
            await state.work?.value
            let page = try XCTUnwrap(state.page?.task)
            XCTAssertEqual(state.page?.daySnapshot?.work.map(\.root), [row.id])
            XCTAssertEqual(page.requests.count, 1)
            XCTAssertEqual(page.tools.first?.name, "Read")
            if row.host != nil {
                XCTAssertTrue(state.live.titles.isEmpty && state.live.commands.isEmpty)
                XCTAssertTrue(state.page?.daySnapshot?.taskSegments(row.id).isEmpty == true)
            }
            state.back()
            XCTAssertEqual(state.rows.map(\.id), ids)
            XCTAssertEqual(state.list?.offset, offset)
            XCTAssertEqual(state.taskQuery.source, filter.source)
            XCTAssertEqual(state.taskQuery.host, filter.host)
            XCTAssertEqual(state.taskQuery.project, filter.project)
        }
        try await pageAndBack(61)
        state.filter { $0.host = "first" }
        await state.work?.value
        XCTAssertTrue(state.rows.allSatisfy { $0.host == "first" })
        try await pageAndBack(61)
        for source in [HistoryTaskSource.local, .collaboration, .machine("first"), .machine("second")] {
            state.filter { $0.source = source; $0.project = nil; $0.host = nil }
            await state.work?.value
            try await pageAndBack(source == .collaboration ? 122 : 61)
            XCTAssertTrue(state.rows.allSatisfy(source.matches))
        }
        state.filter { $0.source = .machine("first"); $0.project = "sample-app"; $0.host = "first" }
        await state.work?.value
        let row = try XCTUnwrap(state.rows.first)
        let list = HistoryTasks(state: state, title: "", tasks: [row], columns: TaskColumn.all(690))
        _ = NSApplication.shared
        // Offscreen AppKit scroll areas expose no children. Host the row buttons directly.
        let view = NSHostingView(rootView: list.table.frame(width: 690, height: 160).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: view.fittingSize), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        func saysPlaces(_ node: AnyObject) -> Bool {
            if node.accessibilityRole?() == .button, let label: String = node.accessibilityLabel?(),
               label.contains(longName + ", " + historyLabel("viaClaude")) { return true }
            return (node.accessibilityChildren?() ?? []).contains { saysPlaces($0 as AnyObject) }
        }
        XCTAssertTrue(saysPlaces(view), "The row draws a long name short and speaks all of it")
        state.connect(actions, hidden: true)
        await state.work?.value
        XCTAssertNil(state.taskQuery.project)
        XCTAssertNil(state.taskQuery.host)
        XCTAssertEqual(state.choices.source(.machine("first")), "SSH")
        XCTAssertEqual(state.choices.source(.machine("second")), "WSL")
        XCTAssertTrue(state.folders.isEmpty && state.rows.allSatisfy { $0.project == nil })
        XCTAssertEqual(row.sourceTag(state.choices.names), historyLabel("viaClaude") + " · SSH")
        state.filter { $0.text = longName }
        await state.work?.value
        XCTAssertTrue(state.rows.isEmpty)
    }
}
