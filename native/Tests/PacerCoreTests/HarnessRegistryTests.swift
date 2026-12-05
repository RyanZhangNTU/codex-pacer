import XCTest
@testable import PacerCore

final class HarnessRegistryTests: XCTestCase {
    func testGrokBuildIsAutomaticAndOffersOnlyVerifiedCapabilities() throws {
        let id = try XCTUnwrap(AgentProvider(rawValue: "grok-build"))
        let descriptor = try XCTUnwrap(HarnessRegistry.descriptor(for: id))
        XCTAssertEqual(id, .grokBuild)
        XCTAssertEqual(descriptor.name, "Grok Build")
        XCTAssertEqual(descriptor.defaultMode, .automatic)
        XCTAssertNil(descriptor.balance)
        XCTAssertFalse(descriptor.hasRateDisplay)
        XCTAssertTrue(descriptor.hasTaskProgress)
        XCTAssertTrue(descriptor.progressConnector)
        XCTAssertEqual(HarnessRegistry.descriptors.filter { $0.brand.dark == descriptor.brand.dark }.count, 1)
        XCTAssertTrue(id.opensApplicationForTasks)
    }
}
