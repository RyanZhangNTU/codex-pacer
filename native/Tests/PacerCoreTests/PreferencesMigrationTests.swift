import Foundation
import XCTest
@testable import PacerCore

final class PreferencesMigrationTests: XCTestCase {
    func testMacLaunchResolvesOnlyMissingModesAndKeepsTheChoiceAcrossLaunches() throws {
        func check(_ saved: [String: Any] = [:], preview: [String: Any] = [:], priorData: Bool = false,
                   expected: IslandDisplayMode, file: StaticString = #filePath, line: UInt = #line) throws {
            let name = testDefaultsName("pacer-mode-migration")
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { removeTestDefaults(name) }
            for (key, value) in saved { defaults.set(value, forKey: key) }
            PreferencesMigration.prepareMacLaunch(defaults: defaults, saved: saved, preview: preview, hasPriorData: priorData)
            XCTAssertEqual(defaults.string(forKey: "islandDisplayMode"), expected.rawValue, file: file, line: line)
            let fresh = saved.isEmpty && preview.isEmpty && !priorData
            XCTAssertEqual(TaskAlertSoundPreferences.enabled(in: defaults), fresh, "Only a new install starts with the sound on",
                           file: file, line: line)
            XCTAssertEqual(defaults.object(forKey: "islandAlertPopups") as? Bool, fresh ? true : nil, file: file, line: line)
            WelcomeGuide.markShown(defaults: defaults)
            WhatsNew.markSeen("4.11.0", defaults: defaults)
            PreferencesMigration.prepareMacLaunch(defaults: defaults, saved: defaults.persistentDomain(forName: name) ?? [:],
                                                  preview: [:], hasPriorData: true)
            XCTAssertEqual(IslandDisplayMode.load(from: defaults), expected, file: file, line: line)
        }
        try check(expected: .menuBar)
        try check([WhatsNew.defaultsKey: "4.10.0"], expected: .automatic)
        try check([WelcomeGuide.defaultsKey: 3], expected: .automatic)
        try check(["migratedNativePreviewPreferences": true], expected: .automatic)
        try check(["systemNotifications": false], expected: .automatic)
        try check(priorData: true, expected: .automatic)
        try check(preview: ["compactMetric": "pace"], expected: .automatic)
        try check(preview: ["floatingIsland": true], expected: .floating)
        try check(["floatingIsland": true], expected: .floating)
        for mode in IslandDisplayMode.allCases {
            try check(["islandDisplayMode": mode.rawValue], preview: ["islandDisplayMode": "notch"], expected: mode)
        }
    }

    func testMigrationPreservesUserChoicesWithoutImportingUnrelatedDataOrOverwritingProduction() throws {
        let name = testDefaultsName("pacer-migration-test")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { removeTestDefaults(name) }
        defaults.set(false, forKey: "showInFullscreen")
        PreferencesMigration.migrate(to: defaults, from: [
            "showInFullscreen": true, "compactMetric": "pace", "islandDisplayMode": "notch",
            "completedRetentionMinutes": 0, "codexHome": "/fixture/.codex", "unrelated": "private"
        ])
        XCTAssertFalse(defaults.bool(forKey: "showInFullscreen"))
        XCTAssertEqual(defaults.string(forKey: "compactMetric"), "pace")
        XCTAssertEqual(defaults.string(forKey: "islandDisplayMode"), "notch")
        XCTAssertEqual(defaults.integer(forKey: "completedRetentionMinutes"), 0)
        XCTAssertEqual(defaults.string(forKey: "codexHome"), "/fixture/.codex")
        XCTAssertNil(defaults.object(forKey: "unrelated"))
        defaults.removeObject(forKey: "codexHome")
        PreferencesMigration.migrate(to: defaults, from: ["codexHome": "/fixture/.codex"])
        XCTAssertNil(defaults.object(forKey: "codexHome"))
    }
}
