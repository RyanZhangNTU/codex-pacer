import AppKit
import SwiftUI
import XCTest
import PacerCore
import PacerTestSupport
@testable import PacerIsland

@MainActor final class ZCodeDemoTests: XCTestCase {
    func testDemoShowsApprovalProgressAndQuotaWindowsWithoutEnablingLiveCollection() async throws {
        let domain = testDefaultsName("zcode-demo"), defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let model = makeIslandModel(demo: true, demoArguments: ["--demo-zcode"], defaults: defaults)
        defer { removeTestDefaults(domain) }
        model.start()
        model.setDemoStage(.tool)
        XCTAssertTrue(model.isModuleEnabled(.zcode))
        XCTAssertEqual(model.activities.first { $0.provider == .zcode }?.phase, .waitingForInput)
        XCTAssertEqual(model.progressGuide(.zcode)?.stage, .allowTool)
        let view = QuotaDashboardView(model: model, providers: [.zcode]).frame(width: 390)
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        let window = NSWindow(contentRect: .init(origin: .init(x: -20000, y: 0), size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(size.height, 40)
        XCTAssertEqual(model.providerQuota(.zcode)?.windows.map(\.usedPercent), [28, 32, 47])
        model.setDemoStage(.responding)
        XCTAssertEqual(model.activities.first { $0.provider == .zcode }?.currentProgress?.percent, 65)
        XCTAssertEqual(model.progressGuide(.zcode)?.stage, .ready)
        model.setDemoStage(.completed)
        XCTAssertEqual(model.activities.first { $0.provider == .zcode }?.phase, .completed)
        XCTAssertNil(defaults.object(forKey: "providerModule.zcode"))

        var modules = ProviderModules.load(from: defaults)
        modules.setMode(.disabled, for: .zcode)
        modules.save(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertFalse(model.isModuleEnabled(.zcode))
        XCTAssertFalse(model.activities.contains { $0.provider == .zcode })
        await model.shutdown()
    }
}
