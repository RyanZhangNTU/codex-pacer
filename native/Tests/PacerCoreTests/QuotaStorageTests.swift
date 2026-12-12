import XCTest
@testable import PacerCore

final class QuotaStorageTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    private func snapshot(_ seconds: Double, remaining: Double = 80, scope: String = "test-account",
                          reset: Double = 604800) throws -> QuotaSnapshot {
        let object: [String: Any] = ["rateLimits": ["secondary": ["usedPercent": 100 - remaining,
            "windowDurationMins": 10080, "resetsAt": epoch.timeIntervalSince1970 + reset]]]
        var value = try QuotaSnapshot.decode(JSONSerialization.data(withJSONObject: object), capturedAt: epoch.addingTimeInterval(seconds))
        value.accountScope = scope
        return value
    }
    func testScheduledPruningMatchesEveryTickOnUnsortedAndReplacedHistories() throws {
        let day = 86400.0, week = 7 * day
        let origin = epoch.addingTimeInterval(0.125)
        let points = [day, 0, 2 * day].map { QuotaPoint(timestamp: origin.addingTimeInterval($0), remaining: 50) }
        let cycles = [
            QuotaCycle(id: "empty", bucketName: nil, startedAt: origin, resetsAt: origin.addingTimeInterval(week), points: []),
            QuotaCycle(id: "short", bucketName: nil, startedAt: origin, resetsAt: origin.addingTimeInterval(day), points: points),
            QuotaCycle(id: "later", bucketName: nil, startedAt: origin, resetsAt: origin.addingTimeInterval(week * 2), points: points)
        ]
        let data = try JSONEncoder().encode(["cycles": cycles])
        var original = try JSONDecoder().decode(QuotaCycleHistory.self, from: data)
        var scheduled = original, schedule = scheduled.pruningSchedule
        func tick(_ offset: Double, line: UInt = #line) {
            let date = origin.addingTimeInterval(offset), before = original
            original.prune(at: date)
            XCTAssertEqual(schedule.isDue(at: date), before != original, line: line)
            if schedule.isDue(at: date) {
                scheduled.prune(at: date)
                schedule = scheduled.pruningSchedule
            }
            XCTAssertEqual(scheduled, original, line: line)
        }
        for offset in [0, 0, day - 0.01, day, week, week + 0.001, week - day, week + day,
                       week + day + 1, week + 2 * day + 1, week * 2] { tick(offset) }
        for reading in [try snapshot(0), try snapshot(40, remaining: 95, reset: week + 30),
                        try snapshot(90, remaining: 99, scope: "other", reset: week + 90)] {
            original.record(reading)
            scheduled.record(reading)
            schedule = scheduled.pruningSchedule
            tick(100)
        }
        tick(week + 89.875)
        tick(week + 100)
    }

    func testFrequentReadingsKeepEndpointsAndOnlyCoarseHistory() throws {
        var history = QuotaCycleHistory()
        for seconds in stride(from: 0, through: 604_770, by: 30) {
            history.record(try snapshot(Double(seconds), remaining: 80 - Double(seconds) / 10000))
        }
        let cycle = try XCTUnwrap(history.cycles.first)
        XCTAssertLessThanOrEqual(cycle.points.count, QuotaCycleHistory.maximumPoints)
        XCTAssertEqual(cycle.points.first?.timestamp, epoch)
        XCTAssertEqual(cycle.points.last?.timestamp, epoch.addingTimeInterval(604770))
        XCTAssertEqual(try XCTUnwrap(cycle.points.last?.remaining), 80 - 604770.0 / 10000, accuracy: 1e-9)
        XCTAssertEqual(cycle.points.count, 2017)
    }
    func testCurrentReadingRemainsVisibleInsideSamplingInterval() throws {
        var history = QuotaCycleHistory()
        history.record(try snapshot(0))
        history.record(try snapshot(30, remaining: 79))
        history.record(try snapshot(60, remaining: 78))
        XCTAssertEqual(history.cycles[0].points.count, 2)
        XCTAssertEqual(history.cycles[0].points.first?.remaining, 80)
        XCTAssertEqual(history.cycles[0].points.last?.remaining, 78)
        history.record(try snapshot(299, remaining: 77.5))
        XCTAssertEqual(history.cycles[0].points.count, 2)
        XCTAssertEqual(history.cycles[0].points.last?.timestamp, epoch.addingTimeInterval(299))
        history.record(try snapshot(300, remaining: 77))
        XCTAssertEqual(history.cycles[0].points.count, 3)
    }
    func testDeferredWritesFlushLatestReadingOnShutdownOrDeadline() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = URL(fileURLWithPath: "/synthetic-home")
        let store = QuotaHistoryStore(directory: directory)
        let cache = QuotaCycleCache(directory: directory)
        var history = QuotaCycleHistory()
        let first = try snapshot(0); history.record(first)
        let initialSaved = await store.save(home: home, snapshot: first, history: history, now: epoch)
        XCTAssertTrue(initialSaved)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let initial = try Data(contentsOf: file)
        for seconds in stride(from: 30, through: 1770, by: 30) {
            let reading = try snapshot(Double(seconds), remaining: 79)
            history.record(reading)
            let scheduled = await store.save(home: home, snapshot: reading, history: history,
                                             now: epoch.addingTimeInterval(Double(seconds)))
            XCTAssertTrue(scheduled)
        }
        XCTAssertEqual(try Data(contentsOf: file), initial)
        let flushed = await store.flush(at: epoch.addingTimeInterval(1780))
        XCTAssertTrue(flushed)
        XCTAssertEqual(cache.load(home: home, accountScope: "test-account", now: epoch.addingTimeInterval(1780))?.0.capturedAt,
                       epoch.addingTimeInterval(1770))
        let flushedBytes = try Data(contentsOf: file)
        let beforeDeadline = try snapshot(3579); history.record(beforeDeadline)
        let queued = await store.save(home: home, snapshot: beforeDeadline, history: history,
                                      now: beforeDeadline.capturedAt)
        XCTAssertTrue(queued)
        XCTAssertEqual(try Data(contentsOf: file), flushedBytes)
        let later = try snapshot(3580); history.record(later)
        let savedAtDeadline = await store.save(home: home, snapshot: later, history: history,
                                               now: epoch.addingTimeInterval(3580))
        XCTAssertTrue(savedAtDeadline)
        XCTAssertEqual(cache.load(home: home, accountScope: "test-account", now: epoch.addingTimeInterval(3580))?.0.capturedAt,
                       later.capturedAt)
    }
    func testAccountAndResetChangesCommitImmediatelyWithoutMixingHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = URL(fileURLWithPath: "/synthetic-home")
        let store = QuotaHistoryStore(directory: directory), cache = QuotaCycleCache(directory: directory)
        var history = QuotaCycleHistory()
        for reading in [try snapshot(0), try snapshot(30, remaining: 79),
                        try snapshot(60, remaining: 100, reset: 604860),
                        try snapshot(90, remaining: 70, scope: "other-account", reset: 604860)] {
            history.record(reading)
            let saved = await store.save(home: home, snapshot: reading, history: history, now: reading.capturedAt)
            XCTAssertTrue(saved)
        }
        XCTAssertNil(cache.load(home: home, accountScope: "test-account", now: epoch.addingTimeInterval(90)))
        let restored = try XCTUnwrap(cache.load(home: home, accountScope: "other-account", now: epoch.addingTimeInterval(90)))
        XCTAssertEqual(restored.1.cycles[0].points.count, 1)
        XCTAssertEqual(restored.1.cycles[0].points[0].remaining, 70)
    }
    /// A local app that is closed cannot name its account, so its last saved
    /// reading comes back whatever the account, for a week at most.
    func testLatestReadingRestoresWhateverAccountWithinItsAge() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = URL(fileURLWithPath: "/synthetic-home")
        let store = QuotaHistoryStore(directory: directory), injected = QuotaCycleCache(directory: directory, files: TestFileSystem())
        let none = await store.restoreLatest(home: home, now: epoch)
        XCTAssertNil(none)
        var history = QuotaCycleHistory()
        let reading = try snapshot(60, remaining: 70, scope: "other-account"); history.record(reading)
        let saved = await store.save(home: home, snapshot: reading, history: history, now: reading.capturedAt)
        XCTAssertTrue(saved)
        let latest = await store.restoreLatest(home: home, now: epoch.addingTimeInterval(3600))
        XCTAssertEqual(latest?.0, reading); XCTAssertEqual(latest?.1.accountScope, "other-account")
        XCTAssertEqual(injected.loadLatest(home: home, now: epoch.addingTimeInterval(3600))?.0, reading)
        XCTAssertNil(injected.loadLatest(home: URL(fileURLWithPath: "/other-home"), now: epoch))
        let expired = await store.restoreLatest(home: home, now: reading.capturedAt.addingTimeInterval(8 * 86400))
        XCTAssertNil(expired, "A reading older than a week is not shown")
    }
    func testLegacyFineHistoryLoadsAsBoundedCoarseCurveWithoutWriting() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = URL(fileURLWithPath: "/synthetic-home"), cache = QuotaCycleCache(directory: directory)
        let reading = try snapshot(3000)
        var history = QuotaCycleHistory(); history.record(reading)
        try cache.save(home: home, snapshot: reading, history: history)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var stored = try XCTUnwrap(envelope["history"] as? [String: Any])
        var cycles = try XCTUnwrap(stored["cycles"] as? [[String: Any]])
        cycles[0]["points"] = (0...3000).map { ["timestamp": epoch.addingTimeInterval(Double($0)).timeIntervalSinceReferenceDate,
                                             "remaining": 80.0 - Double($0) / 1000] }
        stored["cycles"] = cycles; envelope["history"] = stored
        let bytes = try JSONSerialization.data(withJSONObject: envelope); try bytes.write(to: file)
        let restored = try XCTUnwrap(cache.load(home: home, accountScope: "test-account", now: reading.capturedAt))
        XCTAssertEqual(restored.1.cycles[0].points.count, 12)
        XCTAssertEqual(restored.1.cycles[0].points.first?.timestamp, epoch)
        XCTAssertEqual(restored.1.cycles[0].points.last?.timestamp, reading.capturedAt)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }
    func testOptionalHostIOKeepsMacFormatPruningAndScopeFilters() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalFolder = root.appendingPathComponent("original"), injectedFolder = root.appendingPathComponent("injected")
        let original = QuotaCycleCache(directory: originalFolder)
        let injected = QuotaCycleCache(directory: injectedFolder, files: TestFileSystem())
        let home = root.appendingPathComponent("home"), reading = try snapshot(3000)
        var history = QuotaCycleHistory()
        for seconds in stride(from: 0, through: 3000, by: 30) { history.record(try snapshot(Double(seconds))) }
        try original.save(home: home, snapshot: reading, history: history)
        try injected.save(home: home, snapshot: reading, history: history)
        func file(_ folder: URL) throws -> URL { try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first) }
        let oldFile = try file(originalFolder), newFile = try file(injectedFolder)
        XCTAssertEqual(oldFile.lastPathComponent, newFile.lastPathComponent)
        let oldBytes = try Data(contentsOf: oldFile), newBytes = try Data(contentsOf: newFile)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: oldBytes) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: newBytes) as? NSDictionary)
        for scope in ["test-account", "other-account"] {
            for date in [reading.capturedAt, reading.capturedAt.addingTimeInterval(8 * 86400)] {
                let a = original.load(home: home, accountScope: scope, now: date)
                let b = injected.load(home: home, accountScope: scope, now: date)
                XCTAssertEqual(a?.0, b?.0); XCTAssertEqual(a?.1, b?.1)
            }
        }
        XCTAssertNil(original.load(home: root.appendingPathComponent("other-home"), accountScope: "test-account", now: epoch))
        XCTAssertNil(injected.load(home: root.appendingPathComponent("other-home"), accountScope: "test-account", now: epoch))
        XCTAssertEqual(try Data(contentsOf: oldFile), oldBytes)
        XCTAssertEqual(try Data(contentsOf: newFile), newBytes, "Loading never writes compacted history back")
    }

}
