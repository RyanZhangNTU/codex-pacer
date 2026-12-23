import Foundation
import SQLite3

/// Read-only lookup also finds sessions resumed from older date directories.
public enum SessionIndex {
    public struct Entry: Sendable {
        public let url: URL
        public let title: String?
        public let parentThreadID: String?
    }
    public static func files(home: URL, limit: Int = 256) -> [URL] {
        read(home: home, limit: limit) { url, _ in url }
    }

    public static func entries(home: URL, limit: Int = 256) -> [Entry] {
        read(home: home, limit: limit, row: entry)
    }

    static func entries(home: URL, matching files: [URL]) -> [Entry] {
        guard !files.isEmpty else { return [] }
        return read(home: home, limit: 256, matching: Set(files), row: entry)
    }

    private static func entry(_ url: URL, _ statement: OpaquePointer) -> Entry {
        let name = sqlite3_column_text(statement, 1).map { String(cString: $0) }
        let raw = sqlite3_column_text(statement, 2).map { String(cString: $0) }
        let source = raw.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) }
        let parent = source.flatMap { SessionActivity.parentID(in: ["source": $0]) }
        return Entry(url: url, title: name, parentThreadID: parent)
    }

    private static func read<Row>(home: URL, limit: Int, matching files: Set<URL>? = nil,
                                  row: (URL, OpaquePointer) -> Row) -> [Row] {
        // Filter after ORDER BY/LIMIT. Missing and unrelated rows still take
        // their slots, and only the first existing match supplies a name and parent.
        let root = CodexHookSpool.TranscriptRoot(home)
        let names = files.map { Set($0.map(\.lastPathComponent)) }
        var remaining = files
        var result: [Row] = []
        query(home: home, archived: false, limit: min(1024, max(1, limit))) { path, statement in
            guard let url = root.transcript(path, matchingNames: names),
                  remaining?.contains(url) != false, FileManager.default.fileExists(atPath: url.path) else { return true }
            result.append(row(url, statement))
            remaining?.remove(url)
            return remaining?.isEmpty != true
        }
        return result
    }

    /// A conversation by its thread, as Codex names it.
    struct Conversation {
        let thread: String
        let title: String?
        /// Where its rollout was written. Codex may have compressed it or removed it since.
        let rollout: URL
        /// The kind of conversation it is and, for a subagent, what started it.
        let source: String?
    }

    /// The first `count` conversations that are `wanted`, newest first, also when
    /// they are archived or their rollouts are compressed or gone.
    static func conversations(home: URL, count: Int, wanted: (_ thread: String) -> Bool) -> [Conversation] {
        guard count > 0 else { return [] }
        let root = CodexHookSpool.TranscriptRoot(home)
        var result: [Conversation] = [], seen = Set<String>()
        query(home: home, archived: true, limit: nil) { path, statement in
            // Most rows are other conversations, so the name is checked before a URL is made.
            let plain = path.hasSuffix(".zst") ? path.dropLast(4) : path[...]
            guard plain.hasSuffix(".jsonl"), let thread = CodexRolloutName.threadID(in: String(plain.dropLast(6).suffix(73))),
                  wanted(thread), let url = root.transcript(String(plain)), seen.insert(thread).inserted else { return true }
            func text(_ column: Int32) -> String? { sqlite3_column_text(statement, column).map { String(cString: $0) } }
            result.append(.init(thread: thread, title: text(1), rollout: url, source: text(2)))
            return result.count < count
        }
        return result
    }

    /// Steps through the newest database's threads, newest first, until `row` returns false.
    /// Column 0 is the rollout's path, 1 its name and 2 its source.
    private static func query(home: URL, archived: Bool, limit: Int?, row: (String, OpaquePointer) -> Bool) {
        let databases = ((try? FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.range(of: #"^state_[0-9]+\.sqlite$"#, options: .regularExpression) != nil }
            .sorted { version($0) > version($1) }
        for file in databases {
            var db: OpaquePointer?
            guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
                if let db { sqlite3_close(db) }; continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 50)
            var info: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA table_info(threads)", -1, &info, nil) == SQLITE_OK else { continue }
            var columns: Set<String> = []
            while sqlite3_step(info) == SQLITE_ROW { if let name = sqlite3_column_text(info, 1) { columns.insert(String(cString: name)) } }
            sqlite3_finalize(info)
            guard columns.contains("rollout_path") else { continue }
            let order = ["recency_at_ms", "updated_at_ms", "updated_at", "created_at"].first { columns.contains($0) } ?? "rowid"
            var predicates = ["rollout_path IS NOT NULL"]
            if !archived, columns.contains("archived") { predicates.append("archived=0") }
            if columns.contains("thread_source") { predicates.append("COALESCE(thread_source,'') NOT IN ('guardian_review','auto_review','autoreview')") }
            if columns.contains("model") { predicates.append("COALESCE(model,'') NOT LIKE 'codex-auto-review%'") }
            let title: String
            if columns.contains("name"), columns.contains("title") { title = "COALESCE(NULLIF(TRIM(name),''),title)" }
            else { title = columns.contains("name") ? "name" : columns.contains("title") ? "title" : "NULL" }
            let source = columns.contains("source") ? "source" : "NULL"
            let query = "SELECT rollout_path, \(title), \(source) FROM threads WHERE \(predicates.joined(separator: " AND ")) ORDER BY \(order) DESC"
                + (limit.map { " LIMIT \($0)" } ?? "")
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else { continue }
            defer { sqlite3_finalize(statement) }
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let path = sqlite3_column_text(statement, 0) else { continue }
                guard row(String(cString: path), statement) else { break }
            }
            return
        }
    }
    private static func version(_ url: URL) -> Int {
        Int(url.deletingPathExtension().lastPathComponent.dropFirst(6)) ?? 0
    }
}
