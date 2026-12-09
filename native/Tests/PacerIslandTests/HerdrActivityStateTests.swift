import Foundation
import PacerCore
import PacerMacSupport
import PacerTestSupport
import XCTest
@testable import PacerIsland

final class HerdrActivityStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testSessionRenameChangesTitleWithoutRestartingObservedTurn() throws {
        func snapshot(_ title: String?) -> HerdrAgent {
            .init(id: "remote", terminal: "remote/t1", app: "codex", name: nil, machine: "remote",
                  space: "Workspace", tab: "1", status: .working, title: title)
        }
        var state = HerdrActivityState()
        state.update([snapshot("Session Alpha")], connected: true, at: now)
        let first = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(first.title, "Session Alpha")
        state.update([snapshot("Renamed session")], connected: true, at: now.addingTimeInterval(1))
        let renamed = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(renamed.title, "Renamed session")
        XCTAssertEqual(renamed.id, first.id)
        XCTAssertEqual(renamed.turnID, first.turnID)
        XCTAssertEqual(renamed.turnStartedAt, first.turnStartedAt)
    }

    func testRemoteCodexWorkingAndBlockedBecomeTasksWithoutLocalDuplicates() {
        var state = HerdrActivityState()
        state.update([agent(.working), agent(.working, machine: nil),
                      agent(.working, app: "claude-code")], connected: true, at: now)
        XCTAssertEqual(state.activities.count, 1)
        XCTAssertEqual(state.activities.first?.phase, .running)
        XCTAssertEqual(state.activities.first?.sourceHost, "remote")
        XCTAssertEqual(state.activities.first?.title, "Task")
        XCTAssertNil(state.activities.first?.threadID)
        XCTAssertEqual(state.terminal(for: state.activities[0]), "term")
        state.update([agent(.blocked)], connected: true, at: now.addingTimeInterval(5))
        XCTAssertEqual(state.activities.first?.phase, .waitingForInput)
        XCTAssertEqual(state.activities.first?.turnStartedAt, now)
    }

    func testIdleAndDisconnectNeverInventCompletionAndReconnectRecovers() {
        var state = HerdrActivityState()
        for status in [HerdrAgent.Status.idle, .done, .unknown] {
            state.update([agent(status)], connected: true, at: now)
            XCTAssertTrue(state.activities.isEmpty)
        }
        state.update([agent(.working)], connected: true, at: now)
        state.update([], connected: false, at: now.addingTimeInterval(1))
        XCTAssertEqual(state.activities.first?.phase, .unknown)
        XCTAssertNil(state.terminal(for: state.activities[0]))
        state.update([agent(.working)], connected: true, at: now.addingTimeInterval(2))
        XCTAssertEqual(state.activities.first?.phase, .running)
        state.update([agent(.idle)], connected: true, at: now.addingTimeInterval(3))
        XCTAssertEqual(state.activities.first?.phase, .unknown)
        state.update([], connected: true, at: now.addingTimeInterval(4))
        XCTAssertTrue(state.activities.isEmpty)
    }

    func testExplicitDoneEndsObservedTurnAndNextWorkStartsNewTurn() throws {
        var state = HerdrActivityState()
        state.update([agent(.working)], connected: true, at: now)
        let original = try XCTUnwrap(state.activities.first)
        state.update([agent(.done)], connected: true, at: now.addingTimeInterval(1))
        XCTAssertEqual(state.activities.first?.phase, .completed)
        XCTAssertEqual(state.activities.first?.isHistoricalCompletion, true)
        state.update([agent(.working)], connected: true, at: now.addingTimeInterval(2))
        let resumed = try XCTUnwrap(state.activities.first)
        XCTAssertEqual(original.id, resumed.id)
        XCTAssertNotEqual(original.turnID, resumed.turnID)
        XCTAssertEqual(resumed.turnStartedAt, now.addingTimeInterval(2))
    }

    private func agent(_ status: HerdrAgent.Status, machine: String? = "remote", app: String = "codex") -> HerdrAgent {
        .init(id: "synthetic", terminal: "term", app: app, name: "Task", machine: machine,
              space: "Space", tab: "Tab", status: status)
    }
}

@MainActor
final class HerdrActivityIntegrationTests: XCTestCase {
    func testCompletedRemoteTaskOpensAndClearsOnlyAfterSuccess() async throws {
        let (model, _) = try fixture()
        model.receiveHerdrUpdate([agent(.working)], connected: true)
        model.receiveHerdrUpdate([agent(.done)], connected: true)
        let ended = try XCTUnwrap(model.activities.first { $0.phase == .completed })
        XCTAssertTrue(model.canOpen(ended))
        model.onOpenActivity = { _ in .failed("Synthetic failure") }
        model.open(ended)
        let failed = try await TestWait.until { model.navigationError != nil }
        XCTAssertTrue(failed)
        XCTAssertTrue(model.activities.contains { $0.id == ended.id })
        var openedTerminal: String?
        model.onOpenActivity = { activity in
            openedTerminal = model.herdrTerminal(for: activity)
            return .openedConversation
        }
        model.open(ended)
        let opened = try await TestWait.until { !model.activities.contains { $0.id == ended.id } }
        XCTAssertTrue(opened)
        XCTAssertEqual(openedTerminal, "term")
        model.receiveHerdrUpdate([agent(.done)], connected: true)
        XCTAssertFalse(model.activities.contains { $0.id == ended.id })
        model.receiveHerdrUpdate([], connected: false)
        XCTAssertFalse(model.canOpen(ended))
        await model.shutdown()
    }

    func testPollingPublishesRemoteTaskAndStopClearsActiveCount() async throws {
        let (model, _) = try fixture()
        let snapshot = [agent(.working)]
        let monitor = HerdrMonitor(read: { _ in snapshot })
        monitor.onUpdate = { model.receiveHerdrUpdate($0, connected: $1) }
        defer { monitor.stop() }
        monitor.start()
        let received = try await TestWait.until { model.running.count == 1 }
        XCTAssertTrue(received)
        XCTAssertEqual(model.headerActivity().activeCount, 1)
        monitor.stop()
        XCTAssertTrue(model.running.isEmpty)
        XCTAssertTrue(model.pendingCompletions.isEmpty)
        await model.shutdown()
    }

    func testRemoteTaskReachesHeaderAndSurvivesOtherCollectorUpdates() async throws {
        let (model, defaults) = try fixture()
        defer { model.herdrMonitor.stop() }
        let working = agent(.working)
        model.receiveHerdrUpdate([working], connected: true)
        XCTAssertEqual(model.running.count, 1)
        XCTAssertEqual(model.visibleActivities.count, 1)
        let activity = try XCTUnwrap(model.activities.first)
        XCTAssertTrue(model.canOpen(activity))
        XCTAssertEqual(model.herdrTerminal(for: activity), "term")
        XCTAssertNil(activity.threadURL)
        XCTAssertEqual(model.headerActivity().activeCount, 1)

        model.receiveRemoteUpdate([], statuses: [:], unavailable: [], requests: [], names: [])
        model.receiveLocalUpdate([], requests: [])
        XCTAssertEqual(model.running.count, 1)
        model.receiveHerdrUpdate([agent(.blocked)], connected: true)
        XCTAssertEqual(model.running.count, 0)
        XCTAssertEqual(model.waiting.count, 1)
        model.receiveHerdrUpdate([], connected: false)
        XCTAssertTrue(model.running.isEmpty)
        XCTAssertTrue(model.waiting.isEmpty)
        XCTAssertTrue(model.pendingCompletions.isEmpty)

        model.receiveHerdrUpdate([working], connected: true)
        defaults.set(false, forKey: "monitorSSH")
        model.receiveHerdrUpdate([working], connected: true)
        XCTAssertTrue(model.activities.isEmpty)
        await model.shutdown()
    }

    private func fixture() throws -> (IslandModel, UserDefaults) {
        let domain = testDefaultsName("herdr-activity")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        addTeardownBlock { removeTestDefaults(domain) }
        ProviderModules(codexMode: .enabled, claudeMode: .disabled).save(to: defaults)
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults,
            installation: ProviderInstallationDetection(codexInstalled: false, claudeInstalled: false))
        model.hostApplicationResolver = { _, _, _ in [:] }
        return (model, defaults)
    }

    private func agent(_ status: HerdrAgent.Status) -> HerdrAgent {
        .init(id: "remote-terminal", terminal: "term", app: "codex", name: "Task", machine: "remote",
              space: "Space", tab: "Tab", status: status)
    }
}
