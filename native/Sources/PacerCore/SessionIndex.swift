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
        let manager = FileManager.default
        let databases = ((try? manager.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? [])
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
            if columns.contains("archived") { predicates.append("archived=0") }
            if columns.contains("thread_source") { predicates.append("COALESCE(thread_source,'') NOT IN ('guardian_review','auto_review','autoreview')") }
            if columns.contains("model") { predicates.append("COALESCE(model,'') NOT LIKE 'codex-auto-review%'") }
            let title: String
            if columns.contains("name"), columns.contains("title") { title = "COALESCE(NULLIF(TRIM(name),''),title)" }
            else { title = columns.contains("name") ? "name" : columns.contains("title") ? "title" : "NULL" }
            let source = columns.contains("source") ? "source" : "NULL"
            let query = "SELECT rollout_path, \(title), \(source) FROM threads WHERE \(predicates.joined(separator: " AND ")) ORDER BY \(order) DESC LIMIT \(min(1024, max(1, limit)))"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else { continue }
            defer { sqlite3_finalize(statement) }
            // Filter after ORDER BY/LIMIT. Missing and unrelated rows still take
            // their slots, and only the first existing match supplies a name and parent.
            let root = CodexHookSpool.TranscriptRoot(home)
            let names = files.map { Set($0.map(\.lastPathComponent)) }
            var remaining = files
            var result: [Row] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let raw = sqlite3_column_text(statement, 0),
                      let url = root.transcript(String(cString: raw), matchingNames: names),
                      remaining?.contains(url) != false, manager.fileExists(atPath: url.path) else { continue }
                result.append(row(url, statement))
                remaining?.remove(url)
                if remaining?.isEmpty == true { break }
            }
            return result
        }
        return []
    }
    private static func version(_ url: URL) -> Int {
        Int(url.deletingPathExtension().lastPathComponent.dropFirst(6)) ?? 0
    }
}
