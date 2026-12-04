@testable import PacerEngineSupport
import Foundation
import XCTest
@testable import PacerCore

private final class HookStatusFrames: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [EngineSnapshot] = []
    private var lastSnapshot: Data?
    private var errorCode: String?
    func append(_ data: Data) {
        if let value = try? JSONDecoder().decode(EngineSnapshot.self, from: data) {
            lock.withLock { values.append(value); lastSnapshot = data }
        } else if let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any], reply["type"] as? String == "error" {
            lock.withLock { errorCode = reply["code"] as? String }
        }
    }
    func wireHooks() throws -> [String: Any]? {
        let bytes = try XCTUnwrap(lock.withLock { lastSnapshot })
        return (try JSONSerialization.jsonObject(with: bytes) as? [String: Any])?["codexHooks"] as? [String: Any]
    }
    var lastError: String? { lock.withLock { errorCode } }
    func all() -> [EngineSnapshot] { lock.withLock { values } }
}

final class EngineCodexHookStatusTests: XCTestCase {
    private func command(_ method: String, _ params: [String: Any] = [:]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "id": UUID().uuidString, "method": method, "params": params])
    }

    private func start(_ f: EngineHookFixture, cli: URL, desktop: Bool = true) async throws -> (EngineRuntime, HookStatusFrames) {
        let frames = HookStatusFrames(), start = Date()
        let runtime = EngineRuntime(demo: false, now: { start.addingTimeInterval(f.clock.time) }, dismissalStore: nil,
                                    codexHookServices: f.services(desktop: desktop), output: { frames.append($0) })
        addTeardownBlock { await runtime.stop() }
        _ = await runtime.receive(try command("initialize", ["enabledProviders": ["codex"], "codexHome": EngineCodexSourceReport.path(f.home),
                                                              "codexExecutable": EngineCodexSourceReport.path(cli)]))
        return (runtime, frames)
    }

    private func wait(_ condition: () async throws -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let reached = try await TestWait.until(condition)
        XCTAssertTrue(reached, file: file, line: line)
    }
    private func warned(_ frames: HookStatusFrames) -> Bool {
        frames.all().last?.compactWarnings?.contains { $0.kind == .codexHooks } == true
    }
    private func notices(_ frames: HookStatusFrames) -> Int {
        frames.all().flatMap(\.notices).filter { $0.id == "codex:hooks-approval" }.count
    }

    func testMinuteTicksSkipHookChecksAndWakeVerifiesLocallyIncludingRolloutAndSpoolActivity() async throws {
        let f = try EngineHookFixture(self), cli = try f.install(attest: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy/MM/dd"
        let today = formatter.string(from: Date())
        let day = f.home.appendingPathComponent("sessions/" + today)
        let rollout = day.appendingPathComponent("rollout-\(today.replacingOccurrences(of: "/", with: "-"))T10-00-00-019a0000-0000-7000-8000-000000000051.jsonl")
        try EngineHookFixture.write(Data(), rollout)
        let (runtime, frames) = try await start(f, cli: cli)
        try await wait { frames.all().last?.codexHooks?.state == "running" }
        for tick in 1...3 {
            let before = await runtime.codexHookUpdate?.revision ?? 0
            if tick == 2 { try CodexHookFixture.announce([rollout], home: f.home, turn: "fixture") }
            f.clock.advance(60)
            await runtime.maintenanceRefresh()
            let after = await runtime.codexHookUpdate?.revision ?? 0
            XCTAssertEqual(after, before)
        }
        let beforeWake = await runtime.codexHookUpdate?.revision ?? 0
        XCTAssertTrue(f.clock.watching)
        await runtime.prepareForSleep()
        try await wait { !f.clock.watching }
        await runtime.resumeAfterSleep()
        try await wait { (await runtime.codexHookUpdate?.revision ?? 0) > beforeWake }
        XCTAssertTrue(f.clock.watching)
        let woke = await runtime.codexHookUpdate?.revision ?? 0
        f.clock.changed()
        try await wait { (await runtime.codexHookUpdate?.revision ?? 0) > woke }
        XCTAssertEqual(Set(frames.all().compactMap { $0.codexHooks?.state }).subtracting(["settingUp"]), ["running"])
        XCTAssertFalse(warned(frames))
        XCTAssertEqual(f.clientCount, 0)
        XCTAssertEqual(f.helperCount, 0)
        let probes = await f.server.probes
        XCTAssertEqual(probes, 0)
    }

    func testApprovalNoticeRetryAndTrustWatch() async throws {
        let f = try EngineHookFixture(self), cli = try f.install(.legacy)
        await f.server.respond(.pending)
        let (runtime, frames) = try await start(f, cli: cli)
        try await wait { frames.all().last?.codexHooks?.state == "needsApproval" }
        let hooks = try XCTUnwrap(frames.all().last?.codexHooks)
        XCTAssertEqual(hooks.pending, 7)
        XCTAssertEqual(hooks.opensSettings, true)
        XCTAssertFalse(hooks.updateAvailable)
        XCTAssertTrue(warned(frames))
        XCTAssertEqual(notices(frames), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.marker.path))

        f.clock.advance(3600)
        let unchanged = await f.server.calls.map(\.stage)
        XCTAssertEqual(unchanged, [.hooksList], "Elapsed time alone never polls Codex for approval")

        let first = await runtime.codexHookUpdate?.revision ?? 0
        _ = await runtime.receive(try command("retryCodexHooks"))
        try await wait { (await runtime.codexHookUpdate?.revision ?? 0) > first }
        let before = await f.server.calls.count
        XCTAssertEqual(before, 2)
        XCTAssertEqual(notices(frames), 1)
        await f.server.respond(.trusted)
        try EngineHookFixture.config(home: f.home, set: .legacy, trust: "approved")
        f.clock.changed()
        try await wait { frames.all().last?.codexHooks?.state == "running" }
        let stages = await f.server.calls.dropFirst(before).map(\.stage)
        XCTAssertEqual(stages, [.hooksList])
        XCTAssertEqual(f.helperCount, 0)
        XCTAssertNil(frames.all().last?.codexHooks?.opensSettings)
        XCTAssertFalse(warned(frames))
        XCTAssertEqual(notices(frames), 1)
    }

    func testUpdateOffersSevenThenRequestsApprovalForNineAcrossAMaintenanceTick() async throws {
        let f = try EngineHookFixture(self), cli = try f.install(.legacy, attest: true)
        let (runtime, frames) = try await start(f, cli: cli)
        try await wait { frames.all().last?.codexHooks?.updateAvailable == true }
        let wire = try XCTUnwrap(frames.wireHooks())
        XCTAssertEqual(wire["state"] as? String, "running")
        XCTAssertEqual(wire["updateAvailable"] as? Bool, true)
        XCTAssertEqual(wire["hookCount"] as? Int, 7)
        XCTAssertNil(wire["optionalPending"])
        XCTAssertFalse(warned(frames))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.marker.path))

        await f.server.respond(.pending)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        await f.server.holdList(gate.stream)
        _ = await runtime.receive(try command("updateCodexHooks"))
        try await wait { await f.server.calls.last?.stage == .hooksList }
        let beforeTick = f.selectionCount
        await runtime.maintenanceRefresh()
        XCTAssertEqual(f.selectionCount, beforeTick)
        gate.continuation.finish()
        try await wait { frames.all().last?.codexHooks?.pending == 9 }
        let hooks = try XCTUnwrap(frames.all().last?.codexHooks)
        XCTAssertEqual(hooks.state, "needsApproval")
        XCTAssertEqual(hooks.hookCount, 9)
        XCTAssertFalse(hooks.updateAvailable)
        XCTAssertEqual(hooks.opensSettings, true)
        XCTAssertEqual(notices(frames), 1)
        _ = await runtime.receive(try command("updateCodexHooks"))
        XCTAssertEqual(frames.lastError, "codexHooksUnavailable")
        let stages = await f.server.calls.map(\.stage)
        XCTAssertEqual(stages.filter { $0 == .hooksList }.count, 1)
        XCTAssertEqual(stages.filter { $0 == .pluginInstall }.count, 1)
        XCTAssertEqual(f.helperCount, 1)
        await f.server.respond(.trusted)
        try EngineHookFixture.config(home: f.home, set: .full, trust: "all nine approved")
        f.clock.changed()
        try await wait { frames.all().last?.codexHooks?.state == "running" }
        XCTAssertEqual(frames.all().last?.codexHooks?.updateAvailable, false)
    }

    func testFirstTransientIsSettingUpAndLaterTransientKeepsRunning() async throws {
        let f = try EngineHookFixture(self), cli = try f.install()
        await f.server.respond(.disconnect)
        let (runtime, frames) = try await start(f, cli: cli)
        try await wait { await runtime.codexHookUpdate?.status == .checking }
        XCTAssertEqual(frames.all().last?.codexHooks?.state, "settingUp")
        XCTAssertFalse(warned(frames))
        XCTAssertEqual(notices(frames), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.marker.path))
        XCTAssertEqual(f.failures.map(\.attempt), [1, 2, 3])

        await f.server.respond(.trusted)
        _ = await runtime.receive(try command("retryCodexHooks"))
        try await wait { frames.all().last?.codexHooks?.state == "running" }
        let confirmed = await runtime.codexHookUpdate?.revision ?? 0
        await f.server.respond(.disconnect)
        try EngineHookFixture.config(home: f.home, set: .full, trust: "changed trust")
        f.clock.changed()
        try await wait { (await runtime.codexHookUpdate?.revision ?? 0) > confirmed }
        XCTAssertEqual(f.failures.map(\.attempt), [1, 2, 3, 1, 2, 3])
        XCTAssertEqual(frames.all().last?.codexHooks?.state, "running")
        XCTAssertFalse(warned(frames))
        XCTAssertEqual(f.helperCount, 0)
    }

    func testHomeAndCLIChangeCleanUpWithTheOldExecutableAndDisableRemovesTheNewHome() async throws {
        let f = try EngineHookFixture(self), first = try f.install(attest: true)
        let other = f.root.appendingPathComponent("second-home", isDirectory: true)
        let second = try f.install(home: other, attest: true)
        let (runtime, frames) = try await start(f, cli: first)
        try await wait { frames.all().last?.codexHooks?.state == "running" }
        _ = await runtime.receive(try command("configure", ["codexHome": EngineCodexSourceReport.path(other),
                                                             "codexExecutable": EngineCodexSourceReport.path(second)]))
        try await wait {
            let update = await runtime.codexHookUpdate
            return update?.target.home.path == other.path && update?.status == .running
        }
        let old = await f.server.calls
        XCTAssertEqual(old.map(\.stage), [.configRead, .pluginUninstall, .marketplaceRemove])
        XCTAssertTrue(old.allSatisfy { $0.home.path == f.home.path && $0.cli.path == first.path })
        XCTAssertFalse(FileManager.default.fileExists(atPath: WindowsCodexHookLauncher.launcher(home: f.home).path))

        _ = await runtime.receive(try command("configure", ["enabledProviders": [] as [String]]))
        try await wait { await runtime.codexHookUpdate?.status == .off }
        try await wait { !f.clock.watching }
        let removed = await f.server.calls.dropFirst(old.count)
        XCTAssertEqual(removed.map(\.stage), [.configRead, .pluginUninstall, .marketplaceRemove])
        XCTAssertTrue(removed.allSatisfy { $0.home.path == other.path && $0.cli.path == second.path })
        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexHookPlugin.Layout(home: other).root.path))
        XCTAssertEqual(frames.all().last?.codexHooks?.state, "off")
        _ = await runtime.receive(try command("retryCodexHooks"))
        XCTAssertEqual(frames.lastError, "codexHooksUnavailable")
    }

    func testAStaleProgramIsRepairedOnceWithoutReplacingAnApprovedPlugin() async throws {
        let f = try EngineHookFixture(self), cli = try f.install(attest: true)
        let script = CodexHookProgram.script(home: f.home)
        try EngineHookFixture.write(Data("previous release".utf8), script)
        let (runtime, frames) = try await start(f, cli: cli)
        try await wait { frames.all().last?.codexHooks?.state == "running" }
        XCTAssertEqual(try Data(contentsOf: script), EngineHookFixture.program)
        let first = await runtime.codexHookUpdate?.revision ?? 0
        _ = await runtime.receive(try command("codexHookSettingsOpened"))
        try await wait { (await runtime.codexHookUpdate?.revision ?? 0) > first }
        let stages = await f.server.calls.map(\.stage)
        XCTAssertEqual(stages, [.configRead, .hooksList])
        XCTAssertEqual(f.helperCount, 1)
    }

    func testSleepCancelsPendingRPCAndWakeReusesConfirmedHistory() async throws {
        let f = try EngineHookFixture(self), cli = try f.install(attest: true)
        let (runtime, frames) = try await start(f, cli: cli)
        try await wait { frames.all().last?.codexHooks?.state == "running" }
        let first = await runtime.codexHookUpdate?.revision ?? 0
        try EngineHookFixture.config(home: f.home, set: .full, trust: "changed while awake")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        await f.server.holdList(gate.stream)
        _ = await runtime.receive(try command("retryCodexHooks"))
        try await wait { await f.server.calls.count == 1 }
        await runtime.prepareForSleep()
        await f.server.respond(.disconnect)
        await runtime.resumeAfterSleep()
        try await wait { (await runtime.codexHookUpdate?.revision ?? 0) > first }
        XCTAssertEqual(f.failures.map(\.attempt), [1, 2, 3])
        XCTAssertEqual(frames.all().last?.codexHooks?.state, "running")
        XCTAssertEqual(f.helperCount, 0)
    }

    func testUnmanagedAndDemoSnapshotsOmitHookState() async throws {
        let f = try EngineHookFixture(self)
        for demo in [false, true] {
            let frames = HookStatusFrames()
            let runtime = EngineRuntime(demo: demo, dismissalStore: nil, codexHookServices: demo ? f.services(desktop: true) : nil,
                                        output: { frames.append($0) })
            _ = await runtime.receive(try command("initialize", ["enabledProviders": ["codex"], "codexHome": EngineCodexSourceReport.path(f.home)]))
            try await wait { !frames.all().isEmpty }
            XCTAssertNil(try frames.wireHooks())
            await runtime.stop()
        }
        XCTAssertEqual(f.selectionCount, 0)
        XCTAssertEqual(f.helperCount, 0)
    }

    func testMissingCLIAndOldCodexDesktopAction() async throws {
        for desktop in [true, false] {
            let f = try EngineHookFixture(self), cli = try f.install()
            await f.server.respond(.unsupported)
            let (runtime, frames) = try await start(f, cli: cli, desktop: desktop)
            try await wait { frames.all().last?.codexHooks?.state == "needsCodexUpdate" }
            XCTAssertEqual(frames.all().last?.codexHooks?.opensSettings, desktop ? true : nil)
            _ = await runtime.receive(try command("configure", ["codexExecutable": EngineCodexSourceReport.path(f.home.appendingPathComponent("missing.exe"))]))
            try await wait { frames.all().last?.codexHooks?.state == "notInstalled" }
            XCTAssertFalse(warned(frames))
            await runtime.stop()
        }
    }
}
