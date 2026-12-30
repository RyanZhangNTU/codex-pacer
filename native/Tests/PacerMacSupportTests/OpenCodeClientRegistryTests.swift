import Foundation
import XCTest
@testable import PacerCore
@testable import PacerMacSupport

final class OpenCodeClientRegistryTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("opencode-clients-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("pacer/opencode/clients"), withIntermediateDirectories: true)
        return root
    }

    private func write(_ root: URL, name: String, _ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        try data.write(to: root.appendingPathComponent("pacer/opencode/clients/" + name))
    }

    func testLiveTUIProcessMapsItsActiveAndOpenTabs() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        try write(root, name: "tui-\(getpid()).json", [
            "v": 1, "pid": Int(getpid()), "ppid": Int(getppid()), "active": "ses_active", "sessions": ["ses_active", "ses_tab"],
            "updatedAt": now.timeIntervalSince1970 * 1000,
        ])
        let holders = MacOpenCodeClientRegistry.holders(sessions: ["ses_active", "ses_tab", "ses_other"], openCodeHome: root, now: now)
        XCTAssertEqual(holders["ses_active"], getpid())
        XCTAssertEqual(holders["ses_tab"], getpid())
        XCTAssertNil(holders["ses_other"])
    }

    func testStaleDeadAndMalformedClientFilesAreIgnored() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(), ms = now.timeIntervalSince1970 * 1000
        try write(root, name: "tui-stale.json", ["pid": Int(getpid()), "active": "ses_stale", "sessions": ["ses_stale"], "updatedAt": ms - 10_000])
        try write(root, name: "tui-dead.json", ["pid": 0x7ffffffe, "active": "ses_dead", "sessions": ["ses_dead"], "updatedAt": ms])
        try write(root, name: "tui-future.json", ["pid": Int(getpid()), "active": "ses_future", "sessions": ["ses_future"], "updatedAt": ms + 60_000])
        try Data("not json".utf8).write(to: root.appendingPathComponent("pacer/opencode/clients/tui-bad.json"))
        XCTAssertTrue(MacOpenCodeClientRegistry.holders(sessions: ["ses_stale", "ses_dead", "ses_future"], openCodeHome: root, now: now).isEmpty)
    }

    func testOpenCodeDeepLinkIsAcceptedOnlyForSessionIDs() {
        XCTAssertTrue(OpenCodeHarness.isValidSessionID("ses_d3e2c58eaffdQPnqnTspYfQReW"))
        XCTAssertEqual(OpenCodeHarness.conversationURL(for: "ses_d3e2c58eaffdQPnqnTspYfQReW")?.absoluteString,
                       "opencode://session/ses_d3e2c58eaffdQPnqnTspYfQReW")
        XCTAssertNil(OpenCodeHarness.conversationURL(for: "../other"))
    }
}
