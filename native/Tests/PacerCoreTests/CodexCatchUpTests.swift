import XCTest
@testable import PacerCore

/// The shipped SSH programs read again what a host wrote while nobody
/// listened. The record must then be the one that an unbroken connection gives.
final class CodexCatchUpTests: XCTestCase {
    private var home: URL!, helpers: [Helper] = []
    private let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)), clock = Clock()
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-codex-catch-up-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() {
        for helper in helpers { helper.stop() }
        try? FileManager.default.removeItem(at: home)
    }
    /// Seconds from now.
    private func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    /// The night is written while one recorder is connected and the other is not.
    func testANightOffTheConnectionIsRecordedAsIfItHadHeld() async throws {
        #if !canImport(PacerMacSupport)
        throw XCTSkip("The SSH programs run on Linux and macOS hosts.")
        #else
        for runner in [false, true] {
            try? FileManager.default.removeItem(at: home.appendingPathComponent("sessions"))
            try await night(runner: runner)
            for helper in helpers { helper.stop() }
            helpers = []
        }
        #endif
    }

    private func night(runner: Bool) async throws {
        clock.frozen = at(Self.drop - 1000)
        if !runner {
            // A host can keep its logs on another disk.
            let disk = home.appendingPathComponent("disk")
            try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("sessions"), withDestinationURL: disk)
        }
        let drop = Self.drop, root = try log(1, at: drop - 90_000), archived = try log(2, at: drop - 600), run = try log(3, at: drop - 500, Self.run)
        for n in 0..<300 {
            let at = drop - 89_000 + Double(n) * 200
            try root.begin(at, "old\(n)"); try root.add("response_item", at + 1, ["type": "message", "role": "user", "content": String(repeating: "x", count: 4096)])
            try root.reply(at + 9, 1); try root.end(at + 10)
        }
        try root.begin(drop - 900, "long")
        func long(_ steps: Range<Int>) throws {
            for n in steps { try root.reply(drop - 880 + Double(n) * 100, 1000 + n, tool: true); try root.result(drop - 860 + Double(n) * 100, bytes: n == 80 ? 1_300_000 : 8192) }
        }
        try long(0..<9)
        try archived.begin(drop - 400, "kept"); try archived.reply(drop - 390, 51)
        try run.begin(drop - 450, "run"); try run.reply(drop - 440, 61, tool: true)
        if runner { try ledger(run) }

        let whole = recorder(), broken = recorder()
        var lines = [try line([whole, broken])]
        if runner { lines.append(try line([whole, broken], ledger: true)) }
        for line in lines { try await wait(for: "the handshake") { await line.greet() } }
        clock.frozen = at(drop)
        try await pump(lines) { await self.replies(broken) == 11 }
        for line in lines { line.ends.removeLast().connection.close(last: at(drop)) }
        clock.frozen = nil

        try long(9..<150)
        try root.add("compacted", drop + 14_100, ["message": "PRIVATE"]); try root.reply(drop + 14_120, 1150); try root.end(drop + 14_121, latency: 8000)
        try archived.reply(drop + 300, 52); try archived.end(drop + 301)
        try run.result(drop + 100); try run.reply(drop + 200, 62); try run.end(drop + 201)
        let child = try log(4, at: drop + 50, ["parent_thread_id": root.thread, "source": ["subagent": ["thread_spawn": ["parent_thread_id": root.thread]]]])
        try child.begin(drop + 51, "child")
        for n in 0..<40 { try child.reply(drop + 60 + Double(n) * 10, 200 + n, tool: true); try child.result(drop + 64 + Double(n) * 10) }
        try child.reply(drop + 500, 240); try child.end(drop + 501)
        let part = try log(20, at: drop + 110, ["parent_thread_id": run.thread, "source": ["subagent": ["thread_spawn": ["parent_thread_id": run.thread]]]])
        try part.begin(drop + 111, "part"); try part.reply(drop + 150, 63); try part.end(drop + 151)
        // Without response IDs, two conversations reach the same running count.
        for number in 5...6 {
            let log = try log(number, at: drop + 700, exact: false)
            try log.begin(drop + 701, "count"); try log.reply(drop + 710, 50); try log.reply(drop + 730, 50); try log.end(drop + 731)
        }
        for number in 7..<17 {
            let log = try log(number, at: drop + 1000 + Double(number))
            try log.begin(drop + 1001 + Double(number), "small"); try log.reply(drop + 1010 + Double(number), 300 + number); try log.end(drop + 1011 + Double(number))
        }
        let ignored = try log(17, at: drop + 20, ["originator": "zotero", "cwd": "/work/zotero-chat/translate"])
        let review = try log(18, at: drop + 20, ["parent_thread_id": root.thread, "source": ["subagent": "review"]])
        for log in [ignored, review] { try log.begin(drop + 21, "hidden"); try log.reply(drop + 30, 999); try log.end(drop + 31) }
        let open = try log(19, at: -70)
        try open.begin(-60, "open"); try open.reply(-50, 71, tool: true); try open.result(-45)
        let count = 11 + 142 + 1 + 1 + 41 + 1 + 4 + 10 + 1
        try await pump(lines) { await self.replies(whole) == count }

        // A conversation can be archived meanwhile.
        try archived.archive()
        var again = [try line([broken])]
        if runner { again.append(try line([broken], ledger: true)) }
        // The host goes on writing while it reads again. With a runner that has met a line that was not whole yet.
        try await wait(for: "the handshakes") { again.allSatisfy(\.called) }
        let began = Date().timeIntervalSince(start), half = open.replying(began, 72)
        try open.write(half.prefix(half.count - 40))
        try await pump(again) { again.allSatisfy { runner ? !$0.finals.isEmpty : $0.asked } }
        let last = max(Date().timeIntervalSince(start), began + 0.01)
        try open.write(half.suffix(40)); try open.reply(last, 73); try open.end(last + 0.01, latency: 9000)
        try await pump(lines + again) {
            let done = again.allSatisfy { $0.finals.count == 1 }, known = await (self.replies(whole), self.replies(broken))
            return done && known.0 == count + 2 && known.1 == count + 2
        }
        XCTAssertEqual(again.flatMap(\.finals), again.map { _ in true })
        XCTAssertTrue(lines.allSatisfy { !$0.asked }, "Nothing was lost on the unbroken connection")
        let expected = await turns(whole), found = await turns(broken)
        XCTAssertEqual(found.count, 18); XCTAssertEqual(expected.count, found.count)
        for (one, other) in zip(expected, found) { XCTAssertEqual(one, other) }
        XCTAssertTrue(found.allSatisfy { !$0.incomplete })
        XCTAssertEqual(found.first?.requests.first?.ttft, 8000, "The first reply was recorded before the drop, its latency long after it")
        XCTAssertEqual(found.first?.tools.count, 150); XCTAssertEqual(found.first?.compactions, 1)
        XCTAssertEqual(found.filter { $0.origin == .delegated }.map { $0.requests.compactMap(\.tokens.output) }, [[61, 62], [63]])
        XCTAssertFalse(found.contains { $0.requests.contains { $0.tokens.output == 999 } })
    }

    /// Without that log, what the drop hid of its turn stays unknown.
    func testALogThatCannotBeReadLeavesTheRestAndIsNotTakenForWhole() async throws {
        #if !canImport(PacerMacSupport)
        throw XCTSkip("The SSH programs run on Linux and macOS hosts.")
        #else
        clock.frozen = at(Self.drop - 1000)
        let drop = Self.drop, logs = [try log(1, at: drop - 100), try log(2, at: drop - 100)]
        for log in logs { try log.begin(drop - 90, "turn"); try log.reply(drop - 80, 10) }
        let recorder = recorder(), first = try line([recorder])
        try await wait(for: "the handshake") { await first.greet() }
        clock.frozen = at(drop)
        try await pump([first]) { await self.replies(recorder) == 2 }
        first.ends[0].connection.close(last: at(drop))
        first.helper.stop()
        clock.frozen = nil
        for log in logs { try log.reply(drop + 100, 20) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: logs[0].file.path)
        let second = try line([recorder])
        try await pump([second]) { second.finals.count == 1 }
        XCTAssertEqual(second.finals, [false])
        let turns = await turns(recorder)
        XCTAssertEqual(turns.map { $0.requests.count }.sorted(), [1, 2])
        XCTAssertTrue(turns.allSatisfy(\.incomplete))
        #endif
    }

    /// Live, through the runner's ledger or not, and in what is read again after a drop.
    func testAHostWithAWrongClockIsRecordedInThisMacsTime() async throws {
        #if !canImport(PacerMacSupport)
        throw XCTSkip("The SSH programs run on Linux and macOS hosts.")
        #else
        for (runner, skew) in [(false, 3600.0), (true, -3600)] {
            try? FileManager.default.removeItem(at: home.appendingPathComponent("sessions"))
            clock.frozen = at(-1000)
            let log = try log(1, at: -1200, runner ? Self.run : [:]), recorders = [recorder(), recorder(skew: skew)]
            try log.begin(-1100, "first"); try log.reply(-1090, 10)
            if runner { try ledger(log) }
            let first = try line(recorders, ledger: runner)
            try await wait(for: "the handshake") { await first.greet() }
            clock.frozen = at(-900)
            try log.reply(-950, 20, tool: true)
            func recorded(_ count: Int) async -> Bool {
                let found = await (replies(recorders[0]), replies(recorders[1]))
                return found == (count, count)
            }
            try await pump([first]) { await recorded(1) }
            for (end, seconds) in zip(first.ends, [0, skew]) { end.connection.close(last: at(-900 + seconds)) }
            try log.result(-800); try log.reply(-700, 30); try log.end(-699, latency: 4000)
            try log.begin(-600, "second"); try log.reply(-500, 40, tool: true)
            clock.frozen = at(-100)
            let again = try recorders.map { try line([$0], ledger: runner) }
            try await pump(again) { again.allSatisfy { !$0.finals.isEmpty } }
            clock.frozen = at(0)
            try log.result(-20); try log.reply(-10, 50); try log.end(-9)
            try await pump(again) { await recorded(4) }
            XCTAssertEqual(again.map(\.finals), [[true], [true]])
            let right = await turns(recorders[0]), wrong = await turns(recorders[1])
            XCTAssertEqual(right.map(\.states), [[.running, .completed], [.running, .completed]])
            XCTAssertEqual(right.first?.requests.first?.at, at(-950).historyMS)
            XCTAssertEqual(wrong, right.map { $0.shifted(by: Int(skew) * 1000) })
            for helper in helpers { helper.stop() }
            helpers = []; factories = [:]
        }
        #endif
    }

    /// The first frame can wait in the pipe, also through a sleep.
    func testAHostsClockIsOnlyCorrectedWhenItMustBeWrong() throws {
        func hello(_ at: Int, opened: Int = 100_000, now: Int = 101_000, known: Int = 0) throws -> RemoteHistoryHandshake {
            try XCTUnwrap(RemoteHistoryHandshake(["version": 1, "root": String(repeating: "a", count: 64), "at": at], opened: opened, now: now, known: known))
        }
        let late = try hello(100_500, now: 9_000_000), close = try hello(96_100), slow = try hello(71_000), fast = try hello(161_000)
        XCTAssertEqual([late, close, slow, fast].map(\.offset), [0, 0, 30_000, -60_000])
        XCTAssertEqual([late, close, slow, fast].map(\.behind), [8_899_500, 4_900, 0, 0])
        // Long after the pipe opened, a slow clock looks like a late frame. It keeps what it had.
        XCTAssertEqual(try hello(4_971_000, now: 5_000_000, known: 30_000).offset, 30_000)
        XCTAssertEqual(try hello(5_000_000, now: 5_000_000, known: 30_000).offset, 0)
        XCTAssertEqual(try hello(100_000, opened: 200_000, now: 100_000).offset, 0, "This Mac's clock was set back")
    }

    // MARK: The recorder's side

    private static let drop = -8 * 3600.0
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: Date?
        /// Nil runs with the host's clock.
        var frozen: Date? {
            get { lock.withLock { time } }
            set { lock.withLock { time = newValue } }
        }
    }
    private func recorder(skew: TimeInterval = 0) -> HistoryRecorder {
        HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [clock] in (clock.frozen ?? Date()).addingTimeInterval(skew) })
    }
    private var factories: [ObjectIdentifier: RemoteHistoryFactory] = [:]

    /// One helper process on the host, and the recorders that hear it.
    private final class Line {
        let helper: Helper, reader: RemoteHistoryReader, clock: Clock
        var ends: [(connection: RemoteHistoryConnection, feed: RemoteCodexFeed)]
        private(set) var asked = false, finals: [Bool] = []
        private var waiting: [Data] = [], greeted = false
        init(_ helper: Helper, _ reader: RemoteHistoryReader, _ clock: Clock, _ connections: [RemoteHistoryConnection]) {
            self.helper = helper; self.reader = reader; self.clock = clock; ends = connections.map { ($0, .init()) }
        }
        /// The host said something that nobody has read yet.
        var called: Bool {
            waiting += helper.lines()
            return !waiting.isEmpty
        }
        func greet() async -> Bool {
            while !greeted, await next() {}
            return greeted
        }
        func pump() async { while await next() {} }
        private func next() async -> Bool {
            waiting += helper.lines()
            guard !waiting.isEmpty else { return false }
            let line = waiting.removeFirst()
            guard var frame = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return true }
            let kind = frame["kind"] as? String ?? ""
            if kind == "history" || kind == "delegationHistory" {
                greeted = true
                if let time = clock.frozen { frame["at"] = time.historyMS }
            }
            if kind == RemoteCodexFeed.catchUp(reader), frame["final"] as? Bool == true { finals.append(frame["complete"] as? Bool == true) }
            guard reader == .codex || kind.hasPrefix("delegation") else { return true }
            for index in ends.indices {
                var feed = ends[index].feed
                await feed.receive(frame, bytes: line.count, from: ends[index].connection, reader: reader) { asked = true; try helper.write($0) }
                ends[index].feed = feed
            }
            return true
        }
    }
    private func line(_ recorders: [HistoryRecorder], ledger: Bool = false) throws -> Line {
        let helper = try ledger ? Helper(ClaudeActivityProbe.sshScript + Self.runnerLoop, [home.appendingPathComponent("claude").path, "history-v1"], name: "fixture")
            : Helper(codexProgram(), ["ssh-lifetime", "1", "history-v1"], home: home)
        helpers.append(helper)
        let target = RemoteActivityTarget(id: "remote-ssh-discovered:host", name: "host", alias: "host", home: "~/.codex")
        return Line(helper, ledger ? .delegation : .codex, clock, recorders.map { recorder in
            let id = ObjectIdentifier(recorder), factory = factories[id] ?? RemoteHistoryFactory(recorder: recorder, providers: [.codex])
            factories[id] = factory
            return factory.connect(target, id: UUID())
        })
    }
    private func wait(for what: String, _ done: () async -> Bool) async throws {
        let limit = Date().addingTimeInterval(10)
        while Date() < limit {
            if await done() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for " + what)
        throw CancellationError()
    }
    private func pump(_ lines: [Line], until done: () async -> Bool) async throws {
        try await wait(for: "the hosts") {
            for line in lines { await line.pump() }
            return await done()
        }
    }
    private struct Turn: Equatable {
        var start: Int, partial, incomplete, continuation: Bool, project, model: String?, origin: HistoryOrigin
        var states: [HistoryState], requests: [HistoryRequest], tools: [HistoryTool], compactions: Int, context: Int?
        func shifted(by offset: Int) -> Turn {
            var turn = self
            turn.start += offset
            for n in requests.indices {
                turn.requests[n].at += offset
                turn.requests[n].start = requests[n].start.map { $0 + offset }; turn.requests[n].end = requests[n].end.map { $0 + offset }
            }
            for n in tools.indices { turn.tools[n].start = tools[n].start.map { $0 + offset }; turn.tools[n].end = tools[n].end.map { $0 + offset } }
            return turn
        }
    }
    private func segments(_ recorder: HistoryRecorder) async -> [HistorySegment] {
        HistoryDay.joinedSegments(await recorder.records(in: .init(start: at(-200_000), end: at(200_000))))
    }
    private func replies(_ recorder: HistoryRecorder) async -> Int { await segments(recorder).reduce(0) { $0 + $1.requests.count } }
    /// Without the digests, which every store has its own of, and without what tells of the drop itself.
    private func turns(_ recorder: HistoryRecorder) async -> [Turn] {
        await segments(recorder).map { segment in
            var states: [HistoryState] = []
            for mark in segment.marks where mark.state != .gap && mark.state != states.last { states.append(mark.state) }
            var requests = Array(segment.requests.values), tools = Array(segment.tools.values)
            for index in requests.indices { requests[index].id = "" }
            for index in tools.indices { tools[index].id = "" }
            return Turn(start: segment.start, partial: segment.partial, incomplete: segment.incomplete, continuation: segment.continuation,
                        project: segment.project, model: segment.model, origin: segment.origin, states: states,
                        requests: requests.sorted { $0.at < $1.at }, tools: tools.sorted { $0.start ?? 0 < $1.start ?? 0 },
                        compactions: segment.compactions.count, context: segment.context)
        }.sorted { ($0.start, $0.requests.first?.tokens.output ?? 0) < ($1.start, $1.requests.first?.tokens.output ?? 0) }
    }

    // MARK: The host

    private final class Helper: @unchecked Sendable {
        private let child = Process(), input = Pipe(), output = Pipe(), lock = NSLock(), fixture: PythonFixture
        private var bytes = Data(), stopped = false
        init(_ program: String, _ arguments: [String], home: URL? = nil, name: String? = nil) throws {
            child.arguments = ["-u", "-c", (name.map { "__name__='\($0)'\n" } ?? "") + program]
                + (home.map { [Data($0.path.utf8).base64EncodedString()] } ?? []) + arguments
            child.standardInput = input; child.standardOutput = output
            fixture = try PythonFixture.prepare(child)
            output.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                self?.lock.withLock { self?.bytes.append(data) }
            }
            try child.run()
        }
        func write(_ data: Data) throws { try input.fileHandleForWriting.write(contentsOf: data) }
        /// Complete lines only.
        func lines() -> [Data] {
            lock.withLock {
                guard let end = bytes.lastIndex(of: 10) else { return [] }
                let lines = bytes[...end].split(separator: 10).map { Data($0) }
                bytes = Data(bytes[(end + 1)...])
                return lines
            }
        }
        func stop() {
            guard !stopped else { return }
            stopped = true
            output.fileHandleForReading.readabilityHandler = nil
            child.terminate()
            // Not waitUntilExit: away from the thread that started the helper it can miss its exit and wait forever.
            let deadline = Date().addingTimeInterval(TestWait.limit)
            while child.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            XCTAssertFalse(child.isRunning, "The helper did not stop")
            fixture.remove()
        }
    }
    /// A host without an app server looks at its logs once a minute.
    private func codexProgram() throws -> String {
        let minute = "(120 if session and session.ready else 60)"
        XCTAssertTrue(RealtimeProbe.script.contains(minute))
        return RealtimeProbe.script.replacingOccurrences(of: minute, with: ".1")
    }
    /// The Claude helper's loop without the rest of its work.
    private static let runnerLoop = #"""

    claude=pathlib.Path(sys.argv[1])
    def emit(value):print(value if isinstance(value,str) else json.dumps(value),flush=True)
    delegation=DelegationActivity(claude,emit);lines=b''
    while True:
        now=time.monotonic();due=delegation.tick(now,.1,{'session'})
        if select.select([0],[],[],max(0,min(due-now,.1)))[0]:
            data=os.read(0,4096)
            if not data:break
            lines+=data
            while b'\n' in lines:
                line,lines=lines.split(b'\n',1);again=json.loads(line.decode())['delegationCatchUp'];delegation.catch_up(again['id'],again['since'])
    """#
    private static let run: [String: Any] = ["originator": ClaudeCodexDelegation.originator, "source": "exec"]
    private func ledger(_ run: Log) throws {
        let root = home.appendingPathComponent("claude/pacer/codex"), folder = root.appendingPathComponent("runs/session/20261222-080000-task-1")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["codexHome": home.path]).write(to: root.appendingPathComponent("config.json"))
        try JSONSerialization.data(withJSONObject: ["session": "session", "mode": "task", "status": "ok", "thread": run.thread,
            "created": at(Self.drop - 500).timeIntervalSince1970, "ended": at(0).timeIntervalSince1970]).write(to: folder.appendingPathComponent("meta.json"))
    }
    private func log(_ number: Int, at seconds: Double, exact: Bool = true, _ header: [String: Any] = [:]) throws -> Log {
        try Log(home, start, number, at: seconds, exact: exact, header)
    }

    /// Writes a rollout as Codex does.
    private final class Log {
        let thread: String
        private(set) var file: URL
        private let home: URL, start: Date, exact: Bool, format: DateFormatter = {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX"); format.timeZone = TimeZone(identifier: "UTC"); format.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
            return format
        }()
        private var turn = "", total = 0, calls = 0, began = 0.0
        init(_ home: URL, _ start: Date, _ number: Int, at seconds: Double, exact: Bool, _ header: [String: Any]) throws {
            let day = DateFormatter()
            day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy/MM/dd"
            thread = String(format: "019a0000-0000-7000-8000-%012d", number)
            let folder = home.appendingPathComponent("sessions/" + day.string(from: start))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            file = folder.appendingPathComponent("rollout-2026-12-22T08-00-00-" + thread + ".jsonl")
            self.home = home; self.start = start; self.exact = exact
            try Data().write(to: file)
            try add("session_meta", seconds, ["id": thread, "originator": "codex_cli_rs", "cwd": "/work/sample", "source": "cli"].merging(header) { $1 })
        }
        private func line(_ type: String, _ at: Double, _ payload: [String: Any]) -> Data {
            let value: [String: Any] = ["timestamp": format.string(from: start.addingTimeInterval(at)), "type": type, "payload": payload]
            return try! JSONSerialization.data(withJSONObject: value) + Data([10])
        }
        func write(_ data: Data) throws {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: data)
        }
        func add(_ type: String, _ at: Double, _ payload: [String: Any]) throws { try write(line(type, at, payload)) }
        func begin(_ at: Double, _ name: String) throws {
            turn = name; began = at
            try add("event_msg", at, ["type": "task_started", "turn_id": name])
            try add("turn_context", at + 0.01, ["turn_id": name, "model": "gpt-6.3-astra", "effort": "high"])
        }
        func replying(_ at: Double, _ output: Int, tool: Bool = false) -> Data {
            var rows = line("response_item", at - 6, ["type": "reasoning", "summary": ["PRIVATE"]])
            if tool {
                calls += 1
                rows += line("response_item", at - 1, ["type": "function_call", "name": "shell", "call_id": "call-\(thread.suffix(2))-\(calls)", "arguments": "PRIVATE"])
            } else { rows += line("response_item", at - 1, ["type": "message", "role": "assistant", "content": "PRIVATE"]) }
            total += output
            let usage = ["input_tokens": 1000 + output, "cached_input_tokens": 900, "output_tokens": output, "reasoning_output_tokens": output / 2, "total_tokens": 1000 + 2 * output]
            if exact { rows += line("token_usage_record", at, ["response_id": "response-\(thread.suffix(2))-\(total)", "thread_id": thread, "turn_id": turn, "usage": usage]) }
            return rows + line("event_msg", at + 0.005, ["type": "token_count", "info": ["total_token_usage": ["output_tokens": total], "last_token_usage": usage, "model_context_window": 272_000]])
        }
        func reply(_ at: Double, _ output: Int, tool: Bool = false) throws { try write(replying(at, output, tool: tool)) }
        func result(_ at: Double, bytes: Int = 10) throws {
            try add("response_item", at, ["type": "function_call_output", "call_id": "call-\(thread.suffix(2))-\(calls)", "output": String(repeating: "x", count: bytes)])
        }
        func end(_ at: Double, latency: Int? = nil) throws {
            var payload: [String: Any] = ["type": "task_complete", "turn_id": turn, "duration_ms": Int((at - began) * 1000)]
            payload["time_to_first_token_ms"] = latency
            try add("event_msg", at, payload)
        }
        func archive() throws {
            let folder = home.appendingPathComponent("archived_sessions"), target = folder.appendingPathComponent(file.lastPathComponent)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: file, to: target)
            file = target
        }
    }
}
