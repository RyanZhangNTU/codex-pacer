import XCTest
@testable import PacerCore

final class ActivityApplicationStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let visible = ActivityVisibilityOptions()

    private func task(_ number: Int = 1, host: String? = nil, parent: Int? = nil,
                      ended: Bool = false, embedded: Bool = false) -> SessionActivity {
        func id(_ number: Int) -> String { String(format: "019a0000-0000-7000-8000-%012d", number) }
        let thread = id(number)
        var value = SessionActivity(id: AgentProvider.codex.activityID(sessionID: thread, sourceHostID: host), sourceHostID: host)
        value.consumeLive(["method": "turn/started", "threadId": thread, "turnId": "first", "at": now.addingTimeInterval(-5).timeIntervalSince1970])
        if let parent { value.updateParent(id(parent)) }
        value.setCodexOrigin(.init(embedded: embedded, ignored: false))
        if ended { value.consumeLive(["method": "turn/completed", "threadId": thread, "turnId": "first", "status": "completed", "at": now.timeIntervalSince1970]) }
        return value
    }

    private func request(_ task: SessionActivity, kind: PendingAttentionRequest.Kind = .input, id: String = "question") -> PendingAttentionRequest {
        .init(id: id, threadID: task.threadID!, sourceHostID: task.sourceHostID, sourceName: nil,
              kind: kind, detectedAt: now, provider: task.provider)
    }

    private func previousHidden(_ state: ActivityApplicationState, _ visibility: ActivityVisibilityOptions,
                                harnesses: Set<AgentProvider> = [], ignoring ignored: Set<String>? = nil) -> Set<String> {
        let ignored = ignored ?? state.ignoredCodexActivityIDs
        var hidden = ignored
        if !visibility.showsClaudeCloudProjects {
            hidden.formUnion(state.knownActivities(for: .claude).filter { $0.claudeCloud != nil }.map(\.id))
            hidden.formUnion(state.claudeReceivedRequests.filter { $0.claudeCloud != nil }.map { $0.activity.id })
        }
        if !visibility.embeddedProviders.contains(.codex) {
            hidden.formUnion(EmbeddedSessionVisibility.embeddedActivityIDs(state.knownActivities(for: .codex)))
        }
        for provider in harnesses.union(HarnessRegistry.legacyIDs) where provider != .codex && !visibility.embeddedProviders.contains(provider) {
            hidden.formUnion(EmbeddedSessionVisibility.embeddedActivityIDs(state.knownActivities(for: provider)))
        }
        let delegated = state.knownActivities(for: .codex).filter(\.isCodexDelegation)
        if !delegated.isEmpty {
            let claude = Set(state.knownActivities(for: .claude).map(\.id))
            for value in delegated {
                if let owner = state.codexDelegation(for: value)?.parentID, claude.contains(owner),
                   !hidden.contains(owner), !ignored.contains(value.id) {
                    hidden.remove(value.id)
                } else { hidden.insert(value.id) }
            }
        }
        return hidden
    }

    private func delegatedTask(_ number: Int, owner: SessionActivity, state: inout ActivityApplicationState) -> SessionActivity {
        var run = task(number)
        run.setCodexOrigin(.init(embedded: true, ignored: false, delegated: true))
        state.codexDelegations[run.id] = .init(parentID: owner.id, label: nil, mode: .task, write: false, worktree: false,
            status: .running, started: now, directory: FileManager.default.temporaryDirectory)
        return run
    }

    private func cloudTask(_ turn: SessionActivity.ObservedTurnState, readInClaude: Bool = false) -> SessionActivity {
        let host = ClaudeCloudProjectState.sourceID, thread = "cmsg_fixture"
        var owner = SessionActivity(id: AgentProvider.claude.activityID(sessionID: thread, sourceHostID: host),
                                    sourceHostID: host, provider: .claude, sessionID: thread)
        owner.applyObservedTurn(turn, id: "cloud-turn", started: now.addingTimeInterval(-5), at: now, live: true)
        owner.setClaudeCloud(.init(projectID: "chan_fixture", projectName: "Fixture", role: .thread, readInClaude: readInClaude))
        return owner
    }

    func testHiddenSetsMatchPreviousAlgorithmForDelegatedEmbeddedAndCloudRows() {
        var state = ActivityApplicationState()
        var owner = DemoScenario.claudeTask(stage: .thinking, at: now)
        owner.setClaudeLaunch(embedded: true)
        let cloud = cloudTask(.working(.working))
        let linked = delegatedTask(1, owner: owner, state: &state)
        let cloudLinked = delegatedTask(5, owner: cloud, state: &state)
        var unlinked = task(2)
        unlinked.setCodexOrigin(.init(embedded: true, ignored: false, delegated: true))
        let embedded = task(3, embedded: true), child = task(4, parent: 3)
        let cloudOnlyRequest = PendingAttentionRequest(id: "cloud", threadID: "cmsg_request", sourceHostID: cloud.sourceHostID,
            sourceName: nil, kind: .input, detectedAt: now, provider: .claude, claudeCloud: cloud.claudeCloud)
        state.localActivities = [linked, unlinked, embedded, child, cloudLinked]
        state.replaceHarness(.claude, with: .init(activities: [owner, cloud], requests: [cloudOnlyRequest]))

        for providers: Set<AgentProvider> in [[], [.codex], [.claude], [.codex, .claude]] {
            for showsCloud in [false, true] {
                let options = ActivityVisibilityOptions(embeddedProviders: providers, showsClaudeCloudProjects: showsCloud)
                let hidden = state.hiddenActivityIDs(options)
                XCTAssertEqual(hidden, previousHidden(state, options, harnesses: [.claude]))
                XCTAssertTrue(hidden.contains(unlinked.id))
                XCTAssertEqual(hidden.contains(linked.id), !providers.contains(.claude))
                XCTAssertEqual(hidden.contains(cloudLinked.id), !showsCloud)
                XCTAssertEqual(hidden.contains(child.id), !providers.contains(.codex))
                XCTAssertEqual(hidden.contains(cloudOnlyRequest.activity.id), !showsCloud)
            }
        }
    }

    func testReconcileRebuildsHiddenSetAfterOwnerExpiresOrIsDismissed() {
        for readInClaude in [false, true] {
            var state = ActivityApplicationState()
            let owner = readInClaude ? cloudTask(.finished, readInClaude: true) : DemoScenario.claudeTask(stage: .completed, at: now)
            state.inbox.observe([owner], at: now, retention: 300)
            XCTAssertEqual(state.inbox.activities.map(\.id), [owner.id])
            let linked = delegatedTask(1, owner: owner, state: &state)
            let unrelated = task(2), pending = request(unrelated)
            state.localActivities = [linked, unrelated]
            state.codexReceivedRequests = [pending]
            let options = ActivityVisibilityOptions(embeddedProviders: [.claude])
            let ignored = state.ignoredCodexActivityIDs
            let before = previousHidden(state, options, ignoring: ignored)
            XCTAssertEqual(state.hiddenActivityIDs(options), before)
            XCTAssertFalse(before.contains(linked.id), "The owner is still in the inbox during request filtering")
            let time = readInClaude ? now : now.addingTimeInterval(300)
            let update = state.reconcile(at: time, retention: 300, visibility: options)
            XCTAssertTrue(state.inbox.activities.isEmpty)
            let after = previousHidden(state, options, ignoring: ignored)
            XCTAssertEqual(state.hiddenActivityIDs(options), after)
            XCTAssertTrue(after.contains(linked.id))
            XCTAssertEqual(update.activities.map(\.id), [unrelated.id])
            XCTAssertEqual(update.requests, [pending])
        }
    }

    func testReconcileReadsCodexOriginsAgainIfIgnoredRemovalChangesThem() {
        var state = ActivityApplicationState()
        let parent = task(1, ended: true, embedded: true), child = task(2, parent: 1)
        state.inbox.observe([parent], at: now, retention: 300)
        state.localActivities = [child]
        state.excludedCodexActivityIDs = [parent.id]
        let pending = request(child)
        state.codexReceivedRequests = [pending]
        let options = ActivityVisibilityOptions(embeddedProviders: [.claude])
        let ignored = state.ignoredCodexActivityIDs
        XCTAssertTrue(previousHidden(state, options, ignoring: ignored).contains(child.id))
        var afterRemoval = state
        afterRemoval.inbox.remove(activityIDs: ignored)
        let expected = previousHidden(afterRemoval, options, ignoring: ignored)
        XCTAssertFalse(expected.contains(child.id))
        let update = state.reconcile(at: now, retention: 300, visibility: options)
        XCTAssertEqual(update.requests, [pending].filter { !expected.contains($0.activity.id) })
        XCTAssertEqual(update.activities.map(\.id), [child.id])
    }

    func testDemoModuleFilteringDoesNotChangeObservedInputRules() {
        let codex = task(), claude = DemoScenario.claudeTask(stage: .thinking, at: now)
        let deepseek = DemoScenario.deepseekTask(stage: .thinking, at: now)
        var state = ActivityApplicationState()
        state.replaceHarness(.codex, with: .init(activities: [codex]))
        state.replaceHarness(.claude, with: .init(activities: [claude], requests: [request(claude)]))
        state.replaceHarness(.deepseek, with: .init(activities: [deepseek]))
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertEqual(Set(state.activities.map(\.provider)), Set(HarnessRegistry.legacyIDs))
        XCTAssertEqual(state.requests.map(\.provider), [.claude])
        state.demoActivities = [codex, claude, deepseek]; state.demoRequests = [request(claude)]
        state.includesDemoMetadata = true
        state.applyDemoSnapshot(enabled: [.deepseek], at: now, visibility: visible)
        XCTAssertEqual(state.activities.map(\.provider), [.deepseek])
        XCTAssertTrue(state.requests.isEmpty)
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertEqual(Set(state.activities.map(\.provider)), Set(HarnessRegistry.legacyIDs), "Observed snapshots do not inherit demo module filtering")
        XCTAssertEqual(state.requests.map(\.provider), [.claude])
    }

    func testEndedTaskIsListedAgainOnlyWhileItCompacts() throws {
        var state = ActivityApplicationState()
        var ended = task(ended: true)
        state.localActivities = [ended]
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertTrue(state.markAllRead(at: now))
        state.reconcile(at: now.addingTimeInterval(1), retention: 300, visibility: visible)
        XCTAssertTrue(state.activities.isEmpty, "A read ending leaves the list")
        ended.context.preCompact(turn: "first", at: now.addingTimeInterval(10))
        state.localActivities = [ended]
        state.reconcile(at: now.addingTimeInterval(11), retention: 300, visibility: visible)
        let row = try XCTUnwrap(state.presentation(at: now.addingTimeInterval(11)).rows.first)
        XCTAssertEqual(row.status, L10n.text("activity.compacting_context"))
        XCTAssertTrue(state.inbox.unreadActivities.isEmpty, "Compaction is not a new ending")
        ended.context.postCompact(turn: "first", at: now.addingTimeInterval(60))
        state.localActivities = [ended]
        state.reconcile(at: now.addingTimeInterval(61), retention: 300, visibility: visible)
        XCTAssertTrue(state.activities.isEmpty)
        ended.context.preCompact(turn: "first", at: now.addingTimeInterval(900))
        state.localActivities = [ended]
        state.reconcile(at: now.addingTimeInterval(901), retention: 300, visibility: visible)
        XCTAssertEqual(state.activities.map(\.id), [ended.id], "An ending past retention is listed while it compacts")
        let deadline = now.addingTimeInterval(900 + TaskContextState.timeout)
        XCTAssertEqual(state.nextDisplayDeadline(at: now.addingTimeInterval(901), retention: 300), deadline)
        state.prune(at: deadline.addingTimeInterval(-0.001), retention: 300)
        XCTAssertEqual(state.presentation(at: deadline.addingTimeInterval(-0.001)).rows.first?.compactingSince, now.addingTimeInterval(900))
        state.prune(at: deadline, retention: 300)
        XCTAssertTrue(state.activities.isEmpty, "A lost PostCompact ends it at the display deadline")
        state.reconcile(at: deadline, retention: 300, visibility: visible)
        XCTAssertTrue(state.activities.isEmpty, "Replaying the same source after timeout keeps the ending off the list")
    }

    func testManualCompactSurvivesDisplayPruningAfterClaudeResumes() throws {
        for host in [nil, "remote-ssh-discovered:fixture"] {
            // The local ending ages out during compaction. The remote ending aged out days earlier.
            let start = now.addingTimeInterval(host == nil ? 240 : 4 * 86400)
            var claude = ClaudeActivityState(sourceID: host), state = ActivityApplicationState()
            func record(_ kind: String, at date: Date, turn: String = "request", origin: String = "hook", extra: [String: Any] = [:]) throws {
                let row: [String: Any] = ["kind": kind, "origin": origin, "sessionId": "session", "promptId": turn, "at": date.timeIntervalSince1970]
                claude.consume(try XCTUnwrap(ClaudeActivityRecord.encode(row.merging(extra) { _, value in value })), now: date)
            }
            func publish(at date: Date) -> ActivityApplicationUpdate {
                state.replaceHarness(.claude, with: .init(activities: claude.activities, requests: claude.attention))
                return state.reconcile(at: date, retention: 300, visibility: visible)
            }

            try record("prompt", at: now)
            try record("metadata", at: now.addingTimeInterval(1), origin: "transcript", extra: ["contextUsed": 80])
            try record("stopRequested", at: now.addingTimeInterval(1))
            try record("stopVerified", at: now.addingTimeInterval(2), origin: "transcript")
            try record("unavailable", at: now.addingTimeInterval(3))
            try record("metadata", at: now.addingTimeInterval(60), extra: ["sessionLaunch": true])
            XCTAssertEqual(claude.activities.first?.phase, .completed)

            _ = publish(at: start.addingTimeInterval(-1))
            XCTAssertEqual(state.inbox.unreadActivities.count, host == nil ? 1 : 0)
            try record("metadata", at: start, turn: "compact")
            try record("preCompact", at: start, turn: "compact")
            XCTAssertTrue(publish(at: start).notices.isEmpty)
            XCTAssertEqual(state.presentation(at: start).rows.first?.compactingSince, start)

            let tick = start.addingTimeInterval(2)
            state.prune(at: tick, retention: 300)
            XCTAssertEqual(state.presentation(at: tick).rows.first?.compactingSince, start)
            XCTAssertEqual(state.inbox.unreadActivities.count, host == nil ? 1 : 0)
            XCTAssertTrue(state.reconcile(at: tick, retention: 300, visibility: visible).notices.isEmpty)
            XCTAssertEqual(state.presentation(at: tick).rows.first?.compactingSince, start)
            let lastTick = start.addingTimeInterval(134)
            state.prune(at: lastTick, retention: 300)
            XCTAssertEqual(state.presentation(at: lastTick).rows.first?.compactingSince, start)
            XCTAssertTrue(state.inbox.activities.isEmpty)

            let end = start.addingTimeInterval(135)
            try record("postCompact", at: end, turn: "compact")
            XCTAssertTrue(publish(at: end).notices.isEmpty)
            XCTAssertTrue(state.presentation(at: end).rows.isEmpty)
            XCTAssertTrue(state.inbox.unreadActivities.isEmpty)
        }
    }

    func testHiddenEmbeddedFamilyRetainsUnreadEndingAndReturnsWithoutAcknowledgment() {
        var state = ActivityApplicationState()
        let root = task(embedded: true), child = task(2, parent: 1)
        state.localActivities = [child, root]
        state.reconcile(at: now, retention: 300, visibility: visible)
        state.localActivities = [task(2, parent: 1, ended: true), task(ended: true, embedded: true)]
        let hidden = ActivityVisibilityOptions(embeddedProviders: [.claude, .deepseek])
        state.reconcile(at: now, retention: 300, visibility: hidden)
        XCTAssertTrue(state.activities.isEmpty)
        XCTAssertEqual(state.inbox.unreadActivities.count, 2)
        XCTAssertFalse(state.markAllRead(at: now))
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertEqual(state.presentation(at: now).rows.count, 1)
        XCTAssertEqual(state.presentation(at: now).readableCompletions.count, 2)
        XCTAssertTrue(state.markAllRead(at: now))
        XCTAssertTrue(state.inbox.unreadActivities.isEmpty)
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertTrue(state.activities.isEmpty, "Reader replay cannot restore acknowledged family endings")
    }

    func testMarkAllReadAcrossPagesProtectsRequestsRunningFamiliesAndOtherHosts() {
        var state = ActivityApplicationState()
        let endings = (1...8).map { task($0, ended: true) }
        let remote = task(1, host: "remote-control:fixture", ended: true)
        let root = task(20, ended: true), child = task(21, parent: 20)
        state.localActivities = endings + [root, child]; state.remoteActivities = [remote]
        state.codexReceivedRequests = [request(endings[0])]
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertGreaterThan(state.presentation(at: now).pagination.pageCount, 1)
        XCTAssertTrue(state.markAllRead(at: now))
        XCTAssertEqual(Set(state.inbox.unreadActivities.map(\.id)), Set([endings[0].id, root.id]))
        XCTAssertEqual(state.requests.count, 1, "Acknowledgment never resolves a pending reply")
        XCTAssertTrue(state.activities.contains { $0.id == child.id })
        XCTAssertFalse(state.activities.contains { $0.id == remote.id }, "Another host's eligible ending can be read independently")
        state.codexReceivedRequests = []
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertTrue(state.markRead(activityID: endings[0].id, at: now))
        XCTAssertEqual(state.inbox.unreadActivities.map(\.id), [root.id])
    }

    func testMarkAllReadClearsReplayedEndingsThatWereNeverUnread() throws {
        // An ending first seen in a replayed baseline (after a relaunch or an SSH reconnect) is a card but was never unread.
        var replayed = DemoScenario.claudeTask(stage: .completed, at: now)
        replayed.suppressHistoricalCompletionNotifications()
        let live = task(1, ended: true)
        var state = ActivityApplicationState()
        state.replaceHarness(.claude, with: .init(activities: [replayed]))
        state.reconcile(at: now, retention: 300, visibility: visible)
        var value = state.presentation(at: now)
        XCTAssertEqual(value.rows.map(\.activity.id), [replayed.id])
        XCTAssertFalse(try XCTUnwrap(value.rows.first).unread)
        XCTAssertTrue(value.pendingCompletions.isEmpty, "A replayed ending lights no header ending")
        XCTAssertEqual(value.readableCompletions.map(\.id), [replayed.id], "Mark All Read is enabled for it")
        XCTAssertTrue(state.markRead(activityID: replayed.id, at: now))
        XCTAssertTrue(state.presentation(at: now).rows.isEmpty)

        var other = DemoScenario.deepseekTask(stage: .completed, at: now.addingTimeInterval(-60))
        other.suppressHistoricalCompletionNotifications()
        state.replaceHarness(.deepseek, with: .init(activities: [other]))
        state.localActivities = [live]
        state.reconcile(at: now.addingTimeInterval(1), retention: 300, visibility: visible)
        value = state.presentation(at: now.addingTimeInterval(1))
        XCTAssertEqual(Set(value.rows.map(\.activity.id)), [other.id, live.id], "Replay cannot restore a cleared ending")
        XCTAssertEqual(value.pendingCompletions.map(\.id), [live.id], "Only an unread ending lights the header")
        XCTAssertEqual(Set(value.readableCompletions.map(\.id)), [other.id, live.id])
        XCTAssertTrue(state.markAllRead(at: now.addingTimeInterval(1)))
        XCTAssertTrue(state.inbox.endings.isEmpty)
        XCTAssertTrue(state.presentation(at: now.addingTimeInterval(1)).rows.isEmpty)
        state.reconcile(at: now.addingTimeInterval(2), retention: 300, visibility: visible)
        XCTAssertTrue(state.activities.isEmpty, "Replay cannot restore endings Mark All Read cleared")
        XCTAssertFalse(state.markAllRead(at: now.addingTimeInterval(2)))
    }

    func testMarkAllReadAndOpeningClearUnconfirmedTasksUntilTheyChange() {
        var lost = task(1), other = task(2)
        lost.markSourceUnavailable(); other.markSourceUnavailable()
        var state = ActivityApplicationState()
        state.localActivities = [lost, task(3, ended: true)]
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertEqual(state.presentation(at: now).readableCompletions.map(\.phase), [.completed, .unknown])
        XCTAssertTrue(state.markAllRead(at: now))
        XCTAssertFalse(state.activities.contains { $0.id == lost.id })
        state.reconcile(at: now.addingTimeInterval(1), retention: 300, visibility: visible)
        XCTAssertFalse(state.activities.contains { $0.id == lost.id }, "A cleared unconfirmed task stays cleared while nothing changes")
        XCTAssertTrue(state.presentation(at: now).readableCompletions.isEmpty)

        var resumed = lost
        resumed.consumeLive(["method": "turn/started", "threadId": lost.threadID!, "turnId": "second", "at": now.addingTimeInterval(2).timeIntervalSince1970])
        state.localActivities = [resumed]
        state.reconcile(at: now.addingTimeInterval(3), retention: 300, visibility: visible)
        XCTAssertEqual(state.activities.first { $0.id == lost.id }?.phase, .running, "A new turn shows the task again")

        // Opening an unconfirmed task clears it like an ending.
        var inbox = state.inbox, activities = [other]
        let operation = ActivityNavigationOperation(activity: other, target: other, version: 0, activities: activities, inbox: inbox)
        XCTAssertNotNil(operation.acknowledgment)
        let result = operation.complete(.openedConversation, version: 0, active: true, activities: &activities, inbox: &inbox)
        XCTAssertEqual(result.removed.map(\.id), [other.id])
        XCTAssertTrue(activities.isEmpty)
        XCTAssertFalse(inbox.isClearableUnconfirmed(other))
    }

    func testOpeningOnlyTheAppClearsAnEndingAndEndedRowsDoNotAwaitUsage() {
        var state = ActivityApplicationState()
        state.localActivities = [task(1), task(2, ended: true)]
        state.reconcile(at: now, retention: 300, visibility: visible)
        let rows = state.presentation(at: now).rows
        XCTAssertNotNil(rows.first { $0.phase == .running }?.ratePlaceholder, "A running task can still be waiting for usage")
        XCTAssertNil(rows.first { $0.phase == .completed }?.ratePlaceholder, "An ended task without a speed shows none")

        // A harness without conversation links opens its app; that click clears the card too.
        let ended = task(2, ended: true)
        var inbox = state.inbox, activities = [ended]
        let operation = ActivityNavigationOperation(activity: ended, target: ended, version: 0, activities: activities, inbox: inbox)
        let result = operation.complete(.openedApplication, version: 0, active: true, activities: &activities, inbox: &inbox)
        XCTAssertEqual(result.removed.map(\.id), [ended.id])
        XCTAssertTrue(activities.isEmpty)
    }

    func testEndingNoticeNamesItsTaskSoAClickCanClearTheCard() {
        var policy = AttentionPolicy()
        XCTAssertTrue(policy.activityNotices([task(4)], at: now).isEmpty)
        let ended = task(4, ended: true)
        let notice = policy.activityNotices([ended], at: now.addingTimeInterval(1)).first
        XCTAssertEqual(notice?.kind, .completed)
        XCTAssertEqual(notice?.taskActivityID, ended.id)
    }

    func testClearedUnconfirmedRowsExpireIndividuallyAndStayInTheirProfile() {
        var state = ActivityApplicationState()
        state.localActivities = (1...257).map { number in
            var value = task(number)
            value.markSourceUnavailable()
            return value
        }
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertTrue(state.markAllRead(at: now))
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertTrue(state.activities.isEmpty)
        let first = state.localActivities[0]
        state.prune(at: now.addingTimeInterval(900), retention: 0)
        XCTAssertTrue(state.inbox.isClearableUnconfirmed(first), "An expired dismissal can be reclaimed even with unlimited completion retention")

        var inbox = CompletionInbox(), remote = task(1, host: "ssh-fixture")
        remote.markSourceUnavailable()
        let home = FileManager.default.temporaryDirectory
        inbox.bindSourceHomes(provider: .codex, localHome: home, remoteHomes: ["ssh-fixture": "/profile-a"])
        XCTAssertTrue(inbox.dismiss(first)); XCTAssertTrue(inbox.dismiss(remote))
        inbox.bindSourceHomes(provider: .codex, localHome: home, remoteHomes: ["ssh-fixture": "/profile-b"])
        XCTAssertEqual(inbox.observe([first, remote], at: now, retention: 300).map(\.id), [remote.id])
    }

    func testOpeningAnUnconfirmedFamilyProtectsActiveMembersAndPendingRequests() {
        var root = task(), child = task(2, parent: 1)
        root.markSourceUnavailable()
        var rows = [root, child], inbox = CompletionInbox()
        func begin(_ requests: [PendingAttentionRequest] = []) -> ActivityNavigationOperation {
            .init(activity: root, target: root, version: 0, activities: rows, inbox: inbox, requests: requests)
        }
        XCTAssertNil(begin().acknowledgment)
        child.markSourceUnavailable(); rows = [root, child]
        XCTAssertNil(begin([request(child)]).acknowledgment)
        let operation = begin()
        let waiting = operation.complete(.openedConversation, version: 0, active: true, activities: &rows, inbox: &inbox, requests: [request(child)])
        XCTAssertTrue(waiting.removed.isEmpty)
        rows = [root, task(2, parent: 1)]
        XCTAssertTrue(operation.complete(.openedConversation, version: 0, active: true, activities: &rows, inbox: &inbox).removed.isEmpty)
        rows = [root, child]
        let result = begin().complete(.openedConversation, version: 0, active: true, activities: &rows, inbox: &inbox)
        XCTAssertEqual(Set(result.removed.map(\.id)), [root.id, child.id])
        XCTAssertTrue(rows.isEmpty)
    }

    func testPerProviderNoticeBaselinesAndPendingReplySuppression() {
        var state = ActivityApplicationState()
        state.localActivities = [task()]
        state.claudeActivities = [DemoScenario.claudeTask(stage: .thinking, at: now)]
        state.deepseekActivities = [DemoScenario.deepseekTask(stage: .thinking, at: now)]
        XCTAssertTrue(state.reconcile(at: now, retention: 300, visibility: visible).notices.isEmpty)
        let claude = DemoScenario.claudeTask(stage: .completed, at: now)
        state.localActivities = [task(ended: true)]; state.claudeActivities = [claude]
        state.deepseekActivities = [DemoScenario.deepseekTask(stage: .completed, at: now)]
        state.claudeReceivedRequests = [request(claude)]
        let notices = state.reconcile(at: now, retention: 300, visibility: visible).notices
        XCTAssertEqual(notices.filter { $0.kind == .completed }.count, 2)
        XCTAssertEqual(notices.filter { $0.kind == .waitingForInput }.count, 1)
        XCTAssertFalse(notices.contains { $0.kind == .completed && $0.id.hasPrefix(claude.id + ":") })
        XCTAssertTrue(state.reconcile(at: now.addingTimeInterval(1), retention: 300, visibility: visible).notices.isEmpty)
        state.codexAttention = AttentionPolicy()
        XCTAssertTrue(state.reconcile(at: now.addingTimeInterval(2), retention: 300, visibility: visible).notices.allSatisfy { $0.id.hasPrefix(state.localActivities[0].id) }, "Resetting one provider does not reset another provider's reminder baseline")
    }

    func testLogRequestIsSupersededOnlyByMatchingLiveEvidence() {
        var state = ActivityApplicationState()
        let value = task(), logged = request(value)
        state.replaceHarness(.codex, with: .init(activities: [value], requests: [logged]))
        state.codexAttentionThreadIDs = [value.threadID!]
        state.remoteActivities = [task(host: "remote-control:other")]
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertEqual(state.requests, [logged], "Disconnected or another-host evidence cannot answer a local request")
        var newer = value
        newer.consumeLive(["method": "turn/started", "threadId": value.threadID!, "turnId": "next", "at": now.addingTimeInterval(1).timeIntervalSince1970])
        state.remoteActivities = [newer]
        state.reconcile(at: now.addingTimeInterval(1), retention: 300, visibility: visible)
        XCTAssertTrue(state.requests.isEmpty, "A proven later turn suppresses a stale logged question")
    }

    func testGroupingCacheIgnoresClockAndOptionsButRebuildsForChangedActivities() {
        var state = ActivityApplicationState()
        state.replaceActivities([task()], at: now)
        _ = state.presentation(at: now); _ = state.taskGroups(); _ = state.overview(at: now)
        let original = state.taskGroupingComputations
        _ = state.presentation(at: now.addingTimeInterval(1), options: .init(hideProjects: true))
        state.replaceActivities([task()], at: now)
        XCTAssertEqual(state.taskGroupingComputations, original)
        state.replacePendingRequests([request(task())])
        XCTAssertEqual(state.presentation(at: now).rows[0].attention, .input)
        XCTAssertEqual(state.taskGroupingComputations, original)
        state.replaceActivities([task(ended: true)], at: now)
        XCTAssertEqual(state.presentation(at: now).rows[0].phase, .completed)
        XCTAssertEqual(state.taskGroupingComputations, original + 1)
    }

    func testLatestFirstOutputRejectsInvalidSamplesAndSurvivesRemovedCards() {
        var state = ActivityApplicationState()
        state.rememberFirstOutput(2, reportedAt: now.addingTimeInterval(-10), at: now)
        for latency in [-1, Double.nan, .infinity, 3601] {
            state.rememberFirstOutput(latency, reportedAt: now.addingTimeInterval(-1), at: now)
        }
        state.rememberFirstOutput(1, reportedAt: now.addingTimeInterval(1), at: now)
        state.rememberFirstOutput(3, reportedAt: now.addingTimeInterval(-20), at: now)
        state.replaceActivities([], at: now)
        XCTAssertEqual(state.latestFirstOutput?.seconds, 2)
        state.rememberFirstOutput(0, reportedAt: now, at: now)
        XCTAssertEqual(state.latestFirstOutput?.seconds, 0)
        state.clearFirstOutput()
        XCTAssertNil(state.latestFirstOutput)
    }

    func testDesktopMetadataAppliesToLoggedTaskWithoutRecreatingReleasedStream() throws {
        var state = ActivityApplicationState()
        let original = task()
        var renamed = original
        renamed.consumeLive(["method": "metadata", "threadId": original.threadID!, "name": "Synthetic task label",
                             "at": now.addingTimeInterval(1).timeIntervalSince1970])
        let name = try XCTUnwrap(SessionNameUpdate(renamed))
        state.localActivities = [original]
        state.applyCodexMetadata(names: [name], performance: [], at: now.addingTimeInterval(1), visibility: visible)
        state.reconcile(at: now.addingTimeInterval(1), retention: 300, visibility: visible)
        XCTAssertEqual(state.activities.first?.title, "Synthetic task label")
        XCTAssertTrue(state.remoteActivities.isEmpty, "Metadata does not fabricate runtime lifecycle evidence")
        XCTAssertEqual(state.activities.first?.turnID, original.turnID)
        XCTAssertEqual(state.activities.first?.phaseChangedAt, original.phaseChangedAt)
    }

    func testLateNumericMetadataUpdatesLatestTTFTWithoutRecreatingRemovedCard() throws {
        var state = ActivityApplicationState()
        let activity = task(ended: true)
        let update = try XCTUnwrap(SessionPerformanceUpdate(id: activity.id, turnID: "first", response: nil,
            firstTokenLatency: 1.25, firstTokenReportedAt: now.addingTimeInterval(-1)))
        state.applyCodexMetadata(names: [], performance: [update], at: now, visibility: visible)
        XCTAssertEqual(state.latestFirstOutput?.seconds, 1.25)
        XCTAssertTrue(state.activities.isEmpty)
        XCTAssertTrue(state.inbox.activities.isEmpty)
        var embedded = task(embedded: true)
        embedded.consumeLive(["method": "turn/started", "threadId": embedded.threadID!, "turnId": "next", "at": now.timeIntervalSince1970])
        state.localActivities = [embedded]
        let hidden = try XCTUnwrap(SessionPerformanceUpdate(id: embedded.id, turnID: "next", response: nil,
            firstTokenLatency: 2, firstTokenReportedAt: now))
        state.applyCodexMetadata(names: [], performance: [hidden], at: now,
            visibility: .init(embeddedProviders: [.claude, .deepseek]))
        XCTAssertEqual(state.latestFirstOutput?.seconds, 1.25, "A hidden session cannot replace the visible latest TTFT")
    }

    func testRepeatedRemotePublicationsMatchFullReconciliationEventByEvent() throws {
        let host = "remote-ssh-discovered:fixture"
        var actual = ActivityApplicationState(), original = ActivityApplicationState()
        let running = task(host: host), ended = task(host: host, ended: true)
        var replayCount = 0
        func step(_ rows: [SessionActivity], _ seconds: Double, requests: [PendingAttentionRequest] = [],
                  retention: Double = 300, repeatable: Bool? = nil, line: UInt = #line) {
            let date = now.addingTimeInterval(seconds)
            actual.remoteActivities = rows; original.remoteActivities = rows
            actual.codexReceivedRequests = requests; original.codexReceivedRequests = requests
            let expected = original.reconcileFull(at: date, retention: retention, visibility: visible)
            let reused = actual.reconcileRepeatedRemote(at: date, retention: retention, visibility: visible)
            if let repeatable { XCTAssertEqual(reused != nil, repeatable, line: line) }
            if reused != nil { replayCount += 1 }
            let received = reused ?? actual.reconcile(at: date, retention: retention, visibility: visible)
            XCTAssertEqual(received.activities, expected.activities, line: line)
            XCTAssertEqual(received.requests, expected.requests, line: line)
            XCTAssertEqual(received.notices, expected.notices, line: line)
            XCTAssertEqual(received.latestFirstOutputLatency, expected.latestFirstOutputLatency, line: line)
            XCTAssertEqual(actual.firstOutputHistory, original.firstOutputHistory, line: line)
            XCTAssertEqual(actual.inbox.endings, original.inbox.endings, line: line)
            XCTAssertEqual(actual.inbox.unreadActivities, original.inbox.unreadActivities, line: line)
            XCTAssertEqual(actual.nextDisplayDeadline(at: date, retention: retention),
                           original.nextDisplayDeadline(at: date, retention: retention), line: line)
        }

        step([], -6)
        step([], -5, repeatable: true)
        step([running], -4, repeatable: false)
        step([running], -3, repeatable: true)
        let requests = [request(running), request(running, kind: .approval, id: "approval")]
        step([running], -2, requests: requests, repeatable: false)
        step([running], -1, requests: requests)
        step([ended], -0.1, repeatable: false)
        step([ended], -0.01, repeatable: false)
        step([ended], 0, repeatable: false)
        step([ended], 1, repeatable: true)
        step([], 2, repeatable: false) // Release changes the previous-observation baseline.
        step([], 3, repeatable: true)
        var renamed = ended
        renamed.updateName("Synthetic task")
        let name = try XCTUnwrap(SessionNameUpdate(renamed))
        let metric = try XCTUnwrap(SessionPerformanceUpdate(id: ended.id, turnID: "first", response: nil,
            firstTokenLatency: 1.25, firstTokenReportedAt: now.addingTimeInterval(5)))
        actual.inbox.updateNames([name]); original.inbox.updateNames([name])
        actual.inbox.updatePerformance([metric]); original.inbox.updatePerformance([metric])
        step([], 4, repeatable: false)
        step([], 5, repeatable: true)
        XCTAssertEqual(actual.latestFirstOutput?.seconds, 1.25)
        step([ended], 6, repeatable: false)
        step([], 59)
        step([], 60, repeatable: true)
        step([], 299.999, repeatable: true)
        step([], 300, repeatable: false)
        step([ended], 301)
        step([ended], 302, retention: 0)
        XCTAssertTrue(actual.activities.isEmpty)
        let another = task(2, host: host, ended: true)
        actual.rememberCodexEndings([another]); original.rememberCodexEndings([another])
        step([], 303, retention: 0, repeatable: false)
        step([], 304, retention: 0)
        XCTAssertEqual(actual.markAllRead(at: now), original.markAllRead(at: now))
        step([another], 305, retention: 0, repeatable: false)
        var gap = task(3, host: host)
        gap.markSourceUnavailable()
        step([gap], 306, repeatable: false)
        step([gap], 895, repeatable: false)
        step([task(3, host: host)], 896, repeatable: false)
        XCTAssertGreaterThanOrEqual(replayCount, 7)
    }

    func testRemoteReplayRejectsOrderAmbiguityAndChangedDependencies() {
        let host = "remote-ssh-discovered:fixture"
        let running = task(host: host), other = task(2, host: host), ended = task(3, host: host, ended: true)
        var state = ActivityApplicationState()
        state.remoteActivities = [running, ended, task(4, host: host, ended: true)]
        state.reconcile(at: now, retention: 300, visibility: visible)
        var original = state
        let repeatUpdate = state.reconcileRepeatedRemote(at: now, retention: 300, visibility: visible)
        let expected = original.reconcileFull(at: now, retention: 300, visibility: visible)
        XCTAssertNotNil(repeatUpdate)
        XCTAssertEqual(repeatUpdate?.activities, expected.activities)
        XCTAssertEqual(repeatUpdate?.notices, expected.notices)
        for rows in [[running, other], [running, running], [running, task(2, host: host, parent: 1)]] {
            state.remoteActivities = rows
            state.reconcile(at: now, retention: 300, visibility: visible)
            XCTAssertNil(state.reconcileRepeatedRemote(at: now, retention: 300, visibility: visible))
        }
        state.remoteActivities = [task(host: host, embedded: true)]
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertNil(state.reconcileRepeatedRemote(at: now, retention: 300, visibility: .init(embeddedProviders: [])))
        state.codexDelegations[running.id] = .init(parentID: "owner", label: nil, mode: .task, write: false,
            worktree: false, status: .running, started: now, directory: FileManager.default.temporaryDirectory)
        XCTAssertNil(state.reconcileRepeatedRemote(at: now, retention: 300, visibility: visible))
        state.codexDelegations = [:]
        state.claudeActivities = [cloudTask(.working(.working))]
        XCTAssertNil(state.reconcileRepeatedRemote(at: now, retention: 300, visibility: visible))
    }

    func testDisplayDeadlinePrunesRetentionWithoutChangingRequestBaseline() {
        var state = ActivityApplicationState()
        let ended = task(ended: true), pending = request(task(2))
        state.localActivities = [ended]; state.codexReceivedRequests = [pending]
        XCTAssertEqual(state.reconcile(at: now, retention: 10, visibility: visible).notices.filter { $0.kind == .waitingForInput }.count, 1)
        XCTAssertEqual(state.nextDisplayDeadline(at: now, retention: 10), now.addingTimeInterval(10))
        state.prune(at: now.addingTimeInterval(11), retention: 10)
        XCTAssertTrue(state.activities.isEmpty)
        XCTAssertEqual(state.requests, [pending])
        XCTAssertTrue(state.reconcile(at: now.addingTimeInterval(11), retention: 10, visibility: visible).notices.isEmpty)
        XCTAssertNil(state.nextDisplayDeadline(at: now.addingTimeInterval(11), retention: 10))
    }

    func testPendingEndingBufferIsBoundedAndReconcilesBeforeStreamRelease() {
        var state = ActivityApplicationState()
        state.rememberCodexEndings((1...300).map { task($0, ended: true) })
        XCTAssertEqual(state.pendingCodexEndings.count, 256)
        state.reconcile(at: now, retention: 300, visibility: visible)
        XCTAssertTrue(state.pendingCodexEndings.isEmpty)
        XCTAssertEqual(state.inbox.unreadActivities.count, 256)
    }

    func testRateExpiryUsesExactClockAndOnlyInvalidatesTheTimedProjection() throws {
        let thread = "019a0000-0000-7000-8000-000000000001"
        var value = SessionActivity(id: "local:" + thread, phaseAwareRate: true)
        value.consumeLive(["method": "turn/started", "threadId": thread, "turnId": "turn", "at": now.addingTimeInterval(-10).timeIntervalSince1970])
        value.consumeLive(["method": "item/agentMessage/delta", "threadId": thread, "turnId": "turn", "hasText": true, "at": now.timeIntervalSince1970])
        value.consumeLive(["method": "thread/tokenUsage/updated", "threadId": thread, "turnId": "turn", "outputTokens": 600, "lastOutputTokens": 600, "at": now.timeIntervalSince1970])
        var state = ActivityApplicationState()
        state.localActivities = [value]
        state.reconcile(at: now, retention: 300, visibility: visible)
        let expiry = try XCTUnwrap(value.rateExpiresAt)
        XCTAssertEqual(state.nextDisplayDeadline(at: now, retention: 300), expiry)
        let before = state.presentation(at: expiry.addingTimeInterval(-0.001))
        XCTAssertTrue(before.rows[0].rate?.isFresh == true)
        let computations = state.taskGroupingComputations
        state.prune(at: expiry.addingTimeInterval(0.001), retention: 300)
        let after = state.presentation(at: expiry.addingTimeInterval(0.001))
        XCTAssertFalse(after.rows[0].rate?.isFresh == true)
        XCTAssertEqual(after.rows[0].rate?.value, before.rows[0].rate?.value)
        XCTAssertEqual(state.localActivities, [value], "Display expiry never changes collector input")
        XCTAssertEqual(state.taskGroupingComputations, computations)
        XCTAssertEqual(state.nextDisplayDeadline(at: expiry.addingTimeInterval(0.001), retention: 300), value.turnStartedAt?.addingTimeInterval(60))
    }

    func testUnknownTaskExpiresFromDisplayAtItsOwnDeadline() {
        let activity = PendingAttentionRequest(id: "orphan", threadID: "019a0000-0000-7000-8000-000000000003",
            sourceHostID: nil, sourceName: nil, kind: .input, detectedAt: now).activity
        var observed = activity
        observed.consumeLive(["method": "thread/status/changed", "threadId": activity.threadID!, "status": "notLoaded", "at": now.timeIntervalSince1970])
        var state = ActivityApplicationState()
        state.replaceActivities([observed], at: now)
        XCTAssertEqual(state.nextDisplayDeadline(at: now, retention: 0), now.addingTimeInterval(900))
        XCTAssertEqual(state.presentation(at: now.addingTimeInterval(899.999)).rows.count, 1)
        XCTAssertTrue(state.presentation(at: now.addingTimeInterval(900.001)).rows.isEmpty)
        XCTAssertNil(state.nextDisplayDeadline(at: now.addingTimeInterval(900.001), retention: 0))
    }
}
