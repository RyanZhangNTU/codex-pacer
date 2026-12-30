import Foundation
import XCTest
@testable import PacerCore

final class AntigravityLocalClientTests: XCTestCase {
    private struct NoEvents: ActivityFileEvents {
        func watch(_ url: URL, isDirectory: Bool,
                   changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
    }

    private enum HostCancelError: Error { case cancelled }

    private final class StubHost: AntigravityLocalHost, @unchecked Sendable {
        private let lock = NSLock()
        private var verifications = 0
        var verificationCount: Int { lock.withLock { verifications } }
        var handler: (@Sendable (AntigravityLocalRequest) async throws -> (Int, Data))?

        func hubChangeTime(_ hub: URL) -> UInt64? { 1 }
        func processIdentity(pid: Int32) -> String? { pid == 42 ? "42:1" : nil }
        func serverIdentity(hub: URL, pid: Int32, httpPort: UInt16) -> String? {
            lock.withLock { verifications += 1 }
            return processIdentity(pid: pid)
        }
        func post(_ request: AntigravityLocalRequest) async throws -> (Int, Data) {
            if let handler = lock.withLock({ handler }) { return try await handler(request) }
            return (200, Data("{}".utf8))
        }
    }

    private final class Fixture {
        let home: URL
        let host = StubHost()
        let io: LocalHarnessIO
        init() throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-ag-client-" + UUID().uuidString, isDirectory: true)
            let daemon = home.appendingPathComponent("daemon", isDirectory: true)
            try FileManager.default.createDirectory(at: daemon, withIntermediateDirectories: true)
            let hub = daemon.appendingPathComponent("hub_43101.json")
            try Data(#"{"httpPort":43101,"pid":42,"csrfToken":"synthetic-token"}"#.utf8).write(to: hub)
            io = LocalHarnessIO(files: TestFileSystem(), events: NoEvents(), antigravity: host, now: { Date() })
        }
        deinit { try? FileManager.default.removeItem(at: home) }
    }

    func testCancelledCallerPreservesBindingAndConcurrentCall() async throws {
        let fixture = try Fixture()
        let client = AntigravityLocalClient(home: fixture.home, io: fixture.io, uptime: { 10 })
        let discovered = await client.discover()
        let session = try XCTUnwrap(discovered)
        XCTAssertEqual(fixture.host.verificationCount, 1)

        let (quotaEntered, markQuotaEntered) = AsyncStream<Void>.makeStream()
        let (listEntered, markListEntered) = AsyncStream<Void>.makeStream()
        let (releaseList, finishList) = AsyncStream<Void>.makeStream()
        fixture.host.handler = { request in
            if request.path.hasSuffix("RetrieveUserQuotaSummary") {
                markQuotaEntered.yield(); markQuotaEntered.finish()
                try await Task.sleep(nanoseconds: 30_000_000_000)
                return (200, Data("{}".utf8))
            }
            markListEntered.yield(); markListEntered.finish()
            for await _ in releaseList { break }
            try Task.checkCancellation()
            return (200, Data(#"{"conversations":[]}"#.utf8))
        }

        let cancelled = Task { try await client.call(.quota, generation: session) }
        let sibling = Task { try await client.call(.list, generation: session) }
        for await _ in quotaEntered { break }
        for await _ in listEntered { break }

        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancelled call unexpectedly succeeded") }
        catch is CancellationError { }
        catch { XCTFail("Expected CancellationError, got \(error)") }

        finishList.finish()
        let listBody = try await sibling.value
        XCTAssertEqual(listBody, Data(#"{"conversations":[]}"#.utf8))
        let stillCurrent = await client.isCurrent(session)
        XCTAssertTrue(stillCurrent, "Cancelling one caller must not revoke a healthy binding")
        let rediscovered = await client.discover()
        XCTAssertEqual(rediscovered, session, "Cancelling one caller must not refuse the healthy server")
        XCTAssertEqual(fixture.host.verificationCount, 1)

        // Both URLError.cancelled and host-specific cancellation errors (such as WindowsHTTPStream)
        // must leave the binding intact when the caller cancelled the task.
        for error in [URLError(.cancelled) as Error, HostCancelError.cancelled as Error] {
            let (entered, markEntered) = AsyncStream<Void>.makeStream()
            let (waitCancel, releaseCancel) = AsyncStream<Void>.makeStream()
            fixture.host.handler = { _ in
                try await withTaskCancellationHandler {
                    markEntered.yield(); markEntered.finish()
                    for await _ in waitCancel { break }
                    throw error
                } onCancel: {
                    releaseCancel.finish()
                }
            }
            let call = Task { try await client.call(.quota, generation: session) }
            for await _ in entered { break }
            call.cancel()
            do { _ = try await call.value; XCTFail("Cancelled call unexpectedly succeeded") }
            catch is CancellationError { }
            catch { XCTFail("Expected CancellationError, got \(error)") }
            let bound = await client.isCurrent(session)
            XCTAssertTrue(bound)
            let same = await client.discover()
            XCTAssertEqual(same, session)
        }

        // An uncancelled transport failure still revokes and refuses the server.
        fixture.host.handler = { _ in throw URLError(.cannotConnectToHost) }
        do { _ = try await client.call(.list, generation: session); XCTFail("Disconnected call unexpectedly succeeded") }
        catch AntigravityLocalClient.Failure.unavailable { }
        catch { XCTFail("Expected Failure.unavailable, got \(error)") }
        let refused = await client.discover()
        XCTAssertNil(refused)
    }

    func testInFlightRevocationWithCancellableHostThrowsRevoked() async throws {
        let fixture = try Fixture()
        let client = AntigravityLocalClient(home: fixture.home, io: fixture.io, uptime: { 10 })
        let discovered = await client.discover()
        let session = try XCTUnwrap(discovered)

        let (entered, markEntered) = AsyncStream<Void>.makeStream()
        fixture.host.handler = { _ in
            markEntered.yield(); markEntered.finish()
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return (200, Data("{}".utf8))
        }

        let pending = Task { try await client.call(.list, generation: session) }
        for await _ in entered { break }
        await client.revoke()

        do { _ = try await pending.value; XCTFail("Revoked call unexpectedly succeeded") }
        catch AntigravityLocalClient.Failure.revoked { }
        catch { XCTFail("Expected Failure.revoked, got \(error)") }

        // Revocation alone must not mark the healthy server as refused.
        let rebound = await client.discover()
        XCTAssertNotNil(rebound)
        XCTAssertNotEqual(rebound, session)
    }
}
