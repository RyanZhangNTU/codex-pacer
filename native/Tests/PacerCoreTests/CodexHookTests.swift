import XCTest
@testable import PacerCore

final class CodexHookTests: XCTestCase {
    private let thread = "019a0000-0000-7000-8000-000000000001"

    private func line(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
    private func row(_ extra: [String: Any] = [:]) -> [String: Any] {
        var value: [String: Any] = ["v": 1, "hook": 1, "at": 1_800_000_000.25, "event": "Stop", "thread": thread, "turn": "turn-1",
                                    "agent": NSNull(), "agentType": NSNull(), "transcript": "/home/a/.codex/sessions/2026/11/21/rollout.jsonl",
                                    "agentTranscript": NSNull(), "approval": NSNull(), "reason": NSNull()]
        for (key, item) in extra { value[key] = item }
        return value
    }

    func testSpoolRowsDecodeOnlyKnownEventsWithIdentifiersAndAbsolutePaths() throws {
        let decoded = try XCTUnwrap(CodexHookEvent.decode(line(row())))
        XCTAssertEqual(decoded.kind, .stop); XCTAssertEqual(decoded.thread, thread); XCTAssertEqual(decoded.turn, "turn-1")
        XCTAssertEqual(decoded.at.timeIntervalSince1970, 1_800_000_000.25)
        XCTAssertEqual(CodexHookEvent.decode(try line(row(["event": "PermissionRequest", "approval": "exec"])))?.approval, .exec)
        XCTAssertNil(CodexHookEvent.decode(try line(row(["v": 2]))), "A newer spool format is not guessed at")
        XCTAssertNil(CodexHookEvent.decode(try line(row(["event": "PreToolUse"]))))
        XCTAssertNil(CodexHookEvent.decode(try line(row(["thread": "../escape"]))))
        XCTAssertNil(CodexHookEvent.decode(try line(row(["turn": "has space"]))))
        XCTAssertNil(CodexHookEvent.decode(try line(row(["approval": "anything"]))))
        XCTAssertNil(CodexHookEvent.decode(try line(row(["transcript": 3]))))
        XCTAssertNil(CodexHookEvent.decode(Data("{\"v\":1".utf8)))
        XCTAssertNil(CodexHookEvent.decode(Data(repeating: 32, count: 9 * 1024)))
    }

    func testOnlyRolloutsInsideTheCodexHomeAreAccepted() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-codex-hook-paths", isDirectory: true)
        let home = root.appendingPathComponent(".codex", isDirectory: true)
        func path(_ relative: String, in base: URL? = nil) -> String { (base ?? home).appendingPathComponent(relative).path }
        XCTAssertNotNil(CodexHookSpool.transcript(path("sessions/2026/11/21/rollout-x.jsonl"), home: home))
        XCTAssertNotNil(CodexHookSpool.transcript(path("archived_sessions/rollout-x.jsonl"), home: home))
        XCTAssertNil(CodexHookSpool.transcript(home.path + "/sessions/../auth.jsonl", home: home))
        XCTAssertNil(CodexHookSpool.transcript(path("config.jsonl"), home: home))
        XCTAssertNil(CodexHookSpool.transcript(path("sessions/rollout.json"), home: home))
        XCTAssertNil(CodexHookSpool.transcript(path("sessions/rollout.jsonl", in: root.appendingPathComponent("other")), home: home))
        XCTAssertNil(CodexHookSpool.transcript(path("sessions/rollout.jsonl", in: root.appendingPathComponent(".codex-other")), home: home),
                     "A sibling whose name starts with the home's is outside it")
        XCTAssertNil(CodexHookSpool.transcript(home.path + "/sessions/../../outside/sessions/rollout.jsonl", home: home))
        XCTAssertNil(CodexHookSpool.transcript("sessions/rollout.jsonl", home: home))
        XCTAssertNil(CodexHookSpool.transcript(nil, home: home))
        let otherCase = path("sessions/2026/11/21/rollout-x.jsonl", in: root.appendingPathComponent(".CODEX", isDirectory: true))
        #if os(Windows)
        XCTAssertNotNil(CodexHookSpool.transcript(otherCase, home: home), "Windows compares names without case")
        #else
        XCTAssertNil(CodexHookSpool.transcript(otherCase, home: home), "POSIX paths keep their case")
        #endif
        // The home's own form decides, on every platform.
        let windowsHome = URL(fileURLWithPath: "/C:/Users/a/.codex", isDirectory: true)
        XCTAssertNotNil(CodexHookSpool.transcript(#"C:\Users\A\.CODEX\sessions\2026\11\21\rollout-x.jsonl"#, home: windowsHome),
                        "A Windows home compares names without case")
        XCTAssertNil(CodexHookSpool.transcript(#"C:\Users\a\.codex\sessions\..\auth.jsonl"#, home: windowsHome))
        XCTAssertNil(CodexHookSpool.transcript("/Users/a/.codex/sessions/rollout-x.jsonl", home: windowsHome))
        let rootForIndex = CodexHookSpool.TranscriptRoot(windowsHome)
        let expected = windowsHome.appendingPathComponent("sessions/rollout-x.jsonl", isDirectory: false)
        for spelling in [#"\\?\C:\USERS\A\.CODEX\sessions\rollout-x.jsonl"#, "c:/users/A/.codex/sessions/rollout-x.jsonl",
                         "/C:/Users/a/.codex/sessions/rollout-x.jsonl"] {
            XCTAssertEqual(rootForIndex.transcript(spelling, matchingNames: ["rollout-x.jsonl"]), expected)
        }
        for spelling in [#"C:\Users\a\.codex\sessions\..\sessions\rollout-x.jsonl"#,
                         #"C:\Users\a\.codex\sessions\file:rollout-x.jsonl"#, #"C:\other\sessions\rollout-x.jsonl"#] {
            XCTAssertNil(rootForIndex.transcript(spelling, matchingNames: ["rollout-x.jsonl"]))
        }
    }

    func testThePluginDefinesTheFixedHooksAndOnlySessionEndWaits() throws {
        let files = try CodexHookPlugin.files(set: .full, command: "'/home/a/.codex/pacer/bin/codex-hook'", commandWindows: nil)
        XCTAssertEqual(files.map(\.relativePath), [".agents/plugins/marketplace.json", "plugins/pacer-hooks/.codex-plugin/plugin.json",
                                                   "plugins/pacer-hooks/hooks/hooks.json"])
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: files[1].data) as? [String: Any])
        XCTAssertEqual(manifest["version"] as? String, "1.0.0", "A new version makes Codex ask the user to review every hook again")
        XCTAssertEqual(manifest["hooks"] as? String, "./hooks/hooks.json")
        let hooks = try XCTUnwrap((JSONSerialization.jsonObject(with: files[2].data) as? [String: Any])?["hooks"] as? [String: [[String: Any]]])
        XCTAssertEqual(Set(hooks.keys), Set(CodexHookEvent.Kind.allCases.map(\.rawValue)))
        for (event, groups) in hooks {
            XCTAssertEqual(groups.count, 1, event)
            let handlers = try XCTUnwrap(groups[0]["hooks"] as? [[String: Any]])
            XCTAssertEqual(handlers.count, 1, event)
            let handler = handlers[0]
            XCTAssertEqual(handler["command"] as? String, "'/home/a/.codex/pacer/bin/codex-hook'")
            XCTAssertNil(handler["commandWindows"])
            XCTAssertEqual(handler["async"] as? Bool, event == "SessionEnd" ? nil : true, event)
            XCTAssertLessThanOrEqual(handler["timeout"] as? Int ?? 99, ["SessionEnd", "Interrupt"].contains(event) ? 3 : 10, event)
            XCTAssertEqual(groups[0]["matcher"] as? String, event == "PermissionRequest" ? "*" : nil, event)
        }
        let windows = try CodexHookPlugin.files(set: .full, command: nil, commandWindows: "& \"C:\\Users\\a\\.codex\\pacer\\bin\\codex-hook.cmd\"")
        let stop = try XCTUnwrap(((JSONSerialization.jsonObject(with: windows[2].data) as? [String: Any])?["hooks"] as? [String: [[String: Any]]])?["Stop"])
        XCTAssertNil((stop[0]["hooks"] as? [[String: Any]])?[0]["command"])
        XCTAssertNotNil((stop[0]["hooks"] as? [[String: Any]])?[0]["commandWindows"])
        XCTAssertThrowsError(try CodexHookPlugin.files(set: .full, command: nil, commandWindows: nil))
        XCTAssertEqual(try CodexHookPlugin.files(set: .full, command: "c", commandWindows: nil).map(\.data),
                       try CodexHookPlugin.files(set: .full, command: "c", commandWindows: nil).map(\.data), "The definitions are byte-stable")
    }

    func testLegacyPluginMatchesThe480BytesForBothLaunchers() throws {
        let directory = try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("CodexHookFixtures")
        let posix = "'/home/a/.codex/pacer/bin/codex-hook'"
        let windows = #"& 'C:\Users\a\.codex\pacer\bin\codex-hook.cmd'"#
        for (platform, command, commandWindows) in [("posix", posix, nil as String?), ("windows", windows, windows)] {
            let files = try CodexHookPlugin.files(set: .legacy, command: command, commandWindows: commandWindows)
            let names = ["marketplace", "plugin", platform]
            XCTAssertEqual(files.count, names.count)
            for (file, name) in zip(files, names) {
                let expected = try Data(contentsOf: directory.appendingPathComponent(name + ".json"))
                XCTAssertEqual(file.data, expected, platform + " " + file.relativePath)
            }
        }
    }

    func testCompactionCapabilityRequiresBothEventsInTheHookSchema() throws {
        func supports(_ names: [String]) throws -> Bool {
            try CodexClient.compactionSupport(in: line(["definitions": ["HookEventName": ["enum": names]]]))
        }
        XCTAssertTrue(try supports(["stop", "postCompact", "preCompact"]))
        for names in [["stop"], ["stop", "preCompact"], ["postCompact"]] { XCTAssertFalse(try supports(names)) }
        XCTAssertThrowsError(try CodexClient.compactionSupport(in: line(["description": "preCompact postCompact"])))
    }

    func testThePOSIXLauncherQuotesItsPathsAndNeverAnswersAHook() {
        let home = URL(fileURLWithPath: "/Users/a b/it's/.codex")
        XCTAssertEqual(CodexHookProgram.posixCommand(home: home), "'/Users/a b/it'\\''s/.codex/pacer/bin/codex-hook'")
        let launcher = String(decoding: CodexHookProgram.posixLauncher(home: home), as: UTF8.self)
        XCTAssertTrue(launcher.hasPrefix("#!/bin/sh\n"))
        XCTAssertTrue(launcher.contains("exec python3 -S -B '/Users/a b/it'\\''s/.codex/pacer/codex_hook.py' hook '/Users/a b/it'\\''s/.codex' >/dev/null 2>&1"))
        XCTAssertNotNil(CodexHookProgram.source)
    }

    func testApprovalUsesCodexSettingsAndWatchesTheSelectedHomesConfig() {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-home")
        XCTAssertEqual(CodexHookTrustWatch.trustFile(home: home), home.appendingPathComponent("config.toml"))
        XCTAssertEqual(CodexHookTrustWatch.settingsURL.absoluteString, "codex://settings")
        XCTAssertEqual(CodexHookTrustWatch.interval, 2)
    }

    func testCodexClientRefusesMethodsThatCouldStartOrSteerATurn() {
        for method in ["turn/start", "thread/start", "thread/resume", "turn/interrupt", "thread/archive", "command/exec"] {
            XCTAssertFalse(CodexClient.allowedMethods.contains(method), method)
        }
        XCTAssertTrue(CodexClient.allowedMethods.isSuperset(of: ["hooks/list", "thread/read", "thread/list", "thread/goal/get"]))
    }
}

final class CodexHookStateTests: XCTestCase {
    private let thread = "019a0000-0000-7000-8000-000000000011", child = "019a0000-0000-7000-8000-000000000012"
    private func home() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-hook-state-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: CodexHookSpool.folder(home: home), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }
    private func signature(_ url: URL) -> (identity: String, size: UInt64)? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (values[.size] as? NSNumber)?.uint64Value else { return nil }
        return (String((values[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0), size)
    }
    private func append(_ home: URL, _ event: String, turn: String? = nil, agent: String? = nil, approval: String? = nil,
                        transcript: String? = nil, agentTranscript: String? = nil, at: Date = Date(), to url: URL? = nil) throws {
        let row: [String: Any] = ["v": 1, "hook": 1, "at": at.timeIntervalSince1970, "event": event, "thread": thread,
            "turn": turn ?? NSNull(), "agent": agent ?? NSNull(), "agentType": NSNull(),
            "transcript": transcript ?? home.appendingPathComponent("sessions/2026/11/21/rollout-\(thread).jsonl").path,
            "agentTranscript": agentTranscript ?? NSNull(), "approval": approval ?? NSNull(), "reason": NSNull()]
        let file = url ?? CodexHookSpool.current(home: home)
        var data = (try? Data(contentsOf: file)) ?? Data()
        data += try JSONSerialization.data(withJSONObject: row) + Data([10])
        try data.write(to: file)
    }

    func testTurnsApprovalsAndEndingsFollowTheSpoolInOrder() throws {
        let home = try home(); var state = CodexHookState(), now = Date()
        try append(home, "UserPromptSubmit", turn: "t1")
        XCTAssertTrue(state.read(home: home, now: now, signature: signature))
        XCTAssertEqual(state.threads[thread]?.openTurn, "t1")
        XCTAssertEqual(state.transcripts(now: now, recent: 60).count, 1)
        try append(home, "PermissionRequest", turn: "t1", approval: "exec")
        state.read(home: home, now: now, signature: signature)
        XCTAssertEqual(state.threads[thread]?.approval?.kind, .exec)
        try append(home, "Stop", turn: "t1")
        state.read(home: home, now: now, signature: signature)
        XCTAssertNil(state.threads[thread]?.openTurn); XCTAssertNil(state.threads[thread]?.approval)
        XCTAssertFalse(state.read(home: home, now: now, signature: signature), "Nothing new, nothing changed")
        try append(home, "UserPromptSubmit", turn: "t2"); try append(home, "SessionEnd")
        state.read(home: home, now: now, signature: signature)
        XCTAssertNil(state.threads[thread]?.openTurn); XCTAssertNotNil(state.threads[thread]?.endedAt)
        XCTAssertEqual(state.transcripts(now: now.addingTimeInterval(120), recent: 60).count, 0, "An ended, quiet thread is no longer followed")
    }

    func testRotationKeepsReadingTheOldTailBeforeTheNewFile() throws {
        let home = try home(); var state = CodexHookState(), now = Date()
        try append(home, "UserPromptSubmit", turn: "t1")
        state.read(home: home, now: now, signature: signature)
        try append(home, "Stop", turn: "t1")
        try FileManager.default.moveItem(at: CodexHookSpool.current(home: home), to: CodexHookSpool.previous(home: home))
        try append(home, "UserPromptSubmit", turn: "t2")
        state.read(home: home, now: now, signature: signature)
        XCTAssertEqual(state.threads[thread]?.openTurn, "t2", "The rotated file's Stop and the new file's start both apply, in order")
    }

    func testOldRowsAndForeignTranscriptsAreIgnored() throws {
        let home = try home(); var state = CodexHookState(), now = Date()
        try append(home, "UserPromptSubmit", turn: "old", at: now.addingTimeInterval(-CodexHookState.retention - 60))
        try append(home, "UserPromptSubmit", turn: "t1", transcript: "/etc/rollout.jsonl")
        state.read(home: home, now: now, signature: signature)
        XCTAssertEqual(state.threads[thread]?.openTurn, "t1")
        XCTAssertNil(state.threads[thread]?.transcript, "A transcript outside the Codex home is never followed")
    }

    func testSubagentsAreFoundByNameWhileRunningAndByPathWhenTheyStop() throws {
        let home = try home(); var state = CodexHookState(), now = Date()
        let parent = home.appendingPathComponent("sessions/2026/11/21/rollout-2026-11-21T10-00-00-\(thread).jsonl")
        let childFile = parent.deletingLastPathComponent().appendingPathComponent("rollout-2026-11-21T10-01-00-\(child).jsonl")
        try FileManager.default.createDirectory(at: parent.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: parent); try Data().write(to: childFile)
        try append(home, "UserPromptSubmit", turn: "t1", transcript: parent.path)
        try append(home, "SubagentStart", turn: "c1", agent: child, transcript: parent.path)
        state.read(home: home, now: now, signature: signature)
        XCTAssertNil(state.children[child]?.transcript)
        state.locateChildren(home: home, now: now) { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
        XCTAssertEqual(state.children[child]?.transcript?.lastPathComponent, childFile.lastPathComponent)
        XCTAssertEqual(Set(state.transcripts(now: now, recent: 60).map(\.url.lastPathComponent)), [parent.lastPathComponent, childFile.lastPathComponent])
        try append(home, "SubagentStop", turn: "c1", agent: child, transcript: parent.path, agentTranscript: childFile.path)
        state.read(home: home, now: now, signature: signature)
        XCTAssertNotNil(state.children[child]?.stoppedAt)
    }
}

final class CodexHookReaderTests: XCTestCase {
    private let thread = "019a0000-0000-7000-8000-000000000021"
    private func record(_ type: String, _ payload: [String: Any], at date: Date) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": ISO8601DateFormatter().string(from: date), "payload": payload]) + Data([10])
    }
    private func temporaryHome(_ prefix: String) -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }
    /// A rollout that opens turn `t1` at `start`.
    private func rollout(_ home: URL, _ id: String, start: Date) throws -> URL {
        let folder = home.appendingPathComponent("sessions/2026/11/21", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-2026-11-21T10-00-00-\(id).jsonl")
        try (record("session_meta", ["id": id, "originator": "Codex Desktop", "cwd": "/fixture"], at: start)
            + record("event_msg", ["type": "task_started", "turn_id": "t1"], at: start)).write(to: file)
        return file
    }
    private func append(_ file: URL, _ data: Data) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd(); try handle.write(contentsOf: data)
    }
    private func phase(_ activities: [SessionActivity], _ thread: String) -> ActivityPhase? {
        activities.first { $0.threadID == thread }?.phase
    }

    func testRolloutAndHooksShareCompactionEvidenceAcrossReads() async throws {
        let home = temporaryHome("pacer-context-"), start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let file = try rollout(home, thread, start: start)
        let reader = LocalActivityReader()
        func at(_ seconds: Int) -> Date { start.addingTimeInterval(Double(seconds)) }
        func hook(_ event: String, _ seconds: Int) throws {
            try CodexHookFixture.announce([file], home: home, event: event, turn: "t1", at: at(seconds))
        }
        func read(_ seconds: Int) async throws -> SessionActivity {
            let snapshot = await reader.read(home: home, now: at(seconds))
            return try XCTUnwrap(snapshot.activities.first)
        }
        func usage(_ used: Int, _ seconds: Int) throws {
            try append(file, record("event_msg", ["type": "token_count", "info": [
                "last_token_usage": ["total_tokens": used], "model_context_window": 112_000,
                "total_token_usage": ["total_tokens": 1_000_000]]], at: at(seconds)))
        }
        try hook("UserPromptSubmit", 0)
        try usage(76_000, 1)
        try hook("PreCompact", 2)
        let compacting = try await read(3)
        XCTAssertEqual(compacting.contextLevel?.fraction, 0.64)
        XCTAssertEqual(compacting.compactingSince(at: at(3)), at(2))
        try append(file, record("compacted", [:], at: at(5)))
        let compacted = try await read(5)
        XCTAssertNil(compacted.contextLevel)
        XCTAssertNil(compacted.compactingSince(at: at(5)))
        try usage(13_000, 6)
        try append(file, record("event_msg", ["type": "item_completed", "thread_id": thread, "turn_id": "t1",
            "started_at_ms": Int(at(2).timeIntervalSince1970 * 1000), "item": ["type": "ContextCompaction"]], at: at(7)))
        try hook("PostCompact", 8)
        let after = try await read(8)
        XCTAssertEqual(after.contextLevel?.usedTokens, 13_000)
        XCTAssertNil(after.compactingSince(at: at(8)))
        try append(file, record("compacted", [:], at: at(10)))
        let marker = try await read(10)
        XCTAssertNil(marker.contextLevel)
        XCTAssertEqual(marker.phase, .running)
        try usage(26_000, 11)
        try hook("PreCompact", 12)
        try hook("PostCompact", 13)
        try CodexHookFixture.announce([file], home: home, turn: "next", at: at(14))
        try append(file, record("event_msg", ["type": "task_started", "turn_id": "next"], at: at(14)))
        let newerTurn = try await read(15)
        XCTAssertNil(newerTurn.contextLevel, "A new prompt cannot revive usage invalidated by the previous turn's PostCompact")
        XCTAssertNil(newerTurn.compactingSince(at: at(15)))
    }

    /// A Codex that crashed sends no Stop or SessionEnd. A turn the reader already
    /// follows stops running once neither its log nor its hook has said anything
    /// for the hook's limit, while a turn whose log keeps moving runs on, however long.
    func testACrashedTurnStopsRunningAfterTheHookLimitWhileALongActiveTurnRunsOn() async throws {
        let home = temporaryHome("pacer-hook-crash-"), start = Date().addingTimeInterval(-5 * 3600)
        let crashed = "019a0000-0000-7000-8000-000000000031", active = "019a0000-0000-7000-8000-000000000032"
        let crashedFile = try rollout(home, crashed, start: start), activeFile = try rollout(home, active, start: start)
        try CodexHookFixture.announce([crashedFile, activeFile], home: home, turn: "t1", at: start)
        let reader = LocalActivityReader()
        let first = await reader.read(home: home, now: start.addingTimeInterval(2))
        XCTAssertEqual(phase(first.activities, crashed), .running)
        XCTAssertEqual(phase(first.activities, active), .running)

        // Four hours on, the active turn writes every ten minutes; the crashed one says nothing.
        for minute in stride(from: 10, through: 240, by: 10) {
            let at = start.addingTimeInterval(TimeInterval(minute * 60))
            try append(activeFile, record("event_msg", ["type": "token_count", "turn_id": "t1"], at: at))
            let result = await reader.read(home: home, now: at.addingTimeInterval(1))
            XCTAssertEqual(phase(result.activities, active), .running, "A turn whose log moves runs on at minute \(minute)")
            if minute <= 170 {
                XCTAssertEqual(phase(result.activities, crashed), .running, "The hook holds a quiet turn open for three hours, minute \(minute)")
            }
        }
        let late = await reader.read(home: home, now: start.addingTimeInterval(4 * 3600 + 60))
        XCTAssertNotEqual(phase(late.activities, crashed), .running, "Four hours without a word from the log or the hook")
        XCTAssertNotNil(phase(late.activities, crashed), "The task stays listed, unconfirmed")
        XCTAssertEqual(phase(late.activities, active), .running)
    }

    /// A Codex killed or shut down mid-turn sends nothing more. Once the turn's log
    /// has been quiet for two minutes, Pacer asks whether any process still holds
    /// its rollout open; none means the writer is gone, long before the hook's limit.
    func testAQuietTurnWhoseRolloutNoProcessHoldsStopsRunning() async throws {
        final class Calls: @unchecked Sendable {
            private let lock = NSLock(); private var names: [String] = []
            func note(_ name: String) { lock.lock(); names.append(name); lock.unlock() }
            var all: [String] { lock.lock(); defer { lock.unlock() }; return names }
        }
        let home = temporaryHome("pacer-hook-writer-"), start = Date().addingTimeInterval(-3600)
        let lost = "019a0000-0000-7000-8000-000000000041", held = "019a0000-0000-7000-8000-000000000042"
        let unknown = "019a0000-0000-7000-8000-000000000043"
        let files = try [lost, held, unknown].map { try rollout(home, $0, start: start) }
        try CodexHookFixture.announce(files, home: home, turn: "t1", at: start)
        let calls = Calls()
        let reader = LocalActivityReader(writerProbe: { file, _ in
            calls.note(file.lastPathComponent)
            if file.lastPathComponent.contains(lost) { return false }
            return file.lastPathComponent.contains(held) ? true : nil
        })

        let early = await reader.read(home: home, now: start.addingTimeInterval(60))
        for thread in [lost, held, unknown] { XCTAssertEqual(phase(early.activities, thread), .running) }
        XCTAssertTrue(calls.all.isEmpty, "A log quiet for a minute is a tool still running")

        let quiet = await reader.read(home: home, now: start.addingTimeInterval(180))
        XCTAssertEqual(phase(quiet.activities, lost), .unknown, "No process holds the rollout: the writer is gone")
        XCTAssertEqual(phase(quiet.activities, held), .running, "Codex still holds the rollout")
        XCTAssertEqual(phase(quiet.activities, unknown), .running, "An unanswered probe keeps the earlier limits")
        XCTAssertEqual(calls.all.count, 3)

        let soon = await reader.read(home: home, now: start.addingTimeInterval(200))
        XCTAssertEqual(calls.all.count, 3, "Asked at most once a minute")
        let next = await reader.nextRunningExpiry
        XCTAssertEqual(next, start.addingTimeInterval(240), "The next read is due when the next probe is")
        XCTAssertEqual(phase(soon.activities, held), .running)

        try append(files[1], record("event_msg", ["type": "token_count", "turn_id": "t1"], at: start.addingTimeInterval(230)))
        _ = await reader.read(home: home, now: start.addingTimeInterval(250))
        XCTAssertEqual(calls.all.filter { $0.contains(held) }.count, 1, "A log that moved again is not asked about until it is quiet again")
    }

    func testWriterExitSupersedesOnlyOlderRunningHints() async throws {
        let home = temporaryHome("pacer-child-writer-"), start = Date().addingTimeInterval(-600)
        let file = try rollout(home, thread, start: start)
        try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
        func hint(at time: Date) -> [String: SessionActivity.SubagentEvidence] {
            [thread: .init(parentThreadID: "019a0000-0000-7000-8000-000000000099", state: "running", observedAt: time)]
        }
        let reader = LocalActivityReader(writerProbe: { _, _ in false })
        let lost = await reader.read(home: home, now: start.addingTimeInterval(180), subagentStates: hint(at: start))
        XCTAssertEqual(phase(lost.activities, thread), .unknown)
        let later = start.addingTimeInterval(240)
        let recovered = await reader.read(home: home, now: later, subagentStates: hint(at: later))
        XCTAssertEqual(phase(recovered.activities, thread), .running)
    }

    func testPausedGoalKeepsItsDeadlineAfterThePhysicalTurnEnds() async throws {
        let home = temporaryHome("pacer-paused-goal-"), start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 600)
        let file = try rollout(home, thread, start: start)
        try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
        try append(file, record("event_msg", ["type": "thread_goal_updated", "threadId": thread, "turnId": "t1",
            "goal": ["status": "paused", "createdAt": start.timeIntervalSince1970, "updatedAt": start.timeIntervalSince1970 + 1]], at: start.addingTimeInterval(1)))
        try append(file, record("event_msg", ["type": "task_complete", "turn_id": "t1"], at: start.addingTimeInterval(2)))
        let reader = LocalActivityReader(writerProbe: { _, _ in XCTFail("A confirmed goal pause needs no writer check"); return false })
        let result = await reader.read(home: home, now: start.addingTimeInterval(182))
        XCTAssertNotNil(result.activities.first?.codexGoalPause)
        XCTAssertEqual(result.activities.first?.codexGoalDeadline, start.addingTimeInterval(902))
    }

    /// SessionEnd closes a turn the log never ended, and its open question with it;
    /// the thread's next turn can ask again.
    func testSessionEndClearsAPendingQuestionAndTheNextTurnCanAskAgain() async throws {
        let home = temporaryHome("pacer-hook-question-"), start = Date().addingTimeInterval(-120)
        let thread = "019a0000-0000-7000-8000-000000000033"
        let file = try rollout(home, thread, start: start)
        func question(_ turn: String, _ call: String, at second: TimeInterval) throws -> Data {
            try record("response_item", ["type": "function_call", "name": "request_user_input_async", "call_id": call,
                                         "arguments": #"{"questions":[{"title":"synthetic"}]}"#], at: start.addingTimeInterval(second))
                + record("response_item", ["type": "function_call_output", "call_id": call, "output": #"{"accepted":true}"#],
                         at: start.addingTimeInterval(second + 1))
        }
        try append(file, question("t1", "first", at: 2))
        try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
        let reader = LocalActivityReader()
        let asking = await reader.read(home: home, now: start.addingTimeInterval(4))
        XCTAssertEqual(asking.requests.filter { $0.kind == .input }.count, 1)

        try CodexHookFixture.announce([file], home: home, event: "SessionEnd", at: start.addingTimeInterval(5))
        let closed = await reader.read(home: home, now: start.addingTimeInterval(6))
        XCTAssertNotEqual(phase(closed.activities, thread), .running)
        XCTAssertTrue(closed.requests.isEmpty, "A closed session has no question waiting")

        try CodexHookFixture.announce([file], home: home, turn: "t2", at: start.addingTimeInterval(7))
        try append(file, record("event_msg", ["type": "task_started", "turn_id": "t2"], at: start.addingTimeInterval(7)) + question("t2", "second", at: 8))
        let next = await reader.read(home: home, now: start.addingTimeInterval(10))
        XCTAssertEqual(phase(next.activities, thread), .running)
        XCTAssertEqual(next.requests.filter { $0.kind == .input }.count, 1, "The next turn's question shows")
    }

    private func computerUse(_ call: String, at date: Date, namespace: String = "mcp__cua_repl",
                             arguments: String = #"{"code":"await cua.getApp(\"Fixture\")"}"#) throws -> Data {
        try record("response_item", ["type": "function_call", "name": "js", "namespace": namespace,
                                     "call_id": call, "arguments": arguments], at: date)
    }

    private func review(at date: Date, turn: String = "t1") throws -> Data {
        try record("event_msg", ["type": "raw_response_completed", "guardian": ["parent_turn_id": turn]], at: date)
    }

    func testComputerUseWakesOnceAndWaitsForItsOwnOutputWithEitherReviewer() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
        for (reviewer, dueAt) in [("auto_review", at(10)), ("user", at(7)), ("guardian_subagent", at(17))] {
            let home = temporaryHome("pacer-app-access-"), file = try rollout(home, thread, start: start)
            let reader = LocalActivityReader()
            let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { start })
            let source = recorder.bind(.codex, home: home)
            try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
            try append(file, record("turn_context", ["turn_id": "t1", "approvals_reviewer": reviewer], at: at(1))
                + computerUse("app-call", at: at(2)))
            if reviewer == "auto_review" { try append(file, review(at: at(5))) }
            let before = await reader.read(home: home, now: dueAt.addingTimeInterval(-1), history: source)
            XCTAssertTrue(before.requests.isEmpty)
            let deadline = await reader.nextRunningExpiry
            XCTAssertEqual(deadline, dueAt)
            let due = await reader.read(home: home, now: dueAt, metricsOnly: true, history: source)
            let request = try XCTUnwrap(due.requests.first)
            XCTAssertEqual(due.requests.count, 1)
            XCTAssertEqual(request.kind, .approval)
            XCTAssertTrue(request.isCodexAppAccess)
            XCTAssertEqual(request.threadID, thread)
            XCTAssertEqual(request.detectedAt, dueAt)
            XCTAssertFalse(request.isBackfill)
            XCTAssertFalse(request.id.contains("app-call"))
            let next = await reader.nextRunningExpiry
            XCTAssertGreaterThan(try XCTUnwrap(next), at(60))
            var state = ActivityApplicationState(), sound = TaskAlertSoundPolicy()
            state.replaceHarness(.codex, with: .init(activities: due.activities, requests: due.requests))
            let update = state.reconcile(at: dueAt, retention: 60, visibility: .init())
            let tasks = state.presentation(at: dueAt)
            XCTAssertEqual(tasks.header(symbol: { $0.rawValue }).attention, .approval)
            XCTAssertEqual(tasks.rows.first?.attention, .approval)
            XCTAssertEqual(update.notices.map(\.kind), [.waitingForInput])
            let arrivals = state.alertItems(for: update.notices, tasks: tasks)
            XCTAssertEqual(IslandAlertPresentation(arrivals: arrivals)?.latest.kind, .waiting)
            XCTAssertNotNil(sound.consume(arrivals, enabled: true, uptime: dueAt.timeIntervalSince(start)))
            if reviewer == "guardian_subagent" { try append(file, review(at: at(18))) }
            try append(file, record("response_item", ["type": "function_call_output", "call_id": "other"], at: at(19)))
            let still = await reader.read(home: home, now: at(20), metricsOnly: true, history: source)
            XCTAssertEqual(still.requests, [request])
            state.replaceHarness(.codex, with: .init(activities: still.activities, requests: still.requests))
            XCTAssertTrue(state.reconcile(at: at(20), retention: 60, visibility: .init()).notices.isEmpty)
            try append(file, record("response_item", ["type": "function_call_output", "call_id": "app-call"], at: at(50)))
            let after = await reader.read(home: home, now: at(54), metricsOnly: true, history: source)
            XCTAssertTrue(after.requests.isEmpty)
            XCTAssertEqual(after.activities.first?.phase, .running)
            await recorder.flush()
            let days = await recorder.records(in: .init(start: start, duration: 60))
            let segment = try XCTUnwrap(HistoryDay.joinedSegments(days).first)
            XCTAssertEqual(segment.marks.filter { $0.state == .waitingForUser }, [.init(at: dueAt.historyMS, state: .waitingForUser)])
            XCTAssertEqual(segment.marks.last, .init(at: at(50).historyMS, state: .running))
        }
    }

    func testLaterReviewsMoveOnlyTheOpenCallsStillAwaitingReview() async throws {
        let home = temporaryHome("pacer-app-review-"), start = Date(timeIntervalSince1970: 1_800_000_000)
        func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
        let file = try rollout(home, thread, start: start), reader = LocalActivityReader()
        try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
        try append(file, record("turn_context", ["turn_id": "t1", "approvals_reviewer": "guardian_subagent"], at: start)
            + review(at: at(1)) + computerUse("first", at: at(2)) + review(at: at(3), turn: "other"))
        let initial = await reader.read(home: home, now: at(9))
        XCTAssertTrue(initial.requests.isEmpty)
        let provisional = await reader.nextRunningExpiry
        XCTAssertEqual(provisional, at(17))

        try append(file, review(at: at(13)) + computerUse("second", at: at(14), namespace: "mcp__node_repl",
            arguments: #"{"code":"await sky.get_app_state({app: \"Fixture\"})","timeout_ms":60000}"#))
        let reviewed = await reader.read(home: home, now: at(17), metricsOnly: true)
        XCTAssertTrue(reviewed.requests.isEmpty)
        let revised = await reader.nextRunningExpiry
        XCTAssertEqual(revised, at(18))
        let first = await reader.read(home: home, now: at(18), metricsOnly: true)
        XCTAssertEqual(first.requests.map(\.detectedAt), [at(18)])

        try append(file, review(at: at(19)))
        let still = await reader.read(home: home, now: at(19), metricsOnly: true)
        XCTAssertEqual(still.requests, first.requests)
        try append(file, record("response_item", ["type": "function_call_output", "call_id": "first"], at: at(20)))
        let answered = await reader.read(home: home, now: at(20), metricsOnly: true)
        XCTAssertTrue(answered.requests.isEmpty)
        let remaining = await reader.nextRunningExpiry
        XCTAssertEqual(remaining, at(24))
        let second = await reader.read(home: home, now: at(24), metricsOnly: true)
        XCTAssertEqual(second.requests.map(\.detectedAt), [at(24)])
        XCTAssertNotEqual(first.requests.first?.id, second.requests.first?.id)
    }

    func testQuickComputerUseAndOrdinarySlowToolsNeverAskForAccess() async throws {
        let home = temporaryHome("pacer-app-quick-"), start = Date(timeIntervalSince1970: 1_800_000_000)
        let file = try rollout(home, thread, start: start), reader = LocalActivityReader()
        try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
        try append(file, record("turn_context", ["turn_id": "t1", "approvals_reviewer": "auto_review"], at: start)
            + computerUse("quick", at: start)
            + computerUse("ordinary", at: start, namespace: "mcp__other")
            + record("response_item", ["type": "function_call", "namespace": "mcp__cua_repl",
                                       "name": "js_reset", "call_id": "reset"], at: start)
            + review(at: start.addingTimeInterval(1)))
        _ = await reader.read(home: home, now: start.addingTimeInterval(1))
        try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", turn: "t1",
                                      approval: "mcp", at: start.addingTimeInterval(1))
        try append(file, record("response_item", ["type": "function_call_output", "call_id": "quick"],
                                at: start.addingTimeInterval(3)))
        let early = await reader.read(home: home, now: start.addingTimeInterval(4))
        XCTAssertTrue(early.requests.isEmpty)
        let next = await reader.nextRunningExpiry
        XCTAssertGreaterThan(try XCTUnwrap(next), start.addingTimeInterval(60))
        let late = await reader.read(home: home, now: start.addingTimeInterval(60))
        XCTAssertTrue(late.requests.isEmpty)
    }

    func testOverdueComputerUseIsQuietOnAttachAndClosesOnTerminalEvidence() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for ending in ["task_complete", "turn_aborted", "Interrupt", "Stop"] {
            let home = temporaryHome("pacer-app-overdue-"), file = try rollout(home, thread, start: start)
            let reader = LocalActivityReader(), now = start.addingTimeInterval(80)
            try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
            try append(file, computerUse("long", at: start, namespace: "mcp__node_repl",
                                         arguments: #"{"code":"fixture","timeout_ms":60000}"#))
            let read = await reader.read(home: home, now: now)
            let request = try XCTUnwrap(read.requests.first)
            XCTAssertEqual(request.detectedAt, start.addingTimeInterval(65))
            XCTAssertTrue(request.isBackfill)
            var policy = AttentionPolicy(), sound = TaskAlertSoundPolicy()
            let notice = try XCTUnwrap(policy.requestNotices(read.requests).first)
            let row = ActivityTaskRowPresentation(activity: request.activity, unread: false, at: now)
            let item = try XCTUnwrap(IslandAlertPresentation.Item(notice: notice, rows: [row], requests: read.requests))
            XCTAssertNil(sound.consume([item], enabled: true, uptime: 10))
            if ending == "Stop" || ending == "Interrupt" {
                try CodexHookFixture.announce([file], home: home, event: ending, turn: "t1", at: now)
            } else {
                try append(file, record("event_msg", ["type": ending, "turn_id": "t1"], at: now))
            }
            let closed = await reader.read(home: home, now: now.addingTimeInterval(1), metricsOnly: true)
            XCTAssertTrue(closed.requests.isEmpty, ending)
        }
    }

    func testOverdueComputerUseBeyondTurnAnchorFollowsOnlyTheOpenHookTurn() async throws {
        let home = temporaryHome("pacer-app-tail-"), start = Date(timeIntervalSince1970: 1_800_000_000)
        let file = try rollout(home, thread, start: start)
        try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
        try append(file, record("response_item", ["type": "function_call_output", "call_id": "other",
            "output": String(repeating: "x", count: 8 * 1024 * 1024)], at: start.addingTimeInterval(1)))
        try append(file, computerUse("access", at: start.addingTimeInterval(2))
            + record("token_usage_record", ["thread_id": thread, "turn_id": "t1"], at: start.addingTimeInterval(3)))
        let now = start.addingTimeInterval(1800)
        let result = await LocalActivityReader().read(home: home, now: now)
        XCTAssertEqual(result.requests.map(\.kind), [.approval])
        XCTAssertEqual(result.requests.first?.detectedAt, start.addingTimeInterval(17))
        XCTAssertTrue(try XCTUnwrap(result.requests.first).isBackfill)
        XCTAssertNil(result.activities.first?.codexApprovalReviewer)
        try CodexHookFixture.announce([file], home: home, turn: "t2", at: now)
        let stale = await LocalActivityReader().read(home: home, now: now)
        XCTAssertTrue(stale.requests.isEmpty)
    }

    func testPermissionRequestsWaitUntilTheLogMovesOnAndSessionEndStopsARunningTurn() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-hook-reader-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let start = Date().addingTimeInterval(-60)
        let day = home.appendingPathComponent("sessions/2026/11/21", isDirectory: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let file = day.appendingPathComponent("rollout-2026-11-21T10-00-00-\(thread).jsonl")
        try (record("session_meta", ["id": thread, "originator": "Codex Desktop", "cwd": "/fixture"], at: start)
            + record("event_msg", ["type": "task_started", "turn_id": "t1"], at: start.addingTimeInterval(1))
            + record("turn_context", ["turn_id": "t1"], at: start.addingTimeInterval(2))).write(to: file)
        let reader = LocalActivityReader()
        try CodexHookFixture.announce([file], home: home, turn: "t1", at: start.addingTimeInterval(1))
        try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", turn: "t1", approval: "exec", at: start.addingTimeInterval(5))
        let waiting = await reader.read(home: home, now: start.addingTimeInterval(6))
        XCTAssertEqual(waiting.activities.first?.phase, .running)
        XCTAssertEqual(waiting.requests.map(\.kind), [.approval])
        XCTAssertEqual(waiting.requests.first?.threadID, thread)
        XCTAssertTrue(waiting.watchURLs.contains(CodexHookSpool.current(home: home)), "Appends to the spool wake the reader")

        // The command ran after the user's answer: the log moved past the request.
        let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd()
        try handle.write(contentsOf: record("event_msg", ["type": "exec_command_end", "turn_id": "t1"], at: start.addingTimeInterval(9))); try handle.close()
        let answered = await reader.read(home: home, now: start.addingTimeInterval(10))
        XCTAssertTrue(answered.requests.isEmpty)
        XCTAssertEqual(answered.activities.first?.phase, .running)

        try CodexHookFixture.announce([file], home: home, event: "SessionEnd", at: start.addingTimeInterval(12))
        let closed = await reader.read(home: home, now: start.addingTimeInterval(13))
        XCTAssertNotEqual(closed.activities.first?.phase, .running, "A Codex that quit mid-turn cannot leave the task running")
        let last = await reader.lastHookRow
        XCTAssertEqual(last?.timeIntervalSince1970 ?? 0, start.addingTimeInterval(12).timeIntervalSince1970, accuracy: 0.01)
    }

    /// Codex Desktop's Approve for Me sends a turn's approvals to Codex's own reviewer, yet
    /// Codex still fires PermissionRequest; the command then runs with no answer from the user.
    /// A turn whose context names the user as reviewer waits for them, as before.
    func testAPermissionRequestCodexReviewsItselfDoesNotWaitForTheUser() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-hook-reviewer-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let start = Date().addingTimeInterval(-120)
        let day = home.appendingPathComponent("sessions/2026/11/21", isDirectory: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let file = day.appendingPathComponent("rollout-2026-11-21T10-00-00-\(thread).jsonl")
        try record("session_meta", ["id": thread, "originator": "Codex Desktop", "cwd": "/fixture"], at: start).write(to: file)
        let reader = LocalActivityReader()
        for (index, reviewer) in ["auto_review", "user", "guardian_subagent"].enumerated() {
            let turn = "t\(index + 1)", at = start.addingTimeInterval(Double(index) * 30)
            let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd()
            try handle.write(contentsOf: record("event_msg", ["type": "task_started", "turn_id": turn], at: at.addingTimeInterval(1))
                + record("turn_context", ["turn_id": turn, "model": "gpt-fixture", "approval_policy": "on-request", "approvals_reviewer": reviewer],
                         at: at.addingTimeInterval(1.1)))
            try handle.close()
            try CodexHookFixture.announce([file], home: home, turn: turn, at: at.addingTimeInterval(1))
            try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", turn: turn, approval: "exec", at: at.addingTimeInterval(5))
            let read = await reader.read(home: home, now: at.addingTimeInterval(6))
            XCTAssertEqual(read.activities.first?.phase, .running, reviewer)
            XCTAssertEqual(read.requests.map(\.kind), reviewer == "user" ? [.approval] : [],
                           "\(reviewer): only a turn the user reviews waits for them")
        }
    }

    func testNewTurnWaitsForItsContextBeforeShowingAPermissionRequest() async throws {
        let home = temporaryHome("pacer-reviewer-change-"), start = Date().addingTimeInterval(-60)
        let file = try rollout(home, thread, start: start)
        try append(file, record("turn_context", ["turn_id": "t1", "approvals_reviewer": "auto_review"], at: start.addingTimeInterval(1)))
        try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
        let reader = LocalActivityReader()
        let first = await reader.read(home: home, now: start.addingTimeInterval(2))
        XCTAssertEqual(first.activities.first?.codexReviewsApprovals, true)

        try append(file, record("event_msg", ["type": "task_complete", "turn_id": "t1"], at: start.addingTimeInterval(3))
            + record("event_msg", ["type": "task_started", "turn_id": "t2"], at: start.addingTimeInterval(4)))
        try CodexHookFixture.announce([file], home: home, turn: "t2", at: start.addingTimeInterval(4))
        try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", turn: "t2", approval: "exec", at: start.addingTimeInterval(5))
        let next = await reader.read(home: home, now: start.addingTimeInterval(6))
        XCTAssertEqual(next.activities.first?.turnID, "t2")
        XCTAssertTrue(next.requests.isEmpty)

        try append(file, record("turn_context", ["turn_id": "t2", "approvals_reviewer": "user"], at: start.addingTimeInterval(4)))
        let confirmed = await reader.read(home: home, now: start.addingTimeInterval(7))
        XCTAssertEqual(confirmed.requests.map(\.kind), [.approval])
    }

    func testAttachingToALongTurnRecoversItsApprovalReviewer() async throws {
        let home = temporaryHome("pacer-reviewer-attach-"), start = Date().addingTimeInterval(-60)
        let file = try rollout(home, thread, start: start)
        try append(file, record("turn_context", ["turn_id": "t1", "approvals_reviewer": "guardian_subagent"], at: start.addingTimeInterval(1))
            + record("response_item", ["type": "function_call_output", "output": String(repeating: "x", count: 600_000)], at: start.addingTimeInterval(2)))
        try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
        try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", turn: "t1", approval: "exec", at: start.addingTimeInterval(5))

        let read = await LocalActivityReader().read(home: home, now: start.addingTimeInterval(6))
        let activity = try XCTUnwrap(read.activities.first)
        XCTAssertEqual(activity.turnID, "t1")
        XCTAssertEqual(activity.phase, .running)
        XCTAssertTrue(activity.codexReviewsApprovals)
        XCTAssertTrue(read.requests.isEmpty)
    }

    /// A nil reader leaves the first read until after the large append.
    private func largeApprovalRollout(_ home: URL, start: Date, reviewer: String, reader: LocalActivityReader?,
                                      bytes: Int = 8 * 1024 * 1024 + 1) async throws -> URL {
        let file = try rollout(home, thread, start: start)
        try append(file, record("turn_context", ["turn_id": "t1", "approvals_reviewer": reviewer], at: start.addingTimeInterval(1)))
        try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
        if let reader {
            let before = await reader.read(home: home, now: start.addingTimeInterval(2))
            XCTAssertEqual(before.activities.first?.turnID, "t1")
            XCTAssertEqual(before.activities.first?.codexReviewsApprovals, reviewer != "user")
        }

        // Count both records and their newlines in the append size.
        func output(_ count: Int) throws -> Data {
            try record("response_item", ["type": "function_call_output", "call_id": "c1", "output": String(repeating: "x", count: count)],
                       at: start.addingTimeInterval(3))
        }
        let work = try record("response_item", ["type": "reasoning"], at: start.addingTimeInterval(4))
        let padding = try bytes - output(0).count - work.count
        var data = try output(padding)
        data.append(work)
        XCTAssertEqual(data.count, bytes)
        try append(file, data)
        try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", turn: "t1", approval: "exec", at: start.addingTimeInterval(5))
        return file
    }

    func testAutoReviewKeepsItsTurnAtExactlyEightMiB() async throws {
        let home = temporaryHome("pacer-review-limit-"), start = Date().addingTimeInterval(-60)
        let reader = LocalActivityReader()
        _ = try await largeApprovalRollout(home, start: start, reviewer: "auto_review", reader: reader, bytes: 8 * 1024 * 1024)
        let read = await reader.read(home: home, now: start.addingTimeInterval(6))
        let activity = try XCTUnwrap(read.activities.first)
        XCTAssertEqual(activity.phase, .running)
        XCTAssertEqual(activity.turnID, "t1")
        XCTAssertTrue(activity.codexReviewsApprovals)
        XCTAssertTrue(read.requests.isEmpty)
    }

    private func requestOnNextTurn(_ file: URL, home: URL, start: Date, reviewer: String) throws {
        try append(file, record("event_msg", ["type": "task_started", "turn_id": "t2"], at: start.addingTimeInterval(7))
            + record("turn_context", ["turn_id": "t2", "approvals_reviewer": reviewer], at: start.addingTimeInterval(8)))
        try CodexHookFixture.announce([file], home: home, turn: "t2", at: start.addingTimeInterval(7))
        try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", turn: "t2", approval: "exec", at: start.addingTimeInterval(9))
    }

    func testAutoReviewStaysSilentOneByteOverEightMiBAndTheNextUserTurnAlerts() async throws {
        let home = temporaryHome("pacer-review-auto-"), start = Date().addingTimeInterval(-60)
        let reader = LocalActivityReader()
        let file = try await largeApprovalRollout(home, start: start, reviewer: "auto_review", reader: reader)
        let read = await reader.read(home: home, now: start.addingTimeInterval(6))
        let activity = try XCTUnwrap(read.activities.first)
        XCTAssertEqual(activity.phase, .running)
        XCTAssertNil(activity.turnID)
        XCTAssertEqual(activity.codexApprovalReviewer?.kind, .auto)
        XCTAssertTrue(read.requests.isEmpty)

        try requestOnNextTurn(file, home: home, start: start, reviewer: "user")
        let next = await reader.read(home: home, now: start.addingTimeInterval(10))
        XCTAssertEqual(next.activities.first?.turnID, "t2")
        XCTAssertEqual(next.requests.map(\.kind), [.approval])
        XCTAssertEqual(next.requests.first?.id, LocalActivityReader.approvalPrefix + thread + ":t2")
    }

    func testUserApprovalSurvivesALargeAppendAndTheNextAutoTurnStaysSilent() async throws {
        let home = temporaryHome("pacer-review-user-"), start = Date().addingTimeInterval(-60)
        let reader = LocalActivityReader()
        let file = try await largeApprovalRollout(home, start: start, reviewer: "user", reader: reader)
        let read = await reader.read(home: home, now: start.addingTimeInterval(6))
        let activity = try XCTUnwrap(read.activities.first)
        XCTAssertEqual(activity.phase, .running)
        XCTAssertNil(activity.turnID)
        XCTAssertEqual(read.requests.map(\.kind), [.approval])
        XCTAssertEqual(read.requests.first?.id, LocalActivityReader.approvalPrefix + thread + ":t1")
        XCTAssertEqual(read.requests.first?.isBackfill, false)

        try requestOnNextTurn(file, home: home, start: start, reviewer: "auto_review")
        let next = await reader.read(home: home, now: start.addingTimeInterval(10))
        XCTAssertEqual(next.activities.first?.turnID, "t2")
        XCTAssertEqual(next.activities.first?.codexReviewsApprovals, true)
        XCTAssertTrue(next.requests.isEmpty)
    }

    private func checkColdAttach(reviewer: String) async throws {
        let home = temporaryHome("pacer-review-cold-"), start = Date().addingTimeInterval(-60)
        _ = try await largeApprovalRollout(home, start: start, reviewer: reviewer, reader: nil)
        let read = await LocalActivityReader().read(home: home, now: start.addingTimeInterval(6))
        let activity = try XCTUnwrap(read.activities.first)
        XCTAssertEqual(activity.phase, .running)
        XCTAssertNil(activity.turnID)
        XCTAssertNil(activity.codexApprovalReviewer)
        XCTAssertTrue(read.requests.isEmpty)
    }

    func testColdAttachBeyondEightMiBSkipsAutoReview() async throws {
        try await checkColdAttach(reviewer: "auto_review")
    }

    func testColdAttachBeyondEightMiBAlsoSkipsUserApprovals() async throws {
        try await checkColdAttach(reviewer: "user")
    }

    func testReattachmentKeepsTheReviewerButStopClosesTheHookTurn() async throws {
        let home = temporaryHome("pacer-review-reattach-"), start = Date().addingTimeInterval(-60)
        let file = try rollout(home, thread, start: start)
        try append(file, record("turn_context", ["turn_id": "t1", "approvals_reviewer": "user"], at: start.addingTimeInterval(1)))
        try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
        let reader = LocalActivityReader()
        _ = await reader.read(home: home, now: start.addingTimeInterval(2))

        // A shorter rollout forces a new cursor with no turn anchor.
        try (record("session_meta", ["id": thread, "originator": "Codex Desktop"], at: start)
            + record("response_item", ["type": "reasoning"], at: start.addingTimeInterval(3))).write(to: file)
        try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", turn: "t1", approval: "exec", at: start.addingTimeInterval(4))
        let resumed = await reader.read(home: home, now: start.addingTimeInterval(5))
        let activity = try XCTUnwrap(resumed.activities.first)
        XCTAssertEqual(activity.phase, .running)
        XCTAssertNil(activity.turnID)
        XCTAssertNil(activity.codexApprovalReviewer)
        XCTAssertEqual(resumed.requests.map(\.kind), [.approval])

        try CodexHookFixture.announce([file], home: home, event: "Stop", turn: "t1", at: start.addingTimeInterval(6))
        try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", turn: "t1", approval: "exec", at: start.addingTimeInterval(7))
        let stopped = await reader.read(home: home, now: start.addingTimeInterval(8))
        XCTAssertEqual(stopped.activities.first?.phase, .running)
        XCTAssertTrue(stopped.requests.isEmpty)
    }

    func testStaleAndTurnlessPermissionRequestsStayHidden() async throws {
        let home = temporaryHome("pacer-review-stale-"), start = Date().addingTimeInterval(-60)
        let file = try rollout(home, thread, start: start)
        try append(file, record("turn_context", ["turn_id": "t1", "approvals_reviewer": "user"], at: start.addingTimeInterval(1)))
        try CodexHookFixture.announce([file], home: home, turn: "t1", at: start)
        let reader = LocalActivityReader()
        _ = await reader.read(home: home, now: start.addingTimeInterval(2))

        try append(file, record("event_msg", ["type": "task_started", "turn_id": "t2"], at: start.addingTimeInterval(3)))
        try CodexHookFixture.announce([file], home: home, turn: "t2", at: start.addingTimeInterval(3))
        try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", turn: "t1", approval: "exec", at: start.addingTimeInterval(4))
        let stale = await reader.read(home: home, now: start.addingTimeInterval(5))
        XCTAssertEqual(stale.activities.first?.turnID, "t2")
        XCTAssertTrue(stale.requests.isEmpty)

        try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", turn: "t2", approval: "exec", at: start.addingTimeInterval(6))
        let unknown = await reader.read(home: home, now: start.addingTimeInterval(7))
        XCTAssertTrue(unknown.requests.isEmpty, "Knowing who reviews t1 tells us nothing about t2")

        try append(file, record("turn_context", ["turn_id": "t2", "approvals_reviewer": "user"], at: start.addingTimeInterval(8)))
        try CodexHookFixture.announce([file], home: home, event: "PermissionRequest", approval: "exec", at: start.addingTimeInterval(9))
        let missing = await reader.read(home: home, now: start.addingTimeInterval(10))
        XCTAssertEqual(missing.activities.first?.phase, .running)
        XCTAssertTrue(missing.requests.isEmpty)
    }

    func testThreadsWithTheSameTurnIDDoNotShareAReviewer() async throws {
        let home = temporaryHome("pacer-review-threads-"), start = Date().addingTimeInterval(-60)
        let other = "019a0000-0000-7000-8000-000000000022"
        let first = try rollout(home, thread, start: start), second = try rollout(home, other, start: start)
        try append(first, record("turn_context", ["turn_id": "t1", "approvals_reviewer": "user"], at: start.addingTimeInterval(1)))
        // Neither a context naming the other thread nor one without a turn identifies this reviewer.
        try append(second, record("turn_context", ["thread_id": thread, "turn_id": "t1", "approvals_reviewer": "user"], at: start.addingTimeInterval(1))
            + record("turn_context", ["approvals_reviewer": "user"], at: start.addingTimeInterval(2)))
        try CodexHookFixture.announce([first, second], home: home, turn: "t1", at: start)
        try CodexHookFixture.announce([first, second], home: home, event: "PermissionRequest", turn: "t1", approval: "exec", at: start.addingTimeInterval(3))
        let read = await LocalActivityReader().read(home: home, now: start.addingTimeInterval(4))
        XCTAssertEqual(phase(read.activities, other), .running)
        XCTAssertEqual(read.requests.map(\.threadID), [thread])
    }

    func testASpoolAppendNamingANewRolloutIsFollowedByAMetricsOnlyRead() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-hook-append-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let start = Date().addingTimeInterval(-60)
        let reader = LocalActivityReader()
        func rollout(_ day: String, _ id: String) throws -> URL {
            let folder = home.appendingPathComponent("sessions/" + day, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("rollout-2026-11-21T10-00-00-\(id).jsonl")
            try (record("session_meta", ["id": id, "originator": "Codex Desktop", "cwd": "/fixture"], at: start)
                + record("event_msg", ["type": "task_started", "turn_id": "t1"], at: start.addingTimeInterval(1))).write(to: file)
            return file
        }
        let first = try rollout("2026/11/21", thread)
        try CodexHookFixture.announce([first], home: home, turn: "t1", at: start.addingTimeInterval(1))
        let initial = await reader.read(home: home, now: start.addingTimeInterval(2))
        XCTAssertEqual(initial.activities.count, 1)
        XCTAssertFalse(initial.watchURLs.contains(first.deletingLastPathComponent().deletingLastPathComponent()),
                       "The date folders are not watched, so the spool append is the only event for a new rollout")

        // A week-old conversation continues: only the spool file changed.
        let other = "019a0000-0000-7000-8000-000000000022"
        let older = try rollout("2026/11/14", other)
        try CodexHookFixture.announce([older], home: home, turn: "t1", at: start.addingTimeInterval(3))
        let appended = await reader.read(home: home, now: start.addingTimeInterval(4), metricsOnly: true)
        XCTAssertEqual(Set(appended.activities.compactMap(\.threadID)), [thread, other])
        XCTAssertTrue(appended.watchURLs.contains(older), "The newly named rollout is watched from then on")

        // Without new rows, a metrics-only read still only follows what it has.
        let quiet = await reader.read(home: home, now: start.addingTimeInterval(5), metricsOnly: true)
        XCTAssertEqual(quiet.activities.count, 2)
    }
}
