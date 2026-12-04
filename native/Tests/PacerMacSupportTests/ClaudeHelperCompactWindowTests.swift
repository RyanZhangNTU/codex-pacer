import XCTest
@testable import PacerCore

/// The SSH helper forwards where Claude auto-compacts: the hook's window
/// descriptor and whether a transcript compaction was a live automatic one.
final class ClaudeHelperCompactWindowTests: XCTestCase {
    func testHelperKeepsOnlyWindowSizesAndLiveAutomaticCompactions() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-helper-window-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let helper = folder.appendingPathComponent("claude_activity.py"), driver = folder.appendingPathComponent("driver.py")
        try Data(ClaudeActivityProbe.script.utf8).write(to: helper)
        try Data(Self.driver.utf8).write(to: driver)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env"); process.arguments = ["python3", "-I", driver.path, helper.path]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(result["metadata"] as? NSDictionary, ["off": true, "env": 350_000, "default": "auto", "models": ["claude-opus-5-5": 250_000]])
        XCTAssertEqual(result["others"] as? [Bool], [false, false], "Only main-thread metadata carries the window")
        XCTAssertEqual(result["auto"] as? [Bool], [true, false, false], "Precomputed and manual compactions are not live automatic ones")
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("PRIVATE"))
    }

    private static let driver = #"""
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location('helper', sys.argv[1])
helper = importlib.util.module_from_spec(spec); spec.loader.exec_module(helper)
session = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
row = {'kind': 'metadata', 'origin': 'hook', 'sessionId': session, 'at': 1.0, 'pct': 1, 'extra': 'PRIVATE',
       'compactWindow': {'off': True, 'env': 350000, 'default': 'auto', 'no1m': 1, 'note': 'PRIVATE',
                         'models': {'claude-opus-5-5': 250000, 'claude-haiku-5-5': 99999, 'PRIVATE': '200k'}}}
def window(value): return [r.get('compactWindow') for r in helper.sanitized(json.dumps(value))]
others = [bool(window(dict(row, kind='prompt'))[0]), bool(window(dict(row, parentId=session))[0])]
auto = []
for counts in [{'trigger': 'auto', 'preTokens': 367000, 'postTokens': 20000},
               {'trigger': 'auto', 'precomputed': True, 'preTokens': 250000, 'postTokens': 20000},
               {'trigger': 'manual', 'preTokens': 150000, 'postTokens': 20000}]:
    rows = helper.transcript_record({'type': 'system', 'subtype': 'compact_boundary', 'sessionId': session,
        'timestamp': '2026-12-02T10:00:00.000Z', 'compactMetadata': counts}, session)
    auto += [r.get('autoCompact') is True for r in rows if isinstance(r, dict) and r.get('kind') == 'compactBoundary']
print(json.dumps({'metadata': window(row)[0], 'others': others, 'auto': auto}))
"""#
}
