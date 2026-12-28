import Foundation
import XCTest
@testable import PacerCore

/// A host behind a VPN or Wi-Fi that drops overnight backs off to 15 minutes.
/// When the network comes back, only failed SSH hosts reconnect at once.
final class SSHReconnectTests: XCTestCase {
    private final class Child: ChildProcessConnection, @unchecked Sendable {
        let alias: String
        let output: @Sendable (Data) async -> Void
        let ended: @Sendable () async -> Void
        let exited = ShutdownSignal(), ioClosed = ShutdownSignal()
        private let lock = NSLock()
        private var running = true, closes = 0, lines = Data()
        init(alias: String, output: @escaping @Sendable (Data) async -> Void, ended: @escaping @Sendable () async -> Void) {
            self.alias = alias; self.output = output; self.ended = ended
        }
        var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
        var terminationStatus: Int32? { isRunning ? nil : 0 }
        var closeCount: Int { lock.lock(); defer { lock.unlock() }; return closes }
        func errorMessage() -> String { "" }
        func write(_ data: Data) throws { lock.lock(); lines.append(data); lock.unlock() }
        /// What the monitor asked for under this key, in order.
        func requests(_ key: String) -> [[String: Any]] {
            lock.lock(); defer { lock.unlock() }
            return lines.split(separator: 10).compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])?[key] as? [String: Any]
            }
        }
        func close() { lock.lock(); closes += 1; running = false; lock.unlock(); exited.finish(); ioClosed.finish() }
        func terminateImmediately() { close() }
    }
    private final class Launcher: HelperProcessLauncher, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Child] = []
        func launch(_ request: ChildProcessRequest, output: @escaping @Sendable (Data) async -> Void,
                    ended: @escaping @Sendable () async -> Void) throws -> any ChildProcessConnection {
            // Both monitors pass `... -- <host> <helper command>`.
            let child = Child(alias: request.arguments[request.arguments.count - 2], output: output, ended: ended)
            lock.lock(); values.append(child); lock.unlock()
            return child
        }
        var children: [Child] { lock.lock(); defer { lock.unlock() }; return values }
        func launches(_ alias: String) -> [Child] { children.filter { $0.alias == alias } }
    }
    private struct NoEvents: ActivityFileEvents {
        func watch(_ url: URL, isDirectory: Bool, changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
    }
    private struct NoTelemetry: TelemetryTransport {
        func listen(port: UInt16, backlog: Int, accepted: @escaping @Sendable (any TelemetryConnection) -> Void) throws -> any TelemetryListener {
            throw TelemetryTransportFailure.unavailable
        }
    }
    private func target(_ alias: String, id: String? = nil) -> RemoteActivityTarget {
        RemoteActivityTarget(id: id ?? "remote-ssh-discovered:" + alias, name: alias, alias: alias, home: "~/.codex")
    }
    private func line(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) + Data([10]) }
    private func home() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("pacer-ssh-reconnect-" + UUID().uuidString) }

    func testBurstsSettleOnceAndRetriesStayApartWhileALinkFlaps() {
        var policy = SSHReconnectPolicy()
        let start = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(policy.delay(at: start), SSHReconnectPolicy.settle, "The first change waits only for the network to settle")
        policy.ran(at: start)
        XCTAssertEqual(policy.delay(at: start.addingTimeInterval(5)), SSHReconnectPolicy.spacing - 5, accuracy: 0.001)
        XCTAssertEqual(policy.delay(at: start.addingTimeInterval(14)), SSHReconnectPolicy.settle, accuracy: 0.001)
        XCTAssertEqual(policy.delay(at: start.addingTimeInterval(600)), SSHReconnectPolicy.settle)
    }

    func testCodexReconnectsOnlyFailedSSHHelpersAndKeepsLiveOnesAndWSL() async throws {
        let launcher = Launcher()
        let targets = [target("down"), target("up"), target("distro", id: ConnectionSource.wslPrefix + "distro")]
        let monitor = RealtimeActivityMonitor(services: .init(processes: launcher, ssh: URL(fileURLWithPath: "/fixture/ssh"),
            sshTargets: { _ in targets }, sshArguments: { ["-T", "--", $0.alias] }))
        let home = home()
        await monitor.startAsync(home: home, includeSSH: true) { _ in }
        XCTAssertEqual(launcher.children.count, 3)
        let up = try XCTUnwrap(launcher.launches("up").first)
        await up.output(try line(["kind": "status", "connected": true, "attached": 0]))
        // The VPN is down: these helpers die before their first frame.
        for alias in ["down", "distro"] { await launcher.launches(alias)[0].ended() }
        await monitor.startAsync(home: home, includeSSH: true) { _ in }
        XCTAssertEqual(launcher.children.count, 3, "The routine 30-second discovery keeps the backoff")

        await monitor.reconnectUnreachableSSH()
        XCTAssertEqual(launcher.launches("down").count, 2, "The network came back: the failed host reconnects now")
        XCTAssertEqual(launcher.launches("distro").count, 1, "WSL keeps its own schedule")
        XCTAssertEqual(launcher.launches("up").count, 1)
        XCTAssertEqual(up.closeCount, 0, "A live helper keeps its connection and state")
        await monitor.reconnectUnreachableSSH()
        XCTAssertEqual(launcher.launches("down").count, 2, "A helper already reconnecting is not started twice")
        let off = SSHHostMonitoring(offIDs: [targets[0].id])
        await launcher.launches("down")[1].ended()
        await monitor.updateSSHMonitoring(off)
        await monitor.reconnectUnreachableSSH()
        XCTAssertEqual(launcher.launches("down").count, 2)
        await monitor.updateSSHMonitoring(.init())
        XCTAssertEqual(launcher.launches("down").count, 3, "Re-enabling bypasses the previous backoff")
        XCTAssertEqual(up.closeCount, 0)
        await monitor.shutdown()
    }

    func testManagedSSHUsesItsDestinationAndKeepsItsDesktopIDAfterFailure() async throws {
        let launcher = Launcher()
        let managed = RemoteActivityTarget(id: "remote-ssh-codex-managed:fixture", name: "Build server",
            alias: "codex-fixture", home: "~/.codex", sshDestination: "fixture@build.example.test")
        let monitor = RealtimeActivityMonitor(services: .init(processes: launcher, ssh: URL(fileURLWithPath: "/fixture/ssh"),
            sshTargets: { _ in [managed] }, sshArguments: { $0.sshArguments(validDestination: { $0 == "fixture@build.example.test" }) }))
        await monitor.startAsync(home: home()) { _ in }
        let child = try XCTUnwrap(launcher.launches("fixture@build.example.test").first)
        XCTAssertTrue(launcher.launches(managed.alias).isEmpty)
        await child.output(try line(["kind": "status", "connected": true, "attached": 1]))
        let connected = await monitor.statuses()[managed.id]
        XCTAssertEqual(connected?.sourceName, managed.name)
        XCTAssertEqual(connected?.attachedThreads, 1)

        await child.ended()
        let failed = await monitor.statuses()[managed.id]
        XCTAssertEqual(failed?.sourceName, managed.name)
        XCTAssertEqual(failed?.hasConnectionFailure, true)
        await monitor.reconnectUnreachableSSH()
        XCTAssertEqual(launcher.launches("fixture@build.example.test").count, 2)
        await monitor.shutdown()
    }

    func testHistoryRouteResolutionLeavesExistingHelperAndTicketIdentityAlone() async throws {
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles())
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.claude, .codex])
        let launcher = Launcher()
        let monitor = ClaudeActivityMonitor(sshExecutable: URL(fileURLWithPath: "/fixture/ssh"), processes: launcher,
            fileEvents: NoEvents(), telemetryTransport: NoTelemetry(), remoteMirrorSessionIDs: { _ in [] },
            files: TestFileSystem(), clock: { Date() }, sshArguments: { ["-T", "--", $0.alias] })
        var a = target("initial")
        await monitor.start(home: home(), remoteHistory: factory, remoteTargets: [a]) { _, _, _, _ in }
        let connection = factory.connect(a, id: UUID())
        a.historyRoute = "resolved"
        await monitor.updateRemoteTargets([a])
        connection.resolved(a)
        let attached = try await connection.ticket(.claude)
        let direct = try await factory.connect(a, id: UUID()).ticket()
        XCTAssertEqual(attached.host, direct.host)
        a.historyRoute = "repointed"
        await monitor.updateRemoteTargets([a])
        connection.resolved(a)
        let runner = try await connection.ticket(.delegation)
        XCTAssertEqual(runner.host, attached.host)
        XCTAssertEqual(launcher.children.count, 1)
        XCTAssertEqual(launcher.children.first?.closeCount, 0)
        await monitor.shutdown()
    }

    func testClaudeReconnectsOnlyFailedSSHHostsAndKeepsParkedHostsAndWSL() async throws {
        let launcher = Launcher()
        let targets = [target("down"), target("up"), target("nohome"), target("distro", id: ConnectionSource.wslPrefix + "distro")]
        let monitor = ClaudeActivityMonitor(sshExecutable: URL(fileURLWithPath: "/fixture/ssh"), processes: launcher,
            fileEvents: NoEvents(), telemetryTransport: NoTelemetry(), remoteMirrorSessionIDs: { _ in [] },
            files: TestFileSystem(), clock: { Date() }, sshArguments: { ["-T", "--", $0.alias] })
        await monitor.reconnectUnreachableSSH()
        XCTAssertTrue(launcher.children.isEmpty, "Nothing reconnects before the monitor starts or after it stops")
        await monitor.start(home: home(), remoteTargets: targets) { _, _, _, _ in }
        XCTAssertEqual(launcher.children.count, 4)
        let up = try XCTUnwrap(launcher.launches("up").first)
        await up.output(try line(["kind": "status", "connected": true, "watchingLogs": false]))
        await launcher.launches("nohome")[0].output(try line(["kind": "status", "connected": true, "claudeHome": false, "watchingLogs": false]))
        for alias in ["down", "distro"] { await launcher.launches(alias)[0].ended() }
        await monitor.updateRemoteTargets(targets)
        XCTAssertEqual(launcher.children.count, 4, "Routine discovery keeps both backoffs")

        await monitor.reconnectUnreachableSSH()
        XCTAssertEqual(launcher.launches("down").count, 2, "The network came back: the failed host reconnects now")
        XCTAssertEqual(launcher.launches("nohome").count, 1, "A host without a Claude home stays parked")
        XCTAssertEqual(launcher.launches("distro").count, 1, "WSL keeps its own schedule")
        XCTAssertEqual(up.closeCount, 0, "A live helper keeps its connection and state")
        let statuses = await monitor.statuses()
        XCTAssertEqual(statuses["remote-ssh-discovered:up"]?.connected, true)
        let off = SSHHostMonitoring(offIDs: [targets[0].id])
        let replacement = try XCTUnwrap(launcher.launches("down").last)
        await monitor.updateRemoteTargets(off.monitored(targets))
        XCTAssertEqual(replacement.closeCount, 1, "Switching off closes the live reader")
        await replacement.ended()
        await monitor.reconnectUnreachableSSH()
        await monitor.refresh(remoteTargetID: targets[0].id)
        XCTAssertEqual(launcher.launches("down").count, 2, "Late EOF, network changes and manual retry cannot restart it")
        await monitor.updateRemoteTargets(targets)
        XCTAssertEqual(launcher.launches("down").count, 3)
        XCTAssertEqual(up.closeCount, 0)
        await monitor.shutdown()
        await monitor.reconnectUnreachableSSH()
        XCTAssertEqual(launcher.children.count, 6)
    }
}

extension SSHReconnectTests {
    private typealias Frame = [String: Any]
    private static let baseline = Date(timeIntervalSince1970: 1_800_000_000)
    private static let tid = "019a0000-0000-7000-8000-000000000011"
    private static let root = String(repeating: "a", count: 64)

    func testLiveWaitAfterActiveThreadReadBeforeFirstIdentifiedItem() throws {
        for flag in ["waitingOnApproval", "waitingOnUserInput"] {
            var state = RuntimeEventState(sourceID: "ssh", sourceName: nil)
            state.consume(["kind": "status", "connected": true])
            func send(_ method: String, _ second: Double, _ fields: Frame = [:]) {
                let event: Frame = ["method": method, "threadId": Self.tid, "at": Self.baseline.timeIntervalSince1970 + second]
                state.consume(["kind": "runtime", "event": event.merging(fields) { _, v in v }])
            }
            let wait: Frame = ["status": "active", "flags": [flag]]
            send("thread/status/changed", 0, wait)
            XCTAssertTrue(state.activities.isEmpty, "A flag alone cannot establish live activity")
            send("thread/observed", 1, ["status": "active", "flags": [String]()])
            var policy = AttentionPolicy()
            _ = policy.activityNotices(state.activities, at: Self.baseline.addingTimeInterval(1))
            send("thread/status/changed", 2, wait)
            let waiting = try XCTUnwrap(state.activities.first)
            XCTAssertNil(waiting.turnID)
            XCTAssertEqual(waiting.phase, .waitingForInput)
            XCTAssertEqual(waiting.waitingForApproval, flag == "waitingOnApproval")
            XCTAssertEqual(policy.activityNotices([waiting], at: Self.baseline.addingTimeInterval(2)).count, 1)
            send("item/started", 3, ["turnId": "turn", "itemId": "call", "itemType": "mcpToolCall"])
            let identified = try XCTUnwrap(state.activities.first)
            XCTAssertEqual(identified.turnID, "turn")
            XCTAssertEqual(identified.phase, .waitingForInput)
            XCTAssertEqual(identified.waitingForApproval, waiting.waitingForApproval)
            XCTAssertTrue(policy.activityNotices([identified], at: Self.baseline.addingTimeInterval(3)).isEmpty)
            send("thread/status/changed", 4, ["status": "active", "flags": [String]()])
            XCTAssertEqual(state.activities.first?.phase, .running)
            XCTAssertEqual(state.activities.first?.waitingForApproval, false)
            send("thread/status/changed", 5, wait)
            state.consume(["kind": "status", "connected": false])
            XCTAssertTrue(state.activities.isEmpty)
        }
    }

    private func capability(_ runner: Bool = false, root: String = root, version: Int = 1, skew: Int = 0) -> Frame {
        ["kind": runner ? "delegationHistory" : "history", "root": root, "version": version, "at": Self.baseline.historyMS + skew]
    }
    private func entry(_ pos: Int, _ outer: String, _ payload: Frame, seconds: Double = 1) -> Frame {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ["pos": pos, "type": outer, "payload": payload, "timestamp": format.string(from: Self.baseline.addingTimeInterval(seconds))]
    }
    private func log(_ from: Int, _ to: Int, _ records: [Frame], runner: Bool = false, prelude: Int = 0) -> Frame {
        var row: Frame = ["generation": String(repeating: "b", count: 32), "start": from, "end": to,
                          "reset": from == 0 || prelude > 0, "records": records, "partial": prelude > 0]
        if runner {
            row["thread"] = Self.tid; row["prelude"] = prelude; row["kind"] = "delegationActivity"
            return row
        }
        row["id"] = Self.tid; row["threadId"] = Self.tid; row["preludeCount"] = prelude
        return ["kind": "performance", "sessions": [row]]
    }
    private var anchors: [Frame] {
        [entry(10, "session_meta", ["id": Self.tid, "project": "fixture"]),
         entry(20, "event_msg", ["type": "task_started", "turn_id": "turn"]),
         entry(30, "turn_context", ["turn_id": "turn", "model": "gpt-test"]),
         entry(40, "response_item", ["type": "message", "role": "assistant"])]
    }
    private func exact(_ pos: Int, _ id: String, seconds: Double = 2) -> Frame {
        entry(pos, "token_usage_record", ["thread_id": Self.tid, "turn_id": "turn", "response_id": id,
                                          "usage": ["output_tokens": 50, "reasoning_output_tokens": 20]], seconds: seconds)
    }
    private func count(_ pos: Int) -> Frame {
        entry(pos, "event_msg", ["type": "token_count", "info": ["total_token_usage": ["output_tokens": 50],
            "last_token_usage": ["output_tokens": 50, "input_tokens": 200, "cached_input_tokens": 80,
                                  "cache_write_input_tokens": 10, "total_tokens": 250], "model_context_window": 500]], seconds: 2)
    }
    private func segments(_ recorder: HistoryRecorder) async -> [HistorySegment] {
        HistoryDay.joinedSegments(await recorder.records(in: .init(start: Self.baseline, duration: 100)))
    }

    func testRemoteHistoryBothOrdersShareCommittedCursorAndKeepDifferentHomesIndependent() async throws {
        for runnerFirst in [true, false] {
            let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { Self.baseline })
            let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex, .claude])
            let target = target("fixture")
            let a = factory.connect(target, id: UUID()), b = factory.connect(target, id: UUID())
            var direct = RemoteCodexFeed(), runner = RemoteCodexFeed()
            func send(_ frame: Frame, runner usingRunner: Bool) async {
                if usingRunner { await runner.receive(frame, bytes: 1024, from: b, reader: .delegation) }
                else { await direct.receive(frame, bytes: 1024, from: a, reader: .codex) }
            }
            let follow: Frame = ["kind": "delegationThreads", "threads": [Self.tid]]
            let stop: Frame = ["kind": "delegationThreads", "threads": [String]()]
            await send(capability(runnerFirst), runner: runnerFirst)
            if runnerFirst { await send(follow, runner: true) }
            var first = anchors + [runnerFirst ? count(50) : exact(50, "r")]
            first.insert(entry(15, "event_msg", ["type": "thread_settings_applied", "thread_id": Self.tid,
                "thread_settings": ["service_tier": "fast"]]), at: 1)
            await send(log(0, 50, first, runner: runnerFirst), runner: runnerFirst)
            await send(capability(!runnerFirst), runner: !runnerFirst)
            if !runnerFirst { await send(follow, runner: true) }
            // The other reader also opens at byte zero. It must not replay the
            // first half or replace the ID chosen by the original reader.
            if runnerFirst {
                await send(log(0, 50, first), runner: false)
                await send(stop, runner: true)
            }
            let second = first + [runnerFirst ? exact(60, "r") : count(60)]
            let repeated = log(0, 60, second, runner: !runnerFirst)
            await send(repeated, runner: !runnerFirst)
            await send(repeated, runner: !runnerFirst)
            if !runnerFirst {
                await send(log(50, 60, [exact(60, "ignored")]), runner: false)
                await send(stop, runner: true)
            }
            await send(log(60, 70, [entry(70, "event_msg", ["type": "task_complete", "turn_id": "turn"], seconds: 3)]), runner: false)
            let rows = await segments(recorder)
            XCTAssertEqual(rows.count, 1)
            let segment = try XCTUnwrap(rows.first)
            XCTAssertEqual(segment.requests.count, 1)
            let request = try XCTUnwrap(segment.requests.values.first)
            XCTAssertEqual(request.tokens, .init(input: 110, read: 80, write: 10, output: 50, reasoning: 20))
            XCTAssertEqual(request.speed, .fast)
            XCTAssertNil(request.scope); XCTAssertEqual(request.capacity, 500)
            XCTAssertEqual(segment.marks.map(\.state), [.running, .completed])
            XCTAssertEqual(segment.origin, .delegated)
            await send(capability(true, root: String(repeating: "c", count: 64)), runner: true)
            await send(follow, runner: true)
            await send(log(0, 60, second, runner: true), runner: true)
            await send(stop, runner: true)
            let split = await segments(recorder)
            XCTAssertEqual(Set(split.map(\.session)).count, 2)
            XCTAssertEqual(split.filter { $0.marks.last?.state == .gap }.count, 1)
            a.close(); b.close()
        }
    }

    func testTierOnRemotePreludeSurvivesContextAndReattach() async throws {
        for legacy in [false, true] {
            let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { Self.baseline })
            let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex])
            let pipe = factory.connect(target("fixture"), id: UUID())
            var feed = RemoteCodexFeed()
            func send(_ frame: Frame) async { await feed.receive(frame, bytes: 1024, from: pipe, reader: .codex) }
            await send(capability())
            var start: Frame = ["type": "task_started", "turn_id": "turn"]
            if !legacy { start["_service_tier"] = "priority" }
            var payload: Frame = ["type": "thread_settings_applied", "thread_id": Self.tid]
            if !legacy { payload["thread_settings"] = ["service_tier": "default"] }
            let settings = entry(25, "event_msg", payload)
            await send(log(20, 50, [anchors[0], entry(20, "event_msg", start), settings, anchors[2], exact(50, "one")], prelude: 2))
            let before = await segments(recorder)
            XCTAssertEqual(before.first?.requests.values.first?.speed, legacy ? .unspecified : .fast)
            try await recorder.clear()
            let next = entry(70, "event_msg", ["type": "task_started", "turn_id": "second"], seconds: 3)
            let reply = entry(80, "token_usage_record", ["thread_id": Self.tid, "turn_id": "second",
                "response_id": "three", "usage": ["output_tokens": 20]], seconds: 4)
            await send(log(50, 80, [exact(60, "two"), next, reply]))
            let rows = await segments(recorder)
            let requests = rows.flatMap { $0.requests.values }.sorted { $0.at < $1.at }
            XCTAssertEqual(requests.map(\.speed), legacy ? [.unspecified, .unspecified] : [.fast, .standard])
            pipe.close()
        }
    }

    func testHistoryCapabilitiesChunkLossFallbackOverlapClockAndWSL() async throws {
        let launcher = Launcher(), clock = HookTestClock()
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { Self.baseline.addingTimeInterval(clock.now) })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex])
        let wsl = target("fixture", id: ConnectionSource.wslPrefix + "fixture")
        let monitor = RealtimeActivityMonitor(services: .init(processes: launcher, ssh: URL(fileURLWithPath: "/fixture/ssh"),
            sshTargets: { _ in [wsl] }, sshArguments: { ["--", $0.alias] }))
        await monitor.startAsync(home: home(), remoteHistory: factory) { _ in }
        let child = try XCTUnwrap(launcher.children.first)
        let base = log(0, 50, anchors + [exact(50, "old", seconds: -1)])
        for frame in [base, capability(version: 9), base] {
            await child.output(try line(frame))
        }
        let empty = await segments(recorder)
        XCTAssertTrue(empty.isEmpty)
        await child.output(try line(capability()) + line(base))
        func chunk(_ part: Int, _ final: Bool, _ row: Frame) -> Frame {
            ["kind": "fallbackChunk", "snapshotId": "snapshot", "part": part, "final": final, "sessions": row["sessions"]!]
        }
        await child.output(try line(chunk(0, false, log(50, 60, [exact(60, "lost")]))))
        let uncommitted = await segments(recorder)
        XCTAssertEqual(uncommitted.first?.requests.count, 0)
        clock.advance(1)
        await child.output(try line(chunk(2, true, log(60, 70, [exact(70, "lost-final")]))))
        let lost = await segments(recorder)
        XCTAssertEqual(lost.first?.marks.last?.state, .gap)
        let partial = log(100, 110, Array(anchors.prefix(2)) + [exact(110, "kept")], prelude: 2)
        await child.output(try line(chunk(0, false, partial)))
        await child.output(try line(chunk(1, true, log(110, 120, [count(120)]))))
        await child.output(try line(log(0, 130, anchors + [exact(110, "repeat"), exact(130, "future", seconds: 100)])))
        let rows = await segments(recorder)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.transport, .wsl)
        XCTAssertEqual(rows.first?.requests.count, 1)
        XCTAssertEqual(rows.first?.requests.values.first?.tokens.total, 250)
        XCTAssertEqual(rows.first?.requests.values.first?.partial, false)
        XCTAssertEqual(rows.first?.incomplete, true, "Until the host has read again what the lost frame held")
        let requests = child.requests("historyCatchUp")
        XCTAssertEqual(requests.map { $0["id"] as? Int }, [1])
        await child.output(try line(["kind": "historyCatchUp", "id": 1, "final": true, "complete": true]))
        let filled = await segments(recorder)
        XCTAssertEqual(filled.first?.incomplete, false)
        await monitor.shutdown()
    }

    func testLateRunnerAttachmentCorrectionAheadOfLedgerLossAndClearDuringTurn() async throws {
        let clock = HookTestClock()
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { Self.baseline.addingTimeInterval(clock.now) })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex, .claude])
        let target = target("fixture")
        let a = factory.connect(target, id: UUID()), b = factory.connect(target, id: UUID())
        var direct = RemoteCodexFeed(), runner = RemoteCodexFeed()
        func ordinary(_ frame: Frame) async {
            await direct.receive(frame, bytes: 1024, from: a, reader: .codex)
        }
        func delegated(_ frame: Frame) async {
            await runner.receive(frame, bytes: 1024, from: b, reader: .delegation)
        }
        await ordinary(capability())
        await ordinary(log(0, 50, anchors + [exact(50, "r")]))
        clock.advance(3)
        await delegated(capability(true, skew: 3000))
        await delegated(["kind": "delegationThreads", "threads": [Self.tid]])
        var companion = count(60)
        companion["timestamp"] = ISO8601DateFormatter().string(from: Self.baseline.addingTimeInterval(4))
        await delegated(log(50, 60, [companion], runner: true))
        await ordinary(log(50, 70, [companion, exact(70, "ahead", seconds: 5)]))
        let preferred = await segments(recorder)
        XCTAssertEqual(preferred.first?.requests.count, 1)
        XCTAssertEqual(preferred.first?.requests.values.first?.tokens.input, 110)
        await delegated(["kind": "delegationThreads", "threads": [String]()])
        let handedOff = await segments(recorder)
        XCTAssertEqual(handedOff.first?.requests.count, 2)
        XCTAssertFalse(handedOff.first?.marks.contains { $0.state == .gap } ?? true)
        clock.advance(3)
        try await recorder.clear()
        await ordinary(log(70, 90, [exact(80, "pre-clear", seconds: 5), exact(90, "post-clear", seconds: 7)]))
        let after = await segments(recorder)
        XCTAssertEqual(after.first?.requests.count, 1)
        XCTAssertEqual(after.first?.requests.values.first?.at, Self.baseline.historyMS + 7000)
        XCTAssertEqual(after.first?.project, "fixture")
        a.close(); b.close()
    }

    func testATurnStillRunningAfterAReconnectIsMarkedRunningOnceItsLogIsRead() async throws {
        // Everything the new reader finds was already written: an ending can follow in a later part
        // of the same read, and a log that stopped moving long ago proves nothing.
        for (away, ends) in [(10, false), (10, true), (1_200, false)] {
            let clock = HookTestClock()
            let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { Self.baseline.addingTimeInterval(clock.now) })
            let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex])
            let old = factory.connect(target("fixture"), id: UUID())
            var feed = RemoteCodexFeed()
            await feed.receive(capability(), bytes: 1024, from: old, reader: .codex)
            await feed.receive(log(0, 50, anchors + [exact(50, "r")]), bytes: 1024, from: old, reader: .codex)
            clock.advance(5)
            old.close()
            clock.advance(TimeInterval(away))
            let pipe = factory.connect(target("fixture"), id: UUID()), since = (5 + away) * 1000
            feed = RemoteCodexFeed()
            await feed.receive(capability(skew: since), bytes: 1024, from: pipe, reader: .codex)
            var row = try XCTUnwrap((log(100, 110, Array(anchors.prefix(2)) + [exact(110, "a", seconds: 6)], prelude: 2)["sessions"] as? [Frame])?.first)
            row["more"] = true
            await feed.receive(["kind": "performance", "sessions": [row]], bytes: 1024, from: pipe, reader: .codex)
            let part = await segments(recorder)
            XCTAssertEqual(part.first?.marks.map(\.state), [.running, .gap], "The rest of the read can hold the ending")
            let last = ends ? entry(120, "event_msg", ["type": "task_complete", "turn_id": "turn"], seconds: 7) : exact(120, "b", seconds: 7)
            await feed.receive(log(110, 120, [last]), bytes: 1024, from: pipe, reader: .codex)
            let read = await segments(recorder)
            let marked = !ends && away == 10
            XCTAssertEqual(read.first?.marks.map(\.state), marked ? [.running, .gap, .running] : [.running, .gap])
            if marked { XCTAssertEqual(read.first?.marks.last?.at, Self.baseline.historyMS + since) }
            pipe.close()
        }
    }

    func testBusyHostCommitsOnceAcrossRepeatedPositions() async throws {
        let files = HistoryMemoryFiles()
        let recorder = HistoryRecorder(storage: files, clock: { Self.baseline })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex])
        let pipe = factory.connect(target("fixture"), id: UUID())
        var feed = RemoteCodexFeed()
        await feed.receive(capability(), bytes: 150, from: pipe, reader: .codex)
        await feed.receive(log(0, 40, anchors), bytes: 512, from: pipe, reader: .codex)
        await recorder.flush()
        let base = files.files.values.reduce(0) { $0 + $1.count }
        let rows = (1...128).map { exact(40 + $0, "r" + String($0)) }
        let frame = log(40, 168, rows)
        for _ in 0..<3 { await feed.receive(frame, bytes: 60_000, from: pipe, reader: .codex) }
        await recorder.flush()
        let growth = files.files.values.reduce(0) { $0 + $1.count } - base
        let stored = await segments(recorder)
        XCTAssertEqual(stored.first?.requests.count, 128)
        XCTAssertGreaterThan(growth, 0)
        print("WIRE stored 128 exact requests bytes", growth)
        pipe.close()
    }

    func testSocketMetadataBeforeLogCanSupplementWaitButCannotReopenAnEnding() async throws {
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { Self.baseline })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex])
        let pipe = factory.connect(target("fixture"), id: UUID())
        var feed = RemoteCodexFeed()
        func send(_ frame: Frame) async { await feed.receive(frame, bytes: 1024, from: pipe, reader: .codex) }
        func event(_ method: String, at: Double) -> Frame {
            let value: Frame = ["method": method, "threadId": Self.tid, "status": "active",
                                "flags": ["waitingOnUserInput"], "at": Self.baseline.timeIntervalSince1970 + at]
            return ["kind": "runtimeBatch", "events": [value]]
        }
        await send(capability())
        await send(event("metadata", at: 0))
        await send(log(0, 40, anchors))
        await send(event("thread/status/changed", at: 2))
        await send(log(40, 50, [entry(50, "event_msg", ["type": "task_complete", "turn_id": "turn"], seconds: 3)]))
        await send(event("thread/status/changed", at: 4))
        let rows = await segments(recorder)
        XCTAssertEqual(rows.first?.marks.map(\.state), [.running, .waitingForUser, .completed])
        XCTAssertEqual(rows.first?.partial, false)
        pipe.close()
    }

    func testSocketStatusOnlyUsesAnOwnedTurnAndNeverCountsTokens() async throws {
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { Self.baseline })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex])
        let pipe = factory.connect(target("fixture"), id: UUID())
        var feed = RemoteCodexFeed()
        await feed.receive(capability(), bytes: 150, from: pipe, reader: .codex)
        let fields: Frame = ["threadId": Self.tid, "turnId": "turn", "at": Self.baseline.timeIntervalSince1970 + 1]
        let events = [fields.merging(["method": "turn/started"]) { $1 },
                      fields.merging(["method": "thread/tokenUsage/updated", "outputTokens": 77]) { $1 },
                      fields.merging(["method": "thread/status/changed", "status": "active", "flags": ["waitingOnApproval"]]) { $1 },
                      fields.merging(["method": "turn/completed", "status": "completed"]) { $1 }]
        await feed.receive(["kind": "runtimeBatch", "events": events], bytes: 1024, from: pipe, reader: .codex)
        let rows = await segments(recorder)
        XCTAssertEqual(rows.first?.marks.map(\.state), [.running, .waitingForUser, .completed])
        XCTAssertEqual(rows.first?.partial, true)
        XCTAssertTrue(rows.flatMap { $0.requests.values }.isEmpty)
        XCTAssertTrue(rows.flatMap { $0.tools.values }.isEmpty)
        pipe.close()
    }
}

extension SSHReconnectTests {
    func testClaudeWSLRebaselinesAfterParkAndClearWithoutReplayingOrLosingDisplay() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = HookTestClock()
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { now.addingTimeInterval(clock.now) })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.claude])
        let launcher = Launcher(), host = target("distro", id: ConnectionSource.wslPrefix + "distro")
        let monitor = ClaudeActivityMonitor(sshExecutable: URL(fileURLWithPath: "/fixture/wsl"), processes: launcher,
            fileEvents: NoEvents(), telemetryTransport: NoTelemetry(), remoteMirrorSessionIDs: { _ in ["s"] },
            files: TestFileSystem(), clock: { now.addingTimeInterval(clock.now) }, sshArguments: { ["--", $0.alias] })
        await monitor.start(home: home(), remoteHistory: factory, remoteTargets: [host]) { _, _, _, _ in }
        func rows() async -> [HistorySegment] {
            HistoryDay.joinedSegments(await recorder.records(in: DateInterval(start: now, duration: 60)))
        }
        func batch(_ kind: String, _ time: Int, _ fields: [String: Any] = [:], final: Bool = true) throws -> Data {
            let row: [String: Any] = ["kind": kind, "origin": "transcript", "sessionId": "s", "promptId": "p", "at": 1_800_000_000 + time]
            return try line(["kind": "claudeBatch", "baselineFinal": final, "records": [row.merging(fields) { _, new in new }]])
        }
        func hello(_ at: Int) throws -> Data {
            try line(["kind": "claudeHistory", "version": 1, "at": at, "root": String(repeating: "a", count: 64)])
        }
        func request(_ time: Int, historical: Bool = false) throws -> Data {
            try batch("modelBlock", time, ["historyModel": "claude-haiku-5-5", "input": 100, "write": 0, "read": 0, "outputTokens": time,
                "requestId": "r\(time)", "messageId": "m\(time)", "toolIds": [], "historical": historical])
        }
        let first = try XCTUnwrap(launcher.children.first)
        await first.output(try hello(now.historyMS) + batch("prompt", -5, ["historical": true], final: false))
        let pending = await rows()
        XCTAssertTrue(pending.isEmpty)
        await first.output(try request(1, historical: true))
        let baseline = await rows()
        XCTAssertEqual(baseline.first?.marks, [.init(at: now.historyMS, state: .running)])
        XCTAssertEqual(baseline.first?.transport, .wsl)
        XCTAssertTrue(baseline.first?.requests.isEmpty == true)
        await first.output(try request(2) + batch("toolStart", 3, ["itemId": "ask", "attention": "input", "historyTool": "AskUserQuestion", "isBackground": false]))
        let waiting = await monitor.activities()
        XCTAssertEqual(waiting.first?.phase, .waitingForInput)
        await first.output(try line(["kind": "status", "connected": true, "claudeHome": false]))
        let parked = await rows()
        XCTAssertEqual(parked.first?.marks.last?.state, .gap)
        XCTAssertEqual(first.closeCount, 1)
        clock.advance(10)
        await monitor.refresh(remoteTargetID: host.id)
        let second = try XCTUnwrap(launcher.children.last)
        await first.output(try request(11))
        await second.output(try batch("metadata", 10, ["title": "Live"]) + request(12))
        let display = await monitor.activities()
        XCTAssertEqual(display.first?.title, "Live")
        await second.output(try hello(now.historyMS + 10000) + batch("prompt", -5, ["historical": true]) + request(9) + request(13))
        let restored = await rows()
        XCTAssertEqual(restored.count, 1)
        // The host reads the time while it was parked again, so a live reply
        // from just before the second handshake counts as well.
        XCTAssertEqual(restored.first?.requests.values.compactMap(\.tokens.output).sorted(), [2, 9, 13])
        clock.advance(10)
        try await recorder.clear()
        await second.output(try request(19) + request(21))
        let after = await rows()
        XCTAssertEqual(after.first?.requests.values.compactMap(\.tokens.output), [21])
        await monitor.shutdown()
    }
}

extension SSHReconnectTests {
    /// The live tail starts at each connection. A second read brings what the
    /// host did before it, for History alone.
    func testClaudeAsksForWhatItMissedAndShowsNoneOfItOnTheIsland() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000), clock = HookTestClock()
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { now.addingTimeInterval(clock.now) })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.claude])
        let launcher = Launcher(), host = target("fixture")
        let monitor = ClaudeActivityMonitor(sshExecutable: URL(fileURLWithPath: "/fixture/ssh"), processes: launcher,
            fileEvents: NoEvents(), telemetryTransport: NoTelemetry(), remoteMirrorSessionIDs: { _ in [] },
            files: TestFileSystem(), clock: { now.addingTimeInterval(clock.now) }, sshArguments: { ["--", $0.alias] })
        await monitor.start(home: home(), remoteHistory: factory, remoteTargets: [host]) { _, _, _, _ in }
        func hello(_ root: String = "a") throws -> Data {
            try line(["kind": "claudeHistory", "version": 1, "at": now.historyMS + Int(clock.now * 1000), "root": String(repeating: root, count: 64)])
        }
        func row(_ kind: String, _ time: Double, _ turn: String = "p", _ fields: [String: Any] = [:]) -> [String: Any] {
            ["kind": kind, "origin": "transcript", "sessionId": "s", "promptId": turn, "at": 1_800_000_000 + time].merging(fields) { $1 }
        }
        func reply(_ time: Double, _ turn: String = "p") -> [String: Any] {
            row("modelBlock", time, turn, ["historyModel": "claude-haiku-5-5", "input": 100, "write": 0, "read": 0, "outputTokens": Int(time),
                "requestId": "r\(time)", "messageId": "m\(time)", "toolIds": [String](), "sentAt": 1_800_000_000 + time - 2])
        }
        func live(_ rows: [String: Any]...) throws -> Data { try line(["kind": "claudeBatch", "baselineFinal": true, "records": rows]) }
        func again(_ id: Int, _ rows: [[String: Any]], complete: Bool? = nil) throws -> Data {
            var frame: [String: Any] = ["kind": "claudeCatchUp", "id": id, "final": complete != nil, "records": rows]
            if let complete { frame["complete"] = complete }
            return try line(frame)
        }
        func turns() async -> [HistorySegment] {
            HistoryDay.joinedSegments(await recorder.records(in: DateInterval(start: now, duration: 10_000))).sorted { $0.start < $1.start }
        }
        func outputs(_ turn: HistorySegment?) -> [Int] { turn?.requests.values.compactMap(\.tokens.output).sorted() ?? [] }

        let first = try XCTUnwrap(launcher.children.first)
        await first.output(try hello() + live(row("prompt", 1), reply(10)))
        XCTAssertTrue(first.requests("claudeCatchUp").isEmpty, "Nothing came before the first connection")
        clock.advance(20)
        await first.output(try line(["kind": "status", "connected": true, "claudeHome": true]))
        // The lid closes. It is only noticed after it opens again.
        clock.advance(5000)
        await first.ended()
        let lost = await turns()
        XCTAssertEqual(lost.first?.marks.map(\.state), [.running, .gap])
        await monitor.refresh(remoteTargetID: host.id)
        let second = try XCTUnwrap(launcher.children.last)
        await second.output(try hello() + live(row("prompt", 5015, "q")))
        let request = try XCTUnwrap(second.requests("claudeCatchUp").first)
        XCTAssertEqual(request["id"] as? Int, 1); XCTAssertEqual(request["since"] as? Double, 1_800_000_000)
        let shown = await monitor.activities()
        await second.output(try again(1, [row("prompt", 1), reply(10), reply(3000), row("stopVerified", 3001),
                                          row("prompt", 4000, "o"), reply(4010, "o")]))
        // It drops again before the host is through.
        clock.advance(20)
        await second.ended()
        clock.advance(20)
        await monitor.refresh(remoteTargetID: host.id)
        let third = try XCTUnwrap(launcher.children.last)
        await third.output(try hello() + live(row("prompt", 5015, "q", ["historical": true])))
        XCTAssertEqual(try XCTUnwrap(third.requests("claudeCatchUp").first)["since"] as? Double, 1_800_000_000, "It starts over")
        await third.output(try again(9, [reply(4999)], complete: true))
        await third.output(try again(1, [row("prompt", 1), reply(10), reply(3000), row("stopVerified", 3001), row("prompt", 4000, "o"), reply(4010, "o")]))
        await third.output(try again(1, [row("stopVerified", 4020, "o"), row("prompt", 5015, "q"), reply(5030, "q")]) + again(1, [], complete: true))
        let after = await monitor.activities()
        XCTAssertEqual(after.map(\.turnID), shown.map(\.turnID)); XCTAssertEqual(after.map(\.phase), [.running])
        let whole = await turns()
        XCTAssertEqual(whole.map { outputs($0) }, [[10, 3000], [4010], [5030]])
        XCTAssertEqual(whole.map { $0.marks.map(\.state) }, [[.running, .completed], [.running, .completed], [.running, .running]])
        XCTAssertTrue(whole.allSatisfy { !$0.incomplete })
        XCTAssertEqual(whole.first?.requests.values.first { $0.tokens.output == 3000 }?.duration, 2000)
        // Another Claude folder on that machine has a record of its own.
        await third.output(try hello("b"))
        XCTAssertEqual(third.requests("claudeCatchUp").count, 1)
        await third.output(try again(1, [reply(5040, "q")], complete: true))
        let replaced = await turns()
        XCTAssertEqual(outputs(replaced.last), [5030])
        await monitor.shutdown()
    }

    /// Two records account for a reply. Both the second read and the live one
    /// can begin between them, and the host's clock is four seconds behind.
    func testRepliesAtTheBordersCountOnceAndATurnBegunMeanwhileIsWholeOnlyAfterACompleteSecondRead() async throws {
        for complete in [true, false] {
            let clock = HookTestClock(), late = 4.0
            let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { Self.baseline.addingTimeInterval(clock.now) })
            let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex])
            var requests: [Frame] = []
            let ask: (Data) throws -> Void = { requests.append(try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? Frame)) }
            func head(_ turn: String, _ time: Double) -> [Frame] {
                [entry(1, "session_meta", ["id": Self.tid, "project": "fixture"], seconds: 600), entry(2, "event_msg", ["type": "task_started", "turn_id": turn], seconds: time)]
            }
            func reply(_ pos: Int, _ id: String, _ turn: String, _ total: Int, _ time: Double, _ counted: Double) -> [Frame] {
                [entry(pos, "token_usage_record", ["thread_id": Self.tid, "turn_id": turn, "response_id": id, "usage": ["output_tokens": 50]], seconds: time),
                 entry(pos + 1, "event_msg", ["type": "token_count", "info": ["total_token_usage": ["output_tokens": total * 50], "last_token_usage":
                    ["output_tokens": 50, "input_tokens": 200, "cached_input_tokens": 80, "total_tokens": 250]]], seconds: counted)]
            }
            let old = factory.connect(target("fixture"), id: UUID())
            var feed = RemoteCodexFeed()
            await feed.receive(capability(skew: -4000), bytes: 1024, from: old, reader: .codex, ask: ask)
            clock.advance(1000)
            // Five minutes before the loss lie between the records of "x".
            let border = 700.0, first = reply(10, "x", "turn", 1, border - 0.002, border + 0.003) + reply(20, "a", "turn", 2, 990, 990.005)
            await feed.receive(log(0, 30, head("turn", 600) + first), bytes: 1024, from: old, reader: .codex, ask: ask)
            old.close(last: Self.baseline.addingTimeInterval(1000))
            clock.advance(4000)
            let pipe = factory.connect(target("fixture"), id: UUID()), hello = 5000 - late
            feed = RemoteCodexFeed()
            await feed.receive(capability(skew: Int(hello * 1000)), bytes: 1024, from: pipe, reader: .codex, ask: ask)
            let ahead = reply(100, "p", "next", 5, hello - 0.002, hello + 0.003)
            await feed.receive(log(90, 120, head("next", 4000) + ahead + reply(110, "q", "next", 6, hello + 1, hello + 1.005), prelude: 2),
                               bytes: 1024, from: pipe, reader: .codex, ask: ask)
            XCTAssertEqual(requests.compactMap { ($0["historyCatchUp"] as? Frame)?["since"] as? Double }, [Self.baseline.timeIntervalSince1970 + border])
            func again(_ final: Bool, _ row: Frame? = nil) -> Frame {
                ["kind": "historyCatchUp", "id": 1, "final": final, "complete": complete, "sessions": row?["sessions"] ?? [Frame]()]
            }
            if complete {
                let night = reply(40, "b", "turn", 3, 2000, 2000.005) + [entry(50, "event_msg", ["type": "task_complete", "turn_id": "turn"], seconds: 2001),
                    entry(60, "event_msg", ["type": "task_started", "turn_id": "next"], seconds: 4000)] + reply(70, "n", "next", 4, 4100, 4100.005)
                await feed.receive(again(false, log(5, 105, head("turn", 600) + first + night + ahead, prelude: 2)), bytes: 1024, from: pipe, reader: .codex, ask: ask)
            }
            await feed.receive(again(true), bytes: 1024, from: pipe, reader: .codex, ask: ask)
            let turns = HistoryDay.joinedSegments(await recorder.records(in: .init(start: Self.baseline, duration: 6000))).sorted { $0.start < $1.start }
            XCTAssertEqual(turns.map { $0.requests.values.map(\.at).sorted().map { Double($0 - Self.baseline.historyMS) / 1000 } },
                           complete ? [[border - 0.002, 990, 2000], [4100, hello - 0.002, hello + 1]] : [[border - 0.002, 990], [hello - 0.002, hello + 1]])
            XCTAssertTrue(turns.allSatisfy { $0.requests.values.allSatisfy { $0.tokens == .init(input: 120, read: 80, write: 0, output: 50) } })
            XCTAssertEqual(turns.map(\.incomplete), complete ? [false, false] : [true, true])
            XCTAssertEqual(turns.last?.partial, !complete, "Nobody saw how the turn began")
            pipe.close()
        }
    }

    private final class Publications: @unchecked Sendable {
        private let lock = NSLock()
        private var total = 0
        var count: Int { lock.withLock { total } }
        func add() { lock.withLock { total += 1 } }
    }

    /// The same for Codex: its own tasks, and the runs that Claude started.
    func testCodexAsksForWhatItMissedAndShowsNoneOfItOnTheIsland() async throws {
        for runner in [false, true] {
            // The Codex monitor takes the time of its last frame from the real clock.
            let shift = Int(Date().timeIntervalSince(Self.baseline)), clock = HookTestClock(), shown = Publications()
            let now: @Sendable () -> Date = { Self.baseline.addingTimeInterval(Double(shift) + clock.now) }
            let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: now)
            let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex]), launcher = Launcher(), host = target("fixture")
            let codex = RealtimeActivityMonitor(services: .init(processes: launcher, ssh: URL(fileURLWithPath: "/fixture/ssh"),
                sshTargets: { _ in [host] }, sshArguments: { ["--", $0.alias] }))
            let claude = ClaudeActivityMonitor(sshExecutable: URL(fileURLWithPath: "/fixture/ssh"), processes: launcher,
                fileEvents: NoEvents(), telemetryTransport: NoTelemetry(), remoteMirrorSessionIDs: { _ in [] },
                files: TestFileSystem(), clock: now, sshArguments: { ["--", $0.alias] })
            if runner { await claude.start(home: home(), remoteHistory: factory, remoteTargets: [host]) { _, _, _, _ in shown.add() } }
            else { await codex.startAsync(home: home(), remoteHistory: factory) { _ in shown.add() } }
            let key = RemoteCodexFeed.catchUp(runner ? .delegation : .codex)
            func row(_ pos: Int, _ type: String, _ time: Int, _ payload: Frame) -> Frame { entry(pos, type, payload, seconds: Double(shift + time)) }
            func head(_ time: Int = 0) -> Frame { row(1, "session_meta", time, ["id": Self.tid, "project": "fixture"]) }
            func begin(_ pos: Int, _ turn: String, _ time: Int) -> [Frame] {
                [row(pos, "event_msg", time, ["type": "task_started", "turn_id": turn]), row(pos + 1, "response_item", time + 1, ["type": "message", "role": "assistant"])]
            }
            func reply(_ pos: Int, _ turn: String, _ time: Int) -> Frame {
                row(pos, "token_usage_record", time, ["thread_id": Self.tid, "turn_id": turn, "response_id": "r\(time)", "usage": ["output_tokens": time]])
            }
            func end(_ pos: Int, _ turn: String, _ time: Int) -> Frame { row(pos, "event_msg", time, ["type": "task_complete", "turn_id": turn]) }
            func hello() throws -> Data {
                try line(capability(runner, skew: shift * 1000 + Int(clock.now * 1000)))
                    + (runner ? line(["kind": "delegationThreads", "threads": [Self.tid]]) : Data())
            }
            func again(_ id: Int, _ from: Int, _ to: Int, _ records: [Frame], prelude: Int = 0) throws -> Data {
                try line(["kind": key, "id": id, "final": false, "sessions": log(from, to, records, prelude: prelude)["sessions"]!])
            }
            func turns() async -> [HistorySegment] {
                HistoryDay.joinedSegments(await recorder.records(in: DateInterval(start: now().addingTimeInterval(-10_000), duration: 20_000)))
                    .sorted { $0.start < $1.start }
            }
            func outputs(_ turn: HistorySegment?) -> [Int] { turn?.requests.values.compactMap(\.tokens.output).sorted() ?? [] }

            let first = try XCTUnwrap(launcher.children.first)
            await first.output(try hello() + line(log(0, 20, [head()] + begin(10, "a", 1) + [reply(20, "a", 3)], runner: runner)))
            XCTAssertTrue(first.requests(key).isEmpty, "Nothing came before the first connection")
            // The lid closes. It is only noticed after it opens again.
            clock.advance(5000)
            await first.ended()
            let lost = await turns()
            XCTAssertEqual(lost.map { $0.marks.map(\.state) }, [[.running, .gap]])
            XCTAssertLessThan(try XCTUnwrap(lost.first?.marks.last?.at), now().historyMS - 4_000_000, "It was lost when the last frame came")
            if runner { await claude.refresh(remoteTargetID: host.id) } else { await codex.reconnectUnreachableSSH() }
            XCTAssertEqual(launcher.children.count, 2)
            let second = try XCTUnwrap(launcher.children.last)
            let seeds = [head(), begin(302, "c", 4990)[0]]
            await second.output(try hello() + line(log(300, 310, seeds + [begin(302, "c", 4990)[1]], runner: runner, prelude: 2)))
            XCTAssertEqual(second.requests(key).map { $0["id"] as? Int }, [1])
            XCTAssertEqual(try XCTUnwrap(second.requests(key).first?["since"] as? Double), Self.baseline.timeIntervalSince1970 + Double(shift), accuracy: 2)
            // The live tail falls behind and skips a part, so what that hid has to be read too.
            await second.output(try line(log(320, 330, seeds + [reply(330, "c", 4994)], runner: runner, prelude: 2)))
            XCTAssertEqual(second.requests(key).map { $0["id"] as? Int }, [1, 2])
            let count = shown.count, visible = await codex.activities()
            let night = [head()] + begin(10, "a", 1) + [reply(20, "a", 3), reply(21, "a", 1500), end(22, "a", 1501)] + begin(30, "b", 2000)
            await second.output(try again(1, 0, 40, [head(), reply(40, "a", 999)], prelude: 1))
            await second.output(try again(2, 0, 40, night, prelude: 1) + again(2, 40, 330, [reply(50, "b", 3000), end(51, "b", 3001)] + begin(302, "c", 4990) + [reply(330, "c", 4994)]))
            let pending = await turns()
            XCTAssertTrue(pending.contains(where: \.incomplete))
            await second.output(try line(["kind": key, "id": 2, "final": true, "complete": true, "records": [String]()]))
            let whole = await turns(), after = await codex.activities()
            XCTAssertEqual(whole.map { outputs($0) }, [[3, 1500], [3000], [4994]])
            XCTAssertEqual(whole.first?.marks.map(\.state), [.running, .completed])
            XCTAssertTrue(whole.allSatisfy { !$0.partial && $0.origin == (runner ? .delegated : .direct) })
            XCTAssertEqual(whole.map(\.incomplete), [false, false, true], "Nothing was heard of the running turn since")
            XCTAssertEqual(shown.count, count); XCTAssertEqual(after, visible)
            clock.advance(10)
            await second.output(try line(log(330, 340, [reply(340, "c", 5005)], runner: runner)))
            let heard = await turns()
            XCTAssertEqual(heard.last.map { outputs($0) }, [4994, 5005])
            XCTAssertFalse(heard.contains(where: \.incomplete))
            await codex.shutdown(); await claude.shutdown()
        }
    }

    func testBusyClaudeHostReplacesRootWithoutCopyingOpenTurnsOrRepeatedUsage() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000), files = HistoryMemoryFiles()
        let recorder = HistoryRecorder(storage: files, clock: { now })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.claude])
        let launcher = Launcher(), host = target("fixture")
        let monitor = ClaudeActivityMonitor(sshExecutable: URL(fileURLWithPath: "/fixture/ssh"), processes: launcher,
            fileEvents: NoEvents(), telemetryTransport: NoTelemetry(), remoteMirrorSessionIDs: { _ in [] },
            files: TestFileSystem(), clock: { now }, sshArguments: { ["--", $0.alias] })
        await monitor.start(home: home(), remoteHistory: factory, remoteTargets: [host]) { _, _, _, _ in }
        let child = try XCTUnwrap(launcher.children.first)
        func handshake(_ root: String) throws -> Data {
            try line(["kind": "claudeHistory", "version": 1, "at": now.historyMS, "root": String(repeating: root, count: 64)])
        }
        let prompt = try line(["origin": "transcript", "kind": "prompt", "sessionId": "s", "promptId": "p", "at": now.timeIntervalSince1970])
        await child.output(try handshake("a") + prompt)
        await recorder.flush()
        let base = files.files.values.reduce(0) { $0 + $1.count }
        let facts: [[String: Any]] = (1...128).map { index in
            ["origin": "transcript", "kind": "modelBlock", "sessionId": "s", "promptId": "p",
             "at": now.timeIntervalSince1970 + Double(index), "messageId": "m\(index)", "requestId": "r\(index)",
             "historyModel": "claude-haiku-5-5", "input": 10, "read": 90, "write": 0, "outputTokens": 15,
             "toolIds": [String](), "speed": "standard", "terminal": true]
        }
        let batch = try line(["kind": "claudeBatch", "baselineFinal": true, "records": facts + facts])
        await child.output(batch)
        await recorder.flush()
        let growth = files.files.values.reduce(0) { $0 + $1.count } - base
        print("CLAUDE WIRE stored 128 observed requests bytes", growth)
        XCTAssertGreaterThan(growth, 0)
        func rows() async -> [HistorySegment] {
            HistoryDay.joinedSegments(await recorder.records(in: DateInterval(start: now, duration: 3600)))
        }
        let busy = await rows()
        XCTAssertEqual(busy.first?.requests.count, 128)
        XCTAssertEqual(busy.first?.requests.values.filter { $0.duration == 1000 }.count, 128)
        await child.output(try handshake("b"))
        let replaced = await rows()
        XCTAssertEqual(replaced.count, 1)
        XCTAssertTrue(replaced.first?.marks.contains { $0.state == .gap } == true)
        await child.output(try line(["origin": "transcript", "kind": "prompt", "sessionId": "s", "promptId": "fresh", "at": 1_800_000_130]))
        let fresh = await rows()
        XCTAssertEqual(Set(fresh.map(\.session)).count, 2)
        XCTAssertEqual(Set(fresh.compactMap(\.host)).count, 1)
        XCTAssertEqual(fresh.flatMap { $0.requests.values }.count, 128)
        XCTAssertEqual(launcher.children.count, 1)
        await monitor.shutdown()
    }
}

private extension RemoteCodexFeed {
    /// A host that is never asked for a second read.
    mutating func receive(_ frame: [String: Any], bytes: Int, from connection: RemoteHistoryConnection, reader: RemoteHistoryReader) async {
        await receive(frame, bytes: bytes, from: connection, reader: reader) { _ in }
    }
}
