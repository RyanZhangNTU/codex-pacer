import Foundation
import XCTest
@testable import PacerCore

final class KimiQuotaTests: XCTestCase {
    func testManagedWindowsAcrossPlansIncludingCalendarMonths() throws {
        let now = Date()
        func decode(_ entries: [String: Any]) throws -> QuotaSnapshot {
            let data = try JSONSerialization.data(withJSONObject: ["code": 0, "data": ["kind": "ok", "quota":
                ["usages": entries, "extraUsage": ["currency": "USD", "balanceCents": 150]]]])
            return try KimiQuota.decode(data, at: now)
        }
        let item: [String: Any] = ["usedRatio": 0.25, "resetAt": "2027-01-01T00:00:00.000Z"]
        let modern = try decode(["limit5h": item, "monthTotal": ["usedRatio": 0]])
        XCTAssertEqual(modern.windows.map(\.remainingPercent), [75, 100])
        XCTAssertEqual(modern.windows.map(\.durationMinutes), [300, nil])
        XCTAssertNotNil(modern.windows[0].resetsAt)
        XCTAssertNil(modern.windows[1].resetsAt)
        let legacy = try decode(["limit5h": item, "limit7d": item, "monthTotal": item, "monthCode": item])
        XCTAssertEqual(legacy.windows.map(\.durationMinutes), [300, 10080, nil, nil])
        XCTAssertEqual(Set(legacy.windows.map(\.label)).count, 4)
        XCTAssertNil(legacy.accountScope)
        XCTAssertEqual(try decode(["monthCode": item, "limit5h": NSNull(), "limit7d": ["usedRatio": -0.1]]).windows.count, 1)
        let wallet = ["balanceCents": 150, "totalCents": 500, "monthlyUsedCents": 350, "monthlyChargeLimitCents": 1000,
                      "monthlyChargeLimitEnabled": true, "currency": "USD"] as [String: Any]
        let extraOnly = try JSONSerialization.data(withJSONObject: ["code": 0, "data": ["kind": "ok", "quota": ["usages": [:], "extraUsage": wallet]]])
        let reading = try KimiQuota.decode(extraOnly, at: now)
        XCTAssertTrue(reading.windows.isEmpty)
        XCTAssertEqual(reading.buckets.first?.extraUsage?.balanceCents, 150)
        XCTAssertEqual(reading.buckets.first?.extraUsage?.monthlyChargeLimitCents, 1000)
        XCTAssertThrowsError(try decode([:]))
        XCTAssertThrowsError(try decode(["limit7d": ["usedRatio": true]]))
        XCTAssertThrowsError(try KimiQuota.decode(Data(#"{"code":0,"data":{"kind":"error","status":401,"message":"redacted"}}"#.utf8), at: now)) {
            XCTAssertEqual(($0 as? URLError)?.code, .userAuthenticationRequired)
        }
        XCTAssertThrowsError(try KimiQuota.decode(Data(#"{"code":503,"data":null}"#.utf8), at: now))
    }

    private actor Reads {
        var calls = 0
        var states: [LocalHarnessQuotaState] = []
        func add(_ state: LocalHarnessQuotaState) { states.append(state) }
        func read() throws -> Data {
            calls += 1
            switch calls {
            case 1: return Data(#"{"code":0,"data":{"kind":"ok","quota":{"usages":{"limit5h":{"usedRatio":0.5}}}}}"#.utf8)
            case 2: throw URLError(.cannotConnectToHost)
            default: return Data(#"{"code":0,"data":{"kind":"error","status":401}}"#.utf8)
            }
        }
    }
    func testFailedTransportKeepsCaptureTimeAndSignOutClearsUnscopedQuota() async throws {
        let io = Reads(), now = Date()
        let coordinator = KimiQuotaCoordinator(home: FileManager.default.temporaryDirectory, read: { _ in try await io.read() },
                                               clock: { now }, output: { state, _ in await io.add(state) })
        await coordinator.refresh(expanded: true, force: true)
        await coordinator.refresh(expanded: true, force: true)
        let stale = await io.states.last
        XCTAssertEqual(stale?.snapshot?.capturedAt, now)
        XCTAssertEqual(stale?.failures, 1); XCTAssertNotNil(stale?.error)
        XCTAssertTrue(stale?.snapshot?.isStale(at: now.addingTimeInterval(601)) == true)
        await coordinator.refresh(expanded: true, force: true)
        let cleared = await io.states.last
        XCTAssertNil(cleared?.snapshot); XCTAssertEqual(cleared?.failures, 2)
        coordinator.invalidateSource()
        await coordinator.refresh(expanded: true, force: true)
        let calls = await io.calls
        XCTAssertEqual(calls, 3)
    }
}
