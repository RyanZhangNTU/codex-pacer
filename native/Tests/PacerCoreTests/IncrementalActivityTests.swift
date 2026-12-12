import XCTest
@testable import PacerCore

final class IncrementalActivityTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func row(_ n: Int, _ provider: AgentProvider = .codex, _ phase: SessionActivity.ObservedTurnState = .working(.thinking),
                     at seconds: Double = 0, parent: SessionActivity? = nil, host: String? = nil, live: Bool = true) -> SessionActivity {
        let thread = String(format: "019a0000-0000-7000-8000-%012d", n)
        var value = SessionActivity(id: provider.activityID(sessionID: thread, sourceHostID: host), sourceHostID: host,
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
    private enum Decision: Equatable {
        case idle, cancel, retry(UInt64, Date, Double), scan(UInt64, Set<String>, Bool, Bool, Bool)
    }

    private struct Host {
        var state = ActivityApplicationState()
        var lifecycle = ApplicationLifecycleCoordinator()
        var tracking = Tracking()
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

        mutating func track(_ provider: AgentProvider, at now: Date, reference: Bool) -> Decision {
            let version = lifecycle.version(provider), active = lifecycle.acceptsObservedWork
            let references = reference ? state.knownActivities(for: provider) : state.hostReferences(for: provider)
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
        var actual = Host(), reference = Host()
        let start: Date
        var visibility = ActivityVisibilityOptions()
        var retention = 30.0

        mutating func step(_ seconds: Double, repeated: Bool = false, line: UInt = #line,
                           _ event: (inout Host, Date) -> Void = { _, _ in }) {
            let now = start.addingTimeInterval(seconds)
            event(&actual, now)
            event(&reference, now)
            let full = reference.state.reconcileFull(at: now, retention: retention, visibility: visibility)
            let fast = repeated ? actual.state.reconcileRepeatedRemote(at: now, retention: retention, visibility: visibility) : nil
            let result = fast ?? actual.state.reconcile(at: now, retention: retention, visibility: visibility)
            XCTAssertEqual(result.activities, full.activities, line: line)
            XCTAssertEqual(result.requests, full.requests, line: line)
            XCTAssertEqual(result.notices, full.notices, line: line)
            XCTAssertEqual(result.latestFirstOutputLatency?.bitPattern, full.latestFirstOutputLatency?.bitPattern, line: line)
            XCTAssertEqual(actual.state.latestFirstOutput?.at, reference.state.latestFirstOutput?.at, line: line)
            XCTAssertEqual(actual.state.firstOutputHistory, reference.state.firstOutputHistory, line: line)
            XCTAssertEqual(actual.state.pendingCodexEndings, reference.state.pendingCodexEndings, line: line)
            XCTAssertEqual(actual.state.inbox.activities, reference.state.inbox.activities, line: line)
            XCTAssertEqual(actual.state.inbox.endings, reference.state.inbox.endings, line: line)
            XCTAssertEqual(actual.state.inbox.unreadActivities, reference.state.inbox.unreadActivities, line: line)
            XCTAssertEqual(actual.state.ignoredCodexActivityIDs, reference.state.ignoredCodexActivityIDs, line: line)
            XCTAssertEqual(actual.state.preparedHiddenActivityIDs(visibility), reference.state.hiddenActivityIDs(visibility), line: line)
            XCTAssertEqual(actual.state.visibleNotices(result.notices, visibility: visibility),
                           reference.state.visibleNotices(full.notices, visibility: visibility), line: line)
            let options = TaskPresentationOptions(hideProjects: Int(seconds).isMultiple(of: 2))
            let a = actual.state.presentation(at: now, options: options), b = reference.state.presentation(at: now, options: options)
            XCTAssertEqual(a.groups.map(\.primary), b.groups.map(\.primary), line: line)
            XCTAssertEqual(a.groups.map(\.members), b.groups.map(\.members), line: line)
            XCTAssertEqual(a.groups.map(\.delegations), b.groups.map(\.delegations), line: line)
            XCTAssertEqual(a.rows.map(\.activity), b.rows.map(\.activity), line: line)
            XCTAssertEqual(a.visibleActivities, b.visibleActivities, line: line)
            XCTAssertEqual(a.rows.map(\.rate), b.rows.map(\.rate), line: line)
            XCTAssertEqual(a.rows.map(\.title), b.rows.map(\.title), line: line)
            XCTAssertEqual(a.rows.map(\.status), b.rows.map(\.status), line: line)
            XCTAssertEqual(a.rows.map(\.turnTime), b.rows.map(\.turnTime), line: line)
            XCTAssertEqual(a.rows.map(\.unread), b.rows.map(\.unread), line: line)
            XCTAssertEqual(a.rows.map(\.attention), b.rows.map(\.attention), line: line)
            XCTAssertEqual(a.overview.displayedRate?.bitPattern, b.overview.displayedRate?.bitPattern, line: line)
            XCTAssertEqual(a.readableCompletions, b.readableCompletions, line: line)
            XCTAssertEqual(a.pendingCompletions, b.pendingCompletions, line: line)
            XCTAssertEqual(a.requests, b.requests, line: line)
            XCTAssertEqual(actual.actions, reference.actions, line: line)
            XCTAssertEqual(actual.changed, reference.changed, line: line)
            XCTAssertEqual(actual.lifecycle.phase, reference.lifecycle.phase, line: line)
            XCTAssertEqual(actual.lifecycle.revision, reference.lifecycle.revision, line: line)
            XCTAssertEqual(actual.lifecycle.work.count, reference.lifecycle.work.count, line: line)
            XCTAssertEqual(actual.ticket.map(actual.lifecycle.owns), reference.ticket.map(reference.lifecycle.owns), line: line)
            let providers = Set(AgentProvider.allCases)
            for provider in AgentProvider.allCases {
                XCTAssertEqual(actual.lifecycle.version(provider), reference.lifecycle.version(provider), line: line)
                XCTAssertEqual(actual.track(provider, at: now, reference: false), reference.track(provider, at: now, reference: true), line: line)
            }
            for (left, right) in zip(result.activities + a.visibleActivities, full.activities + b.visibleActivities) {
                XCTAssertEqual(left.settledResponses, right.settledResponses, line: line)
                XCTAssertEqual(left.firstTokenLatency?.bitPattern, right.firstTokenLatency?.bitPattern, line: line)
                XCTAssertEqual(left.threadURL, right.threadURL, line: line)
                XCTAssertEqual(actual.state.inbox.sourceToken(for: left), reference.state.inbox.sourceToken(for: right), line: line)
                XCTAssertEqual(actual.state.inbox.acknowledgment(for: left), reference.state.inbox.acknowledgment(for: right), line: line)
                XCTAssertEqual(ActivityNavigationTarget.resolve(left, activities: result.activities, inbox: actual.state.inbox),
                               ActivityNavigationTarget.resolve(right, activities: full.activities, inbox: reference.state.inbox), line: line)
            }
            XCTAssertEqual(actual.writer, reference.writer, line: line)
            for rings: Set<AgentProvider> in [[], providers] {
                let lhs = actual.state.nextDisplayDeadline(at: now, retention: retention, progressRingProviders: rings)
                let rhs = reference.state.nextDisplayDeadline(at: now, retention: retention, progressRingProviders: rings)
                XCTAssertEqual(lhs, rhs, line: line)
                XCTAssertEqual([lhs, actual.writer].compactMap { $0 }.min(), [rhs, reference.writer].compactMap { $0 }.min(), line: line)
            }
        }
    }

    func testReleaseCorrectionRetryAndSourceBoundaries() throws {
        var replay = Replay(start: start)
        var task = row(1)
        task.setCodexOrigin(.init(embedded: true, ignored: false))
        let home = FileManager.default.temporaryDirectory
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
        var replay = Replay(start: start)
        var owner = row(1, .claude), child = row(2), cloud = row(3, .claude, .finished, host: ClaudeCloudProjectState.sourceID, live: false)
        owner.setClaudeLaunch(embedded: true)
        child.setCodexOrigin(.init(embedded: true, ignored: false, delegated: true))
        cloud.setClaudeCloud(.init(projectID: "chan_fixture", projectName: "Fixture", role: .thread, readInClaude: true))
        replay.visibility = .init(embeddedProviders: [], showsClaudeCloudProjects: false)
        replay.step(0) { host, _ in
            host.state.claudeActivities = [owner, cloud]
            host.state.delegatedRollouts = [child]
            host.state.codexDelegations[child.id] = .init(parentID: owner.id, label: nil, mode: .task, write: false,
                worktree: false, status: .running, started: self.start, directory: FileManager.default.temporaryDirectory)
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

    // Fresh Dictionary instances normally have different seeds, even in one
    // process. Compare unsorted arrays with identical seeds, never by sorting.
    func testOrderedMixedProvidersAndChangingFamilies() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SWIFT_DETERMINISTIC_HASHING"] == "1",
                          "Run with SWIFT_DETERMINISTIC_HASHING=1 to compare independent dictionary traversals")
        var replay = Replay(start: start)
        let first = row(1, .claude), second = row(2, .claude), parent = row(3), other = row(4)
        var run = row(5, .codex, .waiting(.input)), child = row(6, parent: parent)
        run.setCodexOrigin(.init(embedded: true, ignored: false, delegated: true))
        let remote = row(7, host: "remote-ssh-discovered:fixture")
        func link(_ owner: SessionActivity) -> CodexDelegationLink {
            .init(parentID: owner.id, label: nil, mode: .task, write: false, worktree: false,
                  status: .running, started: self.start, directory: FileManager.default.temporaryDirectory)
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
            XCTAssertEqual(state.hostReferences(for: .claude), state.knownActivities(for: .claude))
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
        let readers = [LocalActivityReader(writerProbe: { _, _ in true }), LocalActivityReader(writerProbe: { _, _ in true })]
        var replay = Replay(start: start)
        for offset in [0.0, 119, 120, 121, 180] {
            let now = start.addingTimeInterval(offset)
            let left = await readers[0].read(home: home, now: now), right = await readers[1].read(home: home, now: now)
            replay.actual.writer = await readers[0].nextRunningExpiry
            replay.reference.writer = await readers[1].nextRunningExpiry
            replay.actual.state.localActivities = left.activities
            replay.reference.state.localActivities = right.activities
            replay.step(offset)
        }
        XCTAssertEqual(replay.actual.writer, start.addingTimeInterval(240))
    }
}
