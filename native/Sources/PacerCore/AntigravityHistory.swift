import Foundation
import SQLite3

/// Turns the records of an Antigravity conversation into History's rows. This
/// Mac's databases and a host's helper supply the same records, and the live
/// reader, the read-back and the import share this, so all of them name a fact alike.
struct AntigravityHistory {
    /// One model call, as its generator's record measured it.
    struct Call: Equatable {
        var model: String?
        /// Of the prompt, what the service had not cached.
        var input, read, write, output, reasoning: Int?
        var used, capacity: Int?
        /// Seconds.
        var first, streaming: Double?
    }
    struct Change: Equatable { let status: Int, at: Int }
    struct Step: Equatable {
        let index, type, status: Int
        /// The run it belongs to.
        var execution: String?
        var created, finished, completed: Int?
        var changes: [Change] = []
        var tool: String?
        var call: Call?
    }
    /// The end of a run, with its last step.
    struct Run: Equatable { let last, reason: Int }
    struct Records {
        var steps: [Step] = [], runs: [Run] = []
        var isEmpty: Bool { steps.isEmpty && runs.isEmpty }
    }

    let thread: String, parent, project: String?
    let owner: AntigravityStore.Owner
    private var turn, model: String?
    /// `first`: the turn's first step.
    private var started = 0, last = 0, first = 0, context: Int?
    private var continuation = false, ended = false
    /// It ended, and work of it goes on in the background.
    private var lingers = false
    private var waiting = Set<Int>(), changes: [Int: Int] = [:]
    private var stateAt = 0

    init(thread: String, parent: String?, project: String?, owner: AntigravityStore.Owner) {
        self.thread = thread; self.parent = parent; self.project = project; self.owner = owner
    }
    /// A run of it has no end yet.
    var isOpen: Bool { turn != nil && (!ended || lingers) }

    /// Steps in their order, each again until it is settled. `background`: commands
    /// or subagents of the conversation go on after its run.
    mutating func consume(_ records: Records, background: Bool = false, now: Int = 0) -> [HistoryObservation] {
        var rows: [HistoryObservation] = [], runs = records.runs[...]
        func end(before index: Int) {
            while let run = runs.first, run.last < index { runs.removeFirst(); finish(run, background: background, &rows) }
        }
        for step in records.steps {
            end(before: step.index)
            guard let execution = step.execution else { continue }
            if execution != turn {
                // A step of a run before that settled late.
                guard step.index >= first, let at = step.created ?? step.changes.first?.at else { continue }
                // Nothing says how the run before ended, and it does not go on.
                if turn != nil, !ended { rows.append(row(.state(.interrupted), at: last)) }
                // A report from the background or a subagent wakes the agent.
                continuation = step.type == 101 && parent == nil && step.index > 0
                turn = execution; first = step.index; started = at; last = at; ended = false; lingers = false
                waiting.removeAll(); changes.removeAll()
                rows.append(row(.state(.running), at: at))
            }
            add(step, &rows)
        }
        end(before: .max)
        if lingers, !background, records.isEmpty { lingers = false; rows.append(row(.state(.completed), at: max(last, now))) }
        rows = rows.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element)
        for row in rows { if case .state = row.fact { stateAt = row.at } }
        return rows
    }
    /// What a turn that nothing has changed since then was doing at `at`.
    func standing(at: Int) -> HistoryObservation? {
        guard isOpen, stateAt < at else { return nil }
        return row(.state(lingers ? .waitingForBackground : waiting.isEmpty ? .running : .waitingForUser), at: at)
    }
    /// The conversation has nothing new. Its background work can be over, or the
    /// island knows the end of a run whose record has none: its program is gone.
    mutating func conclude(background: Bool, task: SessionActivity?, now: Int) -> [HistoryObservation] {
        let rows = consume(.init(), background: background, now: now)
        guard rows.isEmpty, turn != nil, !ended, let task, let at = (task.phaseChangedAt ?? task.lastObserved)?.historyMS, now - at > 5_000 else { return rows }
        let state: HistoryState
        switch task.phase {
        case .completed: state = .completed
        case .interrupted: state = task.turnFailed ? .failed : .interrupted
        case .unknown: state = .gap
        default: return rows
        }
        ended = true; waiting.removeAll()
        return [row(.state(state), at: state == .gap ? last : max(last, at))]
    }

    private mutating func finish(_ run: Run, background: Bool, _ rows: inout [HistoryObservation]) {
        guard turn != nil, !ended else { return }
        ended = true; waiting.removeAll()
        // `ExecutorTerminationReason`: 1 an error, 2 the user, 3, 6 and 11 a limit,
        // 5 a halted step; the others end a run as its agent meant to.
        let state: HistoryState = switch run.reason {
        case 1: .failed
        case 2, 3, 5, 6, 11: .interrupted
        default: background ? .waitingForBackground : .completed
        }
        lingers = state == .waitingForBackground
        rows.append(row(.state(state), at: last))
    }

    private mutating func add(_ step: Step, _ rows: inout [HistoryObservation]) {
        let settled = AntigravityProjection.Status(database: step.status, owner: owner)?.settled == true
        let done = step.completed ?? step.changes.last?.at ?? step.finished
        for change in step.changes.dropFirst(changes[step.index] ?? 0) {
            let runs = change.status == 2 && !(changes[step.index] ?? 0 > 0 && step.changes.prefix(while: { $0 != change }).contains { $0.status == 2 })
            if let tool = step.tool, runs {
                note(.tool(.init(id: String(step.index), name: tool, start: change.at)), at: change.at, &rows)
            }
            if change.status == 9, waiting.insert(step.index).inserted {
                note(.state(.waitingForUser), at: change.at, &rows)
            } else if change.status != 9, waiting.remove(step.index) != nil, waiting.isEmpty {
                note(.state(.running), at: change.at, &rows)
            }
        }
        changes[step.index] = settled ? nil : step.changes.count
        guard settled else { return }
        switch step.type {
        case 15:
            // Like the other services' records, a model is the same one at every effort.
            if let model = step.call?.model { self.model = HistoryMetadata.identifier(AntigravityModel.split(model)?.base ?? model) }
            if let request = request(step) { note(.request(request), at: request.at, &rows) }
        case 23:
            guard let done else { return }
            // Its summary replaces the conversation, so the next prompt is short again.
            note(.compact(.init(at: done, trigger: .unknown, before: context)), at: done, &rows)
        default:
            guard let tool = step.tool, let done else { return }
            let start = step.changes.first { $0.status == 2 }?.at ?? step.created
            note(.tool(.init(id: String(step.index), name: tool, start: start.map { min($0, done) }, end: done)), at: done, &rows)
        }
    }
    private mutating func request(_ step: Step) -> HistoryRequest? {
        guard let call = step.call, let output = call.output, let end = step.finished ?? step.completed else { return nil }
        let tokens = HistoryTokens(input: call.input ?? 0, read: call.read ?? 0, write: call.write ?? 0, output: output, reasoning: call.reasoning)
        context = call.used ?? tokens.total
        var request = HistoryRequest(id: String(step.index), at: end, model: model, tokens: tokens, context: context, capacity: call.capacity)
        if let start = step.created, end > start, end - start <= 30 * 60_000 {
            request.start = start; request.end = end; request.timing = call.streaming == nil ? .observed : .reported
            if let first = call.first, case let ms = Int((first * 1000).rounded()), ms > 0, ms <= end - start {
                request.ttft = ms; request.firstOutput = .reported
            }
        }
        return request
    }

    private mutating func note(_ fact: HistoryObservation.Fact, at: Int, _ rows: inout [HistoryObservation]) {
        if ended {
            // The run goes on after all.
            guard at > last else { return }
            ended = false; lingers = false
            if case .state = fact {} else { rows.append(row(.state(.running), at: at)) }
        }
        last = max(last, at)
        rows.append(row(fact, at: max(at, started)))
    }
    private func row(_ fact: HistoryObservation.Fact, at: Int) -> HistoryObservation {
        .init(thread: thread, turn: turn ?? "", parent: parent, project: project, model: model, started: started,
              continuation: continuation, at: at, fact: fact)
    }
}

/// How far a conversation's database has been read.
struct AntigravityHistoryCursor {
    /// The first step and the first run not read yet.
    fileprivate(set) var step = 0, run = 0
    /// Steps before it that were not settled, with how often a call's record was missing.
    fileprivate(set) var open: [Int: Int] = [:]
}

extension AntigravityStore {
    /// Whose conversation it is: its workspace's folder and the conversation that started it.
    func historyOrigin(_ id: String, longer: Bool = false) throws -> (parent: String?, project: String?) {
        try snapshot(conversationURL(id), longer: longer) { db in
            guard try hasTable("trajectory_metadata_blob", db: db),
                  let row = try query(db, "SELECT rowid FROM trajectory_metadata_blob LIMIT 1", { sqlite3_column_int64($0, 0) }).first,
                  let blob = AntigravityWireBlob(db: db, table: "trajectory_metadata_blob", column: "data", row: row, maximumBytes: 64 << 20)
            else { return (nil, nil) }
            let wire = try AntigravityWire(blob)
            let folder = try wire.fields.first { $0.number == 7 && $0.wireType == 2 }.flatMap { try wire.string($0, limit: 4096) }
            return (Self.uuid(try wire.string(5, limit: 64)), Self.project(folder, home: home))
        }
    }
    /// A workspace's folder name. One that Antigravity made for itself has none.
    static func project(_ folder: String?, home: URL) -> String? {
        guard let folder, let url = URL(string: folder), url.isFileURL,
              !url.standardizedFileURL.path.hasPrefix(home.standardizedFileURL.path + "/") else { return nil }
        return HistoryMetadata.project(url.lastPathComponent)
    }

    /// How the agent that started this conversation named it.
    func historyAgent(_ id: String) throws -> SubagentDisplay? {
        try snapshot(conversationURL(id)) { db in
            guard try hasTable("trajectory_metadata_blob", db: db),
                  let row = try query(db, "SELECT rowid FROM trajectory_metadata_blob LIMIT 1", { sqlite3_column_int64($0, 0) }).first,
                  let blob = AntigravityWireBlob(db: db, table: "trajectory_metadata_blob", column: "data", row: row, maximumBytes: 64 << 20)
            else { return nil }
            return try Self.subagent(AntigravityWire(blob))
        }
    }
    func historyTitles(_ ids: [String]) throws -> [String: String] {
        let list = Set(ids.compactMap(Self.uuid)).sorted().prefix(512).map { "'" + $0 + "'" }.joined(separator: ",")
        guard !list.isEmpty else { return [:] }
        return try snapshot(summariesURL) { db in
            try requireTables(["conversation_summaries"], db: db)
            return Dictionary(try query(db, "SELECT conversation_id, substr(title,1,240) FROM conversation_summaries WHERE conversation_id IN (\(list))") { row in
                Self.uuid(text(row, 0)).flatMap { id in text(row, 1, limit: 960).map { (id, $0) } }
            }, uniquingKeysWith: { first, _ in first })
        }
    }
    /// The latest shell commands, by run and step.
    func historyCommands(_ id: String, limit: Int) throws -> [(execution: String, step: Int, command: String)] {
        guard Self.uuid(id) == id else { throw Failure.incompatible }
        return try snapshot(conversationURL(id), longer: true) { db in
            try requireTables(["steps"], db: db)
            var found: [(String, Int, String)] = []
            for (row, index) in try query(db, "SELECT rowid, idx FROM steps WHERE step_type NOT IN (14,15,17,23,101) ORDER BY idx DESC LIMIT \(limit)", {
                (sqlite3_column_int64($0, 0), Int(sqlite3_column_int64($0, 1)))
            }) where found.count < 512 {
                guard let blob = AntigravityWireBlob(db: db, table: "steps", column: "metadata", row: row, maximumBytes: 64 << 20),
                      case let wire = try AntigravityWire(blob), let call = try wire.message(4), try call.matches(2, "run_command"),
                      let execution = try wire.string(12, limit: 128), let arguments = try call.string(3, limit: 64 << 10),
                      let command = try? JSONFieldView.document(Data(arguments.utf8), maximumBytes: 64 << 10).fields(["CommandLine"])["CommandLine"]?.string(limit: 512)
                else { continue }
                found.append((execution, index, command))
            }
            return found
        }
    }

    /// What the conversation has since `cursor`, or for a new one from the first
    /// run that was still going at `since` on.
    func history(_ id: String, from cursor: inout AntigravityHistoryCursor?, since: Int, longer: Bool = false) throws -> AntigravityHistory.Records {
        guard Self.uuid(id) == id else { throw Failure.incompatible }
        let (records, next) = try snapshot(conversationURL(id), longer: longer) { db in
            try requireTables(["trajectory_meta", "steps"], db: db)
            guard try query(db, "SELECT cascade_id FROM trajectory_meta LIMIT 2", { Self.uuid(text($0, 0)) }) == [id] else { throw Failure.incompatible }
            var next = try cursor ?? start(db, since: since)
            // Going back to an earlier message removes what came after it.
            let count = (try query(db, "SELECT MAX(idx) FROM steps") { sqlite3_column_type($0, 0) == SQLITE_NULL ? -1 : Int(sqlite3_column_int64($0, 0)) }.first ?? -1) + 1
            if count < next.step { next.step = count; next.open = next.open.filter { $0.key < count } }
            var records = AntigravityHistory.Records()
            let again = next.open.keys.sorted().prefix(512).map(String.init).joined(separator: ",")
            let calls = try hasTable("gen_metadata", db: db)
            for item in try query(db, """
                SELECT rowid, idx, step_type, status FROM steps WHERE idx >= \(next.step)\(again.isEmpty ? "" : " OR idx IN (\(again))")
                ORDER BY idx\(longer ? "" : " LIMIT 4096")
                """, { (row: sqlite3_column_int64($0, 0), index: Int(sqlite3_column_int64($0, 1)), type: Int(sqlite3_column_int64($0, 2)), status: Int(sqlite3_column_int64($0, 3))) }) {
                guard (0..<Int(Int32.max)).contains(item.index) else { throw Failure.incompatible }
                guard let blob = AntigravityWireBlob(db: db, table: "steps", column: "metadata", row: item.row, maximumBytes: 64 << 20) else { continue }
                let wire = try AntigravityWire(blob)
                var step = try Self.historyStep(wire, index: item.index, type: item.type, status: item.status)
                let settled = AntigravityProjection.Status(database: item.status, owner: owner)?.settled == true
                var missing = false
                if item.type == 15, settled, calls {
                    step.call = try historyCall(db, generator: try wire.message(20)?.integer(3) ?? 0, step: item.index)
                    missing = step.call == nil
                } else if step.tool == "call_mcp_tool",
                          let blob = AntigravityWireBlob(db: db, table: "steps", column: "step_payload", row: item.row, maximumBytes: 64 << 20) {
                    step.tool = try Self.mcpTool(AntigravityWire(blob)) ?? step.tool
                }
                next.step = max(next.step, item.index + 1)
                let tries = next.open[item.index] ?? 0
                // The record of a call can come a moment after its reply.
                next.open[item.index] = !settled ? 0 : missing && tries < 3 && !longer ? tries + 1 : nil
                if missing, next.open[item.index] != nil { continue }
                records.steps.append(step)
            }
            if try hasTable("executor_metadata", db: db) {
                for (index, data) in try query(db, "SELECT idx, data FROM executor_metadata WHERE idx >= \(next.run) AND length(data) <= 65536 ORDER BY idx", { row in
                    (Int(sqlite3_column_int64(row, 0)), Self.blob(row, 1))
                }) {
                    guard let data, case let wire = try AntigravityWire(data), let last = try wire.integer(3), let reason = try wire.integer(1), reason > 0 else { break }
                    // Its last step comes first.
                    guard last < next.step, next.open[last] == nil else { break }
                    records.runs.append(.init(last: last, reason: reason))
                    next.run = index + 1
                }
            }
            return (records, next)
        }
        cursor = next
        return records
    }

    /// Before the first run that ended after `since`.
    private func start(_ db: OpaquePointer, since: Int) throws -> AntigravityHistoryCursor {
        var cursor = AntigravityHistoryCursor()
        guard since > 0, try hasTable("executor_metadata", db: db) else { return cursor }
        let runs = try query(db, "SELECT idx, data FROM executor_metadata WHERE length(data) <= 65536 ORDER BY idx DESC LIMIT 512") { row in
            (Int(sqlite3_column_int64(row, 0)), Self.blob(row, 1))
        }
        for (index, data) in runs {
            guard let data, let last = try AntigravityWire(data).integer(3),
                  let row = try query(db, "SELECT rowid FROM steps WHERE idx = \(last)", { sqlite3_column_int64($0, 0) }).first,
                  let blob = AntigravityWireBlob(db: db, table: "steps", column: "metadata", row: row, maximumBytes: 64 << 20),
                  case let wire = try AntigravityWire(blob), let end = try wire.timestamp(8) ?? wire.timestamp(7), end.historyMS < since else { continue }
            cursor.step = last + 1; cursor.run = index + 1
            break
        }
        return cursor
    }

    /// `CortexStepMetadata`, as `cliStepMetadata` reads it, with every status transition.
    static func historyStep(_ wire: AntigravityWire, index: Int, type: Int, status: Int) throws -> AntigravityHistory.Step {
        var step = AntigravityHistory.Step(index: index, type: type, status: status, execution: try wire.string(12, limit: 128))
        step.created = try wire.timestamp(1)?.historyMS; step.finished = try wire.timestamp(7)?.historyMS; step.completed = try wire.timestamp(8)?.historyMS
        if let list = try wire.message(26) {
            step.changes = try list.messages(1, maximumCount: 1024).compactMap { change in
                guard let status = try change.integer(1), let at = try change.timestamp(2)?.historyMS else { return nil }
                return .init(status: status, at: at)
            }
        }
        if ![14, 15, 17, 23, 101].contains(type) { step.tool = HistoryMetadata.identifier(try wire.message(4)?.string(2, limit: 128)) }
        return step
    }

    /// `CortexStepGeneratorMetadata`, as `cliCallFacts` reads it, with the whole usage:
    /// 2 input, 3 output, 4 cache write, 5 cache read, 9 thinking and 10 response tokens.
    private func historyCall(_ db: OpaquePointer, generator: Int, step: Int) throws -> AntigravityHistory.Call? {
        guard let row = try query(db, "SELECT rowid FROM gen_metadata WHERE idx = \(generator)", { sqlite3_column_int64($0, 0) }).first,
              let blob = AntigravityWireBlob(db: db, table: "gen_metadata", column: "data", row: row, maximumBytes: 256 << 20) else { return nil }
        let record = try AntigravityWire(blob)
        guard try record.unsignedList(2, maximumCount: 128).contains(UInt64(step)), let model = try record.message(1) else { return nil }
        let usage = try model.message(4), window = try model.message(9)?.message(10)
        func count(_ wire: AntigravityWire?, _ number: Int) throws -> Int? {
            try wire?.unsigned(number).flatMap { $0 <= UInt64(Int32.max) ? Int($0) : nil }
        }
        var call = AntigravityHistory.Call(model: try model.string(19, limit: 128))
        call.input = try count(usage, 2); call.read = try count(usage, 5); call.write = try count(usage, 4)
        call.reasoning = try count(usage, 9)
        // A count of zero is left out of the record.
        call.output = try usage == nil ? nil : count(usage, 3) ?? (count(usage, 10) ?? 0) + (call.reasoning ?? 0)
        call.used = try count(window, 1); call.capacity = try count(window, 4)
        call.first = try model.duration(11); call.streaming = try model.duration(12)
        return call
    }

    /// The tool of an MCP server, named as the other services name it.
    static func mcpTool(_ wire: AntigravityWire) throws -> String? {
        var server: String?, tool: String?
        if let generic = try wire.message(140) {
            for entry in try generic.messages(1, maximumCount: 256) {
                switch try entry.string(1, limit: 32) {
                case "ServerName": server = try entry.string(2, limit: 128)
                case "ToolName": tool = try entry.string(2, limit: 128)
                default: break
                }
            }
        } else if let call = try wire.message(47) {
            server = try call.string(1, limit: 128); tool = try call.message(2)?.string(2, limit: 128)
        }
        guard let server, let tool else { return nil }
        return HistoryMetadata.identifier("mcp__" + server + "__" + tool)
    }

    private func hasTable(_ name: String, db: OpaquePointer) throws -> Bool {
        try query(db, "SELECT type FROM pragma_table_list WHERE schema='main' AND name='\(name)'") { text($0, 0) } == ["table"]
    }
    private static func blob(_ row: OpaquePointer, _ column: Int32) -> Data? {
        guard sqlite3_column_type(row, column) == SQLITE_BLOB, let bytes = sqlite3_column_blob(row, column) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, column)))
    }
}
