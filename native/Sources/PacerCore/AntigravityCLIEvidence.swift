import Foundation
import SQLite3

/// The agy CLI runs no local service to ask. Its conversation database keeps the
/// records the App's service returns, as protobuf: each step (`Step`, with its
/// `CortexStepMetadata`), each model call (`CortexStepGeneratorMetadata`) and the
/// trajectory's own metadata. This reads the few fields the shared projection uses,
/// numbered as in the descriptors agy 1.5.30 carries. Prompts, outputs, tool
/// arguments of other tools, question text and permission descriptions are skipped
/// by length and never read.
extension AntigravityStore {
    struct CLIEvidence {
        /// Typed steps for the trajectory's tail, in order, then the anchor and first
        /// planner when they lie before it.
        var steps: [AntigravityProjection.TypedStep] = []
        var calls: [Int: AntigravityProjection.Call]?
        var child: SubagentDisplay?
        var conflictingFamily = false
    }

    private static let metadataLimit = 256 * 1024
    private static let payloadReads = 32

    /// One step as its record reads: from this Mac's files or from a host's helper.
    struct CLIStepFact: Equatable {
        var step: Step
        var metadata: CLIStepMetadata?
        var payload: CLIStepPayload?
    }

    /// One model call's record: the step indices it names and what it measured.
    struct CLICallFact: Equatable {
        var indices: [Int]
        var execution: String?
        var call: AntigravityProjection.Call?
        var used: Int?
        var capacity: Int?
    }

    /// Steps whose payload is worth reading: a wait, or a finished MCP call that
    /// may be a progress report. Earlier turns' steps are never read.
    static func readsPayload(_ step: Step, metadata: CLIStepMetadata?, anchor: Int?) -> Bool {
        guard let anchor, step.index > anchor else { return false }
        return step.status == 9 || (step.status == 3 && ![14, 15, 101].contains(step.type) && metadata?.toolName == "call_mcp_tool")
    }

    func cliEvidence(_ row: Summary, trajectory: Trajectory, root: String, readCalls: Bool, readChild: Bool) throws -> CLIEvidence {
        guard owner == .cli, Self.uuid(row.id) == row.id else { throw Failure.incompatible }
        return try snapshot(conversationURL(row.id)) { db in
            try requireTables(["steps"], db: db)
            guard let offset = trajectory.tail.first?.index else { throw Failure.unavailable }
            let anchor = trajectory.anchor?.index
            var extra = Set([anchor, trajectory.firstPlanner].compactMap { $0 }.filter { $0 < offset })
            extra.remove(offset)
            let list = extra.sorted().map(String.init).joined(separator: ",")
            let rows = try query(db, """
                SELECT rowid, idx, step_type, status, length(metadata) <= \(Self.metadataLimit), metadata FROM steps
                WHERE idx >= \(offset)\(list.isEmpty ? "" : " OR idx IN (\(list))") ORDER BY idx LIMIT 131
                """) { s -> (rowid: Int64, step: Step, metadata: Data?) in
                let index = Int(sqlite3_column_int64(s, 1))
                guard (0..<Int(Int32.max)).contains(index) else { throw Failure.incompatible }
                var metadata: Data?
                if sqlite3_column_int(s, 4) == 1, sqlite3_column_type(s, 5) == SQLITE_BLOB, let bytes = sqlite3_column_blob(s, 5) {
                    metadata = Data(bytes: bytes, count: Int(sqlite3_column_bytes(s, 5)))
                }
                return (sqlite3_column_int64(s, 0),
                        Step(index: index, type: Int(sqlite3_column_int64(s, 2)), status: Int(sqlite3_column_int64(s, 3))), metadata)
            }
            // The tail must be the one the trajectory read found: same indices and types.
            let tail = rows.filter { $0.step.index >= offset }
            guard tail.count == trajectory.tail.count,
                  zip(tail, trajectory.tail).allSatisfy({ $0.step.index == $1.index && $0.step.type == $1.type }) else {
                throw Failure.retrySoon
            }
            var facts: [CLIStepFact] = []
            var payloads = 0
            for item in rows.reversed() {
                var fact = CLIStepFact(step: item.step)
                if let data = item.metadata {
                    fact.metadata = try Self.cliStepMetadata(AntigravityWire(data), step: item.step, cascade: row.id, trajectory: trajectory.id)
                }
                if Self.readsPayload(item.step, metadata: fact.metadata, anchor: anchor), payloads < Self.payloadReads,
                   let blob = AntigravityWireBlob(db: db, table: "steps", column: "step_payload", row: item.rowid, maximumBytes: 64 << 20) {
                    payloads += 1
                    fact.payload = try Self.cliStepPayload(AntigravityWire(blob), step: item.step)
                }
                facts.append(fact)
            }
            facts.reverse()
            var evidence = CLIEvidence()
            let generators: [Int: Int]
            (evidence.steps, generators) = Self.assemble(facts, trajectory: trajectory, owner: .cli)
            if readCalls {
                evidence.calls = Self.matchCalls(try cliCallFacts(db, planners: evidence.steps, generators: generators), planners: evidence.steps)
            }
            if readChild, let parent = row.parent {
                (evidence.child, evidence.conflictingFamily) = try cliChild(db, parent: parent, root: root)
            }
            return evidence
        }
    }

    /// The projection's typed steps from step records in index order: the tail
    /// first, then the anchor and first planner when they lie before it. Also
    /// each settled planner's generator, which names its model call.
    static func assemble(_ facts: [CLIStepFact], trajectory: Trajectory, owner: Owner) -> (steps: [AntigravityProjection.TypedStep], generators: [Int: Int]) {
        guard let offset = trajectory.tail.first?.index else { return ([], [:]) }
        let anchor = trajectory.anchor?.index
        var steps: [AntigravityProjection.TypedStep] = [], generators: [Int: Int] = [:]
        for fact in facts {
            let meta = fact.metadata, payload = fact.payload ?? CLIStepPayload()
            let after = anchor.map { fact.step.index > $0 } ?? false
            let status = AntigravityProjection.Status(database: fact.step.status, owner: owner)
            var percent: Int?
            if payload.usesProgressServer, status == .done, after, let json = payload.progressArguments {
                percent = CodexProgressEvidence.percent(json)
            }
            steps.append(AntigravityProjection.TypedStep(
                index: fact.step.index, type: fact.step.type, status: status,
                created: meta?.created, transition: meta?.transition, viewable: meta?.viewable, finished: meta?.finished,
                execution: meta?.execution, wait: payload.wait, progress: percent,
                completed: meta?.completed ?? meta?.transition,
                requestsProgressApproval: after && fact.step.status == 9 && payload.wait == .approval && payload.asksForProgress,
                usesProgressServer: payload.usesProgressServer, unidentifiedMCPTool: payload.unidentifiedMCPTool))
            if fact.step.type == 15, status?.settled == true, let meta { generators[fact.step.index] = meta.generator }
        }
        return (steps.filter { $0.index >= offset } + steps.filter { $0.index < offset }, generators)
    }

    /// Calls by the settled planner each answered; a planner two calls claim gets none.
    static func matchCalls(_ facts: [CLICallFact], planners steps: [AntigravityProjection.TypedStep]) -> [Int: AntigravityProjection.Call] {
        var matcher = AntigravityProjection.CallMatcher(planners: steps.filter { $0.type == 15 && $0.status?.settled == true })
        for fact in facts {
            let indices = matcher.ownedIndices(fact.indices, execution: fact.execution)
            guard !indices.isEmpty, let call = fact.call else { continue }
            matcher.add(indices, call: call, used: fact.used, capacity: fact.capacity)
        }
        return matcher.result
    }

    struct CLIStepMetadata: Equatable {
        var created, viewable, finished, completed, transition: Date?
        var execution: String?
        var generator = 0
        var toolName: String?
    }

    /// `CortexStepMetadata`: 1 created, 6 viewable, 7 finished generating, 8 completed,
    /// 12 execution, 4.2 tool name, 20 owner (1 trajectory, 2 index, 3 generator, 4 cascade),
    /// 26.1 status transitions (1 status, 2 time).
    static func cliStepMetadata(_ wire: AntigravityWire, step: Step, cascade: String, trajectory: String) throws -> CLIStepMetadata {
        guard let owner = try wire.message(20),
              uuid(try owner.string(4, limit: 64)) == cascade,
              uuid(try owner.string(1, limit: 64)) == trajectory,
              (try owner.integer(2) ?? 0) == step.index else { throw AntigravityWire.Failure.malformed }
        var transition: Date?
        if let changes = try wire.message(26), let last = try changes.all(1, maximumCount: 1024).last {
            let change = try changes.message(last)
            if try change.integer(1) == step.status { transition = try change.timestamp(2) }
        }
        return CLIStepMetadata(created: try wire.timestamp(1), viewable: try wire.timestamp(6), finished: try wire.timestamp(7),
                               completed: try wire.timestamp(8), transition: transition,
                               execution: try wire.string(12, limit: 128), generator: try owner.integer(3) ?? 0,
                               toolName: try wire.message(4)?.string(2, limit: 64))
    }

    struct CLIStepPayload: Equatable {
        var wait: PendingAttentionRequest.Kind?
        var asksForProgress = false
        var usesProgressServer = false
        var unidentifiedMCPTool = false
        var progressArguments: String?
    }

    /// `Step`: 1 type and 4 status (checked against the row), 56 the requested
    /// interaction (21 permission with resource 1.{1 action, 2 target}, 22 a question),
    /// 140 a generic tool's argument map (1[].{1 key, 2 value}), 47 an MCP tool
    /// (1 server, 2 call with 2 name and 3 arguments).
    static func cliStepPayload(_ wire: AntigravityWire, step: Step) throws -> CLIStepPayload {
        guard try wire.integer(1) == step.type, (try wire.integer(4) ?? 0) == step.status else { throw AntigravityWire.Failure.malformed }
        var payload = CLIStepPayload()
        if let interaction = try wire.message(56) {
            let arms = Set(interaction.fields.map(\.number))
            if arms == [21] {
                payload.wait = .approval
                if let resource = try interaction.message(21)?.message(1) {
                    payload.asksForProgress = try resource.string(1, limit: 4) == "mcp" &&
                        resource.matches(2, AntigravityProgressPlugin.toolTarget)
                }
            } else if arms == [22] { payload.wait = .input }
        }
        if let generic = try wire.message(140) {
            var server: AntigravityWire.Field?, tool: AntigravityWire.Field?, arguments: AntigravityWire.Field?
            for entry in try generic.messages(1, maximumCount: 256) {
                guard let key = try entry.string(1, limit: 32), let value = try entry.field(2) else { continue }
                switch key {
                case "ServerName": server = value
                case "ToolName": tool = value
                case "Arguments": arguments = value
                default: break
                }
            }
            payload.unidentifiedMCPTool = server == nil
            if let server, try generic.string(server, limit: 128) == AntigravityProgressPlugin.server {
                payload.usesProgressServer = true
                if let tool, try generic.string(tool, limit: 64) == CodexProgressEvidence.tool, let arguments {
                    payload.progressArguments = try generic.string(arguments, limit: 128)
                }
            }
        } else if let tool = try wire.message(47) {
            let server = try tool.string(1, limit: 128)
            payload.unidentifiedMCPTool = server?.isEmpty != false
            if server == AntigravityProgressPlugin.server {
                payload.usesProgressServer = true
                if let call = try tool.message(2), try call.matches(2, CodexProgressEvidence.tool) {
                    payload.progressArguments = try call.string(3, limit: 128)
                }
            }
        }
        return payload
    }

    /// `CortexStepGeneratorMetadata`: 2 step indices, 4 execution, 1 the model call
    /// (4 usage with 3 output, 9 thinking and 10 response tokens; 9.10 context with
    /// 1 used and 4 maximum; 11 time to first token; 12 streaming; 19 response model;
    /// 21 display name). Its prompts are skipped unread.
    private func cliCallFacts(_ db: OpaquePointer, planners: [AntigravityProjection.TypedStep],
                              generators: [Int: Int]) throws -> [CLICallFact] {
        let settled = planners.filter { $0.type == 15 && $0.status?.settled == true }
        let wanted = Set(settled.suffix(8).compactMap { generators[$0.index] })
        guard !wanted.isEmpty else { return [] }
        let types = try query(db, "SELECT type FROM pragma_table_list WHERE schema='main' AND name='gen_metadata'") { text($0, 0) }
        guard types == ["table"] else { return [] }
        let rowids = try query(db, "SELECT rowid FROM gen_metadata WHERE idx IN (\(wanted.sorted().map(String.init).joined(separator: ","))) LIMIT 9") {
            sqlite3_column_int64($0, 0)
        }
        var facts: [CLICallFact] = []
        for rowid in rowids {
            guard let blob = AntigravityWireBlob(db: db, table: "gen_metadata", column: "data", row: rowid, maximumBytes: 256 << 20) else { continue }
            let record = try AntigravityWire(blob)
            var fact = CLICallFact(indices: try record.unsignedList(2, maximumCount: 128).compactMap { $0 <= UInt64(Int32.max) ? Int($0) : nil },
                                   execution: try record.string(4, limit: 128))
            if let model = try record.message(1) {
                let usage = try model.message(4)
                func count(_ number: Int) throws -> Int? {
                    guard let value = try usage?.unsigned(number), value <= UInt64(Int32.max) else { return nil }
                    return Int(value)
                }
                var tokens = try count(3)
                if try usage?.unsigned(3) == nil, let thought = try count(9), let reply = try count(10) { tokens = thought + reply }
                var duration: Double?
                if let first = try model.duration(11), let streaming = try model.duration(12) { duration = first + streaming }
                let window = try model.message(9)?.message(10)
                fact.used = try window?.unsigned(1).flatMap { $0 <= UInt64(Int32.max) ? Int($0) : nil }
                fact.capacity = try window?.unsigned(4).flatMap { $0 <= UInt64(Int32.max) ? Int($0) : nil }
                // The CLI often omits the model's tool list, so its absence proves nothing.
                fact.call = AntigravityProjection.Call(modelID: try model.string(19, limit: 128), displayName: try model.string(21, limit: 120),
                                                       tokens: tokens, duration: duration, permitsMissedToolInference: false)
            }
            facts.append(fact)
        }
        return facts
    }

    /// `CortexTrajectoryMetadata`: 5 parent, 6 root, 8 subagent spec (1 type name, 2 role).
    /// The initial prompt (8.3) is skipped unread.
    private func cliChild(_ db: OpaquePointer, parent: String, root: String) throws -> (SubagentDisplay?, Bool) {
        let types = try query(db, "SELECT type FROM pragma_table_list WHERE schema='main' AND name='trajectory_metadata_blob'") { text($0, 0) }
        guard types == ["table"] else { return (nil, false) }
        let rowids = try query(db, "SELECT rowid FROM trajectory_metadata_blob LIMIT 2") { sqlite3_column_int64($0, 0) }
        guard rowids.count == 1, let blob = AntigravityWireBlob(db: db, table: "trajectory_metadata_blob", column: "data",
                                                               row: rowids[0], maximumBytes: 64 << 20) else { return (nil, false) }
        let metadata = try AntigravityWire(blob)
        guard Self.uuid(try metadata.string(5, limit: 64)) == parent, Self.uuid(try metadata.string(6, limit: 64)) == root else {
            return (nil, true)
        }
        return (try Self.subagent(metadata), false)
    }
    static func subagent(_ metadata: AntigravityWire) throws -> SubagentDisplay {
        guard let spec = try metadata.message(8) else { return SubagentDisplay(role: nil, typeName: nil) }
        var role: String?
        if let field = try spec.field(2), field.wireType == 2 {
            // Keep a long role's first 480 bytes, cut at a character boundary.
            var bytes = try spec.source.data(field.range.lowerBound..<min(field.range.upperBound, field.range.lowerBound + 480))
            while !bytes.isEmpty, String(data: bytes, encoding: .utf8) == nil, field.range.count > bytes.count { bytes.removeLast() }
            role = String(data: bytes, encoding: .utf8)
        }
        return SubagentDisplay(role: role, typeName: try spec.string(1, limit: 48))
    }
}
