import Foundation
import PacerMacSupport
import XCTest
@testable import PacerIsland

@MainActor
final class HerdrMonitorTests: XCTestCase {
    private let snapshot = [HerdrAgent(id: "synthetic", terminal: "terminal", app: "Agent",
        name: "Sample", machine: nil, space: "Space", tab: "Tab", status: .working)]

    func testSuccessThenFailureKeepsSnapshotAndMarksDisconnected() async throws {
        let reader = Reader(results: [.success(snapshot), .failure(HerdrAppError.readFailed)])
        let clock = Clock()
        let monitor = HerdrMonitor(read: { try reader.read($0) }, wait: { await clock.wait() })
        defer { monitor.stop(); clock.resumeAll() }

        monitor.start()
        let first = try await TestWait.until { clock.calls == 1 }
        XCTAssertTrue(first)
        XCTAssertEqual(monitor.agents, snapshot)
        XCTAssertTrue(monitor.connected)
        XCTAssertTrue(monitor.discovered)
        XCTAssertFalse(reader.wasOnMainThread)

        clock.resumeAll()
        let second = try await TestWait.until { clock.calls == 2 }
        XCTAssertTrue(second)
        XCTAssertEqual(monitor.agents, snapshot)
        XCTAssertFalse(monitor.connected)
        XCTAssertTrue(monitor.discovered)
    }

    func testStopRejectsLateRead() async throws {
        let reader = Reader(results: [.success(snapshot)], blocked: true)
        let clock = Clock()
        let monitor = HerdrMonitor(read: { try reader.read($0) }, wait: { await clock.wait() })
        defer { monitor.stop(); reader.release(); clock.resumeAll() }
        monitor.start()
        let started = try await TestWait.until { reader.calls == 1 }
        XCTAssertTrue(started)
        monitor.stop()
        reader.release()
        let finished = try await TestWait.until { reader.finished == 1 }
        XCTAssertTrue(finished)
        // Drain the main actor after the read's return so a late publication would be observable.
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(monitor.agents.isEmpty)
        XCTAssertFalse(monitor.connected)
        XCTAssertEqual(clock.calls, 0)
    }

    func testRepeatedStartKeepsOnePollingLoop() async throws {
        let reader = Reader(results: [.success(snapshot)])
        let clock = Clock()
        let monitor = HerdrMonitor(read: { try reader.read($0) }, wait: { await clock.wait() })
        defer { monitor.stop(); clock.resumeAll() }
        monitor.start()
        monitor.start()
        monitor.start()
        let first = try await TestWait.until { clock.calls == 1 }
        XCTAssertTrue(first)
        XCTAssertEqual(reader.calls, 1)

        monitor.start()
        clock.resumeAll()
        let second = try await TestWait.until { clock.calls == 2 }
        XCTAssertTrue(second)
        XCTAssertEqual(reader.calls, 2)
    }

    func testRestartWaitsForPreviousReadAndPublishesOnlyNewGeneration() async throws {
        let current = [HerdrAgent(id: "current", terminal: "terminal", app: nil,
            name: nil, machine: nil, space: "Space", tab: "Tab", status: .idle)]
        let overlap = expectation(description: "reads must never overlap")
        overlap.isInverted = true
        let reader = Reader(results: [.success(snapshot), .success(current)], blocked: true,
                            onOverlap: { overlap.fulfill() })
        let clock = Clock()
        let monitor = HerdrMonitor(read: { try reader.read($0) }, wait: { await clock.wait() })
        defer { monitor.stop(); reader.release(); clock.resumeAll() }
        monitor.start()
        let first = try await TestWait.until { reader.calls == 1 }
        XCTAssertTrue(first)
        monitor.stop()
        monitor.start()
        await fulfillment(of: [overlap], timeout: 0.1)
        XCTAssertEqual(reader.calls, 1)
        XCTAssertFalse(monitor.connected)
        XCTAssertTrue(monitor.agents.isEmpty)

        reader.release()
        let second = try await TestWait.until { clock.calls == 1 }
        XCTAssertTrue(second)
        XCTAssertEqual(reader.calls, 2)
        XCTAssertEqual(reader.maximumActive, 1)
        XCTAssertEqual(monitor.agents, current)
        XCTAssertTrue(monitor.connected)
    }

    func testPollingDoesNotRetainMonitorWhileWaiting() async throws {
        let reader = Reader(results: [.success(snapshot)])
        let clock = Clock()
        var monitor: HerdrMonitor? = HerdrMonitor(read: { try reader.read($0) }, wait: { await clock.wait() })
        let isReleased = { [weak monitor] in monitor == nil }
        defer { monitor?.stop(); clock.resumeAll() }
        monitor?.start()
        let waiting = try await TestWait.until { clock.calls == 1 }
        XCTAssertTrue(waiting)
        monitor = nil
        XCTAssertTrue(isReleased())
        clock.resumeAll()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(reader.calls, 1)
    }

    @MainActor
    private final class Clock {
        private(set) var calls = 0
        private var continuations: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            calls += 1
            await withCheckedContinuation { continuations.append($0) }
        }

        func resumeAll() {
            let pending = continuations
            continuations.removeAll()
            for continuation in pending { continuation.resume() }
        }
    }

    private final class Reader: @unchecked Sendable {
        private let condition = NSCondition()
        private let results: [Result<[HerdrAgent], Error>]
        private let onOverlap: @Sendable () -> Void
        private var blocked: Bool
        private var readCount = 0
        private var finishedCount = 0
        private var active = 0
        private var peak = 0
        private var mainThread = false

        init(results: [Result<[HerdrAgent], Error>], blocked: Bool = false,
             onOverlap: @escaping @Sendable () -> Void = {}) {
            self.results = results
            self.blocked = blocked
            self.onOverlap = onOverlap
        }

        var calls: Int { condition.lock(); defer { condition.unlock() }; return readCount }
        var finished: Int { condition.lock(); defer { condition.unlock() }; return finishedCount }
        var maximumActive: Int { condition.lock(); defer { condition.unlock() }; return peak }
        var wasOnMainThread: Bool { condition.lock(); defer { condition.unlock() }; return mainThread }

        func read(_ path: String) throws -> [HerdrAgent] {
            condition.lock()
            let index = readCount
            readCount += 1
            active += 1
            peak = max(peak, active)
            mainThread = mainThread || Thread.isMainThread
            if active > 1 { onOverlap() }
            let deadline = Date().addingTimeInterval(TestWait.limit)
            while blocked {
                if !condition.wait(until: deadline) { break }
            }
            let result = results[min(index, results.count - 1)]
            active -= 1
            finishedCount += 1
            condition.unlock()
            return try result.get()
        }

        func release() {
            condition.lock()
            blocked = false
            condition.broadcast()
            condition.unlock()
        }
    }
}
