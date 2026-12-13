// Run with scripts/native/benchmark-local-read.sh. No live profile or process scan.
import Darwin
import Foundation
import PacerCore
import PacerMacSupport
import SQLite3

private struct Sample {
    static let pid = getpid()
    static let tickMS: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom) / 1e6
    }()
    let calls: Int
    let cpu: UInt64

    init() {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        precondition(proc_pidinfo(Self.pid, PROC_PIDTASKINFO, 0, &info, size) == size)
        calls = Int(info.pti_syscalls_unix)
        cpu = info.pti_total_user + info.pti_total_system
    }

    static func measure(_ name: String, count: Int, body: () -> Void) {
        for _ in 0..<5 { body() }
        var calls = [Int](), times = [Double]()
        for _ in 0..<count {
            let start = Sample()
            body()
            let end = Sample()
            calls.append(end.calls - start.calls - 1) // The counter read itself.
            times.append(Double(end.cpu - start.cpu) * tickMS)
        }
        print(name, calls.sorted()[count / 2], "Unix calls,", String(format: "%.3f ms CPU", times.sorted()[count / 2]))
    }
}

private func id(_ i: Int) -> String { String(format: "019a0000-0000-7000-8000-%012d", i) }

private struct Home {
    let root = URL(fileURLWithPath: "/private/tmp/read-\(UUID().uuidString)", isDirectory: true)
    var url: URL { root.appendingPathComponent(".codex", isDirectory: true) }
    let start = Date()
    let children = [8, 12, 48]
    var db: OpaquePointer?
    var files: [URL] = []

    mutating func setup() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: CodexHookSpool.folder(home: url), withIntermediateDirectories: true)
        for i in 0..<48 { try Data().write(to: url.appendingPathComponent("fixture-\(i)")) }
        precondition(sqlite3_open(url.appendingPathComponent("state_5.sqlite").path, &db) == SQLITE_OK)
        func sql(_ s: String) { precondition(sqlite3_exec(db, s, nil, nil, nil) == SQLITE_OK) }
        sql("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE threads (rollout_path TEXT, archived INTEGER, recency_at_ms INTEGER,
                                  thread_source TEXT, model TEXT, title TEXT, name TEXT, source TEXT);
            CREATE INDEX recent ON threads(recency_at_ms);
            BEGIN
            """)
        let stamp = ISO8601DateFormatter()
        let date = DateFormatter(); date.locale = Locale(identifier: "en_US_POSIX"); date.dateFormat = "yyyy/MM/dd"
        for i in 0..<256 {
            let day = date.string(from: start.addingTimeInterval(-86400 * Double(i == 1 ? 100 : i / 32)))
            let directory = url.appendingPathComponent("sessions/\(day)", isDirectory: true)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("rollout-2026-01-01T00-00-00-\(id(i)).jsonl")
            let source = children.contains(i) ? #"{"subagent":{"thread_spawn":{"parent_thread_id":"\#(id(0))"}}}"# : #""vscode""#
            let at = stamp.string(from: start.addingTimeInterval(-Double(i)))
            let log = """
            {"timestamp":"\(at)","type":"session_meta","payload":{"id":"\(id(i))","originator":"codex-tui","source":\(source)}}
            {"timestamp":"\(at)","type":"event_msg","payload":{"type":"task_started","turn_id":"t\(i)"}}

            """
            try Data(log.utf8).write(to: file)
            files.append(file)
            sql("INSERT INTO threads VALUES ('\(file.path)',0,\(256-i),'user','gpt-test','Synthetic \(i)',NULL,'\(source)')")
        }
        sql("COMMIT")
    }

    func announce(dense: Bool) throws {
        var rows = Data()
        for i in dense ? Array(files.indices) : [0, 1] + children {
            var row: [String: Any] = ["v": 1, "hook": 1, "at": start.timeIntervalSince1970 - Double(i), "thread": id(i),
                                      "turn": "t\(i)", "event": "UserPromptSubmit", "transcript": files[i].path]
            if children.contains(i) {
                row["thread"] = id(0); row["agent"] = id(i); row["event"] = "SubagentStart"
                row["transcript"] = files[0].path
            }
            rows += try JSONSerialization.data(withJSONObject: row) + Data([10])
        }
        try rows.write(to: CodexHookSpool.current(home: url))
    }
}

// Run each sample synchronously on the reader's executor, without an actor hop.
private extension LocalActivityReader {
    func measure(_ fixture: Home, dense: Bool) {
        let home = fixture.url
        var now = fixture.start
        let initial = read(home: home, now: now)
        precondition(initial.activities.compactMap(\.title).count == (dense ? 16 : 5))
        if !dense {
            precondition(initial.activities.compactMap(\.parentThreadID).count == 3)
            Sample.measure("Metrics, titles due", count: 71) {
                now.addTimeInterval(5)
                precondition(read(home: home, now: now, metricsOnly: true).activities.count == 5)
            }
            Sample.measure("Metrics, titles not due", count: 71) {
                precondition(read(home: home, now: now, metricsOnly: true).activities.count == 5)
            }
        }
        Sample.measure(dense ? "Discovery, 256 candidates" : "Discovery, 5 candidates", count: dense ? 21 : 71) {
            now.addTimeInterval(5)
            precondition(read(home: home, now: now).activities.count == (dense ? 16 : 5))
        }
    }
}

@main private enum LocalReadBenchmark {
    static func reader() -> LocalActivityReader {
        #if CODEX_MAC_METADATA
        return LocalActivityReader(fileMetadata: MacFileSystem.codexMetadata, writerProbe: { _, _ in true })
        #else
        return LocalActivityReader(writerProbe: { _, _ in true })
        #endif
    }

    static func main() async throws {
        var fixture = Home()
        defer { sqlite3_close(fixture.db); try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.setup()
        try fixture.announce(dense: false)
        await reader().measure(fixture, dense: false)
        Sample.measure("Separate origin scan, child and parent", count: 31) {
            precondition(CodexOriginLookup(home: fixture.url).lookup(id(48))?.parentThreadID == id(0))
        }
        try fixture.announce(dense: true)
        await reader().measure(fixture, dense: true)
    }
}
