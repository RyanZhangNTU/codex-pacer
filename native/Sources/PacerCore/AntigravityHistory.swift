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
    struct Run: Equatable {
        let last, reason: Int
        var execution: String?
    }
    struct Records {
        var steps: [Step] = [], runs: [Run] = []
        var isEmpty: Bool { steps.isEmpty && runs.isEmpty }
    }

    let thread: String, parent, project: String?
    let owner: AntigravityStore.Owner
    private var turn, model: String?
    private var started = 0, last = 0, context: Int?
    /// A command can settle after its report has started another execution.
    /// Keep recent turn headers only. Older facts still carry their execution and time.
    private var previous: [(id: String, started: Int, continuation: Bool, model: String?)] = []
    /// A quick follow-up can precede the executor's record for the turn before it.
    private var pendingEnd: HistoryObservation?
    /// The executor's last step. A step settling late cannot reopen this run.
    private var finishedThrough = -1
    /// An ending inferred from the island can still be followed by work.
    private var inferred: HistoryState?
    private var ended: Bool { finishedThrough >= 0 || inferred != nil }
    private var continuation = false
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
            while let run = runs.first, run.last < index {
                runs.removeFirst()
                // The current summary only describes the latest run.
                finish(run, background: background && index == .max, &rows)
            }
        }
        for step in records.steps {
            end(before: step.index)
            guard let execution = step.execution else { continue }
            // A rewind can reuse a step number. A late step keeps its old execution.
            let current = execution == turn, at = step.created ?? step.changes.first?.at
            if current, inferred != nil {
                // Resume at the first new evidence after the recorded end. An
                // open step brings its earlier transitions again on every read.
                let seen = changes[step.index]
                let fresh = step.changes.dropFirst(seen ?? 0).drop { $0.at <= last }
                let times = [seen == nil ? step.created : nil, fresh.first?.at, step.finished, step.completed]
                if let resumed = times.compactMap({ $0 }).filter({ $0 > last }).min() {
                    inferred = nil
                    changes[step.index] = fresh.startIndex
                    note(.state(.running), at: resumed, &rows)
                }
            }
            let old = current ? nil : previous.last { $0.id == execution }
            let earlierFact = step.type != 14 && step.type != 101 && (at ?? .max) < started
            let late = current ? ended : old != nil || earlierFact
            if late {
                guard AntigravityProjection.Status(database: step.status, owner: owner)?.settled == true else { continue }
                // Project only the fact, keeping all changes to the run on a copy.
                var past = self
                if !current {
                    past.turn = execution; past.started = old?.started ?? at ?? 0
                    past.continuation = old?.continuation ?? false; past.model = old?.model
                    past.last = 0; past.context = nil
                }
                past.settle(step, &rows)
                if let pendingEnd, pendingEnd.turn == execution { self.pendingEnd?.at = max(pendingEnd.at, past.last) }
                continue
            }
            if !current {
                guard let at else { continue }
                if let turn {
                    if previous.count == 16 { previous.removeFirst() }
                    previous.append((turn, started, continuation, model))
                    // Give the executor until the follow-up ends or yields to
                    // another turn before inferring an interruption.
                    if let pendingEnd { rows.append(pendingEnd) }
                    pendingEnd = ended ? nil : row(.state(.interrupted), at: last)
                }
                if lingers { rows.append(row(.state(.completed), at: max(last, at))) }
                // A report from the background or a subagent wakes the agent.
                continuation = step.type == 101 && parent == nil && step.index > 0
                turn = execution; finishedThrough = -1; started = at; last = at; inferred = nil; lingers = false
                waiting.removeAll(); changes.removeAll()
                rows.append(row(.state(.running), at: at))
            }
            add(step, &rows)
        }
        end(before: .max)
        if ended, let pendingEnd { rows.append(pendingEnd); self.pendingEnd = nil }
        if lingers, !background, records.isEmpty { lingers = false; rows.append(row(.state(.completed), at: max(last, now))) }
        rows = rows.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element)
        for row in rows where row.turn == turn { if case .state = row.fact { stateAt = row.at } }
        return rows
    }
    /// What a turn that nothing has changed since then was doing at `at`.
    func standing(at: Int) -> HistoryObservation? {
        guard isOpen, stateAt < at else { return nil }
        return row(.state(lingers ? .waitingForBackground : waiting.isEmpty ? .running : .waitingForUser), at: at)
    }
    /// The conversation has nothing new. Its background work can be over, or the
    /// island knows the end of a run whose record has none: its program is gone.
    mutating func conclude(background: Bool, task: SessionActivity?, now: Int, latestStep: Int? = nil) -> [HistoryObservation] {
        // An SSH summary can already show the report that woke the parent.
        // Its history frame supplies the exact time the wait ended.
        if lingers, let latestStep, latestStep > finishedThrough { return [] }
        let rows = consume(.init(), background: background, now: now)
        guard rows.isEmpty, turn != nil, !ended, let task, let at = (task.phaseChangedAt ?? task.lastObserved)?.historyMS, now - at > 5_000 else { return rows }
        let state: HistoryState
        switch task.phase {
        case .completed: state = .completed
        case .interrupted: state = task.turnFailed ? .failed : .interrupted
        case .unknown: state = .gap
        default: return rows
        }
        if state != .gap { last = max(last, at) }
        inferred = state; waiting.removeAll()
        defer { pendingEnd = nil }
        return [pendingEnd, row(.state(state), at: last)].compactMap { $0 }
    }

    private mutating func finish(_ run: Run, background: Bool, _ rows: inout [HistoryObservation]) {
        guard let turn else { return }
        // `ExecutorTerminationReason`: 1 an error, 2 the user, 3, 6 and 11 a limit,
        // 5 a halted step; the others end a run as its agent meant to.
        let state: HistoryState = switch run.reason {
        case 1: .failed
        case 2, 3, 5, 6, 11: .interrupted
        default: background && (run.execution == nil || run.execution == turn) ? .waitingForBackground : .completed
        }
        if let execution = run.execution, execution != turn {
            guard var pendingEnd, pendingEnd.turn == execution else { return }
            pendingEnd.fact = .state(state)
            rows.append(pendingEnd); self.pendingEnd = nil
            return
        }
        guard finishedThrough < 0 else { return }
        finishedThrough = run.last; waiting.removeAll()
        lingers = state == .waitingForBackground
        // At the same timestamp the last mark supplies the outcome.
        if state != inferred { rows.append(row(.state(state), at: last)) }
        inferred = nil
    }

    private mutating func add(_ step: Step, _ rows: inout [HistoryObservation]) {
        let settled = AntigravityProjection.Status(database: step.status, owner: owner)?.settled == true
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
        if settled { settle(step, &rows) }
    }

    /// Late steps still supply these facts, without replaying their transitions.
    private mutating func settle(_ step: Step, _ rows: inout [HistoryObservation]) {
        let done = step.completed ?? step.changes.last?.at ?? step.finished
        // A stopped planner can have a finish time without a usage record.
        last = max(last, done ?? 0, step.finished ?? 0)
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
    /// The execution at each change of run, including the last skipped step.
    fileprivate var executions: [(first: Int, id: String?)] = []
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
            // A rewind can replace the entire tail between reads. Probe its last
            // execution, then bisect only if it changed or disappeared.
            let oldRun = next.run
            if let cursor, let first = cursor.executions.first {
                func unchanged(_ index: Int) throws -> Bool {
                    guard let wire = try historyMetadata(db, index) else { return false }
                    return try wire.string(12, limit: 128) == cursor.executions.last { $0.first <= index }?.id
                }
                if try !unchanged(cursor.step - 1) {
                    var lo = first.first, hi = cursor.step - 1
                    while lo < hi {
                        let mid = (lo + hi) / 2
                        if try unchanged(mid) { lo = mid + 1 } else { hi = mid }
                    }
                    if lo == first.first { next = try start(db, since: since) }
                    else {
                        next.step = lo; next.run = 0
                        next.open = next.open.filter { $0.key < lo }
                        next.executions.removeAll { $0.first >= lo }
                    }
                }
            }
            let from = next.step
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
                let status = AntigravityProjection.Status(database: item.status, owner: owner)
                let settled = status?.settled == true
                var missing = false
                if item.type == 15, settled, calls {
                    step.call = try historyCall(db, generator: try wire.message(20)?.integer(3) ?? 0, step: item.index)
                    missing = step.call == nil && status != .canceled
                } else if step.tool == "call_mcp_tool",
                          let blob = AntigravityWireBlob(db: db, table: "steps", column: "step_payload", row: item.row, maximumBytes: 64 << 20) {
                    step.tool = try Self.mcpTool(AntigravityWire(blob)) ?? step.tool
                }
                if item.index >= next.step, next.executions.isEmpty || next.executions.last?.id != step.execution {
                    next.executions.append((item.index, step.execution))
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
                    guard let data, case let wire = try AntigravityWire(data), let last = try wire.integer(3) else { break }
                    let execution = try wire.string(9, limit: 128)
                    // A rewind can leave the executor's row behind even when
                    // its last step is gone, reused or still open in a new run.
                    if try wire.field(9) != nil {
                        guard let execution, try historyMetadata(db, last)?.string(12, limit: 128) == execution else {
                            // A missing tail can still arrive. A later valid
                            // ending advances the cursor past this one anyway.
                            if last < next.step { next.run = index + 1 }
                            continue
                        }
                    }
                    // Its last step comes first.
                    guard let reason = try wire.integer(1), reason > 0, last < next.step, next.open[last] == nil else { break }
                    if index >= oldRun || last >= from { records.runs.append(.init(last: last, reason: reason, execution: execution)) }
                    next.run = index + 1
                }
            }
            return (records, next)
        }
        cursor = next
        return records
    }

    private func historyMetadata(_ db: OpaquePointer, _ index: Int) throws -> AntigravityWire? {
        guard let row = try query(db, "SELECT rowid FROM steps WHERE idx = \(index)", { sqlite3_column_int64($0, 0) }).first,
              let blob = AntigravityWireBlob(db: db, table: "steps", column: "metadata", row: row, maximumBytes: 64 << 20) else { return nil }
        return try AntigravityWire(blob)
    }

    /// Before the first run that ended after `since`.
    private func start(_ db: OpaquePointer, since: Int) throws -> AntigravityHistoryCursor {
        var cursor = AntigravityHistoryCursor()
        guard since > 0, try hasTable("executor_metadata", db: db) else { return cursor }
        let runs = try query(db, "SELECT idx, data FROM executor_metadata WHERE length(data) <= 65536 ORDER BY idx DESC LIMIT 512") { row in
            (Int(sqlite3_column_int64(row, 0)), Self.blob(row, 1))
        }
        for (index, data) in runs {
            guard let data, case let run = try AntigravityWire(data), let last = try run.integer(3),
                  let wire = try historyMetadata(db, last), let end = try wire.timestamp(8) ?? wire.timestamp(7), end.historyMS < since else { continue }
            let execution = try wire.string(12, limit: 128)
            if try run.field(9) != nil {
                guard let execution, try run.string(9, limit: 128) == execution else { continue }
            }
            cursor.step = last + 1; cursor.run = index + 1
            cursor.executions.append((last, execution))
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
