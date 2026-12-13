#if canImport(PacerMacSupport)
import PacerMacSupport
#else
@testable import PacerEngineSupport
#endif
import XCTest
@testable import PacerCore

final class CodexSessionOriginTests: XCTestCase {
    private let session = "019a0000-0000-7000-8000-0000000000a1"
    private let child = "019a0000-0000-7000-8000-0000000000a2"

    /// The probes read a reverted thread's `<thread>_<rollout>` name as Swift does (#259).
    func testProbesNameTheThreadOfARevertedRollout() throws {
        let stamp = "rollout-2026-11-19T06-00-00-", names = [stamp + session + "_" + child, stamp + session.uppercased(), stamp + "not-an-id_" + session]
        let input = try JSONSerialization.data(withJSONObject: names).base64EncodedString()
        let output = try python("import json,base64\n" + CodexSessionOrigin.python + "\nnames=json.loads(base64.b64decode('" + input + "').decode())\nprint(json.dumps([rollout_thread(n) for n in names]))")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String], [session, session, session])
        for name in names { XCTAssertEqual(CodexRolloutName.threadID(in: name), session) }
    }

    func testPathSyntaxDeterminesCaseAndSeparatorsOnEveryHost() throws {
        let paths = [#"C:\Fixture\ZOTERO-CHAT\TRANSLATE"#, "C:/Fixture/Zotero-Chat/Translate",
            #"\\server\share\ZOTERO-CHAT-CATALOG.fixture"#, "/fixture/zotero-chat/translate",
            "/fixture/Zotero-Chat/Translate", "/fixture/ZOTERO-CHAT-CATALOG.fixture"]
        let expected = [true, true, true, true, false, false]
        let input = try JSONSerialization.data(withJSONObject: paths).base64EncodedString()
        let output = try python("import json,base64\n" + CodexSessionOrigin.python + "\npaths=json.loads(base64.b64decode('" + input + "').decode())\nprint(json.dumps([codex_origin('fixture-client',p)['ignoredSession'] for p in paths]))")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [Bool], expected)
        for (path, ignored) in zip(paths, expected) {
            XCTAssertEqual(CodexSessionOrigin.classify(originator: "fixture-client", cwd: path)?.ignored, ignored)
            XCTAssertEqual(CodexSessionOrigin.classify(originator: "codex-tui", cwd: path)?.ignored, false)
        }
    }

    func testOriginClassificationAndSanitizedSshParity() throws {
        let fixtures: [[String: Any]] = (CodexSessionOrigin.officialClients + [ClaudeCodexDelegation.originator, "@agentclientprotocol/codex-acp", "private-client-name"]).flatMap { origin in
            ["/fixture/Zotero-Agent", "/fixture/zotero-chat/translate", "/tmp/zotero-chat-catalog.synthetic"].map {
                ["type": "session_meta", "timestamp": "2026-10-15T00:00:00Z", "payload": ["id": session, "originator": origin, "cwd": $0, "source": "vscode"]] as [String: Any]
            }
        } + [["type": "session_meta", "payload": ["id": session, "cwd": "/fixture/zotero-chat/translate"]]]
        let input = try JSONSerialization.data(withJSONObject: fixtures).base64EncodedString()
        let script = "fixtures=json.loads(base64.b64decode('" + input + "').decode())\nprint(json.dumps([sanitize(v) for v in fixtures]))"
        let output = try python(SessionLogProbe.library + "\n" + script)
        XCTAssertFalse(output.contains("private-client-name")); XCTAssertFalse(output.contains("@agentclientprotocol"))
        let sanitized = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [[String: Any]])
        for (raw, reduced) in zip(fixtures, sanitized) {
            var native = SessionActivity(id: session), ssh = SessionActivity(id: session)
            native.consume(try JSONSerialization.data(withJSONObject: raw))
            ssh.consume(try JSONSerialization.data(withJSONObject: reduced))
            XCTAssertEqual(native.codexOrigin, ssh.codexOrigin, "Synthetic input: \(raw); reduced: \(reduced)")
            if let origin = raw["payload"] as? [String: Any], let name = origin["originator"] as? String {
                let embedded = !CodexSessionOrigin.officialClients.contains(name)
                XCTAssertEqual(native.launchedByEmbeddingApp, embedded)
                XCTAssertEqual(native.isIgnoredCodexSession, embedded && origin["cwd"] as? String != "/fixture/Zotero-Agent")
            } else { XCTAssertNil(native.codexOrigin) }
        }
    }

    func testNewestOriginAndParentClassificationWinWithoutCrossingHosts() throws {
        var parent = SessionActivity(id: session), descendant = SessionActivity(id: child)
        parent.consume(try metadata(session, origin: "@agentclientprotocol/codex-acp", cwd: "/fixture/zotero-chat/translate"))
        descendant.consume(try metadata(child, origin: "codex_cli_rs", parent: session))
        var remote = descendant
        remote = SessionActivity(id: "remote-ssh-discovered:synthetic:" + child, sourceHostID: "remote-ssh-discovered:synthetic")
        remote.consume(try metadata(child, origin: "codex_cli_rs", parent: session))
        let inherited = CodexSessionOrigin.inheriting([descendant, parent, remote])
        XCTAssertTrue(inherited[0].isIgnoredCodexSession); XCTAssertFalse(inherited[2].isIgnoredCodexSession)
        parent.consume(try metadata(session, origin: "codex-tui", at: "2026-10-15T00:00:02Z"))
        parent.consume(try metadata(session, origin: "private-client-name", at: "2026-10-15T00:00:01Z"))
        XCTAssertFalse(parent.launchedByEmbeddingApp)
        XCTAssertFalse(CodexSessionOrigin.inheriting([descendant, parent])[0].launchedByEmbeddingApp)

        // A delayed runtime metadata frame cannot override a newer official resume.
        var runtime = RuntimeEventState(sourceID: nil, sourceName: nil)
        runtime.consume(["kind": "status", "connected": true])
        let events: [[String: Any]] = [
            ["method": "metadata", "threadId": session, "at": 200.0, "embedded": false, "ignoredSession": false],
            ["method": "metadata", "threadId": session, "at": 100.0, "embedded": true, "ignoredSession": true],
            ["method": "turn/started", "threadId": session, "turnId": "synthetic", "at": 201.0]
        ]
        for event in events { runtime.consume(["kind": "runtime", "event": event]) }
        XCTAssertEqual(runtime.activities.count, 1)
        XCTAssertFalse(try XCTUnwrap(runtime.activities.first).launchedByEmbeddingApp)
    }

    func testIgnoredRolloutsAndChildrenDoNotConsumeReaderSlotsOrWatches() async throws {
        let root = try directory(), now = Date()
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy/MM/dd"
        let folder = root.appendingPathComponent("sessions/" + formatter.string(from: now))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var ignored: [URL] = []
        for number in 1...40 {
            let id = String(format: "019a0000-0000-7000-8000-%012d", number)
            let url = folder.appendingPathComponent("rollout-" + id + ".jsonl")
            try log(id, origin: "@agentclientprotocol/codex-acp", cwd: "/fixture/zotero-chat/translate", now: now).write(to: url)
            ignored.append(url)
        }
        let parentID = "019a0000-0000-7000-8000-000000000001"
        let descendant = folder.appendingPathComponent("rollout-" + child + ".jsonl")
        var childData = try metadata(child, origin: nil, parent: parentID)
        childData.append(10)
        try childData.write(to: descendant)
        ignored.append(descendant)
        let official = folder.appendingPathComponent("rollout-" + session + ".jsonl")
        try log(session, origin: "codex-tui", now: now).write(to: official)
        let reader = LocalActivityReader()
        try CodexHookFixture.announceAll(home: root, at: now)
        let result = await reader.read(home: root, now: now)
        XCTAssertEqual(result.activities.compactMap(\.threadID), [session])
        XCTAssertTrue(ignored.allSatisfy { !result.watchURLs.contains($0) })
        XCTAssertEqual(result.excludedIDs.count, ignored.count)

        // An official resume of an excluded file must be discoverable again.
        let revived = ignored[0]
        let handle = try FileHandle(forWritingTo: revived); try handle.seekToEnd()
        try handle.write(contentsOf: metadata(parentID, origin: "codex-tui", at: ISO8601DateFormatter().string(from: now)))
        try handle.write(contentsOf: Data([10])); try handle.close()
        try CodexHookFixture.announceAll(home: root, at: now)
        let next = await reader.read(home: root, now: now)
        XCTAssertFalse(next.excludedIDs.contains("local:" + parentID))
        XCTAssertTrue(next.activities.contains { $0.threadID == parentID && !$0.launchedByEmbeddingApp })
    }

    func testOriginScanFreezesDuplicateOrderForTwoSecondsIncludingParents() throws {
        let root = try directory(), manager = FileManager.default
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let days = CodexHookState.dayFolders(home: root, around: now)
        for folder in days { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        let a = days[0].appendingPathComponent("a-" + session.uppercased() + ".jsonl")
        let b = days[0].appendingPathComponent("b-" + session + ".jsonl")
        let agent = days[1].appendingPathComponent("other-" + child + ".jsonl")
        try metadata(session, origin: "codex-tui").write(to: a)
        try metadata(session, origin: "embedded").write(to: b)
        try metadata(child, origin: nil, parent: session).write(to: agent)
        for file in [a, b] { try manager.setAttributes([.modificationDate: now], ofItemAtPath: file.path) }

        let lookup = CodexOriginLookup(home: root, now: { now })
        // Trigger a scan for an unrelated ID. The winner for a later lookup
        // must already be fixed, including a filename tie and case folding.
        XCTAssertNil(lookup.lookup(UUID().uuidString))
        try manager.setAttributes([.modificationDate: now.addingTimeInterval(10)], ofItemAtPath: b.path)
        now.addTimeInterval(1.99)
        XCTAssertEqual(lookup.lookup(session)?.url.lastPathComponent, a.lastPathComponent)
        let inherited = try XCTUnwrap(lookup.lookup(child))
        XCTAssertEqual(inherited.url.lastPathComponent, agent.lastPathComponent)
        XCTAssertEqual(inherited.parentThreadID, session)
        XCTAssertFalse(inherited.origin.embedded)
        now.addTimeInterval(0.01)
        XCTAssertEqual(lookup.lookup(child)?.origin.embedded, true)
        XCTAssertEqual(lookup.lookup(session.uppercased())?.url.lastPathComponent, b.lastPathComponent)
        try manager.removeItem(at: b)
        XCTAssertNil(lookup.lookup(session), "A vanished winner does not fall through until the next scan")
        now.addTimeInterval(2)
        XCTAssertEqual(lookup.lookup(session)?.url.lastPathComponent, a.lastPathComponent)
    }

    func testOriginWindowKeepsTheGlobalNewest512EvenForUniqueIDs() throws {
        let root = try directory(), manager = FileManager.default
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let day = CodexHookState.dayFolders(home: root, around: now)[0]
        try manager.createDirectory(at: day, withIntermediateDirectories: true)
        let file = day.appendingPathComponent("rollout-" + session + ".jsonl")
        try metadata(session, origin: "codex-tui").write(to: file)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: file.path)
        for i in 1...511 { try Data().write(to: day.appendingPathComponent("other-\(i).jsonl")) }
        let lookup = CodexOriginLookup(home: root, now: { now })
        XCTAssertEqual(lookup.lookup(session)?.url.lastPathComponent, file.lastPathComponent)
        try Data().write(to: day.appendingPathComponent("other-512.jsonl"))
        now.addTimeInterval(2)
        XCTAssertNil(lookup.lookup(session))
        try manager.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: file.path)
        now.addTimeInterval(2)
        XCTAssertEqual(lookup.lookup(session)?.url.lastPathComponent, file.lastPathComponent)
    }

    func testMetadataHeadAndTailKeepTheLatestLaunchAcrossChunkBoundaries() throws {
        let root = try directory(), file = root.appendingPathComponent("sessions/rollout-" + session + ".jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        for bytes in [64 * 1024, 160 * 1024] {
            var data = try metadata(session, origin: "@agentclientprotocol/codex-acp")
            data.append(10)
            data.append(try metadata(session, origin: "codex-tui", at: "2026-10-15T00:00:02Z")); data.append(10)
            data.append(try JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": ["text": String(repeating: "S", count: bytes)]])); data.append(10)
            data.append(try metadata(session, origin: "private-client-name", at: "2026-10-15T00:00:01Z")); data.append(10)
            try data.write(to: file)
            XCTAssertFalse(try XCTUnwrap(CodexRolloutMetadata.read(file)).origin.embedded)
            // The reader passes the header chunk it already read; the result must not change.
            XCTAssertFalse(try XCTUnwrap(CodexRolloutMetadata.read(file, head: data.prefix(32768))).origin.embedded)
        }
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-origin-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }; return root
    }
    private func metadata(_ id: String, origin: String?, cwd: String = "/fixture/Zotero-Agent", parent: String? = nil,
                          at: String = "2026-10-15T00:00:00Z") throws -> Data {
        var payload: [String: Any] = ["id": id, "cwd": cwd, "source": "vscode"]
        if let origin { payload["originator"] = origin }
        if let parent { payload["parent_thread_id"] = parent }
        return try JSONSerialization.data(withJSONObject: ["type": "session_meta", "timestamp": at, "payload": payload])
    }
    private func log(_ id: String, origin: String, cwd: String = "/fixture/Zotero-Agent", parent: String? = nil, now: Date) throws -> Data {
        var data = try metadata(id, origin: origin, cwd: cwd, parent: parent)
        data.append(10)
        data.append(try JSONSerialization.data(withJSONObject: ["timestamp": ISO8601DateFormatter().string(from: now.addingTimeInterval(-1)),
            "type": "event_msg", "payload": ["type": "task_started", "turn_id": "synthetic-turn"]]))
        data.append(10); return data
    }
    private func python(_ script: String, home: URL = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-no-user-data")) throws -> String {
        let process = Process(), output = Pipe(), error = Pipe()
        process.executableURL = PythonFixture.executable
        process.arguments = ["-u", "-c", script, Data(home.path.utf8).base64EncodedString()]
        process.standardOutput = output; process.standardError = error
        let pythonFixture = try PythonFixture.prepare(process); defer { pythonFixture.remove() }; try process.run(); let result = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        return String(decoding: result, as: UTF8.self)
    }
}
