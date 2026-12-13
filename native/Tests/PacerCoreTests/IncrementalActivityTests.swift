import XCTest
@testable import PacerCore

final class IncrementalActivityTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func row(_ n: Int, _ provider: AgentProvider = .codex, _ phase: SessionActivity.ObservedTurnState = .working(.thinking),
                     at seconds: Double = 0, parent: SessionActivity? = nil, host: String? = nil, live: Bool = true, rawID: String? = nil) -> SessionActivity {
        let thread = String(format: "019a0000-0000-7000-8000-%012d", n)
        var value = SessionActivity(id: rawID ?? provider.activityID(sessionID: thread, sourceHostID: host), sourceHostID: host,
                                    provider: provider, sessionID: thread)
        value.applyObservedTurn(phase, id: "turn", started: start.addingTimeInterval(-5),
                                at: start.addingTimeInterval(seconds), live: live)
        value.updateParent(parent?.threadID)
        return value
    }

    private func request(_ row: SessionActivity, _ kind: PendingAttentionRequest.Kind = .input) -> PendingAttentionRequest {
        .init(id: "request-" + row.id, threadID: row.threadID!, sourceHostID: row.sourceHostID, sourceName: nil,
              kind: kind, detectedAt: start, provider: row.provider, claudeCloud: row.claudeCloud)
    }

    private typealias Tracking = HostApplicationTrackingState<String>
    private enum Decision {
        case idle, cancel, retry(UInt64, Date, Double), scan(UInt64, Set<String>, Bool, Bool, Bool)
    }

    private struct Host {
        var state = ActivityApplicationState()
        var lifecycle = ApplicationLifecycleCoordinator()
        var tracking = Tracking()
        var ledger = ClaudeCodexDelegation.Ledger()
        var runs: [ClaudeCodexDelegation.Run] = []
        var writer: Date?
        var ticket: ApplicationWorkRegistry.Ticket?
        var actions: [ApplicationLifecycleCoordinator.Action] = []
        var changed: Set<AgentProvider> = []

        mutating func apply(_ plan: ApplicationLifecycleCoordinator.Plan, at now: Date) {
            actions = plan.actions
            changed = plan.changedProviders
            for action in actions {
                switch action {
                case .resetSource(let provider):
                    state.removeHarness(provider)
                    tracking.cancel(provider: provider, clearApplications: true)
                    state.clearFirstOutput()
                case .pruneActivities: state.prune(at: now, retention: 30)
                case .cancelHostTracking: tracking.cancel()
                default: break
                }
            }
        }

        mutating func track(_ provider: AgentProvider, at now: Date) -> Decision {
            let version = lifecycle.version(provider), active = lifecycle.acceptsObservedWork
            let references = state.hostReferences(for: provider)
            switch tracking.prepare(provider: provider, references: references, activities: state.activities, inbox: state.inbox,
                                    version: version, now: now, active: active, demo: false) {
            case .idle: return .idle
            case .cancelRetry: return .cancel
            case .retry(let retry): return .retry(retry.version, retry.deadline, retry.delay)
            case .scan(let scan):
                let result = tracking.complete(scan, found: [:], version: version, active: active)
                return .scan(scan.version, scan.sessions, result.owned, result.accepted, result.changed)
            }
        }
    }

    private struct Replay {
        var actual = Host()
        let start: Date
        var trace: ActivityReplayTrace
        var visibility = ActivityVisibilityOptions()
        let ordered: Bool
        let retention = 30.0

        init(_ name: String, start: Date, ordered: Bool = false) {
            self.start = start
            self.ordered = ordered
            trace = ActivityReplayTrace(name)
        }

        mutating func step(_ seconds: Double, repeated: Bool = false, line: UInt = #line,
                           _ event: (inout Host, Date) -> Void = { _, _ in }) {
            let now = start.addingTimeInterval(seconds)
            event(&actual, now)
            let result = actual.state.replayPublication(at: now, retention: retention, visibility: visibility, repeated: repeated).update
            let hidden = actual.state.preparedHiddenActivityIDs(visibility)
            let options = TaskPresentationOptions(hideProjects: Int(seconds).isMultiple(of: 2))
            let presentation = actual.state.presentation(at: now, options: options)
            let tracking = AgentProvider.allCases.map { provider in
                (provider, actual.lifecycle.version(provider), actual.track(provider, at: now))
            }
            let state = actual.state, inbox = state.inbox
            // Known rows are lookups with arbitrary dictionary order. In the
            // ordered stream, also freeze the unsorted array traversal.
            let known = AgentProvider.allCases.map { state.knownActivities(for: $0) }
            let labels = actual.tracking.labels(for: state.claudeActivities + state.localActivities,
                activities: result.activities, inbox: inbox) { TaskHostLabel(name: $0) }
            let routes = (result.activities + presentation.visibleActivities).map { row in
                (row.settledResponses, row.firstTokenLatency, row.threadURL, inbox.sourceToken(for: row),
                 inbox.acknowledgment(for: row), ActivityNavigationTarget.resolve(row, activities: result.activities, inbox: inbox),
                 state.codexDelegation(forActivityID: row.id))
            }
            let deadlines = [Set<AgentProvider>(), Set(AgentProvider.allCases)].map { rings in
                let display = state.nextDisplayDeadline(at: now, retention: retention, progressRingProviders: rings)
                return (display, [display, actual.writer].compactMap { $0 }.min())
            }
            let rows = presentation.rows.map { ($0.activity, $0.rate, $0.title, $0.status, $0.turnTime, $0.unread, $0.attention) }
            let lifecycle = actual.lifecycle
            trace.check(seconds, result, [
                ("inbox", (inbox.activities, inbox.endings, inbox.unreadActivities, state.pendingCodexEndings)),
                ("visibility", (state.ignoredCodexActivityIDs, hidden, state.visibleNotices(result.notices, visibility: visibility))),
                ("known", (known.map { Dictionary(grouping: $0, by: \.id) }, ordered ? known : [])),
                ("groups", (presentation.groups, presentation.groups.map(\.delegations))),
                ("rows", (rows, presentation.visibleActivities, presentation.overview.displayedRate,
                          presentation.readableCompletions, presentation.pendingCompletions, presentation.requests)),
                ("routes", routes),
                ("hosts", (tracking, labels, actual.actions, actual.changed, lifecycle.phase, lifecycle.revision,
                           lifecycle.work.count, actual.ticket.map(lifecycle.owns))),
                ("timing", (actual.writer, deadlines, state.latestFirstOutput, state.firstOutputHistory)),
                ("ledger", (actual.runs, state.delegatedRollouts, state.codexDelegations))
            ], file: #filePath, line: line)
        }
    }

    func testReleaseCorrectionRetryAndSourceBoundaries() throws {
        var replay = Replay("release", start: start)
        defer { replay.trace.finish() }
        var task = row(1)
        task.setCodexOrigin(.init(embedded: true, ignored: false))
        let home = URL(string: "file:///pacer-replay/")!
        replay.step(0) { host, now in
            host.apply(host.lifecycle.start(), at: now)
            host.ticket = host.lifecycle.work.begin(.init(.activity, provider: .codex), version: host.lifecycle.version(.codex))
            host.state.inbox.bindSourceHomes(provider: .codex, localHome: home, localAccountScope: "first")
            host.state.remoteActivities = [task]
        }
        replay.step(1, repeated: true)
        replay.step(2) { host, _ in
            host.state.localActivities = [task]
            host.state.codexLogRequests = [self.request(task)]
            host.state.codexAttentionThreadIDs = [task.threadID!]
        }
        replay.step(3) { host, _ in host.state.codexStreamConnected = true }
        replay.step(4) { host, _ in
            host.state.remoteActivities = []
            host.state.codexStreamConnected = false
            host.state.localActivities = []
            host.state.codexLogRequests = []
            host.state.rememberCodexEndings([self.row(1, .codex, .finished, at: 5)])
        }
        replay.step(4.9995) { host, _ in host.state.remoteActivities = [self.row(1, .codex, .finished, at: 5)] }
        let response = try XCTUnwrap(ResponsePerformance(responseID: "sample", turnID: "turn", outputTokens: 124,
            startedAt: start, completedAt: start.addingTimeInterval(4), source: .requestUsage))
        let metric = try XCTUnwrap(SessionPerformanceUpdate(id: task.id, turnID: "turn", response: response,
            firstTokenLatency: 1.125, firstTokenReportedAt: start.addingTimeInterval(7)))
        replay.step(6) { host, now in
            host.state.remoteActivities = []
            host.state.applyCodexMetadata(names: [], performance: [metric], at: now, visibility: .init())
        }
        replay.step(7, repeated: true)
        XCTAssertEqual(replay.actual.state.latestFirstOutput?.seconds, 1.125)
        replay.step(8) { host, now in host.apply(host.lifecycle.prepareForSleep(), at: now) }
        XCTAssertFalse(replay.actual.lifecycle.owns(try XCTUnwrap(replay.actual.ticket)))
        replay.step(10) { host, now in
            host.apply(host.lifecycle.resume(), at: now)
            host.state.remoteActivities = [self.row(1, .codex, .finished, at: 5, live: false)]
        }
        replay.step(34.999)
        replay.step(35)
        XCTAssertTrue(replay.actual.state.inbox.activities.isEmpty)
        replay.step(36) { host, now in
            host.apply(host.lifecycle.settings(.init(sources: [.codex: "replacement"])), at: now)
            host.state.inbox.bindSourceHomes(provider: .codex, localHome: home.appendingPathComponent("new"), localAccountScope: "next")
        }
        replay.step(37) { host, _ in host.state.localActivities = [task] }
        replay.step(38) { host, _ in host.state.excludedCodexActivityIDs = [task.id] }
        replay.step(39) { host, _ in
            host.state.excludedCodexActivityIDs = []
            host.state.localActivities[0].markSourceUnavailable()
        }
        replay.step(40) { host, now in _ = host.state.markAllRead(at: now) }
        replay.step(940) { host, now in host.apply(host.lifecycle.shutdown(), at: now) }
    }

    func testHiddenCloudAndReappearingOwner() {
        var replay = Replay("hidden", start: start)
        defer { replay.trace.finish() }
        var owner = row(1, .claude), child = row(2), cloud = row(3, .claude, .finished, host: ClaudeCloudProjectState.sourceID, live: false)
        owner.setClaudeLaunch(embedded: true)
        child.setCodexOrigin(.init(embedded: true, ignored: false, delegated: true))
        cloud.setClaudeCloud(.init(projectID: "chan_fixture", projectName: "Fixture", role: .thread, readInClaude: true))
        replay.visibility = .init(embeddedProviders: [], showsClaudeCloudProjects: false)
        replay.step(0) { host, _ in
            host.state.claudeActivities = [owner, cloud]
            host.state.delegatedRollouts = [child]
            host.state.codexDelegations[child.id] = .init(parentID: owner.id, label: nil, mode: .task, write: false,
                worktree: false, status: .running, started: self.start, directory: URL(string: "file:///pacer-replay/")!)
            host.state.claudeReceivedRequests = [self.request(owner), self.request(cloud)]
            host.state.codexReceivedRequests = [self.request(child)]
        }
        replay.step(1) { host, _ in host.state.claudeActivities = [cloud] }
        replay.step(2) { host, _ in host.state.claudeActivities = [owner, cloud] }
        replay.visibility.showsClaudeCloudProjects = true
        replay.step(3)
        replay.step(4) { host, _ in host.state.codexDelegations = [:] }
        replay.visibility.embeddedProviders.insert(.claude)
        replay.step(5)
        replay.step(6) { host, _ in host.state.removeHarness(.claude) }
        replay.step(7) { host, _ in
            host.state.demoActivities = [owner]
            host.state.includesDemoMetadata = true
            host.state.deepseekActivities = [self.row(4, .deepseek)]
        }
        replay.step(8) { host, _ in host.state.includesDemoMetadata = false }
    }

    // The frozen multi-row publications include the original dictionary traversal.
    func testOrderedMixedProvidersAndChangingFamilies() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SWIFT_DETERMINISTIC_HASHING"] == "1",
                          "Run with SWIFT_DETERMINISTIC_HASHING=1 to compare ordered publications with the frozen reference")
        var replay = Replay("mixed", start: start, ordered: true)
        defer { replay.trace.finish() }
        let first = row(1, .claude), second = row(2, .claude), parent = row(3), other = row(4)
        var run = row(5, .codex, .waiting(.input)), child = row(6, parent: parent)
        run.setCodexOrigin(.init(embedded: true, ignored: false, delegated: true))
        let remote = row(7, host: "remote-ssh-discovered:fixture")
        func link(_ owner: SessionActivity) -> CodexDelegationLink {
            .init(parentID: owner.id, label: nil, mode: .task, write: false, worktree: false,
                  status: .running, started: self.start, directory: URL(string: "file:///pacer-replay/")!)
        }
        replay.step(0) { host, _ in
            host.state.replaceHarness(.claude, with: .init(activities: [first, second]))
            host.state.localActivities = [parent, child, other, parent]
            host.state.remoteActivities = [remote, parent]
            host.state.delegatedRollouts = [run]
            host.state.codexDelegations = [run.id: link(first)]
            host.state.deepseekActivities = [self.row(8, .deepseek)]
        }
        replay.step(1) { host, _ in
            host.state.claudeReceivedRequests = [self.request(second), self.request(first, .approval)]
            host.state.codexReceivedRequests = [self.request(run), self.request(remote)]
            host.state.deepseekReceivedRequests = [self.request(self.row(8, .deepseek))]
        }
        replay.step(2) { host, _ in host.state.codexDelegations[run.id] = link(second) }
        child = row(6, parent: other)
        replay.step(3) { host, _ in host.state.localActivities = [parent, child, other] }
        replay.step(4) { host, _ in
            host.state.replaceHarness(.claude, with: .init(activities: [self.row(1, .claude, .finished, at: 4), second]))
            host.state.deepseekActivities = [self.row(8, .deepseek, .interrupted(failed: true), at: 4)]
            host.state.deepseekReceivedRequests = []
        }
        replay.step(5) { host, _ in host.state.remoteActivities = [] }
        replay.step(6) { host, _ in host.state.remoteActivities = [remote] }
        replay.step(7) { host, _ in host.state.excludedCodexActivityIDs = [parent.id, child.id] }
        replay.step(8) { host, _ in host.state.removeHarness(.claude) }
        replay.step(9) { host, _ in host.state.claudeActivities = [first, second] }
        replay.step(10) { host, _ in
            host.state.delegatedRollouts = []
            host.state.excludedCodexActivityIDs = []
            host.state.rememberCodexEndings([self.row(6, .codex, .finished, at: 10, parent: other), self.row(4, .codex, .finished, at: 10)])
        }
        replay.step(11)
        replay.step(40)
        var reporting = parent, review = row(11)
        reporting.consumeLive(["method": "subagents/updated", "threadId": parent.threadID!, "turnId": "turn",
                               "at": start.addingTimeInterval(41).timeIntervalSince1970,
                               "states": [review.threadID!: "running", self.row(12).threadID!: "running"]])
        review.consumeLive(["method": "metadata", "threadId": review.threadID!, "source": "guardian_review",
                            "at": start.timeIntervalSince1970])
        XCTAssertTrue(review.isInternalReview)
        XCTAssertEqual(reporting.subagentStates.count, 2)
        replay.step(41) { host, _ in
            host.state.localActivities = [reporting]
            host.state.replaceHarness(.deepseek, with: .init(activities: [review]))
        }
        replay.step(42) { host, _ in host.state.removeHarness(.deepseek) }
        replay.step(43) { host, _ in
            host.state.remoteActivities = [remote, remote, reporting]
            host.state.claudeActivities = [first, first, second]
        }
        replay.step(44)
    }

    func testAliasMetadataAndSameTimeEndingCorrection() {
        var replay = Replay("aliases", start: start)
        defer { replay.trace.finish() }
        let claude = row(13, .claude, rawID: "claude-alias")
        replay.step(0) { host, _ in
            host.state.claudeActivities = [claude]
            host.tracking.record([claude.threadID!: "Fixture"], provider: .claude)
        }
        var renamed = claude
        renamed.updateName("Updated")
        replay.step(1) { host, _ in host.state.claudeActivities = [renamed] }
        var logged = row(14, rawID: "log-alias")
        logged.setCodexOrigin(.init(embedded: true, ignored: false))
        logged.updateName("Logged")
        replay.step(2) { host, _ in
            host.state.removeHarness(.claude)
            host.state.localActivities = [logged]
            host.state.remoteActivities = [self.row(14, at: 2, rawID: "stream-alias")]
        }
        replay.step(3)
        var ended = row(14, .codex, .finished, at: 4, rawID: "stream-alias")
        replay.step(4) { host, _ in host.state.remoteActivities = [ended] }
        ended.updateName("Corrected")
        replay.step(5) { host, _ in host.state.remoteActivities = [ended] }
    }

    func testRemoteLedgerPublications() {
        typealias Snapshot = ClaudeCodexDelegation.RemoteSnapshot
        var replay = Replay("ledger", start: start)
        defer { replay.trace.finish() }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        func snapshot(_ alias: String, ended: Bool = false, rows: [SessionActivity]? = nil) -> Snapshot {
            let target = RemoteActivityTarget(id: "remote-ssh-discovered:" + alias, name: alias, alias: alias, home: "~/.claude")
            let session = row(20, .claude).threadID!
            var child = row(21, host: target.id)
            child.setCodexOrigin(.init(embedded: true, ignored: false, delegated: true))
            var run = ClaudeCodexDelegation.Run(session: session, thread: child.threadID, childThreads: [], mode: .task,
                label: alias, write: false, worktree: false, status: ended ? .ok : .running, created: start,
                ended: ended ? start.addingTimeInterval(2) : nil, reference: .ssh(sourceID: target.id, session: session, run: alias))
            run.sshTarget = target
            return Snapshot(target: target, runs: [run], activities: rows ?? [child])
        }
        let a = snapshot("a"), b = snapshot("b")
        let finished = snapshot("a", ended: true, rows: a.activities)
        var renamed = b.activities[0]
        renamed.updateName("Updated")
        let changed = snapshot("b", rows: [renamed])
        func publish(_ seconds: Double, _ snapshots: [Snapshot]?, line: UInt = #line) {
            replay.step(seconds, line: line) { host, now in
                if let snapshots { host.ledger.remote = snapshots }
                host.state.delegatedRollouts = host.ledger.remoteActivities
                host.runs = host.ledger.runs(home: home, at: now, runnerExited: { _ in false })
                host.state.codexDelegations = ClaudeCodexDelegation.links(host.runs, activities: host.state.delegatedRollouts)
            }
        }
        publish(0, [a, b])
        publish(1, [a, b])
        publish(2, [finished, b]) // Same rows, changed run status.
        replay.actual.state.claudeActivities = [row(20, .claude, host: a.target.id)]
        publish(3, nil) // An unrelated owner publication reuses both snapshots.
        publish(4, [finished, changed])
        publish(5, [changed, finished])
        publish(6, [finished])
        publish(7, [])
    }

    func testRetainedReferencesFollowInboxCopiesAndRebinding() {
        let home = FileManager.default.temporaryDirectory
        var state = ActivityApplicationState()
        var original = CompletionInbox()
        original.bindSourceHomes(provider: .claude, localHome: home)
        let ended = row(1, .claude, .finished)
        original.observe([ended], at: start, retention: 30)
        state.inbox = original
        XCTAssertEqual(state.hostReferences(for: .claude), [ended])
        for name in ["First", "Second"] {
            var inbox = original
            var renamed = ended
            renamed.updateName(name)
            inbox.updateNames([SessionNameUpdate(renamed)!])
            state.inbox = inbox
            XCTAssertEqual(state.hostReferences(for: .claude), [renamed])
            XCTAssertEqual(state.hostReferences(for: .claude).first?.title, name)
        }
        state.inbox.bindSourceHomes(provider: .claude, localHome: home.appendingPathComponent("changed"))
        XCTAssertTrue(state.hostReferences(for: .claude).isEmpty)
        var local = row(2)
        local.setCodexRollout(home.appendingPathComponent("rollout.jsonl"))
        state.localActivities = [local]
        XCTAssertEqual(state.hostReferences(for: .codex).first?.rolloutURL, local.rolloutURL)
        state.localActivities = []
        XCTAssertTrue(state.hostReferences(for: .codex).isEmpty)
    }

    func testQuietWriterDeadlines() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent("sessions/2026/11/21", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = row(1).threadID!, file = folder.appendingPathComponent("rollout-2026-11-21T10-00-00-\(id).jsonl")
        func record(_ type: String, _ payload: [String: String]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": ISO8601DateFormatter().string(from: start),
                                                        "payload": payload]) + Data([10])
        }
        try (record("session_meta", ["id": id, "originator": "Codex Desktop"]) +
             record("event_msg", ["type": "task_started", "turn_id": "turn"])).write(to: file)
        try CodexHookFixture.announce([file], home: home, turn: "turn", at: start)
        let reader = LocalActivityReader(writerProbe: { _, _ in true })
        var replay = Replay("writer", start: start)
        defer { replay.trace.finish() }
        for offset in [0.0, 119, 120, 121, 180] {
            let now = start.addingTimeInterval(offset)
            let snapshot = await reader.read(home: home, now: now)
            replay.actual.writer = await reader.nextRunningExpiry
            replay.actual.state.localActivities = snapshot.activities.map { row in
                var value = row
                if let url = row.rolloutURL {
                    XCTAssertEqual(url.lastPathComponent, file.lastPathComponent)
                    value.setCodexRollout(URL(string: "file:///pacer-replay/")!.appendingPathComponent(url.lastPathComponent))
                }
                return value
            }
            replay.step(offset)
        }
        XCTAssertEqual(replay.actual.writer, start.addingTimeInterval(240))
    }
}
