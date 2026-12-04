import Foundation
import XCTest
@testable import PacerCore

final class CodexHookCoordinatorTests: XCTestCase {
    func testVerifiedStartupAndThreeClockTicksUseOnlyLocalFiles() async throws {
        for (set, supportsCompaction) in [(CodexHookSet.legacy, true), (.legacy, false), (.full, true)] {
            let f = try HookCoordinatorFixture(self, set: set)
            try f.attest()
            try f.profile.store.save(supportsCompaction: supportsCompaction, for: f.identity)
            var previous: UInt64 = 0
            for trigger in [CodexHookTrigger.startup, .clock, .clock, .clock] {
                let update = await f.run(trigger)
                XCTAssertEqual(update?.status, .running)
                XCTAssertEqual(update?.hookCount, set.events.count)
                XCTAssertEqual(update?.updateAvailable, set == .legacy && supportsCompaction)
                XCTAssertGreaterThan(update?.revision ?? 0, previous)
                previous = update?.revision ?? 0
            }
            let calls = await f.server.calls, probes = await f.server.probes
            XCTAssertTrue(calls.isEmpty)
            XCTAssertEqual(probes, 0)
            XCTAssertEqual(f.platform.prepareCount, 0)
        }
    }

    func testApprovalIsRecheckedOnlyWhenTrustChangesAndRunningIsSaved() async throws {
        let f = try HookCoordinatorFixture(self)
        try f.attest()
        try f.changeTrust("revoked")
        await f.server.setPending(3)
        for trigger in [CodexHookTrigger.startup, .clock, .wake, .codexLaunched, .trustFileChanged] {
            let update = await f.run(trigger)
            XCTAssertEqual(update?.status, .needsApproval(count: 3))
            XCTAssertNil(try f.profile.store.load())
        }
        var stages = await f.server.calls.map(\.stage)
        XCTAssertEqual(stages, [.hooksList])
        try f.changeTrust("allowed")
        await f.server.setPending(0)
        let update = await f.run(.trustFileChanged)
        XCTAssertEqual(update?.status, .running)
        XCTAssertNotNil(try f.profile.store.load())
        stages = await f.server.calls.map(\.stage)
        XCTAssertEqual(stages, [.hooksList, .hooksList])
        XCTAssertEqual(f.platform.prepareCount, 0)
    }

    func testInconclusiveRoundUsesBackoffCooldownAndExplicitRetry() async throws {
        let f = try HookCoordinatorFixture(self)
        await f.server.fail(.hooksList, .server(method: "hooks/list", code: -32603, message: "dns error"))
        let first = await f.run(.startup)
        XCTAssertEqual(first?.status, .checking)
        XCTAssertEqual(f.clock.backoffs, [2, 10])
        XCTAssertEqual(f.platform.failures.map(\.attempt), [1, 2, 3])
        XCTAssertEqual(f.platform.failures.map(\.category), [.network, .network, .network])
        f.clock.advance(599)
        _ = await f.run(.clock)
        _ = await f.run(.wake)
        XCTAssertEqual(f.platform.failures.count, 3)
        f.clock.advance(1)
        _ = await f.run(.clock)
        XCTAssertEqual(f.platform.failures.count, 6)
        _ = await f.run(.retry)
        XCTAssertEqual(f.platform.failures.count, 9)
        await f.server.fail(.hooksList, nil)
        let healthy = await f.run(.retry)
        XCTAssertEqual(healthy?.status, .running)
        try f.changeTrust("later")
        await f.server.fail(.hooksList, .disconnected)
        let transient = await f.run(.clock)
        XCTAssertEqual(transient?.status, .running)
        XCTAssertEqual(f.platform.failures.last?.category, .disconnected)
    }

    func testExhaustedRoundSchedulesOneRetryWithoutAHostClock() async throws {
        let f = try HookCoordinatorFixture(self)
        await f.server.fail(.hooksList, .disconnected)
        let coordinator = f.coordinator, target = f.target
        _ = await coordinator.reconcile(target: target, trigger: .startup) {
            _ = await coordinator.reconcile(target: target, trigger: .scheduledRetry)
        }
        let waiting = try await TestWait.until { f.clock.waiting }
        XCTAssertTrue(waiting)
        await f.server.fail(.hooksList, nil)
        f.clock.advance(599)
        XCTAssertEqual(f.platform.failures.count, 3)
        f.clock.advance(1)
        let finished = try await TestWait.until { (try? f.profile.store.load()) != nil }
        XCTAssertTrue(finished)
        await f.coordinator.shutdown()
    }

    func testRequiredMethodAndServerErrorsDependOnStage() async throws {
        let f = try HookCoordinatorFixture(self, set: .legacy)
        try f.profile.store.save(supportsCompaction: true, for: f.identity)
        await f.server.fail(.hooksList, .server(method: "hooks/list", code: -32603, message: "fixture"))
        let unrelated = await f.run(.startup)
        XCTAssertEqual(unrelated?.status, .checking)
        XCTAssertEqual(unrelated?.updateAvailable, false)
        await f.server.fail(.hooksList, .server(method: "hooks/list", code: -32601, message: "fixture"))
        let old = await f.run(.retry)
        XCTAssertEqual(old?.status, .needsCodexUpdate)
        XCTAssertEqual(old?.updateAvailable, false)
        XCTAssertEqual(f.platform.failures.last?.code, .methodNotFound)
        XCTAssertEqual(f.platform.failures.count, 4)

        let install = try HookCoordinatorFixture(self)
        try FileManager.default.removeItem(at: install.profile.version)
        await install.server.fail(.pluginInstall, .server(method: "plugin/install", code: -32603, message: "connection reset"))
        let network = await install.run(.startup)
        XCTAssertEqual(network?.status, .checking)
        await install.server.fail(.pluginInstall, .server(method: "plugin/install", code: -32603, message: "fixture"))
        let failed = await install.run(.retry)
        XCTAssertEqual(failed?.status, .installFailed)
        XCTAssertEqual(install.platform.failures.last?.stage, .pluginInstall)
    }

    func testMissingKeysFailOnlyAfterRepairAndNeverReinstallOnTrustChange() async throws {
        let f = try HookCoordinatorFixture(self, set: .legacy)
        try f.profile.store.save(supportsCompaction: true, for: f.identity)
        await f.server.setMissing(true)
        let pending = await f.run(.trustFileChanged)
        XCTAssertEqual(pending?.status, .checking)
        XCTAssertEqual(f.platform.prepareCount, 0)
        let failed = await f.run(.retry)
        XCTAssertEqual(failed?.status, .installFailed)
        XCTAssertEqual(failed?.updateAvailable, false)
        XCTAssertEqual(f.platform.failures.last?.category, .missing)
        let stages = await f.server.calls.map(\.stage)
        XCTAssertEqual(stages, [.hooksList, .hooksList, .configRead, .hooksList])
    }

    func testFailedFingerprintSavePublishesRunningAndVerifiesAgain() async throws {
        let f = try HookCoordinatorFixture(self)
        let blocked = f.profile.layout.root.deletingLastPathComponent().appendingPathComponent("verified-v1.json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        for trigger in [CodexHookTrigger.startup, .clock] {
            let update = await f.run(trigger)
            XCTAssertEqual(update?.status, .running)
        }
        try FileManager.default.removeItem(at: blocked)
        _ = await f.run(.clock)
        _ = await f.run(.clock)
        let calls = await f.server.calls.map(\.stage)
        XCTAssertEqual(calls, [.hooksList, .hooksList, .hooksList])
        XCTAssertNotNil(try f.profile.store.load())
    }

    func testFingerprintChangedDuringVerificationIsNeverSavedOrReused() async throws {
        let f = try HookCoordinatorFixture(self)
        await f.server.pause(.hooksList)
        let task = Task { await f.run(.startup) }
        let blocked = try await TestWait.until { await f.server.blocked }
        XCTAssertTrue(blocked)
        try f.changeTrust("during-verification")
        await f.server.release()
        let update = await task.value
        XCTAssertEqual(update?.status, .running)
        XCTAssertNil(try f.profile.store.load())
        _ = await f.run(.clock)
        let calls = await f.server.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertNotNil(try f.profile.store.load())
    }

    func testLateReplyAndIntermediateHomeCannotPublishForNewestTicket() async throws {
        let a = try HookCoordinatorFixture(self), b = try HookCoordinatorFixture(self), c = try HookCoordinatorFixture(self)
        await a.server.pause(.hooksList)
        let first = Task { await a.run(.retry) }
        let blocked = try await TestWait.until { await a.server.blocked }
        XCTAssertTrue(blocked)
        let second = Task { await a.run(.targetChanged, target: b.target) }
        let selectedB = try await TestWait.until { a.platform.selected(b.target.home) }
        XCTAssertTrue(selectedB)
        let third = Task { await a.run(.targetChanged, target: c.target) }
        let selectedC = try await TestWait.until { a.platform.selected(c.target.home) }
        XCTAssertTrue(selectedC)
        await a.server.setPending(2)
        await a.server.release()
        let firstResult = await first.value, secondResult = await second.value, last = await third.value
        XCTAssertNil(firstResult)
        XCTAssertNil(secondResult)
        XCTAssertEqual(last?.target, c.target)
        XCTAssertEqual(last?.status, .needsApproval(count: 2))
        XCTAssertEqual(a.platform.removed.map(\.path), [a.profile.home.path, b.profile.home.path])
        XCTAssertTrue(a.platform.failures.isEmpty)
        XCTAssertNil(try a.profile.store.load())
    }

    func testDisablingDuringBackoffCancelsSleepAndRemovesInstallation() async throws {
        let f = try HookCoordinatorFixture(self, holdBackoff: true)
        try f.attest()
        try f.changeTrust("pending")
        await f.server.fail(.hooksList, .disconnected)
        let first = Task { await f.run(.retry) }
        let sleeping = try await TestWait.until { f.clock.backoffs == [2] }
        XCTAssertTrue(sleeping)
        let off = await f.run(.targetChanged, target: .init(home: f.profile.home, enabled: false))
        let superseded = await first.value
        XCTAssertNil(superseded)
        XCTAssertEqual(off?.status, .off)
        XCTAssertEqual(off?.hookCount, 0)
        XCTAssertEqual(off?.updateAvailable, false)
        XCTAssertTrue(f.platform.failures.isEmpty)
        XCTAssertEqual(f.platform.removed.map(\.path), [f.profile.home.path])
        XCTAssertFalse(f.platform.storage.exists(f.profile.layout.root))
        XCTAssertFalse(f.platform.storage.exists(f.profile.layout.cachedHooks))
        XCTAssertNil(try f.profile.store.load())
        XCTAssertFalse(f.clock.waiting)
    }

    func testFailedCleanupKeepsOldExecutableAndBlocksNewHomeUntilRetry() async throws {
        let a = try HookCoordinatorFixture(self), b = try HookCoordinatorFixture(self)
        try a.attest()
        let running = await a.run(.startup)
        XCTAssertEqual(running?.status, .running)
        await a.server.fail(.pluginUninstall, .disconnected)
        let retried = expectation(description: "cleanup retries the original home")
        let coordinator = a.coordinator, nextTarget = b.target
        let waiting = await coordinator.reconcile(target: nextTarget, trigger: .targetChanged) {
            let update = await coordinator.reconcile(target: nextTarget, trigger: .scheduledRetry)
            XCTAssertEqual(update?.status, .needsApproval(count: 1))
            retried.fulfill()
        }
        XCTAssertEqual(waiting?.target, b.target)
        XCTAssertEqual(waiting?.status, .checking)
        let failed = await a.server.calls
        XCTAssertTrue(failed.allSatisfy { $0.home.path == a.profile.home.path && $0.executable.path == a.profile.home.appendingPathComponent("test-cli").path })
        XCTAssertNotNil(try a.profile.store.load())
        await a.server.fail(.pluginUninstall, nil)
        await a.server.setPending(1)
        let timerArmed = try await TestWait.until { a.clock.waiting }
        XCTAssertTrue(timerArmed)
        a.clock.advance(600)
        await fulfillment(of: [retried], timeout: TestWait.limit)
        XCTAssertNil(try a.profile.store.load())
        let calls = await a.server.calls
        XCTAssertEqual(calls.last?.home.path, b.profile.home.path)
        XCTAssertEqual(calls.suffix(2).map(\.stage), [.marketplaceRemove, .hooksList])
    }

    func testUpdateReplacesOnlyStaleCacheAndRecoversAfterInstallTimeout() async throws {
        let f = try HookCoordinatorFixture(self, set: .legacy)
        try f.attest()
        await f.server.timeoutAfterWriting(.pluginInstall)
        await f.server.fail(.configRead, .server(method: "config/read", code: -32601, message: "old config method"))
        let update = await f.run(.update)
        XCTAssertEqual(update?.status, .running)
        XCTAssertEqual(update?.hookCount, 9)
        XCTAssertEqual(update?.updateAvailable, false)
        let stages = await f.server.calls.map(\.stage)
        XCTAssertEqual(stages, [.configRead, .pluginUninstall, .pluginInstall, .hooksList])
        XCTAssertEqual(try f.profile.store.supportsCompaction(for: f.identity), true)
        XCTAssertTrue(f.platform.failures.isEmpty)
    }

    func testUnknownCapabilityLeavesNineInstalledAndIsNotCached() async throws {
        let f = try HookCoordinatorFixture(self)
        let original = try Data(contentsOf: f.profile.layout.cachedHooks)
        try f.profile.write(original + Data([10]), f.profile.layout.hooks)
        await f.server.setSupport(nil)
        let update = await f.run(.startup)
        XCTAssertEqual(update?.status, .checking)
        XCTAssertEqual(update?.hookCount, 9)
        XCTAssertEqual(try Data(contentsOf: f.profile.layout.cachedHooks), original)
        XCTAssertNil(try f.profile.store.supportsCompaction(for: f.identity))
        XCTAssertEqual(f.platform.prepareCount, 0)
        let probes = await f.server.probes
        XCTAssertEqual(probes, 3)
        XCTAssertEqual(f.platform.failures.map(\.stage), [.schemaProbe, .schemaProbe, .schemaProbe])
    }

    func testConcurrentProbesShareOneResultAndPersistBothAnswers() async throws {
        for value in [true, false] {
            let f = try HookCoordinatorFixture(self)
            let cache = CodexHookCapabilityCache()
            await f.server.setSupport(value)
            await f.server.pause(.schemaProbe)
            let first = Task { await cache.support(for: f.identity, store: f.profile.store) { await f.server.probe() } }
            let blocked = try await TestWait.until { await f.server.blocked }
            XCTAssertTrue(blocked)
            let second = Task { await cache.support(for: f.identity, store: f.profile.store) { await f.server.probe() } }
            await f.server.release()
            let one = await first.value, two = await second.value
            XCTAssertEqual(one, value)
            XCTAssertEqual(two, value)
            XCTAssertEqual(try f.profile.store.supportsCompaction(for: f.identity), value)
            let probes = await f.server.probes
            XCTAssertEqual(probes, 1)
        }
    }

    func testRoundDeadlineClosesBlockedReadAndStartsCooldown() async throws {
        let f = try HookCoordinatorFixture(self)
        await f.server.pause(.hooksList)
        await f.server.releaseOnClose()
        let task = Task { await f.run(.startup) }
        let started = try await TestWait.until { await f.server.blocked && f.clock.waiting }
        guard started else {
            await f.server.release()
            await f.coordinator.shutdown()
            return XCTFail("The hook read and its deadline should both be waiting")
        }
        f.clock.advance(120)
        let result = await task.value
        XCTAssertEqual(result?.status, .checking)
        XCTAssertEqual(f.platform.failures.map(\.category), [.timeout])
        XCTAssertEqual(f.platform.failures.first?.elapsedMs, 120_000)
        XCTAssertEqual(f.platform.failures.first?.stage, .hooksList)
        _ = await f.run(.clock)
        let calls = await f.server.calls
        XCTAssertEqual(calls.count, 1)
    }

    func testShutdownClosesInFlightReadWithoutPublishingOrLogging() async throws {
        let f = try HookCoordinatorFixture(self)
        await f.server.pause(.hooksList)
        await f.server.releaseOnClose()
        let task = Task { await f.run(.startup) }
        let blocked = try await TestWait.until { await f.server.blocked }
        XCTAssertTrue(blocked)
        await f.coordinator.shutdown()
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertTrue(f.platform.failures.isEmpty)
        XCTAssertNil(try f.profile.store.load())
    }

    func testMissingMarketplaceIsRestoredWithoutReplacingHealthyCache() async throws {
        let f = try HookCoordinatorFixture(self)
        let config = f.profile.tables.filter { !$0.hasPrefix("[marketplaces.") }.joined(separator: "\n")
        try f.profile.write(Data(config.utf8), f.profile.config)
        let result = await f.run(.retry)
        XCTAssertEqual(result?.status, .running)
        let calls = await f.server.calls.map(\.stage)
        XCTAssertEqual(calls, [.configRead, .marketplaceAdd, .hooksList])
    }

    func testForeignMarkerIsAConfirmedFaultWithoutMutations() async throws {
        let f = try HookCoordinatorFixture(self)
        try f.profile.write(Data("foreign".utf8), f.profile.layout.owner)
        let result = await f.run(.startup)
        XCTAssertEqual(result?.status, .installFailed)
        XCTAssertEqual(f.platform.failures.map(\.category), [.ownership])
        let calls = await f.server.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(try Data(contentsOf: f.profile.layout.owner), Data("foreign".utf8))
    }

    func testLegacyApprovalIgnoresEditsToUninstalledCompactionState() async throws {
        let f = try HookCoordinatorFixture(self, set: .legacy)
        await f.server.setPending(1)
        let pending = await f.run(.startup)
        XCTAssertEqual(pending?.status, .needsApproval(count: 1))
        XCTAssertEqual(pending?.updateAvailable, false)
        let key = try XCTUnwrap(CodexHookSet.full.stateKeys.first { !CodexHookSet.legacy.stateKeys.contains($0) })
        let text = f.profile.tables.joined(separator: "\n") + "\n[hooks.state.'\(key)']\nenabled = false"
        try f.profile.write(Data(text.utf8), f.profile.config)
        let unchanged = await f.run(.trustFileChanged)
        XCTAssertEqual(unchanged?.status, .needsApproval(count: 1))
        let calls = await f.server.calls.map(\.stage)
        XCTAssertEqual(calls, [.hooksList])
    }

    func testUnsupportedInlineConfigInstallsVerifiesAndUninstallsThroughRPC() async throws {
        let f = try HookCoordinatorFixture(self)
        let p = f.profile
        try FileManager.default.removeItem(at: p.layout.root)
        try FileManager.default.removeItem(at: p.version.deletingLastPathComponent())
        try p.write(Data(HookTestServer.inlineFeatures.utf8), p.config)
        let installed = await f.run(.startup)
        XCTAssertEqual(installed?.status, .running)
        XCTAssertEqual(installed?.hookCount, 9)
        XCTAssertEqual(p.check(nil), .cannotConfirm(.unsupportedConfig))
        XCTAssertNil(try p.store.load())
        var stages = await f.server.calls.map(\.stage)
        XCTAssertEqual(stages, [.hooksList, .configRead, .marketplaceAdd, .pluginInstall, .hooksList])
        await f.server.setPending(2)
        let approval = await f.run(.retry)
        XCTAssertEqual(approval?.status, .needsApproval(count: 2))
        await f.server.setPending(0)
        let running = await f.run(.retry)
        XCTAssertEqual(running?.status, .running)
        XCTAssertNil(try p.store.load())
        let removed = await f.run(.targetChanged, target: .init(home: p.home, enabled: false))
        XCTAssertEqual(removed?.status, .off)
        XCTAssertFalse(f.platform.storage.exists(p.layout.cachedHooks))
        XCTAssertFalse(f.platform.storage.exists(p.layout.root))
        stages = await f.server.calls.map(\.stage)
        XCTAssertEqual(Array(stages.dropFirst(5)), [.hooksList, .hooksList, .configRead, .pluginUninstall, .marketplaceRemove])
    }

    func testLocalConfigReadDeniedDoesNotPreventRepairOrRemoval() async throws {
        let f = try HookCoordinatorFixture(self, denyConfigRead: true)
        try FileManager.default.removeItem(at: f.profile.version)
        let running = await f.run(.startup)
        XCTAssertEqual(running?.status, .running)
        XCTAssertNil(try f.profile.store.load())
        let off = await f.run(.targetChanged, target: .init(home: f.profile.home, enabled: false))
        XCTAssertEqual(off?.status, .off)
        let calls = await f.server.calls.map(\.stage)
        XCTAssertEqual(calls, [.hooksList, .configRead, .marketplaceAdd, .pluginInstall, .hooksList,
                               .configRead, .pluginUninstall, .marketplaceRemove])
    }

    func testUnprojectedConfigResolvesTimedOutInstallWithHooksList() async throws {
        let f = try HookCoordinatorFixture(self)
        try FileManager.default.removeItem(at: f.profile.version)
        try f.profile.write(Data(HookTestServer.inlineFeatures.utf8), f.profile.config)
        await f.server.timeoutAfterWriting(.pluginInstall)
        let result = await f.run(.startup)
        XCTAssertEqual(result?.status, .running)
        XCTAssertEqual(f.platform.failures.map(\.category), [.timeout])
        let stages = await f.server.calls.map(\.stage)
        XCTAssertEqual(stages, [.hooksList, .configRead, .marketplaceAdd, .pluginInstall, .hooksList])
        XCTAssertNil(try f.profile.store.load())
    }

    func testUnprojectedConfigUsesReportedHookSetWhenCacheIsAbsent() async throws {
        let f = try HookCoordinatorFixture(self)
        try f.profile.write(Data(HookTestServer.inlineFeatures.utf8), f.profile.config)
        try FileManager.default.removeItem(at: f.profile.version)
        await f.server.reportSet(.full)
        await f.server.setPending(2)
        let update = await f.run(.startup)
        XCTAssertEqual(update?.status, .needsApproval(count: 2))
        XCTAssertEqual(update?.hookCount, 9)
        let stages = await f.server.calls.map(\.stage)
        XCTAssertEqual(stages, [.hooksList])
        XCTAssertEqual(f.platform.prepareCount, 0)
        XCTAssertNil(try f.profile.store.load())
    }

    func testMissingExecutableAndFailedLaunchAreInconclusive() async throws {
        let f = try HookCoordinatorFixture(self)
        f.platform.setExecutableAvailable(false)
        let absent = await f.run(.startup)
        XCTAssertEqual(absent?.status, .checking)
        XCTAssertEqual(f.platform.failures.map(\.stage), [.initialize, .initialize, .initialize])
        let calls = await f.server.calls
        XCTAssertTrue(calls.isEmpty)
        f.platform.setExecutableAvailable(true)
        await f.server.fail(.hooksList, .launchFailed(path: "fixture", reason: "fixture"))
        let failed = await f.run(.retry)
        XCTAssertEqual(failed?.status, .checking)
        XCTAssertEqual(f.platform.failures.last?.category, .unavailable)
        XCTAssertEqual(f.platform.failures.last?.stage, .initialize)
        try f.attest()
        let healthy = await f.run(.clock)
        XCTAssertEqual(healthy?.status, .running)
        try f.changeTrust("changed")
        let last = await f.run(.retry)
        XCTAssertEqual(last?.status, .running)
        f.platform.setExecutableAvailable(false)
        let missingAgain = await f.run(.clock)
        XCTAssertEqual(missingAgain?.status, .running)
        try FileManager.default.removeItem(at: f.profile.home.appendingPathComponent("test-cli"))
        f.platform.setExecutableAvailable(true)
        let vanished = await f.run(.retry)
        XCTAssertEqual(vanished?.status, .running)
        XCTAssertEqual(f.platform.failures.last?.stage, .initialize)
        XCTAssertEqual(f.platform.prepareCount, 0)
    }

    func testClockJoinsRetry() async throws {
        let f = try HookCoordinatorFixture(self)
        await f.server.pause(.hooksList)
        let retry = Task { await f.run(.retry) }
        let blocked = try await TestWait.until { await f.server.blocked }
        XCTAssertTrue(blocked)
        let clock = Task { await f.run(.clock) }
        let joined = try await TestWait.until { f.platform.selections == 2 }
        XCTAssertTrue(joined)
        await f.server.release()
        let one = await retry.value, two = await clock.value
        XCTAssertEqual(one?.status, .running)
        XCTAssertEqual(two?.status, .running)
        XCTAssertEqual(one?.revision, two?.revision)
        let calls = await f.server.calls
        XCTAssertEqual(calls.count, 1)
        await f.coordinator.shutdown()
        let stopped = await f.run(.retry)
        XCTAssertNil(stopped)
    }
}
