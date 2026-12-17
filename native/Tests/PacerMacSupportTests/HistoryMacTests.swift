import XCTest
@testable import PacerCore
@testable import PacerMacSupport

final class HistoryMacTests: XCTestCase {
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    func testPrivateAtomicReplacementAndLinkRefusal() throws {
        let root = try folder(), files = MacHistoryStorage(root: root)
        try files.prepare()
        let directory = root.appendingPathComponent("History")
        try files.replace("day", with: Data([1,2])); try files.replace("day", with: Data([3]))
        XCTAssertEqual(try files.read("day"), Data([3]))
        func mode(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        XCTAssertEqual(try mode(directory), 0o700)
        XCTAssertEqual(try mode(directory.appendingPathComponent("day")), 0o600)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("unsafe"), withDestinationURL: directory.appendingPathComponent("day"))
        XCTAssertThrowsError(try files.read("unsafe")); XCTAssertThrowsError(try files.replace("unsafe", with: Data()))
        XCTAssertThrowsError(try files.remove("unsafe")); XCTAssertThrowsError(try files.remove("../day"))
        XCTAssertEqual(try files.read("day"), Data([3]))
    }

    func testTitlesAndCommandsAreOnlyReadLiveForMatchingSource() async throws {
        let home = try folder(), storage = MacHistoryStorage(root: home)
        let recorder = HistoryRecorder(storage: storage)
        let keyValue = await recorder.lookupKey()
        let key = try XCTUnwrap(keyValue)
        let lookup = HistoryDetailLookup(recorder: recorder, homes: [.claude: home], files: MacFileSystem())
        let session = key.session(.claude, home: home, thread: "fixture")
        let segment = key.digest("segment", session, "prompt")
        let call = key.digest("tool", segment, "c")
        var row = HistorySegment(id: segment, session: session, provider: .claude, project: "project", start: 1, last: 2, partial: false)
        row.tools[call] = HistoryTool(id: call, name: "Bash")
        let folder = home.appendingPathComponent("projects/demo")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("fixture.jsonl")
        let text = """
        {"type":"custom-title","sessionId":"fixture","customTitle":"SENTINEL-title"}
        {"type":"assistant","sessionId":"fixture","message":{"content":[{"type":"tool_use","name":"Bash","id":"c","input":{"command":"SENTINEL-command"}}]}}
        """ + "\n"
        try Data(text.utf8).write(to: file)
        let before = try storage.names()
        var page: [HistorySegment] = []
        for i in 0..<65 {
            var item = row
            item.session = "missing-\(i)"
            page.append(item)
        }
        let bounded = await lookup.titles(for: page, hideProjectNames: false)
        XCTAssertEqual(bounded.count, 60)
        let cancelled = Task { () -> [String: String] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await lookup.titles(for: page, hideProjectNames: false)
        }
        let omitted = await cancelled.value
        XCTAssertTrue(omitted.isEmpty)
        let titles = await lookup.titles(for: [row], hideProjectNames: false)
        XCTAssertEqual(titles[session], "SENTINEL-title")
        let detail = await lookup.detail(for: [row], hideProjectNames: false)
        XCTAssertEqual(detail.commands[call], "SENTINEL-command")
        XCTAssertEqual(try storage.names(), before)
        for name in before { XCTAssertNil(try storage.read(name).range(of: Data("SENTINEL".utf8))) }
        let none = await lookup.titles(for: [row], hideProjectNames: true)
        let hidden = await lookup.detail(for: [row], hideProjectNames: true)
        XCTAssertTrue(none.isEmpty); XCTAssertNil(hidden.title); XCTAssertTrue(hidden.commands.isEmpty)
        try FileManager.default.removeItem(at: file)
        let missing = await lookup.detail(for: [row], hideProjectNames: false)
        XCTAssertEqual(missing.title, "project"); XCTAssertTrue(missing.commands.isEmpty)
    }
}
