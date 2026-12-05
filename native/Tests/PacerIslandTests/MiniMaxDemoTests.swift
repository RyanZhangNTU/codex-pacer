import AppKit
import SwiftUI
import XCTest
import PacerCore
import PacerTestSupport
@testable import PacerIsland

@MainActor final class MiniMaxDemoTests: XCTestCase {
    func testDemoShowsApprovalProgressAndQuotaWindowsWithoutEnablingLiveCollection() async throws {
        let domain = testDefaultsName("minimax-code-demo"), defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let model = makeIslandModel(demo: true, demoArguments: ["--demo-minimax-code"], defaults: defaults)
        defer { removeTestDefaults(domain) }
        model.start()
        model.setDemoStage(.tool)
        XCTAssertTrue(model.isModuleEnabled(.miniMax))
        XCTAssertEqual(model.activities.first { $0.provider == .miniMax }?.phase, .waitingForInput)
        XCTAssertEqual(model.progressGuide(.miniMax)?.stage, .allowTool)
        let view = QuotaDashboardView(model: model, providers: [.miniMax]).frame(width: 390)
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        let window = NSWindow(contentRect: .init(origin: .init(x: -20000, y: 0), size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(size.height, 40)
        XCTAssertEqual(model.providerQuota(.miniMax)?.windows.map(\.usedPercent), [28, 32])
        model.setDemoStage(.responding)
        XCTAssertEqual(model.activities.first { $0.provider == .miniMax }?.currentProgress?.percent, 65)
        XCTAssertEqual(model.activities.first { $0.provider == .miniMax }?.outputEstimate(at: model.now)?.value, 30)
        XCTAssertEqual(model.progressGuide(.miniMax)?.stage, .ready)
        model.setDemoStage(.completed)
        XCTAssertEqual(model.activities.first { $0.provider == .miniMax }?.phase, .completed)
        XCTAssertNil(defaults.object(forKey: "providerModule.minimax-code"))

        var modules = ProviderModules.load(from: defaults)
        modules.setMode(.disabled, for: .miniMax)
        modules.save(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertFalse(model.isModuleEnabled(.miniMax))
        XCTAssertFalse(model.activities.contains { $0.provider == .miniMax })
        await model.shutdown()
    }
}
