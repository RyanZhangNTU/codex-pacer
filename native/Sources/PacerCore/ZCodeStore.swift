import Foundation
import SQLite3

/// The desktop index mirrors CLI sessions. Both surfaces ultimately write these
/// same turn, model and tool facts. Never select prompt-derived titles or JSON bodies.
struct ZCodeStore {
    let home: URL
    let files: any PlatformFileSystem
    var override: URL? = nil
    private var sqlite: ReadOnlySQLite { .init(files: files) }
    var database: URL { override ?? files.resolvedDirectory(home).appendingPathComponent("cli/db/db.sqlite", isDirectory: false) }

    struct Turn {
        let session: String
        let parent: String?
        let title: String?
        let workspace: String?
        let id: String
        let start: Date
        var last: Date
        var outcome: String?
        var requests: [PendingAttentionRequest] = []
        var toolRunning = false
        var model: String?
        var performance: ResponsePerformance?
        var progress: ZCodeHook?
    }

    func turns(since: Date) throws -> [Turn] {
        guard override != nil || files.metadata(home.appendingPathComponent("cli"))?.isDirectory == true else { throw ReadOnlySQLite.Failure.missing }
        return try sqlite.snapshot(database) { db in
            try sqlite.requireTables(["session", "message", "turn_usage", "model_usage", "tool_usage", "part"], db: db)
            // 4.1 added owner_project_path for worktree sessions.
            let columns = try sqlite.query(db, "SELECT name FROM pragma_table_info('session') WHERE name='owner_project_path'") { sqlite.text($0, 0) }
            let workspace = columns.isEmpty ? "directory" : "coalesce(owner_project_path,directory)"
            let sessions = try sqlite.query(db, """
                SELECT id, parent_id, CASE WHEN title_source IN ('generated','custom') THEN substr(title,1,240) END,
                       \(workspace)
                FROM session WHERE time_archived IS NULL AND time_deleted IS NULL AND time_updated >= ?
                ORDER BY time_updated DESC, id LIMIT 128
                """, bindings: [String(Int64(since.timeIntervalSince1970 * 1000))]) { row -> (String, String?, String?, String?)? in
                guard let id = sqlite.text(row, 0), AgentProvider.zcode.validatedSessionID(id) != nil else { return nil }
                return (id, sqlite.text(row, 1).flatMap(AgentProvider.zcode.validatedSessionID), sqlite.text(row, 2, limit: 960),
                        sqlite.text(row, 3, limit: 32768))
            }
            return try sessions.compactMap { session, parent, title, workspace in
                // Turn usage is normally committed at settlement. While streaming,
                // the persisted message anchor already names that exact turn.
                let anchors = try sqlite.query(db, """
                    SELECT json_extract(data,'$.anchor.turnId'), time_created FROM message
                    WHERE session_id=? AND json_extract(data,'$.role')='user' AND json_extract(data,'$.anchor.turnId') IS NOT NULL
                      AND coalesce(json_extract(data,'$.anchor.origin'),'realUser') != 'synthetic'
                    ORDER BY time_created DESC,id DESC LIMIT 1
                    """, bindings: [session]) { row -> (String, Date)? in
                    guard let id = CodexProgressEvidence.identifier(sqlite.text(row, 0)), let start = date(row, 1) else { return nil }
                    return (id, start)
                }
                let usage = try sqlite.query(db, """
                    SELECT turn_id,started_at,completed_at,status FROM turn_usage WHERE session_id=?
                    ORDER BY started_at DESC LIMIT 1
                    """, bindings: [session]) { row -> (String, Date, Date?, String?)? in
                    guard let id = CodexProgressEvidence.identifier(sqlite.text(row, 0)), let start = date(row, 1) else { return nil }
                    return (id, start, date(row, 2), sqlite.text(row, 3))
                }.first
                let anchor = anchors.first
                var turn: Turn
                if let usage, anchor == nil || usage.0 == anchor?.0 || usage.1 >= anchor!.1 {
                    turn = Turn(session: session, parent: parent, title: title, workspace: workspace, id: usage.0,
                                start: usage.1, last: usage.2 ?? usage.1, outcome: usage.2 != nil ? usage.3 : nil)
                } else if let anchor {
                    turn = Turn(session: session, parent: parent, title: title, workspace: workspace, id: anchor.0, start: anchor.1, last: anchor.1)
                } else { return nil }
                try readProgress(db, turn: &turn)
                try readModel(db, turn: &turn)
                try readTools(db, turn: &turn)
                return turn
            }
        }
    }

    private func readProgress(_ db: OpaquePointer, turn: inout Turn) throws {
        // Match both the settled usage fact and the corresponding tool part.
        // SQLite compares the receipt in-place. No tool output crosses this boundary.
        let sql = """
            SELECT json_extract(p.data,'$.state.input.percent'),u.completed_at
            FROM tool_usage u JOIN part p ON p.session_id=u.session_id
            WHERE u.session_id=? AND u.turn_id=? AND u.tool_name=? AND u.status='completed'
              AND json_extract(p.data,'$.type')='tool' AND json_extract(p.data,'$.tool')=u.tool_name
              AND json_extract(p.data,'$.callID')=u.tool_call_id AND json_extract(p.data,'$.state.status')='completed'
              AND json_type(p.data,'$.state.input.percent')='integer'
              AND json_extract(p.data,'$.state.output') IN (?,?)
            ORDER BY u.completed_at DESC LIMIT 1
            """
        let key = [turn.session, turn.id, CodexProgressEvidence.qualified, CodexProgressEvidence.receipt, CodexProgressEvidence.acknowledgment]
        turn.progress = try sqlite.query(db, sql, bindings: key) { row -> ZCodeHook? in
            let percent = sqlite3_column_int64(row, 0)
            guard (0...100).contains(percent), let at = date(row, 1) else { return nil }
            return .init(session: turn.session, turn: turn.id, at: at, percent: Int(percent))
        }.first
    }

    private func readModel(_ db: OpaquePointer, turn: inout Turn) throws {
        let rows = try sqlite.query(db, """
            SELECT model_id,output_tokens,first_token_at,completed_at,status FROM model_usage
            WHERE session_id=? AND turn_id=? AND query_source IN ('main_turn','subagent','workflow_child')
            ORDER BY started_at,id LIMIT 513
            """, bindings: [turn.session, turn.id]) { row in
            (sqlite.text(row, 0), sqlite3_column_int64(row, 1), date(row, 2), date(row, 3), sqlite.text(row, 4))
        }
        turn.model = rows.last?.0
        var total = 0, duration = 0.0
        guard !rows.isEmpty, rows.count <= 512 else { return }
        for (_, tokens, first, end, status) in rows {
            guard status == "completed", (1...1_000_000_000).contains(tokens), let first, let end, end > first else { return }
            total += Int(tokens)
            duration += end.timeIntervalSince(first)
            turn.last = max(turn.last, end)
        }
        guard let end = rows.last?.3 else { return }
        turn.performance = ResponsePerformance(responseID: turn.id, turnID: turn.id, outputTokens: total,
            startedAt: end.addingTimeInterval(-duration), completedAt: end, source: .requestUsage)
    }

    private func readTools(_ db: OpaquePointer, turn: inout Turn) throws {
        guard turn.outcome == nil || turn.outcome == "running" else { return }
        let rows = try sqlite.query(db, """
            SELECT tool_call_id,tool_name,approval_status,started_at,side_effect_scope FROM tool_usage
            WHERE session_id=? AND turn_id=? AND status='running' ORDER BY started_at,tool_call_id LIMIT 128
            """, bindings: [turn.session, turn.id]) { row in
            (sqlite.text(row, 0), sqlite.text(row, 1), sqlite.text(row, 2), date(row, 3), sqlite.text(row, 4))
        }
        for (call, name, decision, at, effect) in rows {
            guard let call, let at else { continue }
            turn.toolRunning = true
            turn.last = max(turn.last, at)
            let question = name == "AskUserQuestion" && effect == "userInteraction" && decision != "allowed" && decision != "denied"
            guard decision == "requested" || question else { continue }
            var request = PendingAttentionRequest(id: CompletionDismissalStore.digest(["zcode", turn.session, turn.id, call]),
                threadID: turn.session, sourceHostID: nil, sourceName: nil, kind: question ? .input : .approval,
                detectedAt: at, provider: .zcode)
            request.requestsProgressApproval = name == CodexProgressEvidence.qualified
            turn.requests.append(request)
        }
    }

    private func date(_ row: OpaquePointer, _ column: Int32) -> Date? {
        let time = sqlite3_column_int64(row, column)
        return (1...253402300799999).contains(time) ? Date(timeIntervalSince1970: Double(time) / 1000) : nil
    }
}

extension ZCodeStore.Turn {
    func project(baseline: Date) -> (SessionActivity, [PendingAttentionRequest]) {
        let requests = self.requests.map { item in
            item.detectedAt <= baseline ? item.suppressingNotice() : item
        }
        let state: SessionActivity.ObservedTurnState
        switch outcome {
        case "completed": state = .finished
        case "error": state = .interrupted(failed: true)
        case "cancelled": state = .interrupted(failed: false)
        default: state = requests.first.map { .waiting($0.kind) } ?? .working(toolRunning ? .tool : .thinking)
        }
        var task = SessionActivity.observedSession(provider: .zcode, session: session, stage: .thinking, at: start)
        task.applyObservedTurn(state, id: id, started: start, at: last, live: last > baseline, model: model)
        task.applyObservedTitle(title, project: workspace?.components(separatedBy: CharacterSet(charactersIn: "/\\")).last)
        if let parent, parent != session { task.updateParent(parent); task.subagentDisplay = .init(role: nil, typeName: nil) }
        if let performance { SessionPerformanceUpdate(id: task.id, turnID: id, response: performance, firstTokenLatency: nil, firstTokenReportedAt: nil)?.apply(to: &task) }
        if let progress, let percent = progress.percent { task.reportProgress(percent, at: progress.at, turnID: id) }
        return (task, requests)
    }
}
