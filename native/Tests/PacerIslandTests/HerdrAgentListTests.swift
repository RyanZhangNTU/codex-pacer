import Foundation
import PacerCore
import PacerMacSupport
import PacerTestSupport
import XCTest
@testable import PacerIsland

@MainActor
final class HerdrAgentListTests: XCTestCase {
    func testLocalAndRemoteIdleAgentsOpenFromTheList() async throws {
        let agents = [agent("local", app: "codex", machine: nil), agent("remote", app: "claude-code"), agent("idle-codex")]
        let (model, monitor) = try await fixture(agents)
        defer { monitor.stop() }
        var opened: [String] = []
        model.herdrAgentOpener = { value in opened.append(value.terminal); return .openedConversation }
        for (index, value) in agents.enumerated() {
            model.openHerdrAgent(value)
            let finished = try await TestWait.until { opened.count == index + 1 && model.openingHerdrAgentIDs.isEmpty }
            XCTAssertTrue(finished)
        }
        XCTAssertEqual(opened, agents.map(\.terminal))
        XCTAssertNil(model.herdrNavigationError)
        await model.shutdown()
    }

    func testDoubleClickIsSingleFlightAndDisconnectRejectsLateFailure() async throws {
        let value = agent("remote")
        let (model, monitor) = try await fixture([value])
        defer { monitor.stop() }
        var finish: CheckedContinuation<ActivityOpenOutcome, Never>?
        var calls = 0
        model.herdrAgentOpener = { _ in
            calls += 1
            return await withCheckedContinuation { finish = $0 }
        }
        model.openHerdrAgent(value)
        model.openHerdrAgent(value)
        let started = try await TestWait.until { finish != nil }
        XCTAssertTrue(started)
        XCTAssertEqual(calls, 1)
        monitor.stop()
        finish?.resume(returning: .failed("Stale failure"))
        let finished = try await TestWait.until { model.openingHerdrAgentIDs.isEmpty }
        XCTAssertTrue(finished)
        XCTAssertNil(model.herdrNavigationError)
        model.openHerdrAgent(value)
        XCTAssertEqual(calls, 1)
        await model.shutdown()
    }

    func testFailureIsVisibleAndTrackedTaskUsesExistingNavigation() async throws {
        let value = agent("idle")
        let (model, monitor) = try await fixture([value])
        defer { monitor.stop() }
        model.herdrAgentOpener = { _ in .failed("Synthetic failure") }
        model.openHerdrAgent(value)
        let failed = try await TestWait.until { model.herdrNavigationError != nil }
        XCTAssertTrue(failed)
        XCTAssertTrue(model.expanded)
        await model.shutdown()

        let working = agent("working", status: .working)
        let (tracked, trackedMonitor) = try await fixture([working])
        defer { trackedMonitor.stop() }
        var opened = false
        tracked.onOpenActivity = { activity in
            opened = tracked.herdrTerminal(for: activity) == working.terminal
            return .openedConversation
        }
        tracked.herdrAgentOpener = { _ in XCTFail("Tracked tasks must use normal navigation"); return .openedConversation }
        tracked.openHerdrAgent(working)
        let navigated = try await TestWait.until { opened }
        XCTAssertTrue(navigated)
        XCTAssertEqual(tracked.running.count, 1)
        await tracked.shutdown()
    }

    private func agent(_ id: String, app: String = "codex", machine: String? = "remote", status: HerdrAgent.Status = .idle) -> HerdrAgent {
        .init(id: id, terminal: id + "/t1", app: app, name: "Synthetic", machine: machine,
              space: "Space", tab: "Tab", status: status)
    }

    private func fixture(_ agents: [HerdrAgent]) async throws -> (IslandModel, HerdrMonitor) {
        let domain = testDefaultsName("herdr-agent-list")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        addTeardownBlock { removeTestDefaults(domain) }
        ProviderModules(codexMode: .enabled, claudeMode: .disabled).save(to: defaults)
        let monitor = HerdrMonitor(read: { _ in agents })
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults,
            installation: ProviderInstallationDetection(codexInstalled: false, claudeInstalled: false), herdrMonitor: monitor)
        model.hostApplicationResolver = { _, _, _ in [:] }
        monitor.start()
        let connected = try await TestWait.until { monitor.connected }
        XCTAssertTrue(connected)
        return (model, monitor)
    }
}
