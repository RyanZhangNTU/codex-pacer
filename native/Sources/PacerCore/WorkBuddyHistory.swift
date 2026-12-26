import Foundation

/// One line of a WorkBuddy transcript that belongs to a turn.
struct WorkBuddyRecord {
    enum Kind: String { case message, reasoning, call = "function_call", result = "function_call_result" }
    let kind: Kind
    let id, request: String
    let time: Date
    let values, metadata: [String: JSONFieldView]

    private static let eventFields: Set<String> = ["type", "role", "status", "sessionId", "id", "parentId", "cwd",
        "timestamp", "providerData", "name", "callId", "content", "arguments", "output", "isError", "is_error"]
    private static let metadataFields: Set<String> = ["conversationRequestId", "startsNewUserRequest", "isPartialAborted",
        "skipRun", "model", "requestModelId", "requestModelName", "responseModelId", "responseModelName", "messageId", "stepSeq",
        "usage", "rawUsage"]

    /// Nil for a line of another kind or session. Throws if it is no JSON object.
    init?(_ bytes: Data, session: String, maximumBytes: Int) throws {
        values = try JSONFieldView.document(bytes, maximumBytes: maximumBytes).fields(Self.eventFields)
        guard let kind = values["type"]?.string().flatMap(Kind.init), values["sessionId"]?.string() == session,
              let id = Self.identifier(values["id"]), let stamp = values["timestamp"]?.integer(), stamp > 0,
              let metadata = try? values["providerData"]?.fields(Self.metadataFields),
              let request = Self.identifier(metadata["conversationRequestId"]) else { return nil }
        self.kind = kind; self.id = id; self.request = request; self.metadata = metadata
        time = Date(timeIntervalSince1970: Double(stamp) / 1000)
    }

    var fromUser: Bool { kind == .message && values["role"]?.matchesStringLiteral("user") == true }
    var fromModel: Bool { kind == .message && values["role"]?.matchesStringLiteral("assistant") == true }
    var opensTurn: Bool { fromUser && metadata["startsNewUserRequest"]?.boolean() == true }
    var completed: Bool { values["status"]?.matchesStringLiteral("completed") == true }
    var failed: Bool { fromModel && values["status"]?.matchesStringLiteral("failed") == true }
    var cancelled: Bool {
        metadata["isPartialAborted"]?.boolean() == true ||
            (metadata["skipRun"]?.boolean() == true && values["status"]?.matchesStringLiteral("incomplete") == true)
    }
    var call: String? { Self.identifier(values["callId"]) }
    var asksUser: Bool { kind == .call && values["name"]?.matchesStringLiteral("AskUserQuestion") == true }
    var hasOutputText: Bool {
        guard let items = try? values["content"]?.elements(maximumCount: 64) else { return false }
        return items.contains {
            guard let fields = try? $0.fields(["type", "text"]) else { return false }
            return fields["type"]?.matchesStringLiteral("output_text") == true && fields["text"]?.hasNonemptyString == true
        }
    }

    static func identifier(_ value: JSONFieldView?) -> String? {
        guard let value = value?.string(limit: 129), (1...128).contains(value.utf8.count),
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 || $0 == 95 || $0 == 46 }) else { return nil }
        return value
    }
}

enum WorkBuddyTitles {
    /// The sessions' names as WorkBuddy shows them. Its database is read like
    /// Antigravity's: without a write, and also while its program is closed.
    static func read(home: URL, files: any PlatformFileSystem, sessions: [String]) -> [String: String] {
        let list = sessions.filter { UUID(uuidString: $0) != nil }.prefix(256).map { "'" + $0 + "'" }.joined(separator: ",")
        guard !list.isEmpty else { return [:] }
        let store = AntigravityStore(home: home, files: files)
        return (try? store.snapshot(store.home.appendingPathComponent("workbuddy.db", isDirectory: false)) { db in
            try store.requireTables(["sessions"], db: db)
            let columns = try store.query(db, "SELECT name FROM pragma_table_info('sessions')") { store.text($0, 0) }
            let names = ["custom_title", "title"].filter(columns.contains).map { "NULLIF(trim(\($0)),'')" } + ["NULL", "NULL"]
            return Dictionary(try store.query(db, "SELECT id, COALESCE(\(names.joined(separator: ","))) FROM sessions WHERE id IN (\(list))") { row in
                store.text(row, 0).flatMap { id in store.text(row, 1, limit: 1_024).map { (id, $0) } }
            }, uniquingKeysWith: { first, _ in first })
        }) ?? [:]
    }
}

/// Turns the records of a WorkBuddy transcript into History's rows. The live
/// reader, the read-back and the import share it, so all of them name a fact alike.
struct WorkBuddyHistory: Codable, Sendable {
    // Raw IDs while the live reader follows a task, keyed ones in an import's journal.
    private var turn, response: String?
    private var calls: [String: Int] = [:]
    private var project, model: String?
    private var started = 0
    /// When the model last got something to answer, and when it got what its current response answers.
    private var boundary, begin: Int?
    private var ended = false
    /// The calls that wait for the user. Another one that finishes meanwhile doesn't end that.
    private var waiting = Set<String>()

    mutating func consume(_ record: WorkBuddyRecord, thread: String, naming: (String) -> String = { $0 }) -> [HistoryObservation] {
        let at = record.time.historyMS, request = naming(record.request)
        var rows: [HistoryObservation] = []
        func add(_ fact: HistoryObservation.Fact) { rows.append(row(fact, thread: thread, turn: record.request, at: at)) }
        if record.opensTurn {
            guard turn != request else { return [] }
            let folder = record.values["cwd"]?.string(limit: 4096)?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
            self = Self()
            turn = request; started = at; boundary = at
            // Tasks from WorkBuddy's home screen get a folder named by date and time.
            project = folder.flatMap { $0.range(of: #"^\d{4}(-\d\d){5}$"#, options: .regularExpression) == nil ? HistoryMetadata.project($0) : nil }
            add(.state(.running))
            return rows
        }
        guard turn == request, at >= started - 1000 else { return [] }
        if record.fromUser { boundary = max(boundary ?? at, at); return [] }
        if record.cancelled {
            if !ended { add(.state(.interrupted)) }
            ended = true; waiting.removeAll(); calls.removeAll()
            return rows
        }
        var goesOn = ended
        if record.kind == .result, let call = record.call, waiting.remove(naming(call)) != nil, waiting.isEmpty { goesOn = true }
        if goesOn { add(.state(.running)); ended = false }
        let usage = record.kind == .result ? nil : respond(record, at: at, naming: naming)
        switch record.kind {
        case .call:
            guard let call = record.call else { break }
            if calls.count < 256 { calls[naming(call)] = at }
            let (name, background) = Self.tool(record)
            add(.tool(.init(id: call, name: name, start: at, mode: background ? .background : .foreground)))
            if record.asksUser {
                if waiting.isEmpty { add(.state(.waitingForUser)) }
                waiting.insert(naming(call))
            }
        case .result:
            guard let call = record.call else { break }
            add(.tool(.init(id: call, start: calls.removeValue(forKey: naming(call)), end: at)))
            boundary = max(boundary ?? at, at)
        case .message, .reasoning: break
        }
        if let usage { add(.request(usage)) }
        // Its usage closes a response. One that ends in words asks for nothing more.
        if record.failed { add(.state(.failed)); ended = true; waiting.removeAll() }
        else if usage != nil, record.fromModel, record.completed, calls.isEmpty, record.hasOutputText { add(.state(.completed)); ended = true }
        return rows
    }

    /// The task waits for the user's go-ahead, which only WorkBuddy's database says.
    /// It does not say which call, so a parallel one can finish before the wait shows as this one's.
    mutating func wait(for call: String, thread: String, at: Date) -> HistoryObservation? {
        guard let turn, !ended, waiting.isEmpty, at.historyMS >= started else { return nil }
        waiting = [call]
        return row(.state(.waitingForUser), thread: thread, turn: turn, at: max(at.historyMS, boundary ?? 0))
    }
    /// WorkBuddy's database closes a turn whose transcript has no ending.
    mutating func end(_ state: HistoryState, thread: String, at: Date) -> HistoryObservation? {
        guard let turn, !ended, at.historyMS >= max(started, boundary ?? 0) - 1000 else { return nil }
        ended = true; waiting.removeAll()
        return row(.state(state), thread: thread, turn: turn, at: at.historyMS)
    }

    private func row(_ fact: HistoryObservation.Fact, thread: String, turn: String, at: Int) -> HistoryObservation {
        .init(thread: thread, turn: turn, parent: nil, project: project, model: model, started: started, continuation: false,
              at: max(at, started), fact: fact)
    }

    private mutating func respond(_ record: WorkBuddyRecord, at: Int, naming: (String) -> String) -> HistoryRequest? {
        if let name = WorkBuddyTranscript.model(record.metadata)?.executedID { model = HistoryMetadata.identifier(name) }
        guard let raw = WorkBuddyRecord.identifier(record.metadata["messageId"]) else { return nil }
        if response != naming(raw) {
            response = naming(raw)
            begin = calls.isEmpty ? boundary : nil
        }
        guard let usage = try? record.metadata["usage"]?.fields(["requests", "inputTokens", "outputTokens", "inputTokensDetails", "outputTokensDetails"]),
              let input = usage["inputTokens"]?.integer(), let output = usage["outputTokens"]?.integer(), input >= 0, output >= 0 else { return nil }
        let bill = (try? record.metadata["rawUsage"]?.fields(["prompt_cache_hit_tokens", "prompt_cache_write_tokens",
                                                              "cache_creation_input_tokens", "credit"])) ?? [:]
        func detail(_ list: String, _ name: String) -> Int? {
            (try? usage[list]?.elements(maximumCount: 4))?.first.flatMap { try? $0.fields([name])[name]?.integer() }
        }
        let read = min(input, max(0, bill["prompt_cache_hit_tokens"]?.integer() ?? detail("inputTokensDetails", "cached_tokens") ?? 0))
        let write = min(input - read, max(0, bill["prompt_cache_write_tokens"]?.integer() ?? bill["cache_creation_input_tokens"]?.integer() ?? 0))
        var request = HistoryRequest(id: raw, at: at, model: model,
            tokens: .init(input: input - read - write, read: read, write: write, output: output,
                          reasoning: detail("outputTokensDetails", "reasoning_tokens")), context: input + output)
        if usage["requests"]?.integer() ?? 1 == 1, let begin, at > begin, at - begin <= 30 * 60_000 {
            request.start = begin; request.end = at; request.timing = .observed
        }
        if let credit = bill["credit"]?.number(), (0...1_000_000).contains(credit) { request.creditMicros = Int((credit * 1e6).rounded()) }
        boundary = max(boundary ?? at, at)
        return request
    }

    /// The tool that a call runs. WorkBuddy reaches MCP tools through one of its own.
    private static func tool(_ record: WorkBuddyRecord) -> (name: String?, background: Bool) {
        let own = HistoryMetadata.identifier(record.values["name"]?.string(limit: 129))
        guard ["DeferExecuteTool", "Bash"].contains(own), let raw = record.values["arguments"] else { return (own, false) }
        let object = raw.isObject ? raw : raw.string(limit: 64 << 10).flatMap { try? JSONFieldView.document(Data($0.utf8), maximumBytes: 64 << 10) }
        guard let fields = try? object?.fields(["toolName", "run_in_background"]) else { return (own, false) }
        return (own == "Bash" ? own : HistoryMetadata.identifier(fields["toolName"]?.string(limit: 129)) ?? own,
                fields["run_in_background"]?.boolean() == true)
    }
}
