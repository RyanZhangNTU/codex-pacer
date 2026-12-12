import XCTest
import PacerCore
@testable import PacerIsland

@MainActor
final class TemporaryEnergyTests: XCTestCase {
    func testNoSinkByDefaultAndNoEvaluationOfInputs() async {
        XCTAssertNil(Energy.live)
        var evaluated = false
        func rows() -> Int { evaluated = true; return 1 }
        Energy.live?.hit(.input, nil, .init(rows: rows()))
        XCTAssertFalse(evaluated)
    }

    func testObservedReplayMatchesWithoutRecorderAndDoesNotLogContent() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let meter = try XCTUnwrap(EnergyRecorder(path: url.path))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let marker = "019a0000-0000-7000-8000-000000000003"
        func replay() -> (ActivityApplicationUpdate, [SessionActivity], Int) {
            var state = ActivityApplicationState()
            state.localActivities = [.observedSession(provider: .codex, session: marker, stage: .thinking, at: now)]
            let done = Energy.live?.span(.callback, .codexLocal)
            defer { done?() }
            let change = state.reconcile(at: now, retention: 1800, visibility: .init())
            _ = state.presentation(at: now)
            return (change, state.presentation(at: now).visibleActivities, state.taskGroupingComputations)
        }
        let off = replay()
        XCTAssertNil(Energy.live)
        let on = { () -> (ActivityApplicationUpdate, [SessionActivity], Int) in
            Energy.live = meter
            defer { Energy.live = nil }
            return replay()
        }()
        XCTAssertFalse(off.1.isEmpty)
        XCTAssertEqual(off.0.activities, on.0.activities)
        XCTAssertEqual(off.0.requests, on.0.requests)
        XCTAssertEqual(off.0.notices, on.0.notices)
        XCTAssertEqual(off.1, on.1)
        XCTAssertEqual(off.2, on.2)
        meter.flush(state: [], exit: true)
        let data = try Data(contentsOf: url)
        XCTAssertNil(data.range(of: Data(marker.utf8)))
        let sample = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let stats = try XCTUnwrap(sample["stats"] as? [[UInt64]])
        for stage in [Energy.Stage.reconcile, .known, .inbox, .groups, .taskPresentation, .taskCacheHit] {
            XCTAssertTrue(stats.contains { $0[0] == Energy.Cause.codexLocal.rawValue && $0[1] == stage.rawValue })
        }
    }

    func testNestedScopesNumericOutputAndExitTail() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let meter = try XCTUnwrap(EnergyRecorder(path: url.path))
        XCTAssertNil(EnergyRecorder(path: url.path))
        let outer = meter.span(.callback, .clock)
        let inner = meter.span(.reconcile, nil, .init(rows: 5, requests: 2, performance: 3, retained: 4))
        meter.hit(.modelInvalidation)
        inner?()
        outer?()
        XCTAssertNil(meter.currentCause)
        meter.span(.hosting)?()
        meter.endTurn()
        await Task.detached {
            let done = meter.span(.read, .claudeLocal)
            meter.hit(.fileRead, nil, .init(bytes: 77))
            done?()
        }.value
        XCTAssertTrue(try Data(contentsOf: url).isEmpty)
        meter.flush(state: [1], exit: false)
        meter.flush(state: [0], exit: true)
        let lines = try Data(contentsOf: url).split(separator: 10)
        XCTAssertEqual(lines.count, 2)
        let samples = try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        let first = samples[0], last = samples[1]
        XCTAssertEqual(first["exit"] as? Int, 0)
        XCTAssertEqual(last["exit"] as? Int, 1)
        XCTAssertEqual(first["end"] as? UInt64, last["start"] as? UInt64)
        let rows = try XCTUnwrap(first["stats"] as? [[UInt64]])
        let bins = try XCTUnwrap(first["bins"] as? [[UInt64]])
        XCTAssertEqual(bins.reduce(0) { $0 + $1[3] }, 8)
        XCTAssertEqual(rows.count, 6)
        XCTAssertTrue(rows.allSatisfy { $0.count == 14 })
        func row(_ stage: Energy.Stage) throws -> [UInt64] { try XCTUnwrap(rows.first { $0[1] == stage.rawValue }) }
        XCTAssertEqual(try row(.reconcile)[0], UInt64(Energy.Cause.clock.rawValue))
        XCTAssertEqual(try Array(row(.reconcile).suffix(5)), [5, 2, 3, 4, 0])
        XCTAssertEqual(try row(.hosting)[2], 1)
        XCTAssertEqual(try row(.fileRead)[13], 77)
        XCTAssertEqual(try row(.fileRead)[0], UInt64(Energy.Cause.claudeLocal.rawValue))
        XCTAssertEqual(try row(.read)[4], 0)
        XCTAssertGreaterThan(try row(.read)[5], 0)
        let main = try XCTUnwrap((first["delta"] as? [UInt64])?.first)
        XCTAssertGreaterThan(rows.reduce(0) { $0 + $1[4] }, 0)
        XCTAssertLessThanOrEqual(rows.reduce(0) { $0 + $1[4] }, main)
        XCTAssertEqual((first["after"] as? [UInt64])?.count, 5)
        XCTAssertEqual(last["stats"] as? [[UInt64]], [])
    }
}
