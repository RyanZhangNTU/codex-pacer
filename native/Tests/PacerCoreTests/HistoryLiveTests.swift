import XCTest
@testable import PacerCore

/// A running task's page carries its live readings: the current turn, what is
/// still running, the latest speed and context, and the last quarter hour.
final class HistoryLiveTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Singapore")!
        return value
    }
    private var noon: Int { calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 12))!.historyMS }
    private let minute = 60_000

    /// Turn one ran 11:00–11:10 and compacted; turn two started at 11:40 and
    /// is still working at noon.
    private func day(waiting: Bool = false, finished: Bool = false) -> HistoryDay {
        let first = noon - 60 * minute, second = noon - 20 * minute
        var one = HistorySegment(id: "s1", session: "task", provider: .claude, project: "notes-app", model: "claude-opus-5-5",
                                 start: first, last: first + 10 * minute, partial: false,
                                 marks: [.init(at: first, state: .running), .init(at: first + 10 * minute, state: .completed)])
        var two = HistorySegment(id: "s2", session: "task", provider: .claude, project: "notes-app", model: "claude-opus-5-5",
                                 start: second, last: noon - 5_000, partial: false, marks: [.init(at: second, state: .running)])
        if waiting { two.marks.append(.init(at: noon - 60_000, state: .waitingForBackground)) }
        if finished { two.marks.append(.init(at: noon - 5_000, state: .completed)) }
        func request(_ id: String, _ start: Int, context: Int, output: Int = 1_000) -> HistoryRequest {
            .init(id: id, at: start + 10_000, model: "claude-opus-5-5",
                  tokens: .init(input: 100, read: context - 200, write: 100, write1h: 100, output: output),
                  start: start, end: start + 10_000, ttft: 1_000, timing: .reported, firstOutput: .reported,
                  context: context, capacity: 200_000, scope: "demo")
        }
        one.requests["a"] = request("a", first + minute, context: 90_000)
        // Left open in an earlier turn: not part of what runs now.
        one.tools["stale"] = .init(id: "stale", name: "Bash", start: first + 2 * minute, end: nil, mode: .foreground)
        one.compactions = [.init(at: first + 5 * minute, trigger: .automatic)]
        for (i, offset) in [19, 17, 12, 8, 3].enumerated() {
            two.requests["r\(i)"] = request("r\(i)", noon - offset * minute, context: 40_000 + i * 10_000, output: 1_000 + i * 500)
        }
        // Its end never arrived, but a later request shows it returned.
        two.tools["returned"] = .init(id: "returned", name: "Read", start: noon - 13 * minute, end: nil, mode: .foreground)
        two.tools["test"] = .init(id: "test", name: "Bash", start: noon - 90_000, end: nil, mode: .foreground)
        two.tools["server"] = .init(id: "server", name: "Bash", start: noon - 18 * minute, end: nil, mode: .background)
        two.tools["build"] = .init(id: "build", name: "Bash", start: noon - 16 * minute, end: noon - 14 * minute, mode: .background)
        two.tools["job"] = .init(id: "job", name: "Bash", start: noon - 2 * minute, end: nil, mode: .background, parent: "server")
        two.compactions = [.init(at: noon - 10 * minute, trigger: .automatic), .init(at: noon - 9 * minute, trigger: .manual)]
        two.context = 95_000; two.capacity = 200_000; two.contextAt = noon - 60_000
        var day = HistoryDay()
        day.segments = ["s1": one, "s2": two]
        return day
    }

    private func page(_ day: HistoryDay, now: Int) throws -> HistoryTaskPage {
        let at = now.historyDate
        let analytics = try HistoryAnalytics(days: [day], query: .init(.day, anchor: noon.historyDate), now: at, calendar: calendar,
                                             pricing: .bundled())
        let row = try XCTUnwrap(analytics.taskRows().first)
        return try XCTUnwrap(analytics.taskPage(row.id))
    }

    /// Pacer restarted while the turn ran: the log it read back has the prompt
    /// a little earlier or later than the live record.
    func testATurnReadBackInPartStillBeginsWithItsMessage() throws {
        let second = noon - 20 * minute
        for early in [25, -25] {
            let live = day()
            var log = try XCTUnwrap(live.segments["s2"])
            log.start = second - early; log.partial = true; log.marks = []
            log.requests = log.requests.filter { $0.key == "r1" }; log.tools = [:]; log.compactions = []
            var back = HistoryDay()
            back.segments = ["s2": log]
            let analytics = try HistoryAnalytics(days: [live, back], query: .init(.day, anchor: noon.historyDate), now: noon.historyDate,
                                                 calendar: calendar, pricing: .bundled())
            let page = try XCTUnwrap(analytics.taskPage("task")), start = min(second, second - early)
            XCTAssertEqual(page.messages.map(\.at), [noon - 60 * minute, start], "\(early)")
            XCTAssertEqual(page.live?.turnStart, start, "\(early)")
            XCTAssertEqual(page.live?.turn.requests, 5, "\(early)")
        }
    }

    func testRunningTaskReadsItsTurnAndWhatStillRuns() throws {
        let page = try page(day(), now: noon)
        let live = try XCTUnwrap(page.live)
        XCTAssertEqual(live.state, .working)
        XCTAssertEqual(live.turnStart, noon - 20 * minute)
        XCTAssertEqual(live.lastEvent, noon - 5_000)
        XCTAssertEqual(live.at, noon)
        // The test still runs in front, the server behind; the returned call,
        // the finished build, the server's own job and the earlier turn's call do not.
        XCTAssertEqual(live.open.map(\.id), ["server", "test"])
        XCTAssertEqual(live.open.map(\.background), [true, false])
        let lanes = page.lanes.filter { $0.open == true }
        XCTAssertEqual(lanes.map(\.id), ["server", "test"])
        XCTAssertEqual(lanes.map(\.end), [noon, noon])
        XCTAssertEqual(lanes.map(\.kind), [.background, .tool])
        // Only this turn's automatic compaction counts.
        XCTAssertEqual(live.compactions, 1)
        // The turn holds its five requests; the last quarter hour holds three.
        XCTAssertEqual(live.turn.tokens.output, (0..<5).reduce(0) { $0 + 1_000 + $1 * 500 })
        XCTAssertEqual(live.recent.tokens.output, (2..<5).reduce(0) { $0 + 1_000 + $1 * 500 })
        let last = try XCTUnwrap(page.requests.last)
        XCTAssertEqual(try XCTUnwrap(live.rate), try XCTUnwrap(last.rate), accuracy: 0.001)
        // A reading after the last request wins over that request's.
        XCTAssertEqual(live.context, 95_000)
        XCTAssertEqual(try XCTUnwrap(live.contextPercent), try XCTUnwrap(
            TaskContextLevel(used: 95_000, capacity: 200_000, at: Date(), codex: false)).fraction * 100, accuracy: 0.001)
    }

    func testWaitingForBackgroundWorkReadsAsBackground() throws {
        let live = try XCTUnwrap(try page(day(waiting: true), now: noon).live)
        XCTAssertEqual(live.state, .background)
    }

    func testAntigravityCommandOnTheLiveAndTaskPages() throws {
        var task = day()
        task.segments["s1"] = nil
        task.segments["s2"]?.provider = .antigravity
        task.segments["s2"]?.tools = ["call": .init(id: "call", name: "run_command", start: noon - minute)]
        let page = try page(task, now: noon)
        XCTAssertEqual(page.commandCount, 1)
        XCTAssertEqual(page.live?.open.first?.isCommand, true)
        XCTAssertEqual(page.live?.lastCommand?.id, "call")
    }

    /// Codex subagents whose main conversation is gone read live from the one shown.
    func testSubagentsWithoutTheirMainConversationReadLive() throws {
        var orphaned = day()
        for id in ["s1", "s2"] {
            orphaned.segments[id]?.provider = .codex
            orphaned.segments[id]?.session = "child"
            orphaned.segments[id]?.parent = "gone"
        }
        let page = try page(orphaned, now: noon)
        XCTAssertEqual(page.focus, "child")
        XCTAssertEqual(page.agents.map(\.main), [false])
        let live = try XCTUnwrap(page.live)
        XCTAssertEqual(live.turnStart, noon - 20 * minute)
        XCTAssertEqual(live.open.map(\.id), ["server", "test"])
    }

    private func recorder(_ days: [HistoryDay], now: Int) -> HistoryRecorder {
        let early = (noon - 10 * 24 * 60 * minute).historyDate, files = HistoryMemoryFiles()
        let first = HistoryRecorder(storage: files, clock: { early })
        first.queue.sync {}
        let recorder = HistoryRecorder(storage: files, clock: { now.historyDate })
        recorder.queue.sync {
            for day in days {
                for s in day.segments.values { recorder.store.edit(HistoryStore.day(s.start)) { $0.segments[s.id] = s } }
                for q in day.quota { recorder.store.edit(HistoryStore.day(q.at)) { $0.quota.append(q) } }
            }
        }
        return recorder
    }

    func testDetailReadsOnlyWorkingDaysAndRefreshesOnlyChangedShards() async throws {
        let span = HistoryShard.span, clock = noon.historyDate, files = HistoryMemoryFiles()
        let first = noon - 29 * span, writer = HistoryStore(files)
        writer.open(now: first)
        let key = try XCTUnwrap(writer.key)
        let root = key.digest("root"), helper = key.digest("child"), nested = key.digest("nested")
        let host = key.digest("machine"), remote = key.digest("ssh"), delegated = key.digest("delegated")
        let midnight = key.digest("midnight"), local = key.digest("local")
        func add(_ session: String, at: Int, parent: String? = nil, running: Bool = false) {
            let id = key.digest("turn", session, String(at))
            var s = HistorySegment(id: id, session: session, provider: .codex, parent: parent, host: session == remote ? host : nil,
                                   project: "project", model: "gpt-6.3-astra", start: at, last: at + minute, partial: false,
                                   marks: [.init(at: at, state: .running)], transport: session == remote ? .ssh : .local)
            if !running { s.marks.append(.init(at: s.last, state: .completed)) }
            s.requests[id] = .init(id: id, at: at + 1000, model: s.model, tokens: .init(input: 500, read: 0, write: 0, output: 10))
            s.tools[id] = .init(id: id, name: "Read", start: at + 2000, end: at + 4000)
            if session == delegated { s.markDelegated() }
            writer.edit(HistoryStore.day(at)) { $0.segments[id] = s }
        }
        for i in 0..<30 { add(key.digest("other", String(i)), at: first + i * span - 3 * minute) }
        add(root, at: first)
        add(helper, at: first + 10 * span, parent: root)
        add(nested, at: first + 10 * span + 1000, parent: helper)
        let start = noon - 2 * minute
        for id in [root, remote, delegated, local] { add(id, at: start, running: true) }
        add(midnight, at: noon - 12 * 60 * minute - 30_000)
        writer.flush(now: noon)
        let reader = HistoryRecorder(storage: files, clock: { clock })
        var filter = HistoryTaskQuery()
        filter.range = .thirtyDays
        filter.sort = .tokens
        let list = try await reader.taskIndex(filter, now: clock, calendar: calendar)
        // A write after the list was shown invalidates several neighbouring rollups.
        reader.queue.sync {
            reader.store.edit(HistoryStore.day(start)) { $0.segments[key.digest("turn", root, String(start))]?.last += 1000 }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func detail(_ id: String, _ query: HistoryQuery, previous: HistoryAnalytics? = nil) async throws -> HistoryAnalytics {
            try await reader.taskAnalytics(id, query: query, now: clock, calendar: calendar, previous: previous)
        }
        for id in [local, midnight, remote, delegated, root] {
            let row = try XCTUnwrap(list.rows.first { $0.id == id })
            let query = filter.dayQuery(row.day, through: row.last, calendar: calendar)
            let old = try await reader.analytics(query, now: clock, calendar: calendar, shared: true)
            reader.releaseHistoryCache()
            let reads = files.shardReads
            let data = try await detail(id, query)
            XCTAssertEqual(files.shardReads - reads, id == root ? 2 : id == midnight ? 1 : 0)
            XCTAssertTrue(data.work.allSatisfy { $0.root == id })
            let page = try XCTUnwrap(data.taskPage(id))
            XCTAssertEqual(try encoder.encode(page), try encoder.encode(XCTUnwrap(old.taskPage(id))))
            XCTAssertEqual(data.taskSegments(id), old.taskSegments(id))
            if id == midnight { XCTAssertEqual(query.days, 2) }
            if id == remote { XCTAssertEqual(page.task.transport, .ssh) }
            if id == delegated { XCTAssertEqual(page.task.origin, .delegated) }
            guard id == root else { continue }
            XCTAssertEqual(query.days, 30)
            XCTAssertEqual(page.agents.count, 3)
            XCTAssertNotNil(page.live)
            XCTAssertEqual(try encoder.encode(data.taskPage(id, agent: nested)), try encoder.encode(old.taskPage(id, agent: nested)))
            let late = first + 20 * span
            reader.queue.sync {
                reader.store.edit(HistoryStore.day(late)) {
                    let turn = key.digest("late")
                    $0.segments[turn] = HistorySegment(id: turn, session: root, provider: .codex,
                        start: late, last: late + minute, partial: false,
                        marks: [.init(at: late, state: .running), .init(at: late + minute, state: .completed)])
                }
                reader.store.edit(HistoryStore.day(start)) {
                    $0.segments[key.digest("turn", root, String(start))]?.marks.append(.init(at: start + minute, state: .completed))
                }
                reader.store.releaseCache()
            }
            let before = files.shardReads
            let refreshed = try await detail(root, query, previous: data)
            XCTAssertEqual(files.shardReads, before)
            XCTAssertEqual(refreshed.taskPage(id)?.messages.map(\.at), [first, late, start])
            XCTAssertEqual(refreshed.taskPage(id)?.task.result, .completed)
            XCTAssertEqual(refreshed.taskPage(id)?.agents.count, 3)
            XCTAssertNil(refreshed.taskPage(id)?.live)
            try await reader.clear()
            let cleared = try await detail(root, query, previous: refreshed)
            XCTAssertNil(cleared.taskPage(id))
        }
    }

    /// Overview reads only the tasks it shows, and what ran below them.
    func testShownTasksReadWithoutTheOthers() async throws {
        var day = day()
        func child(_ id: String, of parent: String, state: HistoryState = .running) -> HistorySegment {
            var s = HistorySegment(id: id, session: id, provider: .claude, project: "notes-app", model: "claude-haiku-5-5",
                                   start: noon - 6 * minute, last: noon - 10_000, partial: false, marks: [.init(at: noon - 6 * minute, state: state)])
            s.parent = parent
            s.requests = [id: .init(id: id, at: noon - 5 * minute, model: "claude-haiku-5-5", tokens: .init(input: 0, read: 0, write: 0, output: 200))]
            return s
        }
        day.segments["helper"] = child("helper", of: "task")
        day.segments["nested"] = child("nested", of: "helper")
        day.segments["done"] = child("done", of: "task", state: .completed)
        var other = child("other", of: "task", state: .waitingForUser)
        other.parent = nil
        day.segments["other"] = other
        // It began before yesterday, and yesterday's part still counts.
        var long = other
        long.id = "long"; long.session = "long"; long.start = noon - 30 * 60 * minute
        long.marks = [.init(at: long.start, state: .running)]
        day.segments["long"] = long
        let recorder = recorder([day], now: noon)

        let read = try await recorder.liveTasks(["task", "long", "missing"], now: noon.historyDate, calendar: calendar)
        XCTAssertEqual(Set(read.pages.keys), ["task", "long"])
        XCTAssertEqual(read.originals.mapValues { Set($0.map(\.session)) }, ["task": ["task", "helper", "nested", "done"], "long": ["long"]])
        let page = try XCTUnwrap(read.pages["task"]), live = try XCTUnwrap(page.live)
        XCTAssertEqual(page.agents.map(\.id), ["task", "done", "helper", "nested"])
        // Only those at work have their usage; the task's own page has it all.
        XCTAssertEqual(page.agents.map { $0.usage?.tokens.output }, [nil, nil, 200, 200])
        let whole = try await recorder.analytics(.init(.day, anchor: noon.historyDate), now: noon.historyDate, calendar: calendar).taskPage("task")
        XCTAssertEqual(whole?.agents.dropFirst().map { $0.usage?.tokens.output }, [200, 200, 200])
        XCTAssertEqual(try XCTUnwrap(whole?.agents.first?.usage).tokens.output, (0..<5).reduce(1_000) { $0 + 1_000 + $1 * 500 })
        XCTAssertEqual(live.open.map(\.id), ["server", "test"])
        XCTAssertEqual(live.turn.tokens.output, (0..<5).reduce(600) { $0 + 1_000 + $1 * 500 })
        XCTAssertEqual(live.agentTokens, 600)
        XCTAssertEqual(read.pages["long"]?.live?.turnStart, noon - 30 * 60 * minute)

        // The island knows that a task waits for the user; its page still reads.
        let waiting = try await recorder.liveTasks(["other"], now: noon.historyDate, calendar: calendar)
        XCTAssertEqual(waiting.pages["other"]?.task.result, .waiting)
        XCTAssertNotNil(waiting.pages["other"]?.live)
        let none = try await recorder.liveTasks([], now: noon.historyDate, calendar: calendar)
        XCTAssertTrue(none.pages.isEmpty)
    }

    /// A follow-up goes on in the same Codex thread, so the runs before it
    /// count beside the one under way.
    func testRunsOfOneThreadCountInTheirTurn() throws {
        var day = day()
        // The connection came back while the second run was at work.
        var more = try XCTUnwrap(day.segments["s2"])
        more.id = "s3"; more.start = noon - 60_000; more.continuation = true; more.requests = [:]; more.tools = [:]
        day.segments["s3"] = more
        let data = try HistoryAnalytics(days: [day], query: .init(.day, anchor: noon.historyDate), now: noon.historyDate, calendar: calendar, pricing: .bundled())
        let second = noon - 20 * minute
        // The Claude task's turn began while the first run was at work.
        let running = try XCTUnwrap(data.runs("task", in: noon - 55 * minute..<second))
        XCTAssertEqual(running.finished, 1)
        XCTAssertEqual(running.earlier.tokens.output, 1_000)
        XCTAssertEqual(running.current?.tokens.output, 10_000)
        let ended = try XCTUnwrap(data.runs("task", in: noon - 55 * minute..<Int.max))
        XCTAssertEqual(ended.finished, 2)
        XCTAssertEqual(ended.earlier.tokens.output, 11_000)
        XCTAssertNil(ended.current)
        // The first one ended before a turn that began later.
        let later = try XCTUnwrap(data.runs("task", in: noon - 40 * minute..<second))
        XCTAssertEqual(later.finished, 0)
        XCTAssertEqual(later.earlier.tokens.total, 0)
        XCTAssertEqual(later.current, running.current)
        XCTAssertNil(data.runs("task-elsewhere", in: noon - 55 * minute..<second))
    }

    func testTodayAddsUpAndListsWhatEnded() async throws {
        let hour = 60 * minute, midnight = noon - 12 * hour
        func task(_ id: String, _ provider: AgentProvider, from start: Int, minutes: Int, ends: HistoryState = .completed) -> HistorySegment {
            var s = HistorySegment(id: id, session: id, provider: provider, project: "app-" + id,
                                   model: provider == .codex ? "gpt-6.3-astra" : "claude-opus-5-5", start: start, last: start + minutes * minute,
                                   partial: false, marks: [.init(at: start, state: .running), .init(at: start + minutes * minute, state: ends)])
            s.requests = ["r-" + id: .init(id: "r-" + id, at: start + minute, model: s.model,
                                           tokens: .init(input: 100, read: 800, write: provider == .codex ? nil : 0, output: 100))]
            return s
        }
        var records = HistoryDay()
        for s in [task("early", .claude, from: midnight + 9 * hour + 50 * minute, minutes: 20),
                  task("late", .codex, from: midnight + 11 * hour, minutes: 30, ends: .interrupted),
                  // Yesterday's, and one that ran past midnight.
                  task("before", .claude, from: midnight - 5 * hour, minutes: 10),
                  task("across", .claude, from: midnight - 10 * minute, minutes: 30)] { records.segments[s.id] = s }
        var open = task("open", .claude, from: noon - 5 * minute, minutes: 5)
        open.marks.removeLast()
        records.segments["open"] = open
        // A run that Claude gave to Codex counts, but ends with its Claude task.
        var run = task("run", .codex, from: noon - 20 * minute, minutes: 5)
        run.origin = .delegated
        records.segments["run"] = run
        let recorder = recorder([records], now: noon)

        let today = try await recorder.today(now: noon.historyDate, calendar: calendar)
        // The reply of the task that ran past midnight came yesterday.
        XCTAssertEqual(today.usage.tokens.total, 4_000)
        XCTAssertEqual(today.usage.runningMS, (20 + 30 + 20 + 5 + 5) * minute)
        XCTAssertTrue(today.quota.isEmpty, "There are no readings")
        XCTAssertTrue(today.points.isEmpty)
        // The running task isn't one that ended, and each task shows once.
        XCTAssertEqual(today.ended.map(\.id), ["late", "early", "across", "before"])
        XCTAssertEqual(today.ended.map(\.result), [.interrupted, .completed, .completed, .completed])
        XCTAssertEqual(today.ended[2].usage.runningMS, 30 * minute)
        XCTAssertEqual(today.originals.map(\.session), today.ended.map(\.id))

        let hidden = try await recorder.today(now: noon.historyDate, hideProjectNames: true, limit: 2, calendar: calendar)
        XCTAssertEqual(hidden.ended.map(\.project), [nil, nil])
        XCTAssertTrue(hidden.originals.isEmpty)
    }

    func testFinishedAndPastTasksHaveNoLiveReadings() throws {
        XCTAssertNil(try page(day(finished: true), now: noon).live)
        // The same task read the next day is history, not live.
        let later = try page(day(), now: noon + 24 * 60 * minute)
        XCTAssertNil(later.live)
        XCTAssertFalse(later.lanes.contains { $0.open == true })
    }
}
