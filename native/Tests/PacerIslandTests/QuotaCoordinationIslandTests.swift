import Foundation
import XCTest
@testable import PacerCore
import PacerMacSupport
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class QuotaCoordinationIslandTests: XCTestCase {
    func testQuotaCallbacksMatchUnconditionalAssignmentAndNoticeOrder() throws {
        let domain = testDefaultsName("quota-replay")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { removeTestDefaults(domain) }
        ProviderModules(codexMode: .enabled, claudeMode: .enabled).save(to: defaults)
        let origin = Date(timeIntervalSince1970: 1_800_000_000)
        let model = IslandModel(demo: true, demoClock: { origin }, demoArguments: nil, defaults: defaults)
        // Remove both demo curves so the other provider cannot also expire.
        for provider in [AgentProvider.codex, .claude] {
            model.selectProvider(provider)
            model.history = .init()
        }
        model.updateMeasuredContentHeight(420)
        var invalidations = 0, layouts = 0
        let observation = model.objectWillChange.sink { invalidations += 1 }
        defer { observation.cancel() }
        model.onLayoutChange = { layouts += 1 }
        func reading(_ scope: String, _ used: Double, _ offset: Double, _ reset: Double) -> QuotaSnapshot {
            let windows = [300, 10080].map { minutes in
                QuotaWindow(id: String(minutes), usedPercent: used, durationMinutes: minutes,
                            resetsAt: origin.addingTimeInterval(reset))
            }
            return QuotaSnapshot(buckets: [QuotaBucket(id: "bucket", name: nil, plan: nil, windows: windows, credits: nil)],
                                 capturedAt: origin.addingTimeInterval(offset), accountScope: scope, resetCredits: nil)
        }
        let low = reading("a", 90, 0, 604800)
        let recovered = reading("a", 50, 700, 604800)
        let reset = reading("a", 95, 720, 605520)
        let switched = reading("b", 95, 730, 605520)
        for provider in [AgentProvider.codex, .claude] {
            var policy = AttentionPolicy(), history = QuotaCycleHistory(), count: UInt64 = 0
            let events: [(QuotaSnapshot?, Double, Bool, Bool, String?)] = [
                (nil, 0, false, true, nil), (low, 0, true, false, nil), (low, 600, true, false, nil),
                (low, 601, true, false, nil), (low, 602, false, true, "cache"), (low, 603, false, false, "cache"),
                (recovered, 700, true, false, nil), (reset, 720, true, false, nil),
                (switched, 730, true, false, nil), (nil, 740, false, false, nil)
            ]
            for (sample, offset, success, refreshing, warning) in events {
                let date = origin.addingTimeInterval(offset), previousTime = model.now
                let error = sample == nil && !refreshing ? "signed out" : nil
                if success { count += 1 }
                if let sample { history.record(sample) } else { history = .init() }
                // The original callback always assigned the coordinator values,
                // advancing its clock and policy only on a new success.
                let expectedTime = success ? date : previousTime
                var expected = success ? policy.quotaNotices(try XCTUnwrap(sample), at: expectedTime) : []
                let apply: () -> [IslandNotice]
                if provider == .codex {
                    let state = CodexQuotaState(context: 0, snapshot: sample, history: history, error: error, warning: warning,
                        refreshing: refreshing, failure: nil, lastAttempt: date, failureCount: 0, successCount: count, executable: nil)
                    apply = { model.applyCodexQuota(state, clock: { date }) }
                } else {
                    expected = expected.map { IslandNotice(id: "claude:" + $0.id, kind: $0.kind, title: "Claude · " + $0.title, detail: $0.detail) }
                    let state = ClaudeQuotaState(context: 0, connectionContext: "synthetic", enabled: true, webAvailable: true,
                        refreshing: refreshing, snapshot: sample, history: history, error: error, warning: warning,
                        failure: error == nil ? nil : .organizationSelectionRequired, source: sample == nil ? nil : .webSession,
                        organizations: [.init(id: "org", name: nil)], lastAttempt: date, failureCount: 0, successCount: count)
                    apply = { model.applyClaudeQuota(state, clock: { date }) }
                }
                let windowCountChanged = model.fullQuota(provider)?.windows.count != sample?.windows.count
                layouts = 0
                XCTAssertEqual(apply(), expected)
                XCTAssertEqual(layouts, provider == .claude || windowCountChanged ? 1 : 0)
                XCTAssertEqual(model.now, expectedTime)
                XCTAssertEqual(model.providerQuota(provider), sample)
                XCTAssertEqual(model.providerHistory(provider), history)
                XCTAssertEqual(model.providerHistoryWarning(provider), warning)
                XCTAssertEqual(model.providerQuotaError(provider), error)
                XCTAssertEqual(model.providerRefreshing(provider), refreshing)
                XCTAssertEqual(model.providerQuota(provider)?.isStale(at: model.now), sample?.isStale(at: expectedTime))
                if provider == .claude {
                    XCTAssertEqual(model.claudeQuotaSource, sample == nil ? nil : .webSession)
                    XCTAssertEqual(model.claudeConnectionNeeded, error != nil)
                    XCTAssertEqual(model.claudeNeedsOrganizationSelection, error != nil)
                }
                invalidations = 0; layouts = 0
                XCTAssertTrue(apply().isEmpty)
                XCTAssertEqual(invalidations, 0)
                XCTAssertEqual(layouts, provider == .claude ? 1 : 0)
                let tick = date.addingTimeInterval(0.5)
                history.prune(at: tick)
                model.pruneQuotaHistory(at: tick)
                XCTAssertEqual(model.providerHistory(provider), history)
                XCTAssertEqual(invalidations, 0)
                if sample == switched {
                    let deadline = origin.addingTimeInterval(605520)
                    history.prune(at: deadline)
                    model.pruneQuotaHistory(at: deadline)
                    XCTAssertEqual(model.providerHistory(provider), history)
                    XCTAssertTrue(history.cycles.isEmpty)
                    XCTAssertEqual(invalidations, 1)
                    model.pruneQuotaHistory(at: deadline.addingTimeInterval(30))
                    XCTAssertEqual(invalidations, 1)
                }
            }
        }
    }

    func testOrganizationAndSignInRevokeTheCloudOwnerBeforeReturning() async throws {
        let domain = testDefaultsName("quota-coordination-tests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { removeTestDefaults(domain) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-quota-coordination-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        defaults.set(false, forKey: "monitorSSH")
        defaults.set(root.path, forKey: "codexHome")
        defaults.set(root.appendingPathComponent("claude").path, forKey: "claudeHome")
        defaults.set(true, forKey: IslandModel.showsClaudeCloudProjectsKey)
        ProviderModules(codexMode: .disabled, claudeMode: .enabled).save(to: defaults)
        var reads = ClaudeQuotaReadDependencies()
        reads.passive = { _ in nil }; reads.webSession = { nil }
        reads.compatibility = { _ in throw ClaudeQuotaError.unavailable }
        let model = IslandModel(defaults: defaults,
            installation: .init(codexInstalled: false, claudeInstalled: false), claudeQuotaReads: reads,
            completionDismissalStore: .init(fileURL: root.appendingPathComponent("dismissals.json")))
        var made = 0
        model.makeClaudeCloudMonitor = {
            made += 1
            return ClaudeCloudProjectMonitor(cookieProvider: { nil })
        }
        model.applySettings(sourceChanged: false)
        XCTAssertEqual(made, 1)
        model.retryClaudeWebConnection(organizationID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
        XCTAssertEqual(made, 2, "The old Cloud source is revoked synchronously on organization selection")
        model.retryClaudeWebConnection(afterSignIn: true)
        XCTAssertEqual(made, 3, "Sign-in revokes the old owner even before queued cleanup can run")
        XCTAssertNil(defaults.string(forKey: "claudeWebOrganizationID"))
        await model.shutdown()
    }
}
