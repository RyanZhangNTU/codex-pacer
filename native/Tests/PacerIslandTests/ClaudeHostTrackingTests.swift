import XCTest
@testable import PacerCore
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class ClaudeHostTrackingTests: XCTestCase {
    private let zotero = HostApplication(bundleIdentifier: "org.zotero.zotero",
        bundleURL: URL(fileURLWithPath: "/Applications/Zotero.app"), name: "Zotero")
    private let terminal = HostApplication(bundleIdentifier: "com.apple.Terminal",
        bundleURL: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"), name: "Terminal")
    private let desktop = HostApplication(bundleIdentifier: ClaudeApplicationResolver.bundleIdentifier,
        bundleURL: URL(fileURLWithPath: "/Applications/Claude.app"), name: "Claude")

    private actor Scans {
        var requests: [Set<String>] = []
        func record(_ sessions: Set<String>) { requests.append(sessions) }
        func all() -> [Set<String>] { requests }
    }
    private actor PendingScans {
        var requests: [Set<String>] = []
        var continuations: [Int: CheckedContinuation<[String: HostApplication], Never>] = [:]
        func resolve(_ sessions: Set<String>) async -> [String: HostApplication] {
            requests.append(sessions)
            let index = requests.count
            return await withCheckedContinuation { continuations[index] = $0 }
        }
        func count() -> Int { requests.count }
        func finish(_ index: Int, with hosts: [String: HostApplication]) {
            continuations.removeValue(forKey: index)?.resume(returning: hosts)
        }
    }

    func testRefilterStillPrunesAnExistingHostForAProviderWithoutTargets() async throws {
        let fixture = try fixture(claudeEnabled: false)
        defer { removeTestDefaults(fixture.domain) }
        let model = fixture.model, provider = AgentProvider.deepseek
        let session = "019a0000-0000-7000-8000-0000000000e0"
        model.refilterEmbeddedSessions()
        XCTAssertNil(model.hostApplications[provider])

        model.recordHostApplications([session: terminal], provider: provider)
        XCTAssertEqual(model.hostApplications[provider]?[session], terminal)
        model.refilterEmbeddedSessions()
        XCTAssertEqual(model.hostApplications[provider], [:])
        await model.shutdown()
    }

    func testSleepAndShutdownReleaseHostScansAndRejectTheirLateResults() async throws {
        // DeepSeek Harness is never embedded, so it has no host scans.
        for provider in [AgentProvider.codex, .claude] {
            let fixture = try fixture(claudeEnabled: false)
            defer { removeTestDefaults(fixture.domain) }
            let model = fixture.model, scans = PendingScans()
            let session = "019a0000-0000-7000-8000-0000000000e1"
            let other = "019a0000-0000-7000-8000-0000000000e2"
            model.hostApplicationResolver = { actual, sessions, _ in actual == provider ? await scans.resolve(sessions) : [:] }
            func receive(_ ids: [String]) {
                let rows = ids.map { activity($0, provider: provider) }
                if provider == .claude { model.receiveClaudeUpdate(rows, statuses: [:], requests: []) }
                else { model.receiveRemoteUpdate(rows, statuses: [:], unavailable: [], requests: [], names: []) }
            }
            receive([session])
            try await waitUntil { await scans.count() == 1 }

            await model.prepareForSleep()
            model.trackHostApplications(for: provider, now: Date().addingTimeInterval(3))
            var count = await scans.count()
            XCTAssertEqual(count, 1, "Sleep must not start a replacement scan")
            await model.resumeAfterSleep()
            try await waitUntil { await scans.count() == 2 }

            await scans.finish(1, with: [session: zotero])
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertNil(model.hostApplications[provider]?[session], "A pre-sleep result cannot publish after waking")
            model.trackHostApplications(for: provider, now: Date().addingTimeInterval(3))
            try await Task.sleep(nanoseconds: 20_000_000)
            count = await scans.count()
            XCTAssertEqual(count, 2, "The old result must not clear the new scan's slot")
            await scans.finish(2, with: [session: terminal])
            try await waitUntil { model.hostApplications[provider]?[session] == self.terminal }

            model.trackHostApplications(for: provider, now: Date().addingTimeInterval(3))
            try await Task.sleep(nanoseconds: 20_000_000)
            count = await scans.count()
            XCTAssertEqual(count, 2, "A confirmed host should not be queried again")
            receive([session, other])
            model.trackHostApplications(for: provider, now: Date().addingTimeInterval(3))
            try await waitUntil { await scans.count() == 3 }
            await model.shutdown()
            await scans.finish(3, with: [other: zotero])
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertNil(model.hostApplications[provider]?[other], "A scan returning after shutdown cannot publish")
            XCTAssertEqual(model.hostApplications[provider]?[session], terminal)
        }
    }

    func testHostIsScannedOnceAfterEndingAndKeptOnlyWhileShown() async throws {
        let fixture = try fixture()
        defer { removeTestDefaults(fixture.domain) }
        let model = fixture.model, scans = Scans(), first = zotero, second = terminal
        let running = "019a0000-0000-7000-8000-0000000000a1", ended = "019a0000-0000-7000-8000-0000000000a2"
        let vanishing = "019a0000-0000-7000-8000-0000000000a3"
        model.hostApplicationResolver = { provider, sessions, _ in
            guard provider == .claude else { return [:] }
            await scans.record(sessions)
            return [running: first, vanishing: second].filter { sessions.contains($0.key) }
        }
        model.receiveClaudeUpdate([activity(running), activity(ended, completed: true), activity(vanishing)], statuses: [:], requests: [])
        try await waitUntil { model.hostApplications[.claude]?.count == 2 }
        let requests = await scans.all()
        XCTAssertEqual(requests, [[running, ended, vanishing]])
        XCTAssertEqual(model.taskSourceName(activity(running)), "Zotero")
        XCTAssertNil(model.taskSourceName(activity(ended)), "No live holder was seen for this ending")

        model.trackHostApplications(for: .claude, now: Date())
        model.trackHostApplications(for: .claude, now: Date().addingTimeInterval(3))
        try await Task.sleep(nanoseconds: 20_000_000)
        let laterRequests = await scans.all()
        XCTAssertEqual(laterRequests, requests)

        // The record outlives the process while its completion card is shown;
        // a session that leaves the list takes its record with it.
        model.receiveClaudeUpdate([activity(running, completed: true), activity(ended, completed: true)], statuses: [:], requests: [])
        XCTAssertEqual(model.claudeHost(for: activity(running, completed: true)), zotero)
        try await waitUntil { model.hostApplications[.claude]?[vanishing] == nil }
        XCTAssertEqual(Set((model.hostApplications[.claude] ?? [:]).keys), [running])
        await model.shutdown()
    }

    func testLabelsNameNonDesktopHostsAndSubagentsUseTheirSessionsHost() async throws {
        let fixture = try fixture()
        defer { removeTestDefaults(fixture.domain) }
        let model = fixture.model
        let parent = "019a0000-0000-7000-8000-0000000000b1", child = "019a0000-0000-7000-8000-0000000000b2"
        let inDesktop = "019a0000-0000-7000-8000-0000000000b3", remote = "019a0000-0000-7000-8000-0000000000b4"
        var subagent = activity(child)
        subagent.updateParent(parent)
        let ssh = activity(remote, hostID: "remote-ssh-discovered:synthetic")
        model.receiveClaudeUpdate([activity(parent), subagent, activity(inDesktop), ssh], statuses: [:], requests: [])
        model.recordHostApplications([parent.uppercased(): terminal, inDesktop: desktop, remote: zotero], provider: .claude)
        XCTAssertEqual(model.taskSourceName(activity(parent)), "Terminal")
        XCTAssertEqual(model.claudeHost(for: subagent), terminal)
        XCTAssertEqual(model.taskSourceName(subagent), "Terminal")
        XCTAssertNil(model.taskSourceName(activity(inDesktop)), "Claude Desktop sessions carry no host label")
        XCTAssertEqual(model.claudeHost(for: activity(inDesktop)), desktop)
        XCTAssertEqual(model.taskSourceName(ssh), "Synthetic host", "SSH rows keep their host name")
        XCTAssertNil(model.claudeHost(for: ssh))
        await model.shutdown()
    }

    func testHidingEmbeddedSessionsTakesTheirSubagentsQuestionsAndEndingsAndShowingRestoresThem() async throws {
        let fixture = try fixture()
        defer { removeTestDefaults(fixture.domain) }
        let model = fixture.model
        let plugin = "019a0000-0000-7000-8000-0000000000c1", child = "019a0000-0000-7000-8000-0000000000c2"
        let terminal = "019a0000-0000-7000-8000-0000000000c3"
        var embedded = activity(plugin, completed: true); embedded.setClaudeLaunch(embedded: true)
        var subagent = activity(child); subagent.updateParent(plugin)
        let questions = [plugin, child, terminal].map {
            PendingAttentionRequest(id: "question-" + $0, threadID: $0, sourceHostID: nil, sourceName: nil, kind: .input, detectedAt: Date(), provider: .claude)
        }
        func update() { model.receiveClaudeUpdate([embedded, subagent, activity(terminal)], statuses: [:], requests: questions) }
        func shown() -> Set<String> { Set(model.activities.compactMap(\.threadID)) }
        XCTAssertTrue(model.showsEmbeddedSessions(for: .claude), "On unless turned off")
        update()
        XCTAssertEqual(shown(), [plugin, child, terminal])
        XCTAssertEqual(model.attentionRequests.count, 3)

        fixture.defaults.set(false, forKey: IslandModel.showsEmbeddedClaudeSessionsKey)
        model.refilterEmbeddedSessions()
        XCTAssertEqual(shown(), [terminal])
        XCTAssertEqual(model.attentionRequests.map(\.threadID), [terminal])
        update()
        XCTAssertEqual(shown(), [terminal], "Later reads stay filtered")

        fixture.defaults.set(true, forKey: IslandModel.showsEmbeddedClaudeSessionsKey)
        model.refilterEmbeddedSessions()
        XCTAssertEqual(shown(), [plugin, child, terminal])
        XCTAssertEqual(model.attentionRequests.count, 3)
        await model.shutdown()
    }

    func testOpenFailureClearsItselfUnlessReplaced() async throws {
        let fixture = try fixture()
        defer { removeTestDefaults(fixture.domain) }
        let model = fixture.model
        XCTAssertEqual(model.navigationErrorDuration, 30)
        model.navigationErrorDuration = 0.2
        model.showNavigationError("first")
        XCTAssertEqual(model.navigationError, "first")
        try await Task.sleep(nanoseconds: 100_000_000)
        // The newer failure outlives the older timer by most of a second, so a
        // slow runner's late wake-up cannot reach the newer deadline.
        model.navigationErrorDuration = 1
        model.showNavigationError("second")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.navigationError, "second", "An older timer must not clear a newer failure")
        try await waitUntil { model.navigationError == nil }
        await model.shutdown()
    }

    func testLocalOpenPrefersTheStartingAppOverDesktopAndNeverFallsBackToTerminal() {
        let link = URL(string: "claude://code/continue?session=local_synthetic")!
        typealias Opener = ClaudeConversationOpener
        XCTAssertEqual(Opener.localDestination(host: zotero, desktop: link), .host(zotero))
        XCTAssertEqual(Opener.localDestination(host: zotero, desktop: nil), .host(zotero))
        XCTAssertEqual(Opener.localDestination(host: desktop, desktop: link), .desktop(link))
        XCTAssertEqual(Opener.localDestination(host: desktop, desktop: nil), .host(desktop))
        XCTAssertEqual(Opener.localDestination(host: nil, desktop: link), .desktop(link))
        XCTAssertEqual(Opener.localDestination(host: nil, desktop: nil), .missing)
    }

    private struct Fixture { let model: IslandModel; let defaults: UserDefaults; let domain: String }

    private func fixture(claudeEnabled: Bool = true) throws -> Fixture {
        let domain = testDefaultsName("claude-host-tests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        ProviderModules(codexMode: .disabled, claudeMode: claudeEnabled ? .enabled : .disabled).save(to: defaults)
        // Own defaults leave system notifications off; no monitor is started.
        let model = IslandModel(defaults: defaults,
            installation: ProviderInstallationDetection(codexInstalled: false, claudeInstalled: false))
        model.hostApplicationResolver = { _, _, _ in [:] }
        return Fixture(model: model, defaults: defaults, domain: domain)
    }

    private func activity(_ session: String, completed: Bool = false, hostID: String? = nil, provider: AgentProvider = .claude) -> SessionActivity {
        let now = Date()
        var value = SessionActivity(id: provider.activityID(sessionID: session, sourceHostID: hostID),
            project: "Synthetic task", sourceHost: hostID == nil ? nil : "Synthetic host", sourceHostID: hostID,
            phaseAwareRate: true, provider: provider, sessionID: session)
        value.applyRuntime(["method": "turn/started", "threadId": session, "turnId": "synthetic-turn",
            "at": now.addingTimeInterval(-10).timeIntervalSince1970])
        if completed {
            value.applyRuntime(["method": "turn/completed", "threadId": session, "turnId": "synthetic-turn",
                "status": "completed", "at": now.addingTimeInterval(-1).timeIntervalSince1970])
        }
        if provider == .codex { value.setCodexOrigin(.init(embedded: true, ignored: false)) }
        return value.canonicalized()
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        if try await TestWait.until(condition) { return }
        XCTFail("Timed out")
    }
}
