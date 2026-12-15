import XCTest
@testable import PacerCore

final class DurableActivityStateTests: XCTestCase {
    private let thread = "019a0000-0000-7000-8000-000000000031", other = "019a0000-0000-7000-8000-000000000032"
    private let start = Date().addingTimeInterval(-120)

    private func turn(_ id: String, _ status: DurableTurnHistory.Status, thread: String? = nil, started: Double = 0,
                      completed: Double? = nil, percent: Int? = nil, report: String = "r1") -> DurableTurnHistory {
        DurableTurnHistory(threadID: thread ?? self.thread, name: "Synthetic Dot task", turnID: id, rootTurnID: nil, status: status,
            startedAt: start.addingTimeInterval(started), completedAt: completed.map { start.addingTimeInterval($0) },
            report: percent.map { .init(id: report, percent: $0, at: start.addingTimeInterval(started + 5)) })
    }

    private actor CatalogSocket: DurableCatalogSocket {
        let tracked: String
        let deep: String
        var requests: [String] = []
        var poll = 0
        var reply = Data()

        init(tracked: String, deep: String) { self.tracked = tracked; self.deep = deep }

        func send(_ bytes: Data) throws {
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let params = try XCTUnwrap(request["params"] as? [String: Any])
            let method = try XCTUnwrap(request["method"] as? String)
            let stamp = 1_800_000_000
            let moved = "00000000-0000-4000-8000-000000000000"
            func row(_ id: String, executor: String, active: Bool = false, updated: Int = 1_800_000_000) -> [String: Any] {
                ["id": id, "threadSource": "aeon", "environments": [["environmentId": executor]],
                 "updatedAt": updated, "status": ["type": active ? "active" : "idle"]]
            }
            let result: [String: Any]
            if method == "thread/read" {
                XCTAssertEqual(params["threadId"] as? String, tracked)
                XCTAssertEqual(params["includeTurns"] as? Bool, false)
                requests.append("exact")
                result = ["thread": row(tracked, executor: poll == 2 ? "mine" : "transferred", updated: stamp - 500)]
            } else {
                XCTAssertEqual(method, "thread/list")
                XCTAssertEqual(params["limit"] as? Int, 50)
                let cursor = params["cursor"] as? String
                if cursor == nil { poll += 1 }
                requests.append(cursor ?? "head")
                if poll == 1 {
                    result = ["data": [row(tracked, executor: "mine", active: true), row(moved, executor: "mine")]]
                } else {
                    let page = cursor.flatMap(Int.init) ?? 0
                    if page == 4 {
                        result = ["data": [row(deep, executor: "mine", active: true, updated: stamp - 900)]]
                    } else {
                        // Ineligible rows can fill entire pages even though they have newer activity.
                        let rows = (0..<50).map { index in
                            row(String(format: "00000000-0000-4000-8000-%012d", page * 50 + index),
                                executor: "other", updated: stamp - 100 - page)
                        }
                        result = ["data": rows, "nextCursor": String(page + 1)]
                    }
                }
            }
            reply = try JSONSerialization.data(withJSONObject: ["id": try XCTUnwrap(request["id"]), "result": result])
        }

        func receive() -> Data { reply }
        nonisolated func close() {}
    }

    func testCatalogRechecksTrackedThreadsAndContinuesPastFourPages() async throws {
        let socket = CatalogSocket(tracked: thread, deep: other)
        let reader = DurableCatalogReader(socket: socket, scope: "synthetic", environmentID: "mine")
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try await reader.read(retaining: nil, now: { time })
        XCTAssertEqual(first.catalog.pollStartedAt, time)
        XCTAssertEqual(first.catalog.activeThreadIDs, [thread])
        XCTAssertEqual(first.catalog.threadIDs.count, 2)
        let second = try await reader.read(retaining: first.catalog, now: { time.addingTimeInterval(120) })
        XCTAssertEqual(second.catalog.threadIDs, [thread])
        XCTAssertEqual(second.entries.first?.active, false, "The exact read observes the thread's new state")
        let third = try await reader.read(retaining: second.catalog, activeTurns: [thread], now: { time.addingTimeInterval(135) })
        XCTAssertEqual(third.catalog.threadIDs, [other], "A transferred thread loses eligibility and the next page is read")
        let requests = await socket.requests
        XCTAssertEqual(requests, ["head", "head", "1", "2", "3", "exact", "head", "4", "exact"])
    }

    func testTheCatalogAndLatestTurnsAloneMakeDotTasks() {
        var state = DurableActivityState()
        state.observe([turn("t1", .inProgress)], scope: "a", at: start.addingTimeInterval(10))
        XCTAssertTrue(state.activities.isEmpty, "Nothing shows before the catalog says which threads run here")
        state.setCatalog(DurableActivityCatalog(scope: "a", threadIDs: [thread]))
        state.observe([turn("t1", .inProgress, percent: 40), turn("t9", .inProgress, thread: other)], scope: "a", at: start.addingTimeInterval(10))
        XCTAssertEqual(state.activities.count, 1, "A thread outside the catalog is not this computer's")
        let running = state.activities.first
        XCTAssertEqual(running?.phase, .running); XCTAssertEqual(running?.sourceHostID, DurableActivityCatalog.hostID)
        XCTAssertEqual(running?.currentProgress?.percent, 40)
        XCTAssertEqual(state.scope, "a")

        state.observe([turn("t1", .completed, completed: 30, percent: 100, report: "r2")], scope: "a", at: start.addingTimeInterval(40))
        XCTAssertEqual(state.activities.first?.phase, .completed)
        state.observe([turn("t1", .completed, completed: 30, percent: 100, report: "r2")], scope: "a", at: start.addingTimeInterval(50))
        XCTAssertEqual(state.activities.first?.phase, .completed, "An ended turn is not replayed")
        state.observe([turn("t0", .inProgress, started: -60)], scope: "a", at: start.addingTimeInterval(55))
        XCTAssertEqual(state.activities.first?.turnID, "t1", "An older turn cannot replace a newer one")
        state.observe([turn("t2", .inProgress, thread: thread, started: 60)], scope: "other", at: start.addingTimeInterval(60))
        XCTAssertEqual(state.activities.first?.turnID, "t1", "Another account's turns are ignored")
    }

    func testAnotherAccountStartsOverAndAThreadThatLeavesTheCatalogLeavesTheList() {
        var state = DurableActivityState()
        state.setCatalog(DurableActivityCatalog(scope: "a", threadIDs: [thread, other]))
        state.observe([turn("t1", .inProgress), turn("t2", .inProgress, thread: other)], scope: "a", at: start.addingTimeInterval(10))
        XCTAssertEqual(state.activities.count, 2)
        state.setCatalog(DurableActivityCatalog(scope: "a", threadIDs: [thread]))
        XCTAssertEqual(state.activities.map(\.threadID), [thread])
        state.setCatalog(DurableActivityCatalog(scope: "b", threadIDs: [thread]))
        XCTAssertTrue(state.activities.isEmpty, "A new account starts with no tasks")
        state.setCatalog(nil)
        XCTAssertNil(state.scope)
    }
}
