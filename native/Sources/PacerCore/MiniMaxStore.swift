import Foundation
import SQLite3

/// The v2 repository admits and settles a turn in the same database on both clients.
struct MiniMaxStore {
    let home: URL
    let files: any PlatformFileSystem
    var database: URL { files.resolvedDirectory(home).appendingPathComponent(MiniMaxHarness.definition.dataFile) }
    private var sqlite: ReadOnlySQLite { ReadOnlySQLite(files: files) }

    struct Turn {
        let session: String
        let id: String
        let parent: String?
        let start: Date
        var last: Date
        let state: SessionActivity.ObservedTurnState
        var title: String?
        var model: String?
        var rate: ResponsePerformance?
        var progress: (Int, Date)?
        var requests: [PendingAttentionRequest] = []
        var leaseUntil: Date?
        var active: Bool { leaseUntil != nil }

        mutating func request(_ key: String, kind: PendingAttentionRequest.Kind, at: Date, progress: Bool = false) {
            var item = PendingAttentionRequest(id: CompletionDismissalStore.digest(["minimax-code", session, id, key]),
                threadID: session, sourceHostID: nil, sourceName: nil, kind: kind, detectedAt: at, provider: .miniMax)
            item.requestsProgressApproval = progress
            requests.append(item)
        }

        func project(baseline: Date) -> (SessionActivity, [PendingAttentionRequest]) {
            let waiting = requests.sorted { $0.detectedAt < $1.detectedAt }
            let observed = max(last, waiting.last?.detectedAt ?? start)
            var row = SessionActivity.observedSession(provider: .miniMax, session: session, stage: .thinking, at: start)
            row.applyObservedTurn(waiting.first.map { .waiting($0.kind) } ?? state, id: id, started: start,
                                  at: observed, live: observed > baseline, model: model)
            row.applyObservedTitle(title, project: nil)
            if let parent, parent != session {
                row.updateParent(parent)
                row.subagentDisplay = .init(role: nil, typeName: nil)
            }
            if let rate {
                SessionPerformanceUpdate(id: row.id, turnID: id, response: rate, firstTokenLatency: nil, firstTokenReportedAt: nil)?.apply(to: &row)
            }
            if let (percent, date) = progress { row.reportProgress(percent, at: date, turnID: id) }
            return (row, waiting.map { $0.detectedAt <= baseline ? $0.suppressingNotice() : $0 })
        }
    }

    func turns(at now: Date) throws -> [Turn] {
        guard files.metadata(home.appendingPathComponent("v2"))?.isDirectory == true else { throw ReadOnlySQLite.Failure.missing }
        return try sqlite.snapshot(database) { db in
            try sqlite.requireTables(["local_runtime_sessions", "local_runtime_turn_ingress", "local_runtime_session_locks",
                "local_runtime_message_rows", "local_runtime_token_usage", "questionnaire_requests", "local_runtime_background_tasks"], db: db)
            let ms = Int64(now.timeIntervalSince1970 * 1000)
            // Select the newest admission before filtering out handoffs. Otherwise an
            // earlier local ending can reappear when the session moves to the cloud.
            // Root admissions without a user message have no local/handoff attribution yet.
            let sql = """
                WITH recent AS (SELECT rowid AS seq,session_id,turn_id,accepted_sequence,accepted_at_ms,completed_at_ms,status,source
                   FROM local_runtime_turn_ingress ORDER BY rowid DESC LIMIT 1024),
                ranked AS (SELECT *,row_number() OVER (PARTITION BY session_id ORDER BY accepted_sequence DESC,seq DESC) AS ordinal FROM recent)
                SELECT t.session_id,t.turn_id,s.parent_session_id,t.status,t.accepted_at_ms,t.completed_at_ms,CASE WHEN json_extract(s.extra_data_json,'$.titleSource') IN ('auto','manual')
                            THEN substr(s.title,1,240) END,l.expires_at_ms
                FROM ranked t JOIN local_runtime_sessions s ON s.session_id=t.session_id
                LEFT JOIN local_runtime_session_locks l ON l.session_id=t.session_id
                WHERE ordinal=1 AND s.archived=0 AND (s.visibility='visible' OR s.parent_session_id IS NOT NULL)
                  AND t.source='turn' AND (s.parent_session_id IS NOT NULL OR EXISTS (
                    SELECT 1 FROM local_runtime_message_rows m WHERE m.session_id=t.session_id AND m.turn_id=t.turn_id
                      AND m.role='user')) AND NOT EXISTS (
                    SELECT 1 FROM local_runtime_message_rows m WHERE m.session_id=t.session_id AND m.turn_id=t.turn_id
                      AND m.role='user' AND m.source='cloud_session_handoff') AND
                  ((t.status='accepted' AND l.expires_at_ms>CAST(? AS INTEGER)) OR t.completed_at_ms>=CAST(? AS INTEGER))
                ORDER BY t.seq DESC LIMIT 128
                """
            var turns = try sqlite.query(db, sql, bindings: [String(ms), String(ms - 86_400_000)]) { row -> Turn? in
                guard let session = identifier(row, 0), let turn = identifier(row, 1), let start = date(row, 4),
                      let status = sqlite.text(row, 3), let state = Self.state(status) else { return nil }
                let end = date(row, 5)
                guard status == "accepted" || end.map({ $0 >= start }) == true else { return nil }
                var task = Turn(session: session, id: turn, parent: identifier(row, 2), start: start, last: end ?? start,
                                state: state, title: sqlite.text(row, 6, limit: 960), leaseUntil: status == "accepted" ? date(row, 7) : nil)
                try readMessages(db, turn: &task)
                if task.active {
                    let pending = try sqlite.query(db, """
                        SELECT request_id,created_at FROM questionnaire_requests WHERE session_id=? AND status='pending'
                          AND created_at>=CAST(? AS INTEGER) AND response_mode='sync'
                          AND json_extract(request_json,'$.requester.runId')=? ORDER BY created_at LIMIT 32
                        """, bindings: [session, String(Int64(start.timeIntervalSince1970 * 1000)), turn]) { r -> (String, Date)? in
                            guard let id = identifier(r, 0), let at = date(r, 1) else { return nil }
                            return (id, at)
                        }
                    for (key, at) in pending { task.request(key, kind: .input, at: at) }
                }
                return task
            }
            let sessions = Set(turns.map(\.session))
            let owners = Dictionary(uniqueKeysWithValues: turns.map { ($0.session, $0) })
            let children = try sqlite.query(db, """
                SELECT task_id,owner_session_id,status,created_at_ms,updated_at_ms,ended_at_ms,
                       json_extract(record_json,'$.metadata.childSessionId'),json_extract(record_json,'$.metadata.parentTurnId')
                FROM (SELECT * FROM local_runtime_background_tasks ORDER BY rowid DESC LIMIT 256)
                WHERE is_deleted=0
                """) { row -> Turn? in
                    guard let key = identifier(row, 0), let owner = identifier(row, 1), let parent = owners[owner],
                          let start = date(row, 3), start >= parent.start,
                          let status = sqlite.text(row, 2), let state = Self.state(status) else { return nil }
                    if let turn = identifier(row, 7), turn != parent.id { return nil }
                    let child = identifier(row, 6) ?? key
                    guard !sessions.contains(child) else { return nil }
                    return Turn(session: child, id: key, parent: owner, start: start, last: date(row, 5) ?? date(row, 4) ?? start, state: state)
                }
            var seen = sessions
            turns += children.filter { seen.insert($0.session).inserted }
            return turns
        }
    }

    private static func state(_ status: String) -> SessionActivity.ObservedTurnState? {
        switch status {
        case "accepted", "queued", "running", "stopping": .working(.thinking)
        case "completed", "succeeded": .finished
        case "failed": .interrupted(failed: true)
        case "aborted", "canceled", "lost": .interrupted(failed: false)
        default: nil
        }
    }

    private func readMessages(_ db: OpaquePointer, turn: inout Turn) throws {
        let key = [turn.session, turn.id]
        turn.model = try sqlite.query(db, """
            SELECT model FROM local_runtime_token_usage WHERE session_id=? AND turn_id=? ORDER BY ts DESC,id DESC LIMIT 1
            """, bindings: key) { sqlite.text($0, 0) }.first
        let samples = try sqlite.query(db, """
            SELECT json_extract(data_json,'$.usage.output_tokens'),json_extract(data_json,'$.usage.decode_duration_ms'),created_at_ms
            FROM local_runtime_message_rows WHERE session_id=? AND turn_id=? AND role='assistant'
              AND json_type(data_json,'$.usage')='object' ORDER BY id DESC LIMIT 513
            """, bindings: key) { row in
                (sqlite3_column_type(row, 0) == SQLITE_INTEGER ? Int(sqlite3_column_int64(row, 0)) : 0,
                 sqlite3_column_type(row, 1) == SQLITE_INTEGER ? sqlite3_column_double(row, 1) : 0, date(row, 2))
            }
        if let end = samples.first?.2, samples.count <= 512,
           samples.allSatisfy({ (1...1_000_000_000).contains($0.0) && (1...86_400_000).contains($0.1) }) {
            let seconds = samples.reduce(0) { $0 + $1.1 } / 1000
            turn.rate = .init(responseID: turn.id, turnID: turn.id, outputTokens: samples.reduce(0) { $0 + $1.0 },
                startedAt: end.addingTimeInterval(-seconds), completedAt: end, source: .requestUsage)
            turn.last = max(turn.last, end)
        }
        // Only the owned MCP call's numeric argument and exact receipt may leave SQLite.
        turn.progress = try sqlite.query(db, """
            SELECT json_extract(c.value,'$.tool_call_args'),json_extract(c.value,'$.tool_call_result_data'),m.created_at_ms
            FROM local_runtime_message_rows m,json_each(m.data_json,'$.tool_calls') c
            WHERE m.session_id=? AND m.turn_id=? AND m.role='assistant' AND json_extract(c.value,'$.tool_name')=?
              AND json_extract(c.value,'$.tool_call_status')=2 ORDER BY m.id DESC,CAST(c.key AS INTEGER) DESC LIMIT 32
            """, bindings: key + [CodexProgressEvidence.qualified]) { row -> (Int, Date)? in
                guard let args = sqlite.text(row, 0, limit: 128), let percent = CodexProgressEvidence.percent(args),
                      let response = sqlite.text(row, 1, limit: 4096), let object = try? JSONFieldView.document(Data(response.utf8)),
                      let details = try? object.fields(["details"])["details"]?.fields(["server","tool","mcp","is_error"]),
                      details["server"]?.matchesStringLiteral(CodexProgressEvidence.server) == true,
                      details["tool"]?.matchesStringLiteral(CodexProgressEvidence.tool) == true,
                      details["is_error"]?.boolean() != true, CodexProgressEvidence.resultAccepted(details["mcp"]),
                      let at = date(row, 2) else { return nil }
                return (percent, at)
            }.first
    }

    private func identifier(_ row: OpaquePointer, _ col: Int32) -> String? {
        sqlite.text(row, col).flatMap(AgentProvider.miniMax.validatedSessionID)
    }
    private func date(_ row: OpaquePointer, _ col: Int32) -> Date? {
        let ms = sqlite3_column_int64(row, col)
        guard (1...253402300799999).contains(ms) else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }
}
