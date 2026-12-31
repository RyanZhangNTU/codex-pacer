import Foundation
import SQLite3

/// A bounded, read-only view of OpenCode V2's local database. The schema is
/// OpenCode's own; a missing table or column reports `incompatible` instead of
/// treating the user's tasks as gone. Only routing, titles and numeric usage
/// are projected: message text, reasoning and tool arguments never leave SQLite.
package struct OpenCodeStore {
    package let url: URL
    package init(url: URL) { self.url = url }

    package struct SessionRow: Sendable {
        let id: String
        let parentID: String?
        let forkSessionID: String?
        let title: String?
        let directory: String?
        let created: Int64
        let updated: Int64
        let busy: Int64?
        let idle: Int64?
        /// Start of the current or most recent execution, in milliseconds.
        let timeBusy: Int64?
        let timeIdle: Int64?
        let timeUpdated: Int64
        let timeCreated: Int64
        let compacting: Int64?
        let outcome: String?
        let model: String?
        let agent: String?
        let cost: Double
        let tokensInput: Int64
        let tokensOutput: Int64
        let tokensReasoning: Int64
        let tokensCacheRead: Int64
        let tokensCacheWrite: Int64

        var isRunning: Bool {
            guard let busy else { return false }
            guard let idle else { return true }
            return busy > idle
        }
        var startedAt: Date { OpenCodeStore.date(busy ?? updated) }
        var updatedAt: Date { OpenCodeStore.date(updated) }
    }

    package struct AssistantRow: Sendable {
        let id: String
        let created: Date
        let updated: Date
        let finish: String?
        let failed: Bool
        let modelID: String?
        let providerID: String?
        let variant: String?
        let agent: String?
        let input: Int
        let output: Int
        let reasoning: Int
        let cacheRead: Int
        let cacheWrite: Int
        let cost: Double?
        let firstToken: Date?
        let completed: Date?
    }

    package struct PartRow: Sendable {
        let type: String
        let updated: Date
        let toolStatus: String?
    }

    package struct CompactionRow: Sendable {
        let status: String
        let created: Date
        let updated: Date
    }

    package struct SessionDetail: Sendable {
        var assistant: AssistantRow?
        var part: PartRow?
        var progress: (percent: Int, at: Date)?
        var compaction: CompactionRow?
    }

    package struct Snapshot: Sendable {
        let sessions: [SessionRow]
        let details: [String: SessionDetail]
    }

    package enum Read: Sendable {
        case snapshot(Snapshot)
        case unavailable
        case incompatible
    }

    package static let activityLifetime: TimeInterval = 24 * 60 * 60
    package static let maximumSessions = 64
    private static let timeout: TimeInterval = 0.05
    private static let stepBudget = 250_000

    package static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    private static let sessionColumns: Set<String> = [
        "id", "parent_id", "fork_session_id", "title", "directory", "time_created", "time_updated",
        "time_busy", "time_idle", "idle_outcome", "time_compacting", "time_archived", "model", "agent",
        "cost", "tokens_input", "tokens_output", "tokens_reasoning", "tokens_cache_read", "tokens_cache_write",
    ]
    private static let messageColumns: Set<String> = ["id", "session_id", "type", "seq", "time_created", "time_updated", "data"]
    private static let partColumns: Set<String> = ["message_id", "session_id", "ordinal", "type", "time_created", "time_updated", "data"]

    package func read(now: Date, maximum: Int = OpenCodeStore.maximumSessions) -> Read {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return .unavailable
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 25)
        guard sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF", nil, nil, nil) == SQLITE_OK else { return .unavailable }
        return withBudget(db) {
            guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { return .unavailable }
            defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            guard let sessions = columns(db, "session_v2"), let messages = columns(db, "session_message"),
                  let parts = columns(db, "session_part") else { return .unavailable }
            guard Self.sessionColumns.isSubset(of: sessions), Self.messageColumns.isSubset(of: messages),
                  Self.partColumns.isSubset(of: parts) else { return .incompatible }
            guard let rows = sessionRows(db, now: now, maximum: max(1, min(maximum, Self.maximumSessions))) else { return .unavailable }
            var details: [String: SessionDetail] = [:]
            for row in rows {
                details[row.id] = detail(db, row: row)
            }
            return .snapshot(Snapshot(sessions: rows, details: details))
        }
    }

    private struct Budget {
        let deadline: TimeInterval
        var steps = 0
    }

    private func withBudget<T>(_ db: OpaquePointer, _ body: () -> T) -> T {
        var budget = Budget(deadline: ProcessInfo.processInfo.systemUptime + Self.timeout)
        return withUnsafeMutablePointer(to: &budget) { pointer in
            sqlite3_progress_handler(db, 1_000, { raw in
                guard let raw else { return 1 }
                let limit = raw.assumingMemoryBound(to: Budget.self)
                limit.pointee.steps += 1_000
                return limit.pointee.steps >= Self.stepBudget || ProcessInfo.processInfo.systemUptime >= limit.pointee.deadline ? 1 : 0
            }, pointer)
            defer { sqlite3_progress_handler(db, 0, nil, nil) }
            return body()
        }
    }

    private func columns(_ db: OpaquePointer, _ table: String) -> Set<String>? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        var names = Set<String>()
        var code: Int32
        while true {
            code = sqlite3_step(statement)
            if code == SQLITE_ROW {
                if let raw = sqlite3_column_text(statement, 1) { names.insert(String(cString: raw)) }
            } else { break }
        }
        return code == SQLITE_DONE && !names.isEmpty ? names : nil
    }

    private func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL, let raw = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: raw)
    }

    private func optionalInt(_ statement: OpaquePointer?, _ column: Int32) -> Int64? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, column)
    }

    private func sessionRows(_ db: OpaquePointer, now: Date, maximum: Int) -> [SessionRow]? {
        let cutoff = Int64((now.timeIntervalSince1970 - Self.activityLifetime) * 1000)
        let sql = """
            SELECT id, parent_id, fork_session_id, title, directory, time_created, time_updated,
                   time_busy, time_idle, time_compacting, time_archived, idle_outcome, model, agent,
                   cost, tokens_input, tokens_output, tokens_reasoning, tokens_cache_read, tokens_cache_write
            FROM session_v2
            WHERE time_archived IS NULL
              AND (time_updated >= ? OR (time_busy IS NOT NULL AND (time_idle IS NULL OR time_busy > time_idle)))
            ORDER BY time_updated DESC
            LIMIT ?
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, cutoff)
        sqlite3_bind_int(statement, 2, Int32(maximum))
        var rows: [SessionRow] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = text(statement, 0), id.utf8.count <= 256 else { continue }
            rows.append(SessionRow(
                id: id, parentID: text(statement, 1), forkSessionID: text(statement, 2),
                title: text(statement, 3), directory: text(statement, 4),
                created: sqlite3_column_int64(statement, 5), updated: sqlite3_column_int64(statement, 6),
                busy: optionalInt(statement, 7), idle: optionalInt(statement, 8),
                timeBusy: optionalInt(statement, 7), timeIdle: optionalInt(statement, 8),
                timeUpdated: sqlite3_column_int64(statement, 6), timeCreated: sqlite3_column_int64(statement, 5),
                compacting: optionalInt(statement, 9), outcome: text(statement, 11), model: text(statement, 12),
                agent: text(statement, 13), cost: sqlite3_column_double(statement, 14),
                tokensInput: sqlite3_column_int64(statement, 15), tokensOutput: sqlite3_column_int64(statement, 16),
                tokensReasoning: sqlite3_column_int64(statement, 17), tokensCacheRead: sqlite3_column_int64(statement, 18),
                tokensCacheWrite: sqlite3_column_int64(statement, 19)))
        }
        return rows
    }

    private func detail(_ db: OpaquePointer, row: SessionRow) -> SessionDetail {
        let start = row.busy ?? row.updated
        return SessionDetail(
            assistant: assistant(db, session: row.id, turnStart: start),
            part: part(db, session: row.id, turnStart: start),
            progress: progress(db, session: row.id, turnStart: start),
            compaction: compaction(db, session: row.id))
    }

    private func assistant(_ db: OpaquePointer, session: String, turnStart: Int64) -> AssistantRow? {
        let sql = """
            SELECT id, time_created, time_updated,
                   json_extract(data,'$.finish'), json_type(data,'$.error') IS NOT NULL,
                   json_extract(data,'$.model.id'), json_extract(data,'$.model.providerID'), json_extract(data,'$.model.variant'),
                   json_extract(data,'$.agent'),
                   json_extract(data,'$.tokens.input'), json_extract(data,'$.tokens.output'), json_extract(data,'$.tokens.reasoning'),
                   json_extract(data,'$.tokens.cache.read'), json_extract(data,'$.tokens.cache.write'), json_extract(data,'$.cost'),
                   json_extract(data,'$.time.firstToken'), json_extract(data,'$.time.completed')
            FROM session_message
            WHERE session_id = ? AND type = 'assistant' AND time_created >= ?
            ORDER BY time_created DESC, seq DESC
            LIMIT 1
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, session, -1, OpenCodeStore.transient)
        sqlite3_bind_int64(statement, 2, turnStart - 1_000)
        guard sqlite3_step(statement) == SQLITE_ROW, let id = text(statement, 0) else { return nil }
        func int(_ column: Int32) -> Int { Int(optionalInt(statement, column) ?? 0) }
        return AssistantRow(
            id: id, created: Self.date(sqlite3_column_int64(statement, 1)), updated: Self.date(sqlite3_column_int64(statement, 2)),
            finish: text(statement, 3), failed: (optionalInt(statement, 4) ?? 0) != 0,
            modelID: text(statement, 5), providerID: text(statement, 6), variant: text(statement, 7), agent: text(statement, 8),
            input: max(0, int(9)), output: max(0, int(10)), reasoning: max(0, int(11)),
            cacheRead: max(0, int(12)), cacheWrite: max(0, int(13)),
            cost: optionalInt(statement, 14).map { _ in sqlite3_column_double(statement, 14) },
            firstToken: optionalInt(statement, 15).map(Self.date), completed: optionalInt(statement, 16).map(Self.date))
    }

    private func part(_ db: OpaquePointer, session: String, turnStart: Int64) -> PartRow? {
        let sql = """
            SELECT p.type, p.time_updated, json_extract(p.data,'$.state.status')
            FROM session_part p
            JOIN session_message m ON m.id = p.message_id
            WHERE p.session_id = ? AND m.type = 'assistant' AND m.time_created >= ?
            ORDER BY p.time_updated DESC, p.time_created DESC
            LIMIT 1
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, session, -1, OpenCodeStore.transient)
        sqlite3_bind_int64(statement, 2, turnStart - 1_000)
        guard sqlite3_step(statement) == SQLITE_ROW, let type = text(statement, 0) else { return nil }
        return PartRow(type: type, updated: Self.date(sqlite3_column_int64(statement, 1)), toolStatus: text(statement, 2))
    }

    private func progress(_ db: OpaquePointer, session: String, turnStart: Int64) -> (percent: Int, at: Date)? {
        let sql = """
            SELECT json_extract(p.data,'$.state.input.percent'), p.time_updated
            FROM session_message m
            JOIN session_part p ON p.session_id = m.session_id AND p.message_id = m.id
            WHERE m.session_id = ? AND m.type = 'assistant' AND m.time_created >= ?
              AND p.type = 'tool'
              AND json_extract(p.data,'$.name') IN ('report_progress', 'pacer_progress', 'pacer_report_progress')
              AND json_extract(p.data,'$.state.status') = 'completed'
              AND p.time_updated >= ?
            ORDER BY p.time_updated DESC
            LIMIT 1
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, session, -1, OpenCodeStore.transient)
        sqlite3_bind_int64(statement, 2, turnStart - 1_000)
        sqlite3_bind_int64(statement, 3, turnStart - 1_000)
        guard sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
        let raw = sqlite3_column_double(statement, 0)
        guard raw.isFinite, raw >= 0, raw <= 100 else { return nil }
        return (Int(raw.rounded()), Self.date(sqlite3_column_int64(statement, 1)))
    }

    private func compaction(_ db: OpaquePointer, session: String) -> CompactionRow? {
        let sql = """
            SELECT json_extract(data,'$.status'), time_created, time_updated
            FROM session_message
            WHERE session_id = ? AND type = 'compaction'
            ORDER BY time_created DESC, seq DESC
            LIMIT 1
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, session, -1, OpenCodeStore.transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let status = text(statement, 0) else { return nil }
        return CompactionRow(status: status, created: Self.date(sqlite3_column_int64(statement, 1)),
                             updated: Self.date(sqlite3_column_int64(statement, 2)))
    }

    // MARK: - Bounded history projection

    /// One session's recent user/assistant/idle rows and tool timestamps for
    /// Statistics and Tasks history. Message text and tool arguments stay in SQLite.
    package struct HistorySession: Sendable {
        let id: String
        let parentID: String?
        let directory: String?
        let busy: Int64?
        let idle: Int64?
        let updated: Int64
        let messages: [HistoryMessage]
        let tools: [HistoryTool]
    }

    package struct HistoryMessage: Sendable {
        let id: String
        let type: String
        let created: Int64
        let updated: Int64
        let outcome: String?
        let failed: Bool
        let modelID: String?
        let input: Int?
        let output: Int?
        let reasoning: Int?
        let cacheRead: Int?
        let cacheWrite: Int?
        let startedAt: Int64?
        let firstTokenAt: Int64?
        let completedAt: Int64?
    }

    package struct HistoryTool: Sendable {
        let messageID: String
        let id: String
        let name: String?
        let status: String?
        let startedAt: Int64?
        let endedAt: Int64?
    }

    private static let historyMessageColumns: Set<String> = ["id", "session_id", "type", "seq", "time_created", "time_updated", "data"]
    private static let historyPartColumns: Set<String> = ["message_id", "session_id", "ordinal", "type", "call_id", "time_created", "time_updated", "data"]

    /// Sessions touched at or after `floor` (and anything still running), with
    /// their recent accounting rows. A stopped reader never brings old usage in.
    package func readHistory(floor: Int64, now: Date, maximum: Int = 40) -> [HistorySession]? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 25)
        guard sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF", nil, nil, nil) == SQLITE_OK else { return nil }
        return withBudget(db) {
            guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            guard let sessions = columns(db, "session_v2"), let messages = columns(db, "session_message"),
                  let parts = columns(db, "session_part"), Self.sessionColumns.isSubset(of: sessions),
                  Self.historyMessageColumns.isSubset(of: messages), Self.historyPartColumns.isSubset(of: parts) else { return nil }
            let sql = """
                SELECT id, parent_id, directory, time_busy, time_idle, time_updated, time_created
                FROM session_v2
                WHERE time_updated >= ? OR (time_busy IS NOT NULL AND (time_idle IS NULL OR time_busy > time_idle))
                ORDER BY time_updated DESC
                LIMIT ?
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, floor)
            sqlite3_bind_int(statement, 2, Int32(max(1, min(maximum, 40))))
            var result: [HistorySession] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let id = text(statement, 0), id.utf8.count <= 256 else { continue }
                let busy = optionalInt(statement, 3), idle = optionalInt(statement, 4)
                let updated = sqlite3_column_int64(statement, 5)
                let created = sqlite3_column_int64(statement, 6)
                // An active turn may have begun before this reader bound.
                let lower = min(floor, busy ?? floor, updated) - 1_000
                let bound = max(lower, created - 1_000)
                guard let rows = historyMessages(db, session: id, since: bound), !rows.isEmpty else { continue }
                result.append(HistorySession(
                    id: id, parentID: text(statement, 1), directory: text(statement, 2), busy: busy, idle: idle,
                    updated: updated, messages: rows, tools: historyTools(db, session: id, since: bound)))
            }
            return result
        }
    }

    private func historyMessages(_ db: OpaquePointer, session: String, since: Int64) -> [HistoryMessage]? {
        let sql = """
            SELECT id, type, time_created, time_updated,
                   json_extract(data,'$.outcome'), json_type(data,'$.error') IS NOT NULL,
                   json_extract(data,'$.model.id'),
                   json_extract(data,'$.tokens.input'), json_extract(data,'$.tokens.output'), json_extract(data,'$.tokens.reasoning'),
                   json_extract(data,'$.tokens.cache.read'), json_extract(data,'$.tokens.cache.write'),
                   json_extract(data,'$.time.created'), json_extract(data,'$.time.firstToken'), json_extract(data,'$.time.completed')
            FROM session_message
            WHERE session_id = ? AND type IN ('user', 'idle', 'assistant') AND time_created >= ?
            ORDER BY time_created ASC, seq ASC
            LIMIT 4096
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, session, -1, OpenCodeStore.transient)
        sqlite3_bind_int64(statement, 2, since)
        var rows: [HistoryMessage] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = text(statement, 0), let type = text(statement, 1) else { continue }
            let rawInput = optionalInt(statement, 7), rawOutput = optionalInt(statement, 8), rawReasoning = optionalInt(statement, 9)
            let rawRead = optionalInt(statement, 10), rawWrite = optionalInt(statement, 11)
            func token(_ value: Int64?) -> Int? {
                guard let value, (0...1_000_000_000_000).contains(value) else { return nil }
                return Int(value)
            }
            rows.append(HistoryMessage(
                id: id, type: type, created: sqlite3_column_int64(statement, 2), updated: sqlite3_column_int64(statement, 3),
                outcome: text(statement, 4), failed: (optionalInt(statement, 5) ?? 0) != 0, modelID: text(statement, 6),
                input: token(rawInput), output: token(rawOutput), reasoning: token(rawReasoning),
                cacheRead: token(rawRead), cacheWrite: token(rawWrite),
                startedAt: optionalInt(statement, 12), firstTokenAt: optionalInt(statement, 13), completedAt: optionalInt(statement, 14)))
        }
        return rows
    }

    private func historyTools(_ db: OpaquePointer, session: String, since: Int64) -> [HistoryTool] {
        let sql = """
            SELECT p.message_id, COALESCE(p.call_id, json_extract(p.data,'$.id'), p.message_id || ':' || p.ordinal),
                   json_extract(p.data,'$.name'), json_extract(p.data,'$.state.status'),
                   json_extract(p.data,'$.time.created'), json_extract(p.data,'$.time.completed'),
                   p.time_created, p.time_updated
            FROM session_part p
            WHERE p.session_id = ? AND p.type = 'tool' AND p.time_updated >= ?
            ORDER BY p.time_updated ASC
            LIMIT 4096
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, session, -1, OpenCodeStore.transient)
        sqlite3_bind_int64(statement, 2, since)
        var rows: [HistoryTool] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let message = text(statement, 0), let id = text(statement, 1), id.utf8.count <= 256 else { continue }
            let status = text(statement, 3)
            let start = optionalInt(statement, 4) ?? optionalInt(statement, 6)
            let terminal = status == "completed" || status == "error"
            let end = terminal ? (optionalInt(statement, 5) ?? optionalInt(statement, 7)) : nil
            rows.append(HistoryTool(messageID: message, id: id, name: text(statement, 2), status: status, startedAt: start, endedAt: end))
        }
        return rows
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
