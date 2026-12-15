#if canImport(PacerMacSupport)
import PacerMacSupport
#else
@testable import PacerEngineSupport
#endif
import XCTest
@testable import PacerCore

final class ClaudeActivityDirectoryWatchTests: XCTestCase {
    private let rootSession = "aaaaaaaa-1111-4111-8111-111111111111"
    private let otherSession = "bbbbbbbb-2222-4222-8222-222222222222"
    private let newSession = "cccccccc-3333-4333-8333-333333333333"

    private func fixture() throws -> (home: URL, alpha: URL, beta: URL, sessionDirectory: URL) {
        #if canImport(PacerMacSupport)
        let base = URL(fileURLWithPath: "/private/tmp")
        #else
        let base = FileManager.default.temporaryDirectory
        #endif
        let home = base.appendingPathComponent("pacer-claude-directory-" + UUID().uuidString)
        let alpha = home.appendingPathComponent("projects/alpha"), beta = home.appendingPathComponent("projects/beta")
        let sessionDirectory = alpha.appendingPathComponent(rootSession)
        try FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: beta, withIntermediateDirectories: true)
        for (directory, session) in [(alpha, rootSession), (beta, otherSession)] {
            let file = directory.appendingPathComponent(session + ".jsonl")
            try ClaudeActivityRecord.encode(["type": "custom-title", "sessionId": session, "customTitle": "Synthetic fixture"])!.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(session == rootSession ? 10 : 0)], ofItemAtPath: file.path)
        }
        return (home, alpha, beta, sessionDirectory)
    }

    func testRecentTranscriptInAnOldProjectSurvivesCrowdedDiscovery() throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        let project = home.appendingPathComponent("projects/zz-old")
        try manager.createDirectory(at: project, withIntermediateDirectories: true)
        let now = Date()
        for n in 0..<270 {
            try manager.createDirectory(at: project.appendingPathComponent("a-directory-\(n).jsonl"), withIntermediateDirectories: true)
            let file = project.appendingPathComponent("b-session-\(n).jsonl")
            try Data([10]).write(to: file)
            try manager.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: file.path)
        }
        let resumed = project.appendingPathComponent("zz-resumed.jsonl")
        try Data([10]).write(to: resumed)
        try manager.setAttributes([.modificationDate: now.addingTimeInterval(-200)], ofItemAtPath: resumed.path)
        try manager.setAttributes([.modificationDate: now.addingTimeInterval(-1000)], ofItemAtPath: project.path)
        for n in 0..<65 {
            let competing = home.appendingPathComponent("projects/new-\(n)")
            try manager.createDirectory(at: competing, withIntermediateDirectories: true)
            let log = competing.appendingPathComponent("other-\(n).jsonl")
            try Data([10]).write(to: log)
            try manager.setAttributes([.modificationDate: now.addingTimeInterval(-100)], ofItemAtPath: log.path)
        }
        var reader = ClaudeActivityReader()
        let resolved = resumed.resolvingSymlinksInPath()
        let initial = reader.read(home: home, discover: true)
        XCTAssertFalse(initial.watchURLs.contains { $0.resolvingSymlinksInPath() == resolved })
        XCTAssertEqual(reader.transcriptURL(for: "zz-resumed", home: home)?.resolvingSymlinksInPath(), resolved)
        let writer = try FileHandle(forWritingTo: resumed)
        try writer.seekToEnd(); try writer.write(contentsOf: Data([10])); try writer.close()
        let updated = reader.read(home: home, discover: true)
        XCTAssertTrue(updated.watchURLs.contains { $0.resolvingSymlinksInPath() == resolved })
        let unchanged = try manager.attributesOfItem(atPath: project.path)[.modificationDate] as? Date
        XCTAssertEqual(unchanged?.timeIntervalSince1970 ?? 0, now.addingTimeInterval(-1000).timeIntervalSince1970, accuracy: 1)
    }

    func testSubagentBurstKeepsTheHookSpoolAndTrackedRoot() throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let project = home.appendingPathComponent("projects/fixture")
        let folder = project.appendingPathComponent("root/subagents")
        let hooks = home.appendingPathComponent("pacer/events.jsonl")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hooks.deletingLastPathComponent(), withIntermediateDirectories: true)
        let root = project.appendingPathComponent("root.jsonl")
        let now = Date()
        for file in [root, hooks] {
            try Data([10]).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: file.path)
        }
        var reader = ClaudeActivityReader()
        _ = reader.read(home: home, discover: true)
        for i in 0..<40 { try Data([10]).write(to: folder.appendingPathComponent("agent-\(i).jsonl")) }
        let result = reader.read(home: home, discover: true, retaining: ["root"])
        let names = result.watchURLs.filter { $0.pathExtension == "jsonl" }.map(\.lastPathComponent)
        XCTAssertEqual(names.count, 32)
        XCTAssertTrue(names.contains("root.jsonl"))
        XCTAssertTrue(names.contains("events.jsonl"))
    }

    func testOrdinaryReadsKeepDiscoveredProjectAndNearestSubagentParentWatchesWithoutRescanning() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.home) }
        var reader = ClaudeActivityReader(files: TestFileSystem())
        let first = reader.read(home: fixture.home, discover: true)
        let next = reader.read(home: fixture.home, discover: false)
        let inventory = Set(first.watchURLs.map(\.path))
        XCTAssertEqual(Set(next.watchURLs.map(\.path)), inventory)
        for required in [fixture.alpha, fixture.beta, fixture.sessionDirectory] { XCTAssertTrue(inventory.contains(required.path)) }
        XCTAssertEqual(reader.scans, 1); XCTAssertEqual(reader.fileReads, 2)
        XCTAssertLessThanOrEqual(first.watchURLs.count, 32 + ClaudeActivityReader.maximumDirectoryWatches)
        let subagents = fixture.sessionDirectory.appendingPathComponent("subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        let discovered = reader.read(home: fixture.home, discover: true)
        XCTAssertTrue(discovered.watchURLs.map(\.path).contains(subagents.path))
        let again = reader.read(home: fixture.home, discover: false)
        XCTAssertEqual(Set(discovered.watchURLs.map(\.path)), Set(again.watchURLs.map(\.path)))
        XCTAssertEqual(reader.scans, 2); XCTAssertEqual(reader.fileReads, 2)
        reader.reset()
        XCTAssertTrue(reader.read(home: fixture.home, discover: false).watchURLs.isEmpty)
    }

    private final class Observations: @unchecked Sendable {
        private let lock = NSLock()
        private var delivered: Set<String> = []
        func observe(_ values: [SessionActivity], main: String, parent: String, mainReady: XCTestExpectation, childReady: XCTestExpectation) {
            lock.lock(); defer { lock.unlock() }
            if values.contains(where: { $0.threadID == main && $0.phase == .running }), delivered.insert("main").inserted { mainReady.fulfill() }
            if values.contains(where: { $0.threadID == "fixture-child" && $0.parentThreadID == parent && $0.phase == .running }), delivered.insert("child").inserted { childReady.fulfill() }
        }
    }

    func testExistingVnodeWatchesPublishNewMainAndNestedChildWithoutPeriodicDiscovery() async throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.home) }
        let monitor = ClaudeActivityMonitor(), observations = Observations()
        let mainReady = expectation(description: "new main log in another selected project was discovered")
        let childReady = expectation(description: "new nested child log was discovered through its existing parent")
        let main = newSession, parent = rootSession
        await monitor.start(home: fixture.home, refreshPolicy: .collapsed) { values, _, _, _ in
            observations.observe(values, main: main, parent: parent, mainReady: mainReady, childReady: childReady)
        }
        // Queue synchronization proves the real vnode registrations are in
        // place; this is not a sleep that guesses when startup finished.
        let watches = await monitor.localWatchCount()
        XCTAssertGreaterThan(watches, 6, "Selected directory coverage must survive the old four-directory cap")
        XCTAssertLessThanOrEqual(watches, 32 + ClaudeActivityReader.maximumDirectoryWatches)
        func prompt(session: String, id: String) -> Data {
            ClaudeActivityRecord.encode(["type": "user", "sessionId": session, "promptId": id, "uuid": "user-" + id,
                "timestamp": ISO8601DateFormatter().string(from: Date()), "message": ["content": "synthetic"]])! + Data([10])
        }
        let mainStarted = Date()
        try prompt(session: newSession, id: "fixture-main-turn").write(to: fixture.beta.appendingPathComponent(newSession + ".jsonl"))
        await fulfillment(of: [mainReady], timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(mainStarted), 2, "New sources cannot wait for the 60-second maintenance scan")
        _ = await monitor.localWatchCount()
        let childStarted = Date(), subagents = fixture.sessionDirectory.appendingPathComponent("subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        try prompt(session: rootSession, id: "fixture-child-turn").write(to: subagents.appendingPathComponent("agent-fixture-child.jsonl"))
        await fulfillment(of: [childReady], timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(childStarted), 2)
        let finalWatches = await monitor.localWatchCount()
        XCTAssertLessThanOrEqual(finalWatches, 32 + ClaudeActivityReader.maximumDirectoryWatches)
        await monitor.shutdown()
    }

    func testWorkflowAgentsAreFollowedAndNamedFromTheirMeta() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.home) }
        let run = fixture.sessionDirectory.appendingPathComponent("subagents/workflows/wf_fixture")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        for n in 0..<17 {
            let older = run.deletingLastPathComponent().appendingPathComponent("older-\(n)")
            try FileManager.default.createDirectory(at: older, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: older.path)
        }
        for n in 0..<80 { try Data().write(to: run.appendingPathComponent("agent-padding-\(n).meta.json")) }
        let agent = "a6c5b85e432a8b56d"
        try Data().write(to: run.appendingPathComponent("agent-" + agent + ".jsonl"))
        try JSONSerialization.data(withJSONObject: ["agentType": "Explore", "description": "Find the callers", "finished": false])
            .write(to: run.appendingPathComponent("agent-" + agent + ".meta.json"))
        var reader = ClaudeActivityReader(files: TestFileSystem())
        let result = reader.read(home: fixture.home, discover: true)
        let rows = result.records.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let label = try XCTUnwrap(rows.first { $0["kind"] as? String == "metadata" && $0["sessionId"] as? String == agent })
        var state = ClaudeActivityState()
        state.consume(try JSONSerialization.data(withJSONObject: label))
        let child = try XCTUnwrap(state.activities.first { $0.threadID == agent })
        let line = ActivityTaskRowPresentation.subagentLine(child, options: .init(), at: Date())
        XCTAssertEqual(line.row.title, "Find the callers"); XCTAssertEqual(line.typeTag, "Explore"); XCTAssertNil(line.nameTag)
        XCTAssertTrue(result.watchURLs.map(\.path).contains(run.deletingLastPathComponent().path))
        XCTAssertEqual(label["parentId"] as? String, rootSession)
        XCTAssertTrue(result.watchURLs.map(\.path).contains(run.path), "A new agent in the run is noticed")
        // An unchanged meta file is not read again.
        let again = reader.read(home: fixture.home, discover: true).records.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        XCTAssertFalse(again.contains { $0["kind"] as? String == "metadata" && $0["sessionId"] as? String == agent })
        reader.reset()
        XCTAssertTrue(reader.read(home: fixture.home, discover: true).records.contains(try XCTUnwrap(ClaudeActivityRecord.encode(label))))
    }
}
