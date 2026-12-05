import AppKit
import SwiftUI
import XCTest
import PacerCore
import PacerTestSupport
@testable import PacerIsland

@MainActor final class KimiDemoTests: XCTestCase {
    func testDemoShowsApprovalProgressAndBothQuotaBarsWithoutEnablingLiveCollection() async throws {
        let domain = testDefaultsName("kimi-demo"), defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let model = IslandModel(demo: true, demoArguments: ["--demo-kimi-code"], defaults: defaults)
        defer { removeTestDefaults(domain) }
        model.start()
        model.setDemoStage(.tool)
        XCTAssertTrue(model.isModuleEnabled(.kimiCode))
        XCTAssertEqual(model.activities.first { $0.provider == .kimiCode }?.phase, .waitingForInput)
        XCTAssertEqual(model.progressGuide(.kimiCode)?.stage, .allowTool)
        let view = QuotaDashboardView(model: model, providers: [.kimiCode]).frame(width: 390)
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        let window = NSWindow(contentRect: .init(origin: .init(x: -20000, y: 0), size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(size.height, 40)
        XCTAssertEqual(model.providerQuota(.kimiCode)?.windows.map(\.usedPercent), [28, 47])
        model.setDemoStage(.responding)
        XCTAssertEqual(model.activities.first { $0.provider == .kimiCode }?.currentProgress?.percent, 65)
        XCTAssertEqual(model.progressGuide(.kimiCode)?.stage, .ready)
        model.setDemoStage(.completed)
        XCTAssertEqual(model.activities.first { $0.provider == .kimiCode }?.phase, .completed)
        XCTAssertNil(defaults.object(forKey: "providerModule.kimi-code"))

        var modules = ProviderModules.load(from: defaults)
        modules.setMode(.disabled, for: .kimiCode)
        modules.save(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertFalse(model.isModuleEnabled(.kimiCode))
        XCTAssertFalse(model.activities.contains { $0.provider == .kimiCode })
        await model.shutdown()
    }
}
