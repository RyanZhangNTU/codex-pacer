import SwiftUI
import XCTest
import PacerCore
@testable import PacerIsland

@MainActor final class GrokBuildDemoTests: XCTestCase {
    func testAutomaticDemoShowsChildrenAndProgress() async throws {
        let model = makeIslandModel(demo: true, demoArguments: ["--demo-grok-build"])
        model.start()
        XCTAssertTrue(model.isModuleEnabled(.grokBuild))
        XCTAssertNil(model.defaults.object(forKey: "providerModule.grok-build"))
        model.setDemoStage(.tool)
        let tasks = model.activities.filter { $0.provider == .grokBuild }
        XCTAssertEqual(tasks.count, 2)
        XCTAssertTrue(tasks.contains { $0.parentThreadID == "demo-grok-build" })
        XCTAssertEqual(model.progressGuide(.grokBuild)?.stage, .newConversation)
        model.setDemoStage(.responding)
        XCTAssertEqual(model.activities.first { $0.threadID == "demo-grok-build" }?.currentProgress?.percent, 65)
        XCTAssertEqual(model.progressGuide(.grokBuild)?.stage, .ready)
        model.setDemoStage(.completed)
        XCTAssertEqual(model.activities.first { $0.threadID == "demo-grok-build" }?.phase, .completed)
        XCTAssertNil(model.providerQuota(.grokBuild))
        XCTAssertEqual(HelpTab.grokBuild.title, "Grok Build")
        var modules = ProviderModules.load(from: model.defaults)
        modules.setMode(.disabled, for: .grokBuild); modules.save(to: model.defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertFalse(model.activities.contains { $0.provider == .grokBuild })
        await model.shutdown()
    }
}
