import AppKit
import os
import PacerCore
import PacerMacSupport
import PacerTestSupport
import SwiftUI
import XCTest
@testable import PacerIsland

@MainActor
final class AntigravityBackgroundQuotaTests: XCTestCase {
    private func model(demo: Bool = false, demoArguments: [String]? = nil, enabled: Bool = true) throws -> (IslandModel, URL) {
        let name = testDefaultsName("background-quota")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = URL(fileURLWithPath: name).deletingLastPathComponent()
        defaults.set(false, forKey: "monitorSSH")
        defaults.set(["antigravity": root.appendingPathComponent("activity").path], forKey: IslandModel.harnessHomesKey)
        var modules = ProviderModules()
        modules.setMode(enabled ? .enabled : .disabled, for: .antigravity)
        modules.save(to: defaults)
        let model = IslandModel(demo: demo, demoArguments: demoArguments, defaults: defaults, installation: .init(installed: []),
                                historyDirectory: root, antigravityAppSettings: .init(directory: root))
        addTeardownBlock {
            await model.shutdown()
            removeTestDefaults(name)
        }
        return (model, root)
    }

    private struct Coordinator: LocalHarnessQuotaCoordinator {
        func invalidateSource() {}
        func flush() async {}
        func refresh(expanded: Bool, force: Bool) async {}
    }

    func testHubLossAndReplacementKeepOnlyTheReadingUntilTheNewServerAnswers() async throws {
        let (model, home) = try model(demo: true)
        let codex = try XCTUnwrap(model.fullQuota(.codex)), claude = try XCTUnwrap(model.fullQuota(.claude))
        func bind() async throws -> LocalQuotaOutput {
            let output = OSAllocatedUnfairLock<LocalQuotaOutput?>(initialState: nil)
            await model.bindLocalQuota(.antigravity, factory: { _, _, _, receive in
                output.withLock { $0 = receive }
                return Coordinator()
            }, home: home, version: 0)
            return try XCTUnwrap(output.withLock { $0 })
        }
        let first = try await bind()
        let captured = Date().addingTimeInterval(-601)
        var reading = DemoScenario.antigravityQuota(at: captured)
        reading.refreshing = true; reading.error = "offline"; reading.warning = "warning"
        await first(reading, [])
        model.updateMeasuredContentHeight(420)
        var layoutCount = 0
        model.onLayoutChange = { layoutCount += 1 }
        await first(reading, [])
        XCTAssertEqual(layoutCount, 1, "Even an unchanged local callback requests layout")
        XCTAssertEqual(model.providerHistoryWarning(.antigravity), reading.warning)
        XCTAssertEqual(model.providerQuotaError(.antigravity), reading.error)
        await model.bindLocalQuota(.antigravity, factory: nil, home: home, version: 0)
        XCTAssertEqual(layoutCount, 2)
        XCTAssertEqual(model.fullQuota(.antigravity), reading.snapshot)
        XCTAssertEqual(model.providerHistory(.antigravity), reading.history)
        XCTAssertFalse(model.providerRefreshing(.antigravity))
        XCTAssertNil(model.providerHistoryWarning(.antigravity))
        XCTAssertNil(model.providerQuotaError(.antigravity))
        await first(.init(), [])
        XCTAssertEqual(model.fullQuota(.antigravity), reading.snapshot, "The retired server cannot publish")
        XCTAssertEqual(layoutCount, 2)

        let next = try await bind()
        XCTAssertEqual(layoutCount, 3, "Retaining the same reading again still requests layout")
        model.onLayoutChange = nil
        var loading = LocalHarnessQuotaState()
        loading.refreshing = true; loading.lastAttempt = Date()
        await next(loading, [])
        XCTAssertTrue(model.providerRefreshing(.antigravity))
        XCTAssertEqual(model.fullQuota(.antigravity), reading.snapshot)
        XCTAssertEqual(model.providerHistory(.antigravity), reading.history)
        let updated = DemoScenario.antigravityQuota(at: Date())
        await next(updated, [])
        XCTAssertEqual(model.fullQuota(.antigravity), updated.snapshot)
        // Core emits an empty state on a live account change, including sign-out.
        await next(.init(), [])
        XCTAssertNil(model.fullQuota(.antigravity))
        XCTAssertTrue(model.providerHistory(.antigravity).cycles.isEmpty)
        await next(loading, [])
        XCTAssertNil(model.fullQuota(.antigravity), "The previous account cannot come back while loading")

        // An account switch during the replacement's very first read also clears the fallback.
        await next(updated, [])
        let replacement = try await bind()
        await replacement(loading, [])
        await replacement(.init(), [])
        XCTAssertNil(model.fullQuota(.antigravity))
        await replacement(updated, [])
        let failing = try await bind()
        var error = LocalHarnessQuotaState()
        error.error = "unavailable"
        await failing(error, [])
        XCTAssertNil(model.fullQuota(.antigravity))
        XCTAssertEqual(model.providerQuotaError(.antigravity), error.error)
        await failing(loading, [])
        XCTAssertNil(model.fullQuota(.antigravity))
        XCTAssertEqual(model.fullQuota(.codex), codex)
        XCTAssertEqual(model.fullQuota(.claude), claude)
    }

    func testStartupWithoutHubRestoresOnlyAntigravityAndShowsItsDelay() async throws {
        let (model, root) = try model()
        let home = try XCTUnwrap(model.localHarnessHome(.antigravity))
        let saved = DemoScenario.antigravityQuota(at: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 601))
        let snapshot = try XCTUnwrap(saved.snapshot)
        let store = QuotaHistoryStore(directory: root.appendingPathComponent("Antigravity"))
        let wrote = await store.save(home: home, snapshot: snapshot, history: saved.history)
        XCTAssertTrue(wrote)

        model.desktopApplicationResolver = { _ in nil }
        model.start()
        await model.ownedWork.task(.init(.activity, provider: .antigravity, identifier: "local-harness"))?.value
        XCTAssertEqual(model.fullQuota(.antigravity), snapshot)
        XCTAssertEqual(model.providerHistory(.antigravity), saved.history)
        XCTAssertNil(model.providerQuotaError(.antigravity))
        let delay = try XCTUnwrap(model.warningItems(warnings: [.quotaDelay]).first { $0.kind == .quotaDelay })
        XCTAssertEqual(delay.affectedProviders, ["antigravity"])
        XCTAssertFalse(delay.solid)
        for provider in model.supportedModules where provider != .antigravity {
            XCTAssertNil(model.fullQuota(provider))
        }
    }

    func testGuideFollowsExplicitFalseAndAtomicReplacements() async throws {
        let (model, root) = try model()
        let file = root.appendingPathComponent(AntigravityAppSettings.filename)
        model.desktopApplicationResolver = { _ in root }
        func refresh(_ target: IslandModel) async {
            target.refreshDesktopApplications()
            await target.ownedWork.task(.init(.applications))?.value
            await target.ownedWork.task(.init(.maintenance, provider: .antigravity, identifier: "background-setting"))?.value
        }

        await refresh(model)
        XCTAssertFalse(model.showsAntigravityBackgroundGuide, "The Mac default keeps Antigravity running")
        for (json, off) in [(#"{"runInBackground":"false"}"#, true), (#"{"runInBackground":"true"}"#, false),
                            (#"{"runInBackground":false}"#, false), (#"{"runInBackground":"unknown"}"#, false),
                            ("{}", false), ("{", false), (#"{"runInBackground":"false"}"#, true)] {
            try Data(json.utf8).write(to: file, options: .atomic)
            await refresh(model)
            XCTAssertEqual(model.showsAntigravityBackgroundGuide, off, json)
        }
        try await checkGuideRow(model)
        model.desktopApplicationResolver = { _ in nil }
        await refresh(model)
        XCTAssertFalse(model.showsAntigravityBackgroundGuide, "A leftover settings file is not an installed app")
        let (disabled, otherRoot) = try self.model(enabled: false)
        try Data(#"{"runInBackground":"false"}"#.utf8).write(to: otherRoot.appendingPathComponent(AntigravityAppSettings.filename))
        disabled.desktopApplicationResolver = { _ in otherRoot }
        await refresh(disabled)
        XCTAssertFalse(disabled.showsAntigravityBackgroundGuide)
        try FileManager.default.removeItem(at: file)
        model.desktopApplicationResolver = { _ in root }
        await refresh(model)
        XCTAssertFalse(model.showsAntigravityBackgroundGuide)
    }

    func testUsageRowReplacesPercentageAtWeeklyReset() async throws {
        let (model, _) = try model(demo: true, demoArguments: ["--demo-antigravity"])
        let week = try XCTUnwrap(model.providerWindow(.antigravity, period: .weekly))
        let reset = try XCTUnwrap(week.resetsAt)
        let remaining = L10n.text("harness.weekly_remaining", Int(try XCTUnwrap(week.remainingPercent).rounded()))
        model.redrawClock(reset.addingTimeInterval(-1))
        let window = try settingsWindow(model)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        let visible = try await TestWait.until { element(remaining, in: host) != nil }
        XCTAssertTrue(visible)
        model.redrawClock(reset)
        let expired = try await TestWait.until { element(L10n.text("quota.expired"), in: host) != nil }
        XCTAssertTrue(expired)
        XCTAssertNil(element(remaining, in: host))
    }

    private func settingsWindow(_ model: IslandModel) throws -> NSWindow {
        let descriptor = try XCTUnwrap(model.localHarnessDescriptors.first { $0.id == .antigravity })
        let sections = SettingsHarnessSections(model: model, descriptor: descriptor, showsProgress: .constant(false),
                                              showsTurnCredits: .constant(false), dataFolder: .constant(""), commitDataFolder: {})
        let host = NSHostingView(rootView: sections.frame(width: 440).fixedSize(horizontal: false, vertical: true)
            .environment(\.accessibilityEnabled, true))
        let frame = NSRect(origin: NSPoint(x: -20000, y: -20000), size: host.fittingSize)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        return window
    }

    private func element(_ text: String, in node: AnyObject) -> AnyObject? {
        if node.accessibilityLabel?() == text { return node }
        if node.accessibilityRole?() == .staticText {
            let value: String? = node.accessibilityValue?()
            if value == text { return node }
        }
        for child in node.accessibilityChildren?() ?? [] {
            if let match = element(text, in: child as AnyObject) { return match }
        }
        return nil
    }

    private func checkGuideRow(_ model: IslandModel) async throws {
        let window = try settingsWindow(model)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        let title = L10n.text("antigravity.background.title")
        let info = L10n.text("antigravity.background.info")
        let steps = L10n.text("antigravity.background.steps", "⌘,")
        let visible = try await TestWait.until { element(steps, in: host) != nil }
        XCTAssertTrue(visible)
        XCTAssertNotNil(element(L10n.text("antigravity.background.off"), in: host))
        XCTAssertNil(element(info, in: host))
        let button = try XCTUnwrap(element(L10n.text("main.info", title), in: host))
        XCTAssertEqual(button.accessibilityPerformPress?(), true)
        let explained = try await TestWait.until { element(info, in: host) != nil }
        XCTAssertTrue(explained)
    }
}
