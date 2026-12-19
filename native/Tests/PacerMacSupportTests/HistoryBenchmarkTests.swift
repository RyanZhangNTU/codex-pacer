import Darwin
import XCTest
@testable import PacerCore
@testable import PacerMacSupport

/// Run one case per optimized XCTest process so peak RSS is attributable.
final class HistoryBenchmarkTests: XCTestCase {
    private func usage() -> (cpu: Double, peak: Int) {
        var value = rusage()
        getrusage(RUSAGE_SELF, &value)
        let user = Double(value.ru_utime.tv_sec) + Double(value.ru_utime.tv_usec) / 1e6
        let system = Double(value.ru_stime.tv_sec) + Double(value.ru_stime.tv_usec) / 1e6
        return (user + system, value.ru_maxrss)
    }
    private func heap() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return stats.size_in_use
    }
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func makeFile(_ folder: URL, claude: Bool, target: Int) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let thread = UUID().uuidString.lowercased()
        let file = folder.appendingPathComponent((claude ? "" : "rollout-") + thread + ".jsonl")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let block = Data(repeating: 120, count: 1_000_000)
        var size = 0
        func write(_ value: String) throws {
            let data = Data(value.utf8)
            try handle.write(contentsOf: data); size += data.count
        }
        func fill(_ bytes: Int) throws {
            var remaining = bytes
            while remaining > 0 {
                let count = min(remaining, block.count)
                try handle.write(contentsOf: block.prefix(count)); size += count; remaining -= count
            }
        }
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = Date().addingTimeInterval(-86400)
        var i = 0
        if !claude {
            try write("{\"type\":\"session_meta\",\"timestamp\":\"\(stamp.string(from: date))\",\"payload\":{\"id\":\"\(thread)\",\"cwd\":\"/tmp/example\",\"originator\":\"Codex Desktop\"}}\n")
        }
        while size < target {
            let time = stamp.string(from: date.addingTimeInterval(Double(i)))
            let turn = "t\(i / 10)"
            if claude {
                let common = "\"sessionId\":\"\(thread)\",\"timestamp\":\"\(time)\",\"cwd\":\"/tmp/example\",\"promptId\":\"\(turn)\""
                if i % 10 == 0 {
                    try write("{\(common),\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"Question\"}}\n")
                }
                try write("{\(common),\"type\":\"assistant\",\"requestId\":\"r\(i)\",\"message\":{\"id\":\"m\(i)\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"text\",\"text\":\"")
                try fill(i % 3 == 0 ? 3200 : 500)
                try write("\"},{\"type\":\"tool_use\",\"id\":\"a\(i)\",\"name\":\"Read\",\"input\":{}}],\"usage\":{\"input_tokens\":90,\"cache_read_input_tokens\":80100,\"output_tokens\":400}}}\n")
                try write("{\(common),\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"a\(i)\",\"content\":\"")
                let length = i % 2000 == 0 ? 50_000_000 : i % 12 == 0 ? 640_000 : i % 4 == 0 ? 32000 : 1200
                try fill(length)
                try write("\"}]}}\n")
            } else {
                func line(_ type: String, _ fields: String) throws {
                    try write("{\"timestamp\":\"\(time)\",\"type\":\"\(type)\",\"payload\":{\(fields)}}\n")
                }
                if i % 10 == 0 {
                    try line("event_msg", "\"type\":\"task_started\",\"turn_id\":\"\(turn)\"")
                    try line("turn_context", "\"model\":\"gpt-6.3-astra\",\"turn_id\":\"\(turn)\"")
                }
                try line("response_item", "\"type\":\"function_call\",\"name\":\"exec_command\",\"call_id\":\"a\(i)\"")
                try line("event_msg", "\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"input_tokens\":80190,\"cached_input_tokens\":80100,\"output_tokens\":400},\"total_token_usage\":{\"output_tokens\":\(400 * (i+1))}},\"rate_limits\":{\"limit_id\":\"codex\",\"plan_type\":\"pro\",\"secondary\":{\"window_minutes\":10080,\"resets_at\":\(Int(date.timeIntervalSince1970)+604800),\"used_percent\":41}}")
                try write("{\"timestamp\":\"\(time)\",\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\",\"call_id\":\"a\(i)\",\"output\":\"")
                try fill(i % 16 == 0 ? 350000 : i % 4 == 0 ? 25000 : 2000)
                try write("\"}}\n")
                if i % 10 == 9 { try line("event_msg", "\"type\":\"task_complete\",\"turn_id\":\"\(turn)\"") }
            }
            i += 1
        }
    }

    func testImportBenchmark() async throws {
        guard let kind = ProcessInfo.processInfo.environment["PACER_HISTORY_BENCH"], ["claude", "codex"].contains(kind) else { return }
        let home = try root(), claude = kind == "claude"
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: home))
        if claude { try makeFile(home.appendingPathComponent("projects/example"), claude: true, target: 1_000_000_000) }
        else {
            for i in 0..<16 {
                try makeFile(home.appendingPathComponent(i < 8 ? "sessions/2026/12/16" : "archived_sessions"), claude: false, target: 16_000_000)
            }
            let source = recorder.bind(.codex, home: home)
            let window = QuotaWindow(id: "codex/secondary", usedPercent: 41, durationMinutes: 10080, resetsAt: Date().addingTimeInterval(518400))
            source.quota(.init(buckets: [.init(id: "codex", name: nil, plan: "pro", windows: [window], credits: nil)],
                               capturedAt: Date(), accountScope: "synthetic", resetCredits: nil))
        }
        let sources = HistoryImportSources(homes: [claude ? .claude : .codex: [home]], files: MacFileSystem())
        let before = usage()
        let estimate = try await recorder.estimateImport(sources)
        let result = try await recorder.startImport(sources)
        let after = usage()
        XCTAssertGreaterThan(result.requests, 1000)
        XCTAssertTrue(result.skippedFiles.isEmpty && result.skippedLines.isEmpty)
        print("BENCH \(kind) bytes=\(estimate.bytes) requests=\(result.requests) seconds=\(result.duration) MBps=\(Double(estimate.bytes)/1e6/result.duration) CPU=\(after.cpu-before.cpu) peakRSS=\(after.peak) baselinePeak=\(before.peak)")
    }

    func testRecorderBenchmark() async throws {
        guard ProcessInfo.processInfo.environment["PACER_HISTORY_BENCH"] == "daily" else { return }
        let home = try root(), store = MacHistoryStorage(root: home)
        let now = Date(), at = now.historyMS, day = HistoryStore.day(at)
        let recorder = HistoryRecorder(storage: store, clock: { now })
        let source = recorder.bind(.claude, home: home)
        await recorder.flush()
        var cpu = 0.0
        for batch in 0..<20 {
            var rows = HistoryBatch()
            for n in 0..<500 {
                let i = batch * 500 + n
                let fact: HistoryObservation.Fact = i.isMultiple(of: 2)
                    ? .request(.init(id: "r\(i)", at: at + i, tokens: .init(input: 110, read: 95000, write: 30, output: 890)))
                    : .tool(.init(id: "t\(i)", name: "Read", start: at + i))
                rows.rows.append(.init(thread: "s\(i/100)", turn: "t\(i/50)", parent: nil, project: "example",
                    model: "claude-opus-5-5", started: at, continuation: false, at: at + i, fact: fact))
            }
            let before = usage().cpu
            source.submit(rows)
            _ = await recorder.status()
            cpu += usage().cpu - before
            let begin = DispatchTime.now().uptimeNanoseconds, start = usage().cpu
            await recorder.flush()
            let end = usage().cpu, duration = DispatchTime.now().uptimeNanoseconds - begin
            if [0, 3, 9, 19].contains(batch) {
                let file = try XCTUnwrap(try store.names().first { $0.hasSuffix("-0.json") })
                let data = try store.read(file)
                print("BENCH flush observations=\((batch+1)*500) bytes=\(data.count) wallMS=\(Double(duration)/1e6) cpuMS=\((end-start)*1000)")
                if batch == 19 {
                    let baseline = heap()
                    let decoded = try (0..<8).map { _ in try HistoryShard.decode(data, base: day) }
                    withExtendedLifetime(decoded) { print("BENCH decodedBytes=\((heap() - baseline) / 8)") }
                }
            }
        }
        print("BENCH CPUmsPer1000=\(cpu * 100)")
    }
}

extension HistoryBenchmarkTests {
    /// Stats and the task list over a copy of a real store. Prints timings and
    /// counts only. PACER_HISTORY_REAL is the folder that holds History.
    func testStoredDataBenchmark() async throws {
        guard ProcessInfo.processInfo.environment["PACER_HISTORY_BENCH"] == "stored",
              let path = ProcessInfo.processInfo.environment["PACER_HISTORY_REAL"] else { return }
        let now = Date()
        let recorder = HistoryRecorder(storage: MacHistoryStorage(root: URL(fileURLWithPath: path)), clock: { now })
        func timed<T>(_ body: () async throws -> T) async rethrows -> (T, Double) {
            let start = DispatchTime.now().uptimeNanoseconds
            let value = try await body()
            return (value, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        let baseline = heap()
        let (year, cold) = try await timed { try await recorder.overview(.init(.year, anchor: now), now: now) }
        let retained = heap() - baseline
        let (_, week) = try await timed { try await recorder.overview(.init(.week, anchor: now), now: now) }
        let (_, month) = try await timed { try await recorder.overview(.init(.month, anchor: now), now: now) }
        var query = HistoryTaskQuery()
        query.range = .all
        query.sort = .value
        let (index, list) = try await timed { try await recorder.taskIndex(query, now: now) }
        query.sort = .newest
        query.text = "a"
        let (_, search) = try await timed { try await recorder.taskIndex(query, now: now) }
        print("BENCH stored coldYearMS=\(Int(cold)) weekMS=\(Int(week)) monthMS=\(Int(month)) listMS=\(Int(list)) searchMS=\(Int(search))")
        var old = 0, ids = Set<String>(), cursor: HistoryTaskList.Cursor?
        var plain = HistoryTaskQuery()
        plain.range = .all
        repeat {
            let page = try await recorder.taskList(plain, now: now, after: cursor)
            old += page.rows.count; ids.formUnion(page.rows.map(\.id)); cursor = page.next
        } while cursor != nil
        let newest = try await recorder.taskIndex(plain, now: now)
        print("BENCH stored newestRows=\(newest.total) newestTasks=\(newest.count) oldTasks=\(ids.count)")
        let before = heap()
        recorder.rollupCache.removeAll()
        let rollups = before - heap()
        print("BENCH stored tasks=\(index.count) rows=\(index.total) oldRows=\(old) activeDays=\(year.activity.activeDays) retainedKB=\(retained / 1024) rollupKB=\(rollups / 1024) peakMB=\(usage().peak / 1_048_576)")
    }
}

/// Capture the on-disk count immediately before the first replacement.
private final class ProfileStorage: HistoryStorage, @unchecked Sendable {
    let disk: MacHistoryStorage
    var before: Int?
    init(_ home: URL) { disk = MacHistoryStorage(root: home) }
    func withImportBatch(_ body: () throws -> Void) rethrows { try disk.withImportBatch(body) }
    func prepare() throws { try disk.prepare() }
    func names() throws -> Set<String> { try disk.names() }
    func read(_ name: String) throws -> Data { try disk.read(name) }
    func remove(_ name: String) throws { try disk.remove(name) }
    func partCount() throws -> Int {
        try names().filter { $0.hasPrefix("import.") && $0.split(separator: ".").count == 4 }.count
    }
    func replace(_ name: String, with bytes: Data) throws {
        if before == nil, name.contains(".merged-") { before = try partCount() }
        try disk.replace(name, with: bytes)
    }
}

extension HistoryBenchmarkTests {
    /// Both cases have exactly 258,187 assistant blocks. "profile" puts
    /// 129,679 in other sessions' copied prefixes. "blocks" keeps all in place.
    private func makeProfile(home: URL, end: Date, copies: Bool) throws {
        let folder = home.appendingPathComponent("projects/fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let total = 57346
        var lines = 0, copied = 0
        for d in 0..<68 {
            let start = end.addingTimeInterval(Double(d - 68) * 86400)
            let sessions = (d + 1) * 500 / 68 - d * 500 / 68
            let first = d * total / 68, count = (d + 1) * total / 68 - first
            var originals = Array(repeating: Data(), count: sessions)
            var prefixes = Array(repeating: Data(), count: sessions)
            for j in 0..<sessions {
                let session = "file-\(d)-\(j)"
                let lo = j * count / sessions, hi = (j + 1) * count / sessions
                for i in lo..<hi {
                    let id = first + i, rank = id * 193 % total
                    let blocks = 4 + (rank < 258187 - total * 4 ? 1 : 0)
                    let foreign = copies ? 2 + (rank < 129679 - total * 2 ? 1 : 0) : 0
                    let time = start.addingTimeInterval(Double(3600 + i * 90))
                    let fields = #""sessionId":"\#(session)","promptId":"t\#((i-lo)/10)","cwd":"/tmp/example","timestamp":"\#(stamp.string(from: time))""#
                    if (i-lo).isMultiple(of: 10) {
                        originals[j].append(contentsOf: ("{" + fields + #","type":"user","message":{"role":"user","content":"Question"}}"# + "\n").utf8)
                    }
                    for block in 0..<blocks {
                        let content = block == 0 ? #"{"type":"tool_use","id":"call\#(id)","name":"Read","input":{}}"#
                            : #"{"type":"text","text":"Part \#(block)"}"#
                        let line = #"{"type":"assistant",\#(fields),"requestId":"request-\#(id)","uuid":"block-\#(id)-\#(block)","message":{"id":"m\#(id)","model":"claude-opus-5-5","content":[\#(content)],"usage":{"input_tokens":\#(50 + i),"cache_read_input_tokens":\#(30000 + i*40),"cache_creation_input_tokens":1500,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":1500},"output_tokens":\#(200 + i)}}}"# + "\n"
                        if block < blocks - foreign { originals[j].append(contentsOf: line.utf8) }
                        else { prefixes[(j + 1) % sessions].append(contentsOf: line.utf8); copied += 1 }
                        lines += 1
                    }
                    let result = #"{"type":"user","sessionId":"\#(session)","timestamp":"\#(stamp.string(from: time.addingTimeInterval(5)))","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"call\#(id)","content":"done"}]}}"# + "\n"
                    originals[j].append(contentsOf: result.utf8)
                }
            }
            for j in 0..<sessions {
                try (prefixes[j] + originals[j]).write(to: folder.appendingPathComponent("file-\(d)-\(j).jsonl"))
            }
        }
        XCTAssertEqual(lines, 258187)
        XCTAssertEqual(copied, copies ? 129679 : 0)
    }

    func testProfileBenchmark() async throws {
        guard let kind = ProcessInfo.processInfo.environment["PACER_HISTORY_BENCH"], ["profile", "blocks"].contains(kind) else { return }
        let home = try root(), store = ProfileStorage(home)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let end = try XCTUnwrap(calendar.dateInterval(of: .month, for: Date())?.end)
        let now = end.addingTimeInterval(-1)
        try makeProfile(home: home, end: end, copies: kind == "profile")
        let writer = HistoryRecorder(storage: store, clock: { now })
        let input = HistoryImportSources(homes: [.claude: [home]], files: MacFileSystem())
        let estimate = try await writer.estimateImport(input)
        XCTAssertEqual(estimate.files, 500)
        let result = try await writer.startImport(input)
        XCTAssertEqual(result.requests, 57346)
        XCTAssertEqual(result.tasks, 500)
        XCTAssertTrue(result.skippedFiles.isEmpty && result.skippedLines.isEmpty)
        let before = try XCTUnwrap(store.before), after = try store.partCount()
        XCTAssertEqual(after, 68)
        let bytes = try store.names().reduce(0) { try $0 + store.read($1).count }
        print("PROFILE \(kind) requests=\(result.requests) before=\(before) after=\(after) storeBytes=\(bytes)")
        for period in [HistoryPeriod.month, .day] {
            var times = [Double]()
            for _ in 0..<3 {
                let reader = HistoryRecorder(storage: store, clock: { now })
                _ = await reader.status()
                let start = DispatchTime.now().uptimeNanoseconds
                let data = try await reader.analytics(.init(period, anchor: now), now: now, calendar: calendar)
                let summary = period == .day ? data.dayPage().summary : data.periodPage().summary
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                let days = period == .day ? 1 : calendar.component(.day, from: now)
                XCTAssertEqual(summary.usage?.requests, 57346 - (68 - days) * 57346 / 68)
            }
            print("PROFILE \(kind) \(period) coldMS=\(times.sorted()[1]) runs=\(times)")
        }
    }
}
