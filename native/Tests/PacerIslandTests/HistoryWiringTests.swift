import XCTest
import PacerCore
@testable import PacerIsland

@MainActor
final class HistoryWiringTests: XCTestCase {
    func testDemoNeverOpensARealHistoryStore() async {
        let model = IslandModel(demo: true, demoArguments: nil)
        XCTAssertNil(model.historyRecorder)
        XCTAssertNil(model.historyLookup)
        for provider in AgentProvider.allCases { XCTAssertNil(model.historySource(provider)) }
        await model.shutdown()
    }
}
