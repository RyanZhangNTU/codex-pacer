#if canImport(PacerMacSupport)
import PacerMacSupport
#else
@testable import PacerEngineSupport
#endif
import XCTest
@testable import PacerCore

final class SharedActivityMonitorTests: XCTestCase {
    private struct NoEvents: ActivityFileEvents {
        func watch(_ url: URL, isDirectory: Bool, changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
    }
    private struct NoTelemetry: TelemetryTransport {
        func listen(port: UInt16, backlog: Int, accepted: @escaping @Sendable (any TelemetryConnection) -> Void) throws -> any TelemetryListener { throw TelemetryTransportFailure.unavailable }
    }
    private final class Child: ChildProcessConnection, @unchecked Sendable {
        private let lock = NSLock()
        private var running = true, closes = 0, kills = 0
        let output: @Sendable (Data) async -> Void
        let ended: @Sendable () async -> Void
        let exited = ShutdownSignal(), ioClosed = ShutdownSignal()
        let ignoresClose: Bool
        init(ignoresClose: Bool, output: @escaping @Sendable (Data) async -> Void, ended: @escaping @Sendable () async -> Void) {
            self.ignoresClose = ignoresClose; self.output = output; self.ended = ended
        }
        var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
        var terminationStatus: Int32? { isRunning ? nil : 0 }
        func errorMessage() -> String { "" }
        func write(_ data: Data) throws {}
        func close() {
            lock.lock(); closes += 1; if !ignoresClose { running = false }; lock.unlock()
            if !ignoresClose { exited.finish(); ioClosed.finish() }
        }
        func terminateImmediately() { lock.lock(); kills += 1; running = false; lock.unlock(); exited.finish(); ioClosed.finish() }
        var counts: (close: Int, kill: Int) { lock.lock(); defer { lock.unlock() }; return (closes, kills) }
    }
    private final class Launcher: HelperProcessLauncher, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Child] = []
        var ignoresClose = false
        func launch(_ request: ChildProcessRequest, output: @escaping @Sendable (Data) async -> Void,
                    ended: @escaping @Sendable () async -> Void) throws -> any ChildProcessConnection {
            let child = Child(ignoresClose: ignoresClose, output: output, ended: ended)
            lock.lock(); values.append(child); lock.unlock()
            return child
        }
        var children: [Child] { lock.lock(); defer { lock.unlock() }; return values }
    }
    private final class Observations: @unchecked Sendable {
        private let lock = NSLock()
        private var updates = 0
        func receive() { lock.lock(); updates += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return updates }
    }
    private func monitor(_ launcher: Launcher) -> ClaudeActivityMonitor {
        ClaudeActivityMonitor(sshExecutable: FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-ssh"), processes: launcher,
            fileEvents: NoEvents(), telemetryTransport: NoTelemetry(), remoteMirrorSessionIDs: { _ in [] }, files: TestFileSystem(), clock: { Date() }, sshArguments: {
                $0.sshArguments(validDestination: { ClaudeSSHRouteResolver.validDestination($0, normalizeIPv6: { _ in nil }) })
            })
    }
    private func target(_ id: String = "fixture") -> RemoteActivityTarget {
        RemoteActivityTarget(id: "remote-ssh-discovered:" + id, name: "Synthetic SSH", alias: id, home: "~/.claude")
    }
    private func row(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) + Data([10]) }
    func testRouteAndFallbackReplayStillDeliverHealthReleaseAndRecoveryInOrder() async throws {
        actor Deliveries {
            var snapshots: [RealtimeActivitySnapshot] = []
            func add(_ snapshot: RealtimeActivitySnapshot) { snapshots.append(snapshot) }
        }
        let launcher = Launcher(), source = target(), deliveries = Deliveries()
        let monitor = RealtimeActivityMonitor(services: .init(processes: launcher, ssh: URL(fileURLWithPath: "/ssh"),
            sshTargets: { _ in [source] }, sshArguments: { _ in ["--", "fixture"] }))
        func discover() async {
            await monitor.startAsync(home: FileManager.default.temporaryDirectory) { await deliveries.add($0) }
        }
        await discover()
        let child = try XCTUnwrap(launcher.children.first)
        let connected = try row(["kind": "status", "connected": true])
        let fallback = try row(["kind": "fallbackChunk", "snapshotId": "snapshot", "part": 0, "final": true, "sessions": []])
        await child.output(connected)
        await discover()
        await child.output(fallback)
        await child.output(fallback)
        let thread = "019a0000-0000-7000-8000-000000000001", time = Date().timeIntervalSince1970
        let events: [[String: Any]] = ["turn/started", "turn/completed", "stream/released"].map {
            ["method": $0, "threadId": thread, "turnId": "turn", "at": time, "status": "completed"]
        }
        await child.output(try row(["kind": "runtimeBatch", "events": events]))
        await discover()
        await child.ended()
        await discover()
        XCTAssertEqual(launcher.children.count, 1)
        await monitor.reconnectUnreachableSSH()
        XCTAssertEqual(launcher.children.count, 2)
        await launcher.children[1].output(connected)
        let snapshots = await deliveries.snapshots
        XCTAssertEqual(snapshots.count, 11)
        XCTAssertTrue(snapshots.allSatisfy { $0.discoveredTargets == [source] })
        XCTAssertEqual(snapshots.map { $0.activities.map(\.phase) }, [[], [], [], [], [], [.completed], [], [], [], [], []])
        XCTAssertEqual(snapshots.map { $0.statuses[source.id]?.connected }, [false, true, true, true, true, true, true, nil, nil, false, true])
        XCTAssertEqual(snapshots.filter { !$0.unavailableSources.isEmpty }.map(\.unavailableSources), Array(repeating: [source.id], count: 3))
        await monitor.shutdown()
    }

    func testCodexHeartbeatsMatchPreAndPostProjection() async throws {
        actor Updates {
            var snapshots: [RealtimeActivitySnapshot] = []
            func add(_ snapshot: RealtimeActivitySnapshot) { snapshots.append(snapshot) }
        }
        let launcher = Launcher(), source = target(), updates = Updates()
        let monitor = RealtimeActivityMonitor(services: .init(processes: launcher, ssh: URL(fileURLWithPath: "/ssh"),
            sshTargets: { _ in [source] }, sshArguments: { _ in ["--", "fixture"] }))
        await monitor.startAsync(home: FileManager.default.temporaryDirectory) { await updates.add($0) }
        let child = try XCTUnwrap(launcher.children.first)
        var reference = RuntimeEventState(sourceID: source.id, sourceName: source.name)
        let thread = "019a0000-0000-7000-8000-000000000001"
        let heartbeat: [String: Any] = ["kind": "status", "connected": true, "attached": 1]
        let counters = heartbeat.merging(["helperLoopIterations": 37, "helperCpuSeconds": 2.25, "notifications": 40]) { _, n in n }
        func event(_ method: String) -> [String: Any] {
            ["kind": "runtime", "event": ["method": method, "threadId": thread, "turnId": "turn", "at": 100.0]]
        }
        var count = 1
        for frame in [heartbeat, event("turn/started"), counters, ["kind": "status", "connected": false],
                      heartbeat, event("turn/started"), event("turn/completed"), counters, event("stream/released"), heartbeat] {
            let data = try row(frame)
            let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let status = reference.status, before = reference.activities
            reference.consume(decoded)
            let after = reference.activities
            let shouldPublish = decoded["kind"] as? String != "status" || !status.sameState(as: reference.status) || before != after
            await child.output(data)
            let snapshots = await updates.snapshots, diagnostics = await monitor.statuses()
            if shouldPublish {
                count += 1
                XCTAssertEqual(snapshots.last?.activities, after)
                XCTAssertEqual(snapshots.last?.statuses[source.id], reference.status)
                reference.releasePublishedState()
            }
            XCTAssertEqual(snapshots.count, count)
            XCTAssertEqual(diagnostics[source.id], reference.status)
            let current = await monitor.activities()
            XCTAssertEqual(current, reference.activities)
        }
        await monitor.shutdown()
    }

    func testClaudeHeartbeatBatchesMatchByteDecoderAndFullProjection() async throws {
        struct Delivery: Equatable {
            let rows: [SessionActivity]
            let status: RuntimeStreamStatus?
            let requests: [PendingAttentionRequest]
            let measurements: [SessionPerformanceUpdate]
        }
        actor Updates {
            var values: [Delivery] = []
            func add(_ value: Delivery) { values.append(value) }
        }
        let launcher = Launcher(), monitor = monitor(launcher), source = target(), updates = Updates()
        await monitor.start(home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                            remoteTargets: [source]) { rows, statuses, requests, measurements in
            await updates.add(Delivery(rows: rows, status: statuses[source.id], requests: requests, measurements: measurements))
        }
        let child = try XCTUnwrap(launcher.children.first)
        var reference = ClaudeActivityState(sourceID: source.id, sourceName: source.name)
        var expected = await updates.values
        let time = Date().timeIntervalSince1970
        let heartbeat: [String: Any] = ["kind": "status", "connected": true, "watchingLogs": true]
        let counters = heartbeat.merging(["loopIterations": 10, "scans": 3, "cpuSeconds": 0.75]) { _, n in n }
        let prompt: [String: Any] = ["kind": "prompt", "origin": "hook", "sessionId": "fixture", "promptId": "turn", "at": time]
        let span: [String: Any] = ["kind": "request", "sessionId": "fixture", "promptId": "turn", "requestId": "r1",
                                   "startedAt": time + 1, "at": time + 5, "outputTokens": 100, "durationMs": 3000, "ttftMs": 250]
        let oversized = prompt.merging(["padding": String(repeating: "x", count: 1 << 20)]) { _, n in n }
        let frames: [[String: Any]] = [heartbeat, oversized, prompt, counters, span, heartbeat,
            ["kind": "status", "connected": false], heartbeat, ["kind": "claudeBatch", "records": [prompt], "baselineFinal": true],
            ["kind": "status", "connected": true, "claudeHome": false]]
        for frame in frames {
            let data = try row(frame)
            reference.consume(Data(data.dropLast()))
            // Parked sources contribute activities and status only.
            let parked = frame["claudeHome"] as? Bool == false
            if parked { reference.sourceMissing() }
            let projected = Delivery(rows: reference.activities, status: reference.status,
                                     requests: parked ? [] : reference.attention, measurements: parked ? [] : reference.performanceUpdates)
            let previous = try XCTUnwrap(expected.last)
            let visibleChange = previous.status?.sameState(as: reference.status) != true
            if visibleChange || projected.rows != previous.rows || projected.requests != previous.requests ||
                projected.measurements != previous.measurements { expected.append(projected) }
            await child.output(data)
            if visibleChange {
                let immediate = await updates.values
                XCTAssertEqual(immediate, expected)
            }
            // Drain the ordinary batch deterministically without reconnecting a parked host.
            if child.isRunning { await monitor.refresh(remoteTargetID: source.id) }
            let delivered = await updates.values, status = await monitor.statuses()
            XCTAssertEqual(delivered, expected)
            XCTAssertEqual(status[source.id], reference.status)
        }
        await monitor.shutdown()
    }

    func testFragmentedTerminalFramesHeartbeatEOFAndLateResultsShareOneLifecycle() async throws {
        let launcher = Launcher(), monitor = monitor(launcher), target = target(), observations = Observations()
        await monitor.start(home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), remoteTargets: [target]) { _, _, _, _ in observations.receive() }
        let child = try XCTUnwrap(launcher.children.first), date = Date().timeIntervalSince1970
        let bytes = try row(["kind": "status", "connected": true, "watchingLogs": false, "loopIterations": 3])
            + row(["kind": "prompt", "origin": "hook", "sessionId": "fixture-session", "promptId": "fixture-turn", "at": date])
            + row(["kind": "stopVerified", "origin": "transcript", "sessionId": "fixture-session", "promptId": "fixture-turn", "at": date + 0.01])
        for offset in stride(from: 0, to: bytes.count, by: 17) { await child.output(bytes.subdata(in: offset..<min(bytes.count, offset + 17))) }
        let live = await monitor.statuses(), activities = await monitor.activities()
        XCTAssertEqual(live[target.id]?.helperLoopIterations, 3)
        XCTAssertEqual(live[target.id]?.connected, true)
        XCTAssertEqual(activities.first { $0.sourceHostID == target.id }?.phase, .completed)
        await child.ended()
        let ended = await monitor.statuses(), retained = await monitor.activities()
        XCTAssertEqual(ended[target.id]?.connected, false)
        XCTAssertEqual(retained.first { $0.sourceHostID == target.id }?.phase, .completed)
        XCTAssertEqual(child.counts.close, 1)
        await monitor.shutdown()
        let count = observations.count
        await child.output(bytes); await child.ended()
        XCTAssertEqual(observations.count, count)
        let stopped = await monitor.statuses(); XCTAssertNil(stopped[target.id])
    }
    func testRemoteCapParkBackoffAndExplicitRefreshRetainHealthyChildren() async throws {
        let launcher = Launcher(), monitor = monitor(launcher)
        let targets = (0..<9).map { target("fixture-\($0)") }
        await monitor.start(home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), remoteTargets: targets) { _, _, _, _ in }
        XCTAssertEqual(launcher.children.count, 8)
        for child in launcher.children {
            await child.output(try row(["kind": "status", "connected": true, "watchingLogs": false]))
        }
        let first = try XCTUnwrap(launcher.children.first)
        await first.output(try row(["kind": "status", "connected": true, "claudeHome": false, "watchingLogs": false]))
        XCTAssertEqual(first.counts.close, 1)
        let statuses = await monitor.statuses()
        XCTAssertEqual(statuses.values.filter { $0.sourceAvailable == false }.count, 1)
        XCTAssertFalse(statuses.filter { $0.key != "local" }.values.contains { $0.hasConnectionFailure })
        await monitor.updateRemoteTargets(targets)
        XCTAssertEqual(launcher.children.count, 8, "Routine reconcile retains the missing-home backoff")
        await monitor.refresh()
        XCTAssertEqual(launcher.children.count, 9)
        XCTAssertTrue(launcher.children.dropFirst().prefix(7).allSatisfy { $0.counts.close == 0 })
        await monitor.shutdown()
        XCTAssertTrue(launcher.children.allSatisfy { $0.counts.close == 1 })
    }
    func testShutdownDeadlineEscalatesWhenChildAndReaderIgnoreClose() async throws {
        let launcher = Launcher(); launcher.ignoresClose = true
        let monitor = monitor(launcher)
        await monitor.start(home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), remoteTargets: [target()]) { _, _, _, _ in }
        let child = try XCTUnwrap(launcher.children.first), started = ProcessInfo.processInfo.systemUptime
        await monitor.shutdown(deadline: ShutdownDeadline(timeout: 0.05))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, ShutdownDeadline.maximumWait)
        XCTAssertEqual(child.counts.close, 1); XCTAssertEqual(child.counts.kill, 1)
        XCTAssertFalse(child.isRunning)
    }
}
