import PacerMacSupport
import XCTest
import Darwin
@testable import PacerCore

final class ClaudeActivityMonitorTests: XCTestCase {
    private final class Observations: @unchecked Sendable {
        private let lock = NSLock()
        private var quietDelivered = false
        private var completedDelivered = false
        private var eofDelivered = false
        private var updates = 0
        private var latest: [String: RuntimeStreamStatus] = [:]
        func quiet(_ statuses: [String: RuntimeStreamStatus], hosts: [String], expectation: XCTestExpectation) {
            lock.lock(); defer { lock.unlock() }; updates += 1; latest = statuses
            if !quietDelivered && hosts.allSatisfy({ statuses[$0]?.connected == true && statuses[$0]?.watchingLogs == false }) {
                quietDelivered = true; expectation.fulfill()
            }
        }
        func terminal(_ values: [SessionActivity], statuses: [String: RuntimeStreamStatus], host: String,
                      completed: XCTestExpectation, eof: XCTestExpectation) {
            lock.lock(); defer { lock.unlock() }; updates += 1; latest = statuses
            guard values.contains(where: { $0.sourceHostID == host && $0.turnID == "fixture-turn" && $0.phase == .completed }) else { return }
            if statuses[host]?.connected == true && !completedDelivered { completedDelivered = true; completed.fulfill() }
            if statuses[host]?.connected == false && !eofDelivered { eofDelivered = true; eof.fulfill() }
        }
        func snapshot() -> (count: Int, statuses: [String: RuntimeStreamStatus]) {
            lock.lock(); defer { lock.unlock() }; return (updates, latest)
        }
    }

    private func fixture() throws -> (root: URL, home: URL) {
        let root = URL(fileURLWithPath: "/private/tmp/pacer-claude-monitor-" + UUID().uuidString)
        let home = root.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return (root, home)
    }
    private func executable(in root: URL, script: String) throws -> URL {
        let file = root.appendingPathComponent("fixture-ssh")
        try Data(("#!/usr/bin/env python3\n" + script).utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }
    private func target(_ alias: String) -> RemoteActivityTarget {
        RemoteActivityTarget(id: "remote-ssh-discovered:" + alias, name: "Synthetic SSH", alias: alias, home: "~/.claude")
    }
    private func assertExited(_ pid: Int32) async throws {
        if try await TestWait.until({ Darwin.kill(pid, 0) != 0 && errno == ESRCH }) { return }
        XCTFail("The exact owned helper remained alive after stdin EOF")
        _ = Darwin.kill(pid, SIGKILL)
    }

    func testRemoteLedgerPublishesWithoutClaudeChangesAndIsRevokedOnEOFAndReplacement() async throws {
        actor Seen {
            var runs: [ClaudeCodexDelegation.Run] = []
            var connected = false
            func receive(_ snapshots: [ClaudeCodexDelegation.RemoteSnapshot], _ status: RuntimeStreamStatus?) {
                runs = snapshots.flatMap(\.runs); connected = status?.connected == true
            }
        }
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let gate = fixture.root.appendingPathComponent("disconnect")
        let script = """
        import json,os,sys,time
        host=sys.argv[-2];gate=\(String(reflecting: gate.path))
        print(json.dumps({'kind':'status','connected':True,'claudeHome':True}),flush=True)
        if host=='first':
            print(json.dumps({'kind':'delegationLedger','removed':[],'runs':[{'session':'s','run':'a'*64,
                'created':1,'status':'running','mode':'task','childThreads':[],'write':False,'worktree':False}]}),flush=True)
            while not os.path.exists(gate):time.sleep(.02)
        else:sys.stdin.read()
        """
        let old = target("first"), seen = Seen()
        let monitor = ClaudeActivityMonitor(sshExecutable: try executable(in: fixture.root, script: script))
        await monitor.start(home: fixture.home, remoteTargets: [old]) { _, statuses, _, _, snapshots, _ in
            await seen.receive(snapshots, statuses[old.id])
        }
        let first = try await TestWait.until { await seen.runs.count == 1 }; XCTAssertTrue(first)
        try Data().write(to: gate)
        let eof = try await TestWait.until { await seen.runs.isEmpty }; XCTAssertTrue(eof)
        try FileManager.default.removeItem(at: gate); await monitor.refresh(remoteTargetID: old.id)
        let reconnected = try await TestWait.until { await seen.runs.count == 1 }; XCTAssertTrue(reconnected)
        let replacement = RemoteActivityTarget(id: old.id, name: "Replacement", alias: "second", home: old.home)
        await monitor.updateRemoteTargets([replacement])
        let revoked = try await TestWait.until { await seen.runs.isEmpty }; XCTAssertTrue(revoked)
        await monitor.shutdown()
    }

    func testHostWithoutClaudeHomeIsPausedWithoutSSHFailureAndReleasesItsHelper() async throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let pidFile = fixture.root.appendingPathComponent("helper.pid")
        let script = """
        import json,os,sys
        open(\(String(reflecting: pidFile.path)),'a').write(str(os.getpid())+'\\n')
        sys.stdout.write(json.dumps({'kind':'status','connected':True,'claudeHome':False,'watchingLogs':False})+'\\n');sys.stdout.flush()
        sys.stdin.read()
        """
        final class Seen: @unchecked Sendable {
            let lock = NSLock(); var done = false
            func once(_ value: Bool, _ expectation: XCTestExpectation) { lock.lock(); defer { lock.unlock() }; if value && !done { done = true; expectation.fulfill() } }
        }
        let monitor = ClaudeActivityMonitor(sshExecutable: try executable(in: fixture.root, script: script))
        let host = target("no-claude-home"), parked = expectation(description: "reachable without Claude"), seen = Seen()
        await monitor.start(home: fixture.home, remoteTargets: [host]) { _, statuses, _, _ in
            seen.once(statuses[host.id]?.sourceAvailable == false && statuses[host.id]?.watchingLogs == false, parked)
        }
        await fulfillment(of: [parked], timeout: TestWait.limit)
        let pid = try XCTUnwrap(Int32(String(decoding: Data(contentsOf: pidFile), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        try await assertExited(pid)
        let statuses = await monitor.statuses()
        XCTAssertEqual(statuses[host.id]?.connected, false, "A released helper cannot remain a live connection")
        XCTAssertEqual(statuses[host.id]?.hasConnectionFailure, false, "A missing Claude home is not an SSH failure")
        for _ in 0..<3 { await monitor.updateRemoteTargets([host]); try await Task.sleep(nanoseconds: 50_000_000) }
        let launches = try String(contentsOf: pidFile).split(separator: "\n")
        XCTAssertEqual(launches.count, 1, "Count actual helper starts rather than checking a file the helper never creates")
        await monitor.shutdown()
    }

    func testMissingRemoteHomeInvalidatesRunningAndAttentionButKeepsCompletedTasks() async throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let script = """
        import json,sys,time
        now=time.time()
        rows=[{'kind':'prompt','origin':'hook','sessionId':'running-session','promptId':'running-turn','at':now-2},
              {'kind':'approval','origin':'hook','sessionId':'running-session','promptId':'running-turn','itemId':'permission','at':now-1},
              {'kind':'prompt','origin':'hook','sessionId':'ended-session','promptId':'ended-turn','at':now-2},
              {'kind':'stopVerified','origin':'hook','sessionId':'ended-session','promptId':'ended-turn','at':now-1},
              {'kind':'status','connected':True,'claudeHome':False,'watchingLogs':False},
              {'kind':'prompt','origin':'hook','sessionId':'late-session','promptId':'late-turn','at':now}]
        for row in rows:sys.stdout.write(json.dumps(row)+'\\n')
        sys.stdout.flush();sys.stdin.read()
        """
        let monitor = ClaudeActivityMonitor(sshExecutable: try executable(in: fixture.root, script: script))
        let host = target("missing-after-running"), parked = expectation(description: "source disappearance delivered")
        parked.assertForOverFulfill = false
        await monitor.start(home: fixture.home, remoteTargets: [host]) { _, statuses, requests, _ in
            if statuses[host.id]?.sourceAvailable == false { XCTAssertTrue(requests.isEmpty); parked.fulfill() }
        }
        await fulfillment(of: [parked], timeout: TestWait.limit)
        let values = await monitor.activities(), statuses = await monitor.statuses()
        XCTAssertEqual(values.first { $0.threadID == "running-session" }?.phase, .unknown)
        XCTAssertEqual(values.first { $0.threadID == "late-session" }?.phase, .unknown, "A later record in the parked batch cannot leave a running task")
        XCTAssertEqual(values.first { $0.threadID == "ended-session" }?.phase, .completed)
        XCTAssertEqual(statuses[host.id]?.attachedThreads, 0)
        XCTAssertEqual(statuses[host.id]?.hasConnectionFailure, false)
        await monitor.shutdown()
    }

    func testExplicitRefreshReconnectsReadyParkedHostWithoutRestartingHealthyHelpers() async throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let script = """
        import json,os,pathlib,sys
        root=pathlib.Path(\(String(reflecting: fixture.root.path)))
        alias=sys.argv[sys.argv.index('--')+1]
        with (root/(alias+'.pids')).open('a') as file:file.write(str(os.getpid())+'\\n')
        available=alias=='healthy' or (root/'ready').exists()
        sys.stdout.write(json.dumps({'kind':'status','connected':True,'claudeHome':available,'watchingLogs':False})+'\\n')
        sys.stdout.flush();sys.stdin.read()
        """
        let monitor = ClaudeActivityMonitor(sshExecutable: try executable(in: fixture.root, script: script))
        let healthy = target("healthy"), missing = target("missing")
        let parked = expectation(description: "missing source parked"), recovered = expectation(description: "explicit source refresh recovered")
        final class Seen: @unchecked Sendable {
            let lock = NSLock(); var parked = false; var recovered = false
            func update(_ status: RuntimeStreamStatus?, parked expectation: XCTestExpectation, recovered recovery: XCTestExpectation) {
                lock.lock(); defer { lock.unlock() }
                if status?.sourceAvailable == false && !parked { parked = true; expectation.fulfill() }
                if status?.sourceAvailable == true && status?.connected == true && !recovered { recovered = true; recovery.fulfill() }
            }
        }
        let seen = Seen()
        await monitor.start(home: fixture.home, remoteTargets: [healthy, missing]) { _, statuses, _, _ in
            seen.update(statuses[missing.id], parked: parked, recovered: recovered)
        }
        await fulfillment(of: [parked], timeout: TestWait.limit)
        func pids(_ alias: String) throws -> [Int32] { try String(contentsOf: fixture.root.appendingPathComponent(alias + ".pids")).split(separator: "\n").compactMap { Int32($0) } }
        let old = try XCTUnwrap(pids("missing").first); try await assertExited(old)
        try Data().write(to: fixture.root.appendingPathComponent("ready"))
        await monitor.updateRemoteTargets([healthy, missing])
        await monitor.refresh(remoteTargetID: "not-wanted")
        XCTAssertEqual(try pids("missing").count, 1, "Routine discovery retains the pause")
        await monitor.refresh(remoteTargetID: missing.id)
        await fulfillment(of: [recovered], timeout: TestWait.limit)
        await monitor.refresh()
        XCTAssertEqual(try pids("missing").count, 2)
        XCTAssertEqual(try pids("healthy").count, 1, "Explicit refresh must preserve healthy source ownership")
        let activeHealthy = try XCTUnwrap(pids("healthy").first), activeMissing = try XCTUnwrap(pids("missing").last)
        XCTAssertEqual(Darwin.kill(activeHealthy, 0), 0)
        XCTAssertEqual(Darwin.kill(activeMissing, 0), 0)
        await monitor.shutdown(); try await assertExited(activeHealthy); try await assertExited(activeMissing)
    }

    func testQuietFragmentedSSHHeartbeatsPublishWithoutTasksAndShutdownClosesOnlyOwnedHelpers() async throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let root = Data(fixture.root.path.utf8).base64EncodedString()
        let script = """
        import base64,json,os,pathlib,select,sys,time
        root=pathlib.Path(base64.b64decode('\(root)').decode())
        alias=sys.argv[sys.argv.index('--')+1]
        (root/(alias+'.pid')).write_text(str(os.getpid()))
        def ended():
            (root/(alias+'.eof')).write_text('closed');sys.exit(0)
        for loops in range(1,4):
            frame=json.dumps({'kind':'status','connected':True,'watchingLogs':False,'scans':1,'loopIterations':loops})+'\\n'
            sys.stdout.write(frame[:11]);sys.stdout.flush();time.sleep(.02)
            sys.stdout.write(frame[11:]);sys.stdout.flush()
            until=time.monotonic()+.15
            while time.monotonic()<until:
                ready,_,_=select.select([sys.stdin],[],[],max(0,until-time.monotonic()))
                if ready and not sys.stdin.readline():ended()
        for line in sys.stdin:pass
        ended()
        """
        let monitor = ClaudeActivityMonitor(sshExecutable: try executable(in: fixture.root, script: script))
        let targets = [target("quiet-one"), target("quiet-two"), target("quiet-three")]
        let quiet = expectation(description: "quiet SSH heartbeats published the connection promptly")
        let observations = Observations(), hosts = targets.map(\.id), started = Date()
        await monitor.start(home: fixture.home, remoteTargets: targets, refreshPolicy: .collapsed) { values, statuses, requests, performance in
            XCTAssertTrue(values.isEmpty); XCTAssertTrue(requests.isEmpty); XCTAssertTrue(performance.isEmpty)
            observations.quiet(statuses, hosts: hosts, expectation: quiet)
        }
        await fulfillment(of: [quiet], timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "Transport health must not wait for the collapsed five-second activity batch")
        // Later fragmented heartbeats still reach the actor, but change only
        // diagnostic counters, so they are not published again.
        var statuses: [String: RuntimeStreamStatus] = [:]
        let counted = try await TestWait.until {
            statuses = await monitor.statuses()
            return hosts.allSatisfy { (statuses[$0]?.helperLoopIterations ?? 0) >= 3 }
        }
        XCTAssertTrue(counted, "Every fragmented heartbeat reached the actor")
        for host in hosts { XCTAssertTrue(statuses[host]?.connected == true); XCTAssertFalse(statuses[host]?.watchingLogs == true) }
        let pids = try targets.map { try XCTUnwrap(Int32(String(contentsOf: fixture.root.appendingPathComponent($0.alias + ".pid"), encoding: .utf8))) }
        await monitor.shutdown()
        let count = observations.snapshot().count
        for pid in pids { try await assertExited(pid) }
        for destination in targets { XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent(destination.alias + ".eof"), encoding: .utf8), "closed") }
        XCTAssertEqual(observations.snapshot().count, count, "Cancelled pipe delivery cannot publish after shutdown")
        let stopped = await monitor.statuses()
        XCTAssertFalse(hosts.contains { stopped[$0] != nil })
    }

    func testFragmentedTerminalFramesRemainOrderedBeforeNormalSSHOutputEOF() async throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let script = """
        import json,sys,time
        at=time.time()
        status={'kind':'status','connected':True,'watchingLogs':False,'scans':1}
        records=[dict(kind=kind,origin=origin,sessionId='fixture-session',promptId='fixture-turn',at=at) for kind,origin in [('prompt','hook'),('stopRequested','hook'),('stopVerified','transcript')]]
        payload=json.dumps(status)+'\\n'+json.dumps({'kind':'claudeBatch','records':records})+'\\n'
        for offset in range(0,len(payload),17):
            sys.stdout.write(payload[offset:offset+17]);sys.stdout.flush()
        """
        let monitor = ClaudeActivityMonitor(sshExecutable: try executable(in: fixture.root, script: script)), destination = target("normal-eof")
        let completed = expectation(description: "terminal frame was published before EOF")
        let eof = expectation(description: "normal EOF preserved completed activity and disconnected transport")
        let observations = Observations()
        await monitor.start(home: fixture.home, remoteTargets: [destination]) { values, statuses, _, _ in
            observations.terminal(values, statuses: statuses, host: destination.id, completed: completed, eof: eof)
        }
        await fulfillment(of: [completed, eof], timeout: TestWait.limit, enforceOrder: true)
        let values = await monitor.activities(), statuses = await monitor.statuses()
        XCTAssertEqual(values.filter { $0.sourceHostID == destination.id }.map(\.phase), [.completed])
        XCTAssertFalse(statuses[destination.id]?.connected == true)
        await monitor.shutdown()
    }
}

extension ClaudeActivityMonitorTests {
    // Accessed exclusively on the recorder queue.
    private final class RunnerStore: HistoryStorage, @unchecked Sendable {
        var files = [String: Data]()
        func prepare() {}
        func names() -> Set<String> { Set(files.keys) }
        func read(_ name: String) throws -> Data {
            guard let value = files[name] else { throw CocoaError(.fileReadNoSuchFile) }
            return value
        }
        func replace(_ name: String, with bytes: Data) { files[name] = bytes }
        func remove(_ name: String) { files[name] = nil }
    }

    func testRunnerHistoryRequiresCodexAndFollowsReviewAndChildUntilLedgerLoss() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recorder = HistoryRecorder(storage: RunnerStore(), clock: { now })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex, .claude])
        let script = #"""
        import sys,json,uuid
        def send(kind,**data):print(json.dumps(dict(data,kind=kind)),flush=True)
        enabled=sys.argv[-1].endswith(' history-v1')
        parent,review,child=[str(uuid.UUID(int=i)) for i in (1,2,3)]
        run=dict(session='s',run='a'*64,created=1,status='running',mode='review',thread=parent,
                 childThreads=[review,child],write=False,worktree=False,usage=dict(input_tokens=900,output_tokens=999))
        send('delegationLedger',removed=[],runs=[run])
        send('delegationHistory',version=1,root='a'*64,at=1800000000000)
        send('delegationThreads',threads=[parent,review,child])
        def record(pos,outer,**p):
            return dict(pos=pos,type=outer,timestamp='2027-01-15T08:00:00Z',payload=p)
        for tid in [child,review,parent]:
            meta=dict(id=tid,embedded=True,delegated=True,ignoredSession=False,project='sample')
            if tid!=parent:meta['parent_thread_id']=parent
            if tid==review:meta['source']=dict(subagent='review')
            records=[record(10,'session_meta',**meta),record(20,'event_msg',type='task_started',turn_id='t'),
                     record(30,'token_usage_record',thread_id=tid,turn_id='t',response_id='r',usage=dict(output_tokens=12))]
            send('delegationActivity',thread=tid,start=0,end=30,reset=True,generation='b'*32,prelude=0,records=records)
        send('delegationLedger',removed=[['s','a'*64]],runs=[])
        send('delegationThreads',threads=[])
        send('delegationActivity',thread=tid,start=30,end=40,reset=False,generation='b'*32,prelude=0,
             records=[record(40,'token_usage_record',thread_id=tid,turn_id='t',response_id='late',usage=dict(output_tokens=120))])
        send('status',connected=True,claudeHome=True,watchingLogs=enabled)
        sys.stdin.read()
        """#
        let monitor = ClaudeActivityMonitor(sshExecutable: try executable(in: fixture.root, script: script))
        let host = target("fixture")
        await monitor.start(home: fixture.home, remoteHistory: factory, remoteTargets: [host]) { _, _, _, _ in }
        let delivered = try await TestWait.until { await monitor.statuses()[host.id]?.connected == true }
        XCTAssertTrue(delivered, "delivered")
        let status = await monitor.statuses()[host.id]
        XCTAssertEqual(status?.watchingLogs, true)
        let rows = HistoryDay.joinedSegments(await recorder.records(in: .init(start: now, duration: 60)))
        XCTAssertEqual(rows.count, 3)
        let root = try XCTUnwrap(rows.first { $0.parent == nil })
        XCTAssertEqual(rows.filter { $0.parent == root.session }.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.origin == .delegated && $0.provider == .codex && $0.transport == .ssh }, "origin and transport")
        XCTAssertEqual(rows.flatMap { $0.requests.values }.compactMap(\.tokens.output), [12,12,12])
        XCTAssertTrue(rows.allSatisfy { $0.incomplete && $0.marks.contains { $0.state == .gap } }, "ledger loss")
        await monitor.shutdown()
    }
}

extension ClaudeActivityMonitorTests {
    func testClaudeAndRunnerSwitchOnOnePipeAndEOFDrainsHistoryWithoutPublication() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recorder = HistoryRecorder(storage: RunnerStore(), clock: { now })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex])
        let script = #"""
        import sys,json,pathlib
        cmd=sys.argv[-1]
        assert cmd.endswith(' history-v1') and not cmd.endswith(' claude-history-v1 history-v1')
        with pathlib.Path(__file__).with_name('starts').open('a') as f:f.write('1')
        def send(kind,**fields):print(json.dumps(dict(fields,kind=kind)),flush=True)
        def status(n):send('status',connected=True,claudeHome=True,scans=n)
        def block(r):
            send('claudeBatch',baselineFinal=True,records=[dict(origin='transcript',sessionId='s',promptId='p',kind='modelBlock',
                messageId='m'+r,requestId=r,at=1800000003,outputTokens=80,toolIds=[],historyModel='claude-haiku-5-5',input=10,read=1,write=0)])
        # Legacy activity followed by incompatible and disabled handshakes.
        send('claudeBatch',baselineFinal=True,records=[dict(origin='transcript',sessionId='s',promptId='p',kind='metadata',
             title='Live title',project='demo',model='claude-haiku-5-5',at=1800000000),
             dict(origin='transcript',sessionId='s',promptId='p',kind='prompt',at=1800000000)])
        block('old')
        send('claudeHistory',version=1,root='c'*64,at=1800000000000)
        block('disabled')
        thread='019a0000-0000-7000-8000-000000000001'
        send('delegationHistory',version=1,root='b'*64,at=1800000000000)
        send('delegationThreads',threads=[thread])
        def record(pos,kind,**fields):return dict(pos=pos,type=kind,timestamp='2027-01-15T08:00:00Z',payload=fields)
        send('delegationActivity',thread=thread,start=0,end=30,reset=True,generation='b'*32,prelude=0,
             records=[record(10,'session_meta',id=thread,delegated=True,embedded=True,ignoredSession=False),
                      record(20,'event_msg',type='task_started',turn_id='t'),
                      record(30,'token_usage_record',thread_id=thread,turn_id='t',response_id='r',usage=dict(output_tokens=12))])
        status(1)
        for line in sys.stdin:
            setting=json.loads(line)
            if setting.get('claudeHistory') is True and setting.get('runnerHistory') is False:
                send('claudeHistory',version=0,root='c'*64,at=1800000000000);block('bad')
                send('claudeHistory',version=1,root='c'*64,at=1800000000000)
                block('accepted');status(2)
            elif setting.get('claudeHistory') is False and setting.get('runnerHistory') is True:
                block('after');status(3)
            elif setting.get('claudeHistory') is True:
                send('claudeHistory',version=1,root='c'*64,at=1800000000000)
                send('claudeBatch',baselineFinal=True,records=[dict(origin='hook',kind='prompt',sessionId='s',promptId='last',at=1800000004)])
                break
        """#
        let monitor = ClaudeActivityMonitor(sshExecutable: try executable(in: fixture.root, script: script), clock: { now })
        let host = target("fixture")
        await monitor.start(home: fixture.home, remoteHistory: factory, remoteTargets: [host]) { _, _, _, _ in }
        func waitFor(_ n: Int) async throws {
            let done = try await TestWait.until { await monitor.statuses()[host.id]?.fallbackScans == n }
            XCTAssertTrue(done)
        }
        func segments() async -> [HistorySegment] {
            HistoryDay.joinedSegments(await recorder.records(in: DateInterval(start: now, duration: 60)))
        }
        try await waitFor(1)
        let live = await monitor.activities().first { $0.sourceHostID == host.id }
        XCTAssertEqual(live?.title, "Live title")
        XCTAssertEqual(live?.project, "demo")
        XCTAssertEqual(live?.modelName, "claude-haiku-5-5")
        XCTAssertEqual(live?.phase, .running)
        let runner = await segments()
        XCTAssertEqual(runner.map(\.provider), [.codex])
        XCTAssertEqual(runner.first?.requests.values.first?.tokens.output, 12)
        factory.update(providers: [.claude])
        await monitor.updateRemoteHistory()
        try await waitFor(2)
        let recorded = await segments().filter { $0.provider == .claude }
        XCTAssertEqual(recorded.flatMap { $0.requests.values }.compactMap(\.tokens.total), [91])
        factory.update(providers: [.codex])
        await monitor.updateRemoteHistory()
        try await waitFor(3)
        factory.update(providers: [.codex, .claude])
        await monitor.updateRemoteHistory()
        let ended = try await TestWait.until { await monitor.statuses()[host.id]?.connected == false }
        XCTAssertTrue(ended)
        let all = await segments().filter { $0.provider == .claude }
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.flatMap { $0.requests.values }.count, 1)
        XCTAssertTrue(all.contains { $0.marks.last?.state == .gap })
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("starts")), "1")
        await monitor.shutdown()
    }

    /// The shipped helper on a machine that works on while Pacer is away.
    func testReconnectedHostSendsWhatItWroteMeanwhile() async throws {
        try await reconnect(skew: 0)
    }
    func testAHostWithAWrongClockIsRecordedInThisMacsTime() async throws {
        try await reconnect(skew: 3600)
        try await reconnect(skew: -3600)
    }
    /// `skew`: what this Mac's clock shows more than the host's.
    private func reconnect(skew: TimeInterval) async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let host = fixture.root.appendingPathComponent("host"), folder = host.appendingPathComponent(".claude/projects/-work-sample")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transcript = folder.appendingPathComponent("session.jsonl"), stamps = ISO8601DateFormatter()
        stamps.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        FileManager.default.createFile(atPath: transcript.path, contents: nil)
        var last: String?
        func write(_ type: String, _ fields: [String: Any]) throws {
            let id = UUID().uuidString
            var row: [String: Any] = ["type": type, "uuid": id, "sessionId": "session", "cwd": "/work/sample", "timestamp": stamps.string(from: Date())]
            if let last { row["parentUuid"] = last }
            last = id
            let file = try FileHandle(forWritingTo: transcript); defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: JSONSerialization.data(withJSONObject: row.merging(fields) { $1 }) + Data([10]))
            Thread.sleep(forTimeInterval: 0.02)
        }
        func prompt(_ turn: String) throws {
            try write("user", ["promptId": turn, "origin": ["kind": "human"], "message": ["role": "user", "content": "PRIVATE"]])
        }
        func reply(_ id: String, tool: String? = nil) throws {
            let content: [String: Any] = tool.map { ["type": "tool_use", "id": $0, "name": "Bash", "input": [String: String]()] } ?? ["type": "text", "text": "PRIVATE"]
            try write("assistant", ["requestId": id, "message": ["id": "m-" + id, "role": "assistant", "model": "claude-haiku-5-5",
                "stop_reason": tool == nil ? "end_turn" : "tool_use", "content": [content], "usage": ["input_tokens": 10,
                "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0, "output_tokens": 50]]])
            guard tool == nil else { return }
            try write("system", ["subtype": "stop_hook_summary", "preventedContinuation": false, "hookErrors": [String](), "hookAdditionalContext": [String]()])
        }
        func result(_ turn: String, _ tool: String) throws {
            try write("user", ["promptId": turn, "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": tool, "content": "PRIVATE"]]]])
        }
        let ssh = try executable(in: fixture.root, script: """
        import os,sys
        os.environ['HOME']=\(String(reflecting: host.path))
        os.execv('/bin/sh',['/bin/sh','-c',sys.argv[-1]])
        """)
        let clock: @Sendable () -> Date = { Date().addingTimeInterval(skew) }
        let recorder = HistoryRecorder(storage: RunnerStore(), clock: clock), start = clock()
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.claude])
        let monitor = ClaudeActivityMonitor(sshExecutable: ssh, clock: clock), target = target("fixture")
        func turns() async -> [HistorySegment] {
            HistoryDay.joinedSegments(await recorder.records(in: .init(start: start.addingTimeInterval(-60), duration: 600))).sorted { $0.start < $1.start }
        }
        await monitor.start(home: fixture.home, remoteHistory: factory, remoteTargets: [target]) { _, _, _, _ in }
        let connected = try await TestWait.until { await monitor.statuses()[target.id]?.connected == true }
        XCTAssertTrue(connected)
        try prompt("one"); try reply("a", tool: "t1")
        await monitor.refresh(remoteTargetID: target.id)
        let seen = try await TestWait.until { await turns().first?.requests.count == 1 }
        XCTAssertTrue(seen)
        await monitor.updateRemoteTargets([])
        let lost = await turns()
        XCTAssertEqual(lost.map(\.incomplete), [true])
        // Nobody listens.
        try result("one", "t1"); try reply("b"); try prompt("two"); try reply("c", tool: "t2"); try result("two", "t2"); try reply("d")
        try prompt("three"); try reply("e", tool: "t3")
        await monitor.updateRemoteTargets([target])
        let recovered = try await TestWait.until { let rows = await turns(); return rows.count == 3 && !rows.contains(where: \.incomplete) }
        XCTAssertTrue(recovered)
        let rows = await turns()
        XCTAssertEqual(rows.map(\.requests.count), [2, 2, 1])
        XCTAssertEqual(rows.map { $0.marks.last?.state }, [.completed, .completed, .running])
        XCTAssertEqual(rows.map { $0.tools.count }, [1, 1, 1])
        XCTAssertFalse(rows.contains { $0.marks.contains { $0.state == .gap } })
        XCTAssertTrue(rows.dropFirst().flatMap { $0.requests.values }.allSatisfy { ($0.duration ?? 0) > 0 }, "They count towards the speed curve")
        await monitor.shutdown()
    }

    func testShippedSSHCommandStartsWithIndependentClaudeHandshakeAndFitsBudget() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let encoded = Data("~/.claude".utf8).base64EncodedString()
        let command = ClaudeActivityProbe.sshCommand + " " + encoded + " 5.0 claude-history-v1 history-v1"
        print("CLAUDE WIRE command bytes with both capabilities", command.utf8.count)
        XCTAssertLessThanOrEqual(command.utf8.count + 8192, 128 * 1024)
        let child = Process(), input = Pipe(), output = Pipe()
        child.environment = ["HOME": fixture.root.path, "PATH": "/usr/bin:/bin"]
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", command]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        try input.fileHandleForWriting.write(contentsOf: Data("""
        {"claudeHistory":false,"runnerHistory":false}
        {"claudeHistory":true}

        """.utf8))
        try input.fileHandleForWriting.close()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        let frames = try bytes.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        let handshakes = frames.filter { $0["kind"] as? String == "claudeHistory" }
        XCTAssertEqual(handshakes.count, 3)
        let root = try XCTUnwrap(handshakes.first?["root"] as? String)
        XCTAssertEqual(root.count, 64)
        XCTAssertTrue(handshakes[1]["root"] is NSNull)
        XCTAssertEqual(handshakes.last?["root"] as? String, root)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(fixture.root.path))
    }
}
