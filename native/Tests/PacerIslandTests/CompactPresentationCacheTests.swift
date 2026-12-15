import XCTest
@testable import PacerCore
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class CompactPresentationCacheTests: XCTestCase {
    private func defaults() throws -> (UserDefaults, String) {
        let suite = testDefaultsName("CompactPresentationCacheTests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: "monitorSSH")
        return (defaults, suite)
    }

    func testAlternatingStatusRequestsKeepSeparateCachedLayoutsAndInvalidateIndependently() async throws {
        let (defaults, suite) = try defaults()
        defer { removeTestDefaults(suite) }
        CompactIslandLayout(leading: [.activity, .status, .tps], trailing: [.quota]).save(to: defaults)
        let model = IslandModel(defaults: defaults,
            installation: .init(codexInstalled: true, claudeInstalled: false, deepseekInstalled: false))
        model.now = Date(timeIntervalSince1970: 1_800_000_000)
        for showsStatus in [true, false, true, false] {
            let output = model.compactPresentation(showsStatus: showsStatus)
            XCTAssertEqual(output.leading.contains("status"), showsStatus)
            XCTAssertEqual(output.component(.status).shown, showsStatus)
        }
        XCTAssertEqual(Set(model.compactPresentationCache.keys), [true, false])
        let shown = try XCTUnwrap(model.compactPresentationCache[true])
        let hidden = try XCTUnwrap(model.compactPresentationCache[false])
        XCTAssertTrue(shown.layout.components.contains(.status))
        XCTAssertFalse(hidden.layout.components.contains(.status))
        XCTAssertEqual(model.compactPresentation(showsStatus: true), shown.output)
        XCTAssertEqual(model.compactPresentationCache[false]?.output, hidden.output)
        var layout = model.compactLayout
        let item = try XCTUnwrap(layout.quotaItems.first)
        layout.quotas[item.rawValue]?.number = .pace
        model.saveCompactConfiguration(layout)
        model.applySettings(sourceChanged: false)
        _ = model.compactPresentation(showsStatus: false)
        XCTAssertEqual(model.compactPresentationCache[false]?.layout.quota(item)?.number, .pace)
        XCTAssertEqual(model.compactPresentationCache[true]?.layout.quota(item)?.number, .remaining)
        _ = model.compactPresentation(showsStatus: true)
        XCTAssertEqual(model.compactPresentationCache[true]?.layout.quota(item)?.number, .pace)
        await model.shutdown()
    }

    func testStatusRequestsHaveSeparateCacheSlotsEvenWhenTheSavedLayoutOmitsStatus() async throws {
        let (defaults, suite) = try defaults()
        defer { removeTestDefaults(suite) }
        CompactIslandLayout.standard.save(to: defaults)
        let model = IslandModel(defaults: defaults,
            installation: .init(codexInstalled: false, claudeInstalled: false, deepseekInstalled: false))
        model.now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = model.compactPresentation(showsStatus: true)
        XCTAssertEqual(model.compactPresentation(showsStatus: false), first)
        XCTAssertEqual(Set(model.compactPresentationCache.keys), [true, false])
        await model.shutdown()
    }

    func testInvalidProjectionAndMissingComponentsHideSafelyThenRecover() async throws {
        let (defaults, suite) = try defaults()
        defer { removeTestDefaults(suite) }
        let model = IslandModel(defaults: defaults,
            installation: .init(codexInstalled: false, claudeInstalled: false, deepseekInstalled: false))
        model.now = Date(timeIntervalSince1970: .infinity)
        XCTAssertEqual(model.compactPresentation(), .empty)
        XCTAssertTrue(model.compactPresentationCache.isEmpty)
        for component in CompactIslandLayout.Component.allCases {
            XCTAssertFalse(model.compactComponent(component).visible)
        }
        model.now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNotEqual(model.compactPresentation(), .empty)
        XCTAssertTrue(model.compactComponent(.activity).visible)
        let cached = try XCTUnwrap(model.compactPresentationCache[true])
        model.compactPresentationCache[true] = (cached.layout, cached.request, .empty)
        XCTAssertFalse(model.compactComponent(.activity).visible)
        model.compactPresentationCache.removeAll()
        XCTAssertTrue(model.compactComponent(.activity).visible)
        await model.shutdown()
    }

    func testSnapshotRefreshesTaskStateAndRateInBothBarModes() async throws {
        let (defaults, suite) = try defaults()
        defer { removeTestDefaults(suite) }
        CompactIslandLayout(leading: [.activity, .status, .tps], trailing: [.quotaLabel, .quota]).save(to: defaults)
        ProviderModules(codexMode: .enabled, claudeMode: .disabled, deepseekMode: .disabled).save(to: defaults)
        let tomorrow = Date().addingTimeInterval(86_400)
        let now = try XCTUnwrap(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: tomorrow))
        let model = IslandModel(demo: true, demoClock: { now }, demoArguments: ["--demo-collapsed"], defaults: defaults)
        let thinking = model.compactBarSnapshot()
        XCTAssertEqual(thinking.output.leading, ["activity", "status", "tps"])
        XCTAssertEqual(thinking.output.component(.status).text, L10n.text("activity.thinking"))
        XCTAssertTrue(thinking.context.rateFresh)
        XCTAssertNotNil(thinking.context.rate)

        model.setDemoStage(.tool)
        let tool = model.compactBarSnapshot()
        XCTAssertEqual(tool.output.component(.status).text, L10n.text("activity.tool_compact"))
        XCTAssertNotEqual(tool.output.component(.tps).text, thinking.output.component(.tps).text)
        XCTAssertEqual(thinking.output.component(.status).text, L10n.text("activity.thinking"))

        model.sideDock = .topLeft
        let strip = model.compactBarSnapshot(showsStatus: false)
        XCTAssertEqual(strip.output.leading, ["activity", "tps"])
        XCTAssertEqual(strip.output.trailing, model.compactLayout.quotaItems.map(\.rawValue))
        XCTAssertEqual(strip.output.component(.tps).stripText, tool.output.component(.tps).stripText)

        model.setDemoStage(.completed)
        let completed = model.compactBarSnapshot(showsStatus: false)
        XCTAssertTrue(completed.hasPendingAttention)
        XCTAssertEqual(completed.activity.ending, .completed(.codex))
        XCTAssertNotEqual(completed.output.component(.tps).stripText, strip.output.component(.tps).stripText)

        model.activities = []
        let idleStrip = model.compactBarSnapshot(showsStatus: false)
        XCTAssertEqual(idleStrip.output.leading, ["activity", "tps"])
        XCTAssertEqual(idleStrip.output.component(.tps).stripText, "000")
        XCTAssertFalse(idleStrip.context.rateFresh)
        model.sideDock = nil
        let idleBar = model.compactBarSnapshot()
        XCTAssertEqual(idleBar.output.leading, ["activity", "status", "tps"])
        XCTAssertEqual(idleBar.output.component(.tps).text, "000")
        XCTAssertEqual(idleBar.output.component(.tps).accessibility, "0 t/s")
        await model.shutdown()
    }

    func testWelcomeModuleChangesDriveTheDefaultUntilTheFirstLayoutEdit() async throws {
        let (defaults, suite) = try defaults()
        defer { removeTestDefaults(suite) }
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults,
            installation: .init(codexInstalled: false, claudeInstalled: false, deepseekInstalled: false))
        XCTAssertNil(defaults.object(forKey: CompactBarConfiguration.defaultsKey))
        XCTAssertTrue(model.compactLayout.quotaItems.isEmpty)
        ProviderModules(codexMode: .disabled, claudeMode: .enabled).save(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertEqual(model.compactLayout, .standard(enabled: [.claude]))
        XCTAssertNil(defaults.object(forKey: CompactBarConfiguration.defaultsKey))
        var edited = model.compactLayout
        edited.hide(.tps)
        model.saveCompactConfiguration(edited)
        ProviderModules(codexMode: .enabled, claudeMode: .enabled).save(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertEqual(model.compactLayout, edited)
        await model.shutdown()
    }

    func testDemoDetectionDoesNotPersistAnAutomaticMigration() async throws {
        let (defaults, suite) = try defaults()
        defer { removeTestDefaults(suite) }
        CompactIslandLayout.standard.save(to: defaults)
        let demo = IslandModel(demo: true, demoArguments: ["--demo"], defaults: defaults)
        demo.applySettings(sourceChanged: false)
        XCTAssertNil(defaults.object(forKey: CompactBarConfiguration.defaultsKey))
        await demo.shutdown()
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults,
            installation: .init(codexInstalled: false, claudeInstalled: true, deepseekInstalled: false))
        XCTAssertEqual(model.compactLayout.quotas.values.flatMap(\.services).map(\.provider), [.claude])
        XCTAssertNotNil(defaults.data(forKey: CompactBarConfiguration.defaultsKey))
        await model.shutdown()
    }

    func testLoadingAFutureQuotaLeavesOriginalBytesUntilAnEdit() async throws {
        let (defaults, suite) = try defaults()
        defer { removeTestDefaults(suite) }
        var layout = CompactBarConfiguration.standard(enabled: [.claude])
        layout.hide(.activity)
        let expected = layout
        _ = try XCTUnwrap(layout.addQuota(enabled: [.codex]))
        let saved = Data(layout.json.replacingOccurrences(of: #""codex""#, with: #""future-service""#).utf8)
        defaults.set(saved, forKey: CompactBarConfiguration.defaultsKey)
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertEqual(model.compactLayout, expected)
        XCTAssertEqual(defaults.data(forKey: CompactBarConfiguration.defaultsKey), saved)
        await model.shutdown()
    }

    func testMigrationRestoresTheOffServicesSelectedPeriodWhenEnabled() async throws {
        let (defaults, suite) = try defaults()
        defer { removeTestDefaults(suite) }
        defaults.set("codex", forKey: "quotaRingOuter")
        defaults.set("claude", forKey: "quotaRingInner")
        defaults.set("5h", forKey: "claudeQuotaWindowID")
        ProviderModules(codexMode: .enabled, claudeMode: .disabled).save(to: defaults)
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults,
            installation: .init(codexInstalled: false, claudeInstalled: false, deepseekInstalled: false))
        let item = try XCTUnwrap(model.compactLayout.quotaItems.first)
        XCTAssertEqual(model.compactLayout.quota(item)?.second, .init(.claude, period: .fiveHour))
        let saved = try XCTUnwrap(defaults.data(forKey: CompactBarConfiguration.defaultsKey))
        ProviderModules(codexMode: .enabled, claudeMode: .enabled).save(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertEqual(model.compactPresentation().item(item.rawValue)?.quota?.rings.map(\.window), ["7d", "5h"])
        XCTAssertEqual(defaults.data(forKey: CompactBarConfiguration.defaultsKey), saved)
        await model.shutdown()
    }

    func testFirstLaunchMigratesOnceAndPreservesReleasedSettingsThroughEdits() async throws {
        let (defaults, suite) = try defaults()
        defer { removeTestDefaults(suite) }
        let originalLayout = CompactIslandLayout(leading: [.tps], trailing: [.quotaGauge, .quota, .timeRemaining])
        originalLayout.save(to: defaults)
        var choices = CompactComponentOptions()
        choices.paceTick = false; choices.lowColor = false; choices.timeStyle = .countdown; choices.ringDim = false
        choices.save(to: defaults)
        ProviderModules(codexMode: .enabled, claudeMode: .disabled, deepseekMode: .disabled).save(to: defaults)
        defaults.set("future", forKey: "compactSingleTask")
        defaults.set("pace", forKey: "compactMetric")
        defaults.set("codex", forKey: "quotaRingOuter")
        defaults.set("none", forKey: "quotaRingInner")
        defaults.set("5h", forKey: "quotaWindowID")
        defaults.set("7d", forKey: "claudeQuotaWindowID")
        defaults.set("auto", forKey: "antigravityQuotaWindowID")
        let legacyKeys = [CompactIslandLayout.defaultsKey, CompactComponentOptions.defaultsKey,
            "compactSingleTask", "compactMetric", "quotaRingOuter", "quotaRingInner", "quotaWindowID", "claudeQuotaWindowID", "antigravityQuotaWindowID"]
        let before = legacyKeys.map { defaults.object(forKey: $0) as? NSObject }
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults,
            installation: .init(codexInstalled: true, claudeInstalled: false, deepseekInstalled: false))
        let item = try XCTUnwrap(model.compactLayout.quotaItems.first)
        XCTAssertEqual(model.compactLayout.quota(item), .init(first: .init(.codex, period: .fiveHour),
            show: .ringAndNumber, number: .pace, numberFrom: .first))
        XCTAssertEqual(model.compactLayout.singleTask, .stage)
        XCTAssertEqual(model.compactLayout.shared, .init(paceTick: false, lowColor: false))
        XCTAssertNotNil(defaults.data(forKey: CompactBarConfiguration.defaultsKey))
        var layout = model.compactLayout
        layout.hide(item)
        model.saveCompactConfiguration(layout)
        model.applySettings(sourceChanged: false)
        XCTAssertEqual(model.compactLayout, layout)
        XCTAssertEqual(legacyKeys.map { defaults.object(forKey: $0) as? NSObject }, before)
        XCTAssertEqual(CompactIslandLayout.load(from: defaults), originalLayout)

        let relaunched = IslandModel(demo: true, demoArguments: nil, defaults: defaults)
        XCTAssertTrue(relaunched.compactLayout.quotaItems.isEmpty)
        XCTAssertEqual(relaunched.compactLayout, layout)
        await relaunched.shutdown()
        await model.shutdown()
    }
}
