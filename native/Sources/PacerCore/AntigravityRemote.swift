import Foundation

/// How the Antigravity monitor reaches SSH hosts: the platform's ssh and launcher.
package struct AntigravityRemoteIO: Sendable {
    let sshExecutable: URL
    let processes: any HelperProcessLauncher
    let sshArguments: @Sendable (RemoteActivityTarget) -> [String]?

    package init(sshExecutable: URL, processes: any HelperProcessLauncher,
                 sshArguments: @escaping @Sendable (RemoteActivityTarget) -> [String]?) {
        self.sshExecutable = sshExecutable; self.processes = processes; self.sshArguments = sshArguments
    }
}

/// Pacer's read-only helper for an SSH host's Antigravity folders: the App's server
/// (`~/.gemini/antigravity`) and the agy CLI (`~/.gemini/antigravity-cli`). It sends
/// the records this Mac's reader takes from local files, as JSON lines, and stops
/// when its stdin closes.
enum AntigravityRemoteProbe {
    static let script: String = {
        guard let url = Bundle.module.url(forResource: "antigravity_activity", withExtension: "py"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text
    }()
    /// The progress tool's names, which the helper matches without decoding other tools.
    static let configuration: String = {
        let value = ["server": AntigravityProgressPlugin.server, "tool": CodexProgressEvidence.tool, "target": AntigravityProgressPlugin.toolTarget]
        return (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]))?.base64EncodedString() ?? ""
    }()
    /// `-I` keeps the host's working folder and Python settings out of the helper's
    /// imports. A base64 copy could pass Linux's 128 KiB argument limit; this cannot.
    static func command(interval: TimeInterval) -> String {
        "python3 -I -u -c '" + script.replacingOccurrences(of: "'", with: "'\\''") + "' " + String(interval) + " " + configuration
    }
}

/// One line from the helper. Rows repeat in every root frame; a row's record comes
/// only when it changed, so a missing record keeps the last one.
enum AntigravityRemoteFrame {
    case root(Root)
    case status(app: Bool, cli: Bool, now: Date?, cpuSeconds: Double, loops: Int)
    /// Which user's data this is and the host's clock, for `RemoteHistoryHandshake`.
    case historyHello([String: Any])
    case history(History)
    /// The conversations that had something new when `request` came have been sent.
    case historyRead(request: Int, complete: Bool)

    /// A part of a conversation for its task records.
    struct History {
        let request: Int
        let owner: AntigravityStore.Owner
        let id: String, parent, project: String?
        let background: Bool
        /// The next part follows at once.
        let more: Bool
        let records: AntigravityHistory.Records
    }

    struct Root {
        let owner: AntigravityStore.Owner
        let status: HarnessSourceStatus?
        /// The read failed for a moment; the last rows stand.
        let retrying: Bool
        let now: Date?
        let rows: [Row]
    }

    struct Row {
        let summary: AntigravityStore.Summary
        /// Nil: unchanged since the last frame.
        let record: Record??
    }

    struct Record: Equatable {
        /// The database file's identity on the host; a new one is a new conversation file.
        let identity: String?
        let trajectory: AntigravityStore.Trajectory?
        let error: AntigravityStore.Failure?
        let evidence: Evidence?
        /// Whether the program that writes this conversation holds its files; nil when
        /// the conversation looks settled or the host cannot tell.
        let live: Bool?
        let transcript: [AntigravityTranscript.Record]?
    }

    struct Evidence: Equatable {
        let steps: [AntigravityStore.CLIStepFact]
        let calls: [AntigravityStore.CLICallFact]
        let child: SubagentDisplay?
        let conflictingFamily: Bool
    }

    private static let maximumRows = 512
    private static let maximumSteps = 131

    static func decode(_ data: Data) -> AntigravityRemoteFrame? {
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        switch value["kind"] as? String {
        case "status":
            let roots = value["roots"] as? [String: Any]
            return .status(app: roots?["app"] as? Bool ?? false, cli: roots?["cli"] as? Bool ?? false, now: date(value["now"]),
                           cpuSeconds: number(value["cpuSeconds"]) ?? 0, loops: integer(value["loopIterations"]) ?? 0)
        case "root":
            guard let owner = (value["owner"] as? String).flatMap(owner), let rows = value["rows"] as? [Any], rows.count <= maximumRows else { return nil }
            let text = value["status"] as? String
            let status: HarnessSourceStatus?
            switch text {
            case "ready": status = .ready
            case "missing": status = .missing
            case "incompatible": status = .incompatible
            case "unavailable": status = .unavailable
            case "retry": status = nil
            default: return nil
            }
            var decoded: [Row] = []
            for item in rows {
                guard let row = item as? [String: Any], let summary = summary(row) else { continue }
                if let record = row["record"] {
                    decoded.append(Row(summary: summary, record: .some(Self.record(record, owner: owner, conversation: summary.id))))
                } else {
                    decoded.append(Row(summary: summary, record: nil))
                }
            }
            return .root(Root(owner: owner, status: status, retrying: text == "retry", now: date(value["now"]), rows: decoded))
        case "historyHello": return .historyHello(value)
        case "history": return history(value).map { .history($0) }
        case "historyRead":
            guard let request = integer(value["request"]) else { return nil }
            return .historyRead(request: request, complete: value["complete"] as? Bool == true)
        default: return nil
        }
    }

    private static func history(_ value: [String: Any]) -> History? {
        guard let request = integer(value["request"]), let owner = (value["owner"] as? String).flatMap(owner),
              let id = AntigravityStore.uuid(value["id"] as? String), value["id"] as? String == id,
              let steps = value["steps"] as? [[Any]], let runs = value["runs"] as? [[Any]] else { return nil }
        func at(_ value: Any?) -> Int? { (value as? Int).flatMap { (946_684_800_000...4_102_444_800_000).contains($0) ? $0 : nil } }
        func count(_ value: Any?) -> Int? { integer(value).flatMap { $0 >= 0 ? $0 : nil } }
        func seconds(_ value: Any?) -> Double? { number(value).flatMap { (0...86_400).contains($0) ? $0 : nil } }
        var records = AntigravityHistory.Records()
        for row in steps {
            guard row.count == 10, let index = count(row[0]), let type = integer(row[1]), let status = integer(row[2]) else { return nil }
            var step = AntigravityHistory.Step(index: index, type: type, status: status, execution: string(row[3], limit: 128))
            step.created = at(row[4]); step.finished = at(row[5]); step.completed = at(row[6])
            step.changes = (row[7] as? [[Any]] ?? []).prefix(1024).compactMap { change in
                guard change.count == 2, let status = integer(change[0]), let at = at(change[1]) else { return nil }
                return .init(status: status, at: at)
            }
            step.tool = HistoryMetadata.identifier(string(row[8], limit: 280))
            if let call = row[9] as? [Any], call.count == 10 {
                step.call = .init(model: string(call[0], limit: 128), input: count(call[1]), read: count(call[2]), write: count(call[3]),
                                  output: count(call[4]), reasoning: count(call[5]), used: count(call[6]), capacity: count(call[7]),
                                  first: seconds(call[8]), streaming: seconds(call[9]))
            }
            records.steps.append(step)
        }
        for run in runs {
            guard run.count == 2 || run.count == 3, let last = count(run[0]), let reason = integer(run[1]) else { return nil }
            var execution: String?
            if run.count == 3, !(run[2] is NSNull) {
                guard let id = string(run[2], limit: 128) else { return nil }
                execution = id
            }
            records.runs.append(.init(last: last, reason: reason, execution: execution))
        }
        return History(request: request, owner: owner, id: id, parent: AntigravityStore.uuid(value["parent"] as? String),
                       project: HistoryMetadata.project(string(value["project"], limit: 240)), background: value["background"] as? Bool == true,
                       more: value["more"] as? Bool == true, records: records)
    }

    private static func owner(_ value: String) -> AntigravityStore.Owner? {
        switch value { case "app": .app; case "cli": .cli; default: nil }
    }

    /// JSON numbers as Foundation returns them on each platform.
    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? Int, abs(number) <= Int(Int32.max) else { return nil }
        return number
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? Double, number.isFinite { return number }
        return (value as? Int).map(Double.init)
    }

    /// Host times within 2000–2100, as the local reader accepts.
    private static func date(_ value: Any?) -> Date? {
        guard let seconds = number(value), (946_684_800...4_102_444_800).contains(seconds) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func string(_ value: Any?, limit: Int) -> String? {
        guard let text = value as? String, text.utf8.count <= limit else { return nil }
        return text
    }

    private static func summary(_ row: [String: Any]) -> AntigravityStore.Summary? {
        guard let id = AntigravityStore.uuid(row["id"] as? String), row["id"] as? String == id,
              let count = integer(row["count"]), count >= 0,
              let status = string(row["status"], limit: 128),
              let depth = integer(row["depth"]), let inputIndex = integer(row["inputIndex"]) else { return nil }
        var parent: String?
        if let value = row["parent"], !(value is NSNull) {
            guard let uuid = AntigravityStore.uuid(value as? String), value as? String == uuid else { return nil }
            parent = uuid
        }
        return AntigravityStore.Summary(id: id, title: string(row["title"], limit: 960), count: count,
                                        updated: date(row["updated"]) ?? .distantPast, status: status, parent: parent, depth: depth,
                                        background: row["background"] as? Bool ?? false, inputTime: date(row["inputTime"]), inputIndex: inputIndex)
    }

    private static func step(_ value: Any?) -> AntigravityStore.Step? {
        guard let triple = value as? [Any], triple.count == 3, let index = integer(triple[0]), index >= 0,
              let type = integer(triple[1]), let status = integer(triple[2]) else { return nil }
        return AntigravityStore.Step(index: index, type: type, status: status)
    }

    private static func steps(_ value: Any?, limit: Int) -> [AntigravityStore.Step]? {
        guard let list = value as? [Any], list.count <= limit else { return nil }
        let decoded = list.compactMap(step)
        return decoded.count == list.count ? decoded : nil
    }

    private static func record(_ value: Any, owner: AntigravityStore.Owner, conversation: String) -> Record? {
        guard let record = value as? [String: Any] else { return nil }
        var error: AntigravityStore.Failure?
        switch record["error"] as? String {
        case "missing": error = .missing
        case "unavailable": error = .unavailable
        case "incompatible": error = .incompatible
        case "retry": error = .retrySoon
        default: error = nil
        }
        var trajectory: AntigravityStore.Trajectory?
        if let value = record["trajectory"] as? [String: Any] {
            guard let id = AntigravityStore.uuid(value["id"] as? String), let tail = steps(value["tail"], limit: 128), !tail.isEmpty,
                  let open = steps(value["open"], limit: 128) else { return nil }
            let anchor = value["anchor"].flatMap { $0 is NSNull ? nil : $0 }
            guard anchor == nil || step(anchor) != nil else { return nil }
            trajectory = AntigravityStore.Trajectory(id: id, anchor: anchor.flatMap(step), firstPlanner: integer(value["first"]),
                                                     tail: tail, unresolved: open)
        } else if error == nil { error = .unavailable }
        var evidence: Evidence?
        if let value = record["evidence"] as? [String: Any], let trajectory {
            evidence = Self.evidence(value, trajectory: trajectory)
        }
        var transcript: [AntigravityTranscript.Record]?
        if let list = record["transcript"] as? [Any] {
            var records: [AntigravityTranscript.Record] = []
            for item in list.prefix(64) {
                guard let entry = item as? [Any], entry.count == 4,
                      let index = integer(entry[0]), index >= 0,
                      let type = string(entry[1], limit: 64),
                      let created = date(entry[2]) else { continue }
                let model = type == "PLANNER_RESPONSE" ? string(entry[3], limit: 128) : nil
                records.append(AntigravityTranscript.Record(index: index, type: type, created: created, model: model))
            }
            transcript = records
        }
        return Record(identity: string(record["identity"], limit: 64), trajectory: trajectory, error: error, evidence: evidence,
                      live: record["live"] as? Bool, transcript: transcript)
    }

    private static func evidence(_ value: [String: Any], trajectory: AntigravityStore.Trajectory) -> Evidence? {
        guard let list = value["steps"] as? [Any], list.count <= maximumSteps else { return nil }
        var facts: [AntigravityStore.CLIStepFact] = []
        for item in list {
            guard let row = item as? [String: Any], let index = integer(row["i"]), index >= 0,
                  let type = integer(row["t"]), let status = integer(row["s"]) else { return nil }
            let step = AntigravityStore.Step(index: index, type: type, status: status)
            var fact = AntigravityStore.CLIStepFact(step: step)
            if let meta = row["m"] as? [String: Any] {
                fact.metadata = AntigravityStore.CLIStepMetadata(
                    created: date(meta["created"]), viewable: date(meta["viewable"]), finished: date(meta["finished"]),
                    completed: date(meta["completed"]), transition: date(meta["transition"]),
                    execution: string(meta["execution"], limit: 128), generator: integer(meta["generator"]) ?? 0,
                    toolName: string(meta["tool"], limit: 64))
            }
            if let payload = row["p"] as? [String: Any] {
                var decoded = AntigravityStore.CLIStepPayload()
                switch payload["wait"] as? String {
                case "approval": decoded.wait = .approval
                case "input": decoded.wait = .input
                default: break
                }
                decoded.asksForProgress = payload["asks"] as? Bool ?? false
                decoded.usesProgressServer = payload["server"] as? Bool ?? false
                decoded.unidentifiedMCPTool = payload["unidentified"] as? Bool ?? false
                decoded.progressArguments = string(payload["args"], limit: 128)
                fact.payload = decoded
            }
            facts.append(fact)
        }
        // The helper reads the steps its trajectory names: the tail, then earlier anchors.
        let tail = facts.filter { $0.step.index >= trajectory.tail[0].index }
        guard tail.count == trajectory.tail.count, zip(tail, trajectory.tail).allSatisfy({ $0.step.index == $1.index && $0.step.type == $1.type }) else {
            return nil
        }
        var calls: [AntigravityStore.CLICallFact] = []
        for item in (value["calls"] as? [Any] ?? []).prefix(9) {
            guard let row = item as? [String: Any], let indices = row["indices"] as? [Any], indices.count <= 128 else { continue }
            var fact = AntigravityStore.CLICallFact(indices: indices.compactMap(integer).filter { $0 >= 0 }, execution: string(row["execution"], limit: 128))
            var duration = number(row["duration"])
            if let value = duration, !(0...172_800).contains(value) { duration = nil }
            fact.call = AntigravityProjection.Call(modelID: string(row["model"], limit: 128), displayName: string(row["display"], limit: 120),
                                                   tokens: integer(row["tokens"]).flatMap { $0 >= 0 ? $0 : nil }, duration: duration,
                                                   permitsMissedToolInference: false)
            fact.used = integer(row["used"]).flatMap { $0 >= 0 ? $0 : nil }
            fact.capacity = integer(row["capacity"]).flatMap { $0 >= 0 ? $0 : nil }
            calls.append(fact)
        }
        var child: SubagentDisplay?
        if let value = value["child"] as? [String: Any] {
            child = SubagentDisplay(role: string(value["role"], limit: 480), typeName: string(value["type"], limit: 48))
        }
        return Evidence(steps: facts, calls: calls, child: child, conflictingFamily: value["conflictingFamily"] as? Bool ?? false)
    }
}

/// Pacer's progress tool for Antigravity on an SSH host: the plugin the local app
/// gets, with the host's python3 running the reporter. Antigravity asks the user
/// before the first call; nothing here grants it. See `antigravity_remote_progress_setup.py`.
enum AntigravityRemoteProgress {
    struct Status: Equatable, Sendable {
        let configured: Bool
        let conflict: Bool
        let connection: LocalHarnessProgressConnection?
    }

    private static let resources: (installer: Data, reporter: Data)? = {
        guard let installer = Bundle.module.url(forResource: "antigravity_remote_progress_setup", withExtension: "py").flatMap({ try? Data(contentsOf: $0) }),
              let reporter = Bundle.module.url(forResource: "codex_progress_mcp", withExtension: "py").flatMap({ try? Data(contentsOf: $0) }),
              !installer.isEmpty, !reporter.isEmpty else { return nil }
        return (installer, reporter)
    }()

    /// Off is a request too: a host Pacer set up loses Pacer's files.
    static func command(enabled: Bool) -> String? {
        guard let (installer, reporter) = resources else { return nil }
        var request: [String: Any] = ["enabled": enabled]
        if enabled {
            request["reporter"] = reporter.base64EncodedString()
            request["rule"] = AntigravityProgressPlugin.rule.base64EncodedString()
            request["manifest"] = AntigravityProgressPlugin.manifest.base64EncodedString()
        }
        guard let payload = try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]) else { return nil }
        return "python3 -I -u -c 'import base64;exec(base64.b64decode(\"\(installer.base64EncodedString())\").decode())' " + payload.base64EncodedString()
    }

    /// Identifies what a run installs, so a host is set up again only when it changes.
    static func digest(enabled: Bool) -> String? { enabled ? onDigest : offDigest }
    private static let onDigest = command(enabled: true).map { CompletionDismissalStore.digest([$0]) }
    private static let offDigest = command(enabled: false).map { CompletionDismissalStore.digest([$0]) }

    static func status(_ data: Data) -> Status? {
        guard data.count <= 4096, let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(value.keys) == ["configured", "conflict", "connection"],
              let configured = value["configured"] as? Bool, let conflict = value["conflict"] as? Bool else { return nil }
        let connection: LocalHarnessProgressConnection?
        switch value["connection"] {
        case is NSNull: connection = nil
        case let word as String:
            guard let known = LocalHarnessProgressConnection(rawValue: word), [.trusted, .needsTrust, .disabled].contains(known) else { return nil }
            connection = known
        default: return nil
        }
        return Status(configured: configured, conflict: conflict, connection: connection)
    }
}
