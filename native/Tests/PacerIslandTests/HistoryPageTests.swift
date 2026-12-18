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

    init(full: Bool = false) {
        let monday = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 14))!.historyMS
        let span = HistoryShard.span
        anchor = (monday + 2 * span).historyDate
        now = (monday + 5 * span - 1).historyDate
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
                for q in 0..<96 {
                    let at = date + q * 900000
                    let rise = min(10, steps.filter { $0 < at }.count)
                    used = cycle * 10 + rise
                    result.quota.append(.init(provider: provider, scope: "demo", window: "w", minutes: 10080, reset: reset,
                                              at: at, used: Double(used), rollout: true))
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
        day = result
    }
    func actions(empty: Bool = false) -> HistorySourceActions {
        .init(load: { route in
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
        }, retention: { $0 ?? .year }, clear: {}, export: { _,_ in Data() })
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
        let scale = HistoryTimeline.SpeedScale(page.timeline)
        XCTAssertEqual(scale.top, 140)
        let fast = try XCTUnwrap(page.timeline.first?.rate)
        XCTAssertEqual(fast, 1700)
        XCTAssertTrue(scale.dot(fast).hollow)
        XCTAssertEqual(scale.dot(fast).y, scale.y(scale.top))
        XCTAssertFalse(scale.dot(scale.top).hollow)
        XCTAssertEqual(scale.dot(100).y, scale.y(100))
        XCTAssertEqual(page.requests.first?.throughput, 1700)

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
        XCTAssertEqual(HistoryTimeline.SpeedScale(visible).top, 160)
        XCTAssertEqual(HistoryTimeline.SpeedScale(page.timeline).top, 400)
        XCTAssertEqual(HistoryTimeline.SpeedScale([]).top, 0)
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
        let page = try XCTUnwrap(data.taskPage(segment.session))
        let summary = data.periodPage().summary
        let cycle = try XCTUnwrap(summary.quota.first?.cycles.last)
        XCTAssertNil(cycle.capTokens)
        XCTAssertTrue(cycle.observations.contains { $0.tokensPerPoint == 0 })
        func contents(_ summary: HistorySummary) -> some View {
            VStack {
                HistoryTaskView(state: state, page: page)
                HistoryQuotaCard(state: state, summary: summary, model: nil)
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
        XCTAssertFalse(texts.contains(historyLabel("waitLegend")))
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
        XCTAssertEqual(L10n.text("history.comparison.week", language: .english), "Same time last week")
        XCTAssertEqual(L10n.text("history.compare.week", language: .english), "the same time last week")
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
        let state = HistoryPageState()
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
        func loaded() async throws -> HistorySummary {
            host.layoutSubtreeIfNeeded()
            await Task.yield()
            await state.work?.value
            return try XCTUnwrap(state.page?.summary)
        }
        let empty = try await loaded()
        XCTAssertNil(empty.usage)
        XCTAssertTrue(empty.spending.isEmpty)

        let at = start.historyMS
        let request = HistoryRequest(id: "request", at: at, tokens: .init(input: 20, read: 0, write: 0, output: 10))
        source.submit(.init(rows: [.init(thread: "test", turn: "one", parent: nil, project: "notes-app", model: nil,
                                         started: at, continuation: false, at: at, fact: .request(request))]))
        await recorder.flush()
        XCTAssertNil(state.page?.summary?.usage)
        host.rootView = pane(active: true)
        let refreshed = try await loaded()
        XCTAssertEqual(refreshed.usage?.tasks, 1)

        host.rootView = pane(active: true, visible: false)
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        XCTAssertNil(state.page)
        try await recorder.clear()
        host.rootView = pane(active: true)
        let reopened = try await loaded()
        XCTAssertNil(reopened.usage)
    }

    func testPastQuotaCardOmitsLiveControlsWhenNoReadingsInPeriod() throws {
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
            let card = HistoryQuotaCard(state: state, summary: past, model: model)
            let host = NSHostingView(rootView: card.frame(width: 695).environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 695, height: 300), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            func elements(_ node: AnyObject) -> [AnyObject] {
                [node] + (node.accessibilityChildren?() ?? []).flatMap { elements($0 as AnyObject) }
            }
            let items = elements(host)
            let values = items.compactMap { item -> String? in
                guard item.accessibilityRole?() == .staticText else { return nil }
                return item.accessibilityValue?()
            }
            XCTAssertTrue(values.contains(historyLabel("noQuota")))
            XCTAssertFalse(items.contains { $0.accessibilityRole?() == .button })
        }
    }

    func testWalletOnlyDisclosureExpandsWithoutRecordedSpend() async throws {
        let (model, _, _) = try demo(at: Date())
        let state = HistoryPageState()
        state.update { $0.provider = .deepseek }
        let week = try XCTUnwrap(DeepSeekSoloPresentation.week(model.deepseekWallet))
        let pane = HistorySpending(state: state, summary: nil, model: model)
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

    func testNavigationLookupLifetimeAndPrivacy() async throws {
        let sample = HistoryExample(), state = HistoryPageState()
        state.connect(sample.actions(), hidden: false)
        state.update { $0.anchor = sample.anchor }
        await state.work?.value
        let summary = try XCTUnwrap(state.page?.summary)
        XCTAssertEqual(summary.period, .week)
        state.jump(summary.back)
        await state.work?.value
        let previous = try XCTUnwrap(state.page?.summary)
        XCTAssertEqual(previous.next, summary.start)
        state.jump(try XCTUnwrap(previous.next))
        await state.work?.value
        XCTAssertEqual(state.page?.summary?.start, summary.start)
        state.openDay(sample.anchor.historyMS)
        await state.work?.value
        XCTAssertNotNil(state.live.titles[sample.task])
        XCTAssertTrue(state.live.commands.isEmpty)
        state.openTask(sample.task)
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
        XCTAssertNotNil(state.page?.day)
        state.connect(sample.actions(), hidden: true)
        await state.work?.value
        XCTAssertTrue(state.live.titles.isEmpty)
        XCTAssertTrue(state.page?.day?.tasks.allSatisfy { $0.project == nil } == true)
        state.leave()
        XCTAssertNil(state.page)
    }

    func testObsoleteLookupCannotPublishAndBackRestoresPeriod() async {
        let sample = HistoryExample(), state = HistoryPageState()
        let started = expectation(description: "lookup")
        var actions = sample.actions()
        actions.lookup = { _,_ in
            started.fulfill()
            try? await Task.sleep(for: .seconds(5))
            return HistoryText(titles: ["late":"old"])
        }
        state.connect(actions, hidden: false)
        state.update { $0.anchor = sample.anchor; $0.period = .month; $0.provider = .claude }
        state.openDay(sample.anchor.historyMS)
        let old = state.work
        await fulfillment(of: [started], timeout: 3)
        state.back()
        await old?.value
        await state.work?.value
        XCTAssertTrue(state.live.titles.isEmpty)
        XCTAssertEqual(state.page?.summary?.period, .month)
        XCTAssertEqual(state.query.provider, .claude)
        state.leave()
    }

    func testFilteredExportAndClear() async throws {
        let sample = HistoryExample(), state = HistoryPageState()
        var actions = sample.actions()
        let cleared = expectation(description: "clear")
        let saved = expectation(description: "saved")
        let changed = expectation(description: "retention")
        actions.retention = { value in
            if value == .quarter { changed.fulfill() }
            return .quarter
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
        state.update { $0.anchor = sample.anchor; $0.period = .day; $0.provider = .claude }
        state.update { $0.project = "landing-page" }
        await state.work?.value
        await state.setRetention(.quarter)
        await state.work?.value
        XCTAssertEqual(state.retention, .quarter)
        await state.export { data in
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertTrue(text.hasPrefix("record,segment,session"))
            XCTAssertTrue(text.contains("landing-page")); XCTAssertTrue(text.contains("requests,"))
            XCTAssertFalse(text.contains("notes-app")); XCTAssertFalse(text.contains("npm test"))
            XCTAssertFalse(text.contains("quota,"))
            saved.fulfill()
        }
        await state.clear()
        await fulfillment(of: [cleared,saved,changed], timeout: 1)
        XCTAssertTrue(state.live.titles.isEmpty)
        XCTAssertNil(state.query.project)
        state.leave()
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
        let state = HistoryPageState()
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
        XCTAssertEqual(state.page?.summary?.usage?.tasks, 1)
        await state.clear()
        await fulfillment(of: [again], timeout: 3)
        await state.work?.value
        XCTAssertNil(state.page?.summary?.usage)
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
        let reading = HistoryImportRow.running(3100, 8200)
        XCTAssertEqual(reading.action, "importStop")
        XCTAssertEqual(try XCTUnwrap(reading.fraction), 31.0 / 82, accuracy: 0.001)
        estimate.stopped = true
        XCTAssertEqual(HistoryImportRow(estimate)?.action, "importResume")
        var result = HistoryImportResult()
        result.first = 1800000000000; result.last = 1800100000000
        result.skippedFiles = ["unreadable": 3]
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
        let sample = HistoryExample(full: true), state = HistoryPageState()
        let (model, suite, _) = try demo(at: sample.now)
        var selection = SettingsSelection(from: suite)
        selection.open(.page(.history))
        state.connect(sample.actions(), hidden: false)
        let size = SettingsWindow.defaultContentSize
        let folder = URL(fileURLWithPath: path)
        let providers: [AgentProvider] = [.codex, .claude, .deepseek]
        func render(_ page: String, confirmation: Bool = false, full: Bool = false) async throws {
            await state.work?.value
            XCTAssertNil(state.failure)
            XCTAssertNotNil(state.page)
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
        try await render("Week")
        try await render("Week-full", full: true)
        state.update { $0.period = .month; $0.metric = .tokens; $0.grouping = .type }
        try await render("Month")
        state.update { $0.period = .day; $0.metric = .time }
        try await render("Day")
        try await render("Clear", confirmation: true)
        state.update { $0.metric = .quota }
        try await render("Day-quota")
        state.openTask(sample.task)
        try await render("Task")
        try await render("Task-full", full: true)
        state.back()
        state.connect(sample.actions(empty: true), hidden: false)
        try await render("Empty")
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
        XCTAssertEqual(HistoryFormat.source(row), historyLabel("viaClaude"))
        XCTAssertEqual(HistoryFormat.source(page.task), HistoryFormat.source(row))
        XCTAssertEqual(L10n.text("history.viaClaude", language: .english), "Via Claude")
        XCTAssertEqual(L10n.text("history.viaClaude", language: .simplifiedChinese), "协作")
        let direct = try XCTUnwrap(a.dayPage().tasks.first { $0.id == "direct" })
        XCTAssertNil(HistoryFormat.source(direct))
    }
}
