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

    func testFinishedAndPastTasksHaveNoLiveReadings() throws {
        XCTAssertNil(try page(day(finished: true), now: noon).live)
        // The same task read the next day is history, not live.
        let later = try page(day(), now: noon + 24 * 60 * minute)
        XCTAssertNil(later.live)
        XCTAssertFalse(later.lanes.contains { $0.open == true })
    }
}
