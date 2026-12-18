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

    func testCollaborationRunsKeepTheirFolderAndTitlesKeepTheirFirstLine() async throws {
        let home = try folder()
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: home))
        let keyValue = await recorder.lookupKey()
        let key = try XCTUnwrap(keyValue)
        let lookup = HistoryDetailLookup(recorder: recorder, homes: [.claude: home], files: MacFileSystem())
        let folder = home.appendingPathComponent("projects/demo")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var rows: [HistorySegment] = []
        for (thread, origin) in [("direct", HistoryOrigin.direct), ("delegated", .delegated)] {
            let session = key.session(.claude, home: home, thread: thread)
            let segment = key.digest("segment", session, "prompt")
            var row = HistorySegment(id: segment, session: session, provider: .claude, project: "project", start: 1, last: 2, partial: false)
            row.origin = origin
            row.tools[key.digest("tool", segment, "c")] = HistoryTool(id: key.digest("tool", segment, "c"), name: "Bash")
            rows.append(row)
            let text = """
            {"type":"custom-title","sessionId":"\(thread)","customTitle":"\\n  First line\\n\\nHow this run works"}
            {"type":"assistant","sessionId":"\(thread)","message":{"content":[{"type":"tool_use","name":"Bash","id":"c","input":{"command":"ls"}}]}}
            """ + "\n"
            try Data(text.utf8).write(to: folder.appendingPathComponent(thread + ".jsonl"))
        }
        let titles = await lookup.titles(for: rows, hideProjectNames: false)
        XCTAssertEqual(titles, [rows[0].session: "First line"])
        let direct = await lookup.detail(for: [rows[0]], hideProjectNames: false)
        XCTAssertEqual(direct.title, "First line")
        // The run's own commands still show; only Claude's brief stays out of the title.
        let delegated = await lookup.detail(for: [rows[1]], hideProjectNames: false)
        XCTAssertEqual(delegated.title, "project")
        XCTAssertEqual(Array(delegated.commands.values), ["ls"])
        XCTAssertEqual(HistoryDetailLookup.titleLine("Run ls\r\n\nHow this run works (set by Codex Pacer):"), "Run ls")
        XCTAssertEqual(HistoryDetailLookup.titleLine(String(repeating: "x", count: 300))?.count, 240)
        XCTAssertNil(HistoryDetailLookup.titleLine(" \n\t\n"))
    }
}

extension HistoryMacTests {
    func testRemoteWorkNeverResolvesAMatchingLocalTranscriptOrAddsImportSources() async throws {
        let root = try folder()
        let home = root.appendingPathComponent("home")
        let projects = home.appendingPathComponent("projects/sample-app")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
        let text = """
        {"type":"custom-title","sessionId":"fixture","customTitle":"SENTINEL"}
        {"timestamp":"\(stamp)","type":"user","sessionId":"fixture","promptId":"turn","message":{"role":"user"}}
        """ + "\n"
        try Data(text.utf8).write(to: projects.appendingPathComponent("fixture.jsonl"))
        let now = Date().addingTimeInterval(1)
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: root), clock: { now })
        let lookup = HistoryDetailLookup(recorder: recorder, homes: [.claude: home], files: MacFileSystem())
        let secret = await recorder.lookupKey()
        let key = try XCTUnwrap(secret)
        let session = key.session(.claude, home: home, thread: "fixture")
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.claude])
        for transport in [HistoryTransport.ssh, .wsl] {
            let id = transport == .ssh ? "ssh:dev-box" : "wsl:Ubuntu"
            let pipe = factory.connect(.init(id: id, name: "dev-box", alias: "dev-box", home: home.path), id: UUID())
            let attached = await pipe.attach(.claude, root: "fixture", version: 1)
            let ticket = try XCTUnwrap(attached)
            let item = HistorySegment(id: "turn", session: session, provider: .claude, host: ticket.host,
                project: "sample-app", start: 1, last: 2, partial: false, transport: transport)
            let titles = await lookup.titles(for: [item], hideProjectNames: false)
            let detail = await lookup.detail(for: [item], hideProjectNames: false)
            XCTAssertTrue(titles.isEmpty)
            XCTAssertNil(detail.title)
            XCTAssertTrue(detail.commands.isEmpty)
        }
        let remote = try XCTUnwrap(URL(string: "ssh://dev-box" + home.path))
        let excluded = HistoryImportSources(homes: [.claude: [remote]], files: MacFileSystem())
        let empty = try await recorder.estimateImport(excluded)
        XCTAssertEqual(empty.files, 0)
        let sources = HistoryImportSources(homes: [.claude: [home, remote]], files: MacFileSystem())
        let estimate = try await recorder.estimateImport(sources)
        XCTAssertEqual(estimate.files, 1)
        XCTAssertEqual(estimate.bytes, Int64(text.utf8.count))
        let result = try await recorder.startImport(sources)
        XCTAssertEqual(result.tasks, 1)
        let days = await recorder.records(in: DateInterval(start: now.addingTimeInterval(-120), end: now))
        let segments = HistoryDay.joinedSegments(days)
        XCTAssertEqual(segments.count, 1)
        XCTAssertTrue(segments.allSatisfy { $0.host == nil && $0.transport == .local })
    }
}
