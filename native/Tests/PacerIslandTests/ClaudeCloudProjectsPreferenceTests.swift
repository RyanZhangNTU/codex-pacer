import XCTest
@testable import PacerIsland

final class ClaudeCloudProjectsPreferenceTests: XCTestCase {
    private let key = IslandModel.showsClaudeCloudProjectsKey

    func testExplicitReleaseValueIsLeftAlone() {
        for stored in [false, true] {
            XCTAssertNil(ClaudeCloudProjectsPreference.initialValue(
                releaseDefaults: [key: stored], previewDefaults: [key: !stored], hasPriorData: { true }))
        }
    }

    func testFreshInstallationDefaultsToOff() {
        XCTAssertEqual(ClaudeCloudProjectsPreference.initialValue(
            releaseDefaults: [:], previewDefaults: [:], hasPriorData: { false }), false)
    }

    func testPriorDefaultsPreserveThePreviouslyEffectiveValue() {
        XCTAssertEqual(ClaudeCloudProjectsPreference.initialValue(
            releaseDefaults: ["migratedNativePreviewPreferences": true], previewDefaults: [key: false], hasPriorData: { false }), true)
        XCTAssertEqual(ClaudeCloudProjectsPreference.initialValue(
            releaseDefaults: [:], previewDefaults: ["codexHome": "/synthetic/codex"], hasPriorData: { false }), true)
        XCTAssertEqual(ClaudeCloudProjectsPreference.initialValue(
            releaseDefaults: [:], previewDefaults: [key: false], hasPriorData: { true }), false)
    }

    func testPriorDataWithoutDefaultsKeepsCloudProjectsOn() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("pacer-cloud-migration-" + UUID().uuidString)
        defer { try? files.removeItem(at: home) }
        let appData = home.appendingPathComponent("Library/Application Support/CodexPacerIsland")
        let codexHome = home.appendingPathComponent(".codex")
        try files.createDirectory(at: codexHome, withIntermediateDirectories: true)
        func priorData() -> Bool {
            ClaudeCloudProjectsPreference.hasPriorData(appData: appData, userHome: home, environment: [:])
        }
        XCTAssertFalse(priorData())
        try files.createDirectory(at: codexHome.appendingPathComponent("pacer"), withIntermediateDirectories: true)
        XCTAssertEqual(ClaudeCloudProjectsPreference.initialValue(
            releaseDefaults: [:], previewDefaults: [:], hasPriorData: priorData), true)
    }
}
