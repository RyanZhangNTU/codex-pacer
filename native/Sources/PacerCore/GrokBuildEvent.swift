import Foundation

#if os(Windows)
private let grokBuildWindowsPaths = true
#else
private let grokBuildWindowsPaths = false
#endif

/// A hook receipt contains routing metadata only. In particular neither the hook
/// request nor its MCP arguments/result are serialized to the receipt directory.
struct GrokBuildEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable { case start, finish, progress }
    enum Outcome: String, Codable {
        case completed, aborted, error
        var state: SessionActivity.ObservedTurnState {
            switch self {
            case .completed: .finished
            case .error: .interrupted(failed: true)
            case .aborted: .interrupted(failed: false)
            }
        }
    }
    let kind: Kind
    let session: String
    let generation: String
    let at: Date
    var parent: String?
    var outcome: Outcome?
    var percent: Int?
    var duration: TimeInterval?
    var transcript: GrokBuildTranscript?
    var model: String?
    var workspace: String?
    var childType: String?

    static func isReceiptName(_ name: String) -> Bool {
        let parts = name.dropFirst(6).prefix(while: { $0.isNumber })
        guard name.hasPrefix("event-"), parts.count == 16, name.hasSuffix(".json"), name.count == 64 else { return false }
        let suffix = name.dropFirst(6 + parts.count)
        return suffix.first == "-" && UUID(uuidString: String(suffix.dropFirst().dropLast(5))) != nil
    }

    private static func workspacePath(_ path: String) -> String {
        if grokBuildWindowsPaths, path.range(of: #"^/[A-Za-z]:/"#, options: .regularExpression) != nil { return String(path.dropFirst()) }
        return path
    }

    static func decode(_ data: Data, at: Date, home: URL, files: any PlatformFileSystem) -> Self? {
        // PowerShell can prefix the UTF-8 payload with a BOM.
        let json = data.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(data.dropFirst(3)) : data
        guard let fields = try? JSONFieldView.document(json, maximumBytes: 2 << 20).fields([
            "hook_event_name", "conversation_id", "generation_id", "parent_conversation_id", "subagent_id", "subagent_type",
            "status", "duration_ms", "mcp_server_name", "tool_name", "tool_input", "result_json", "transcript_path", "model", "workspace_roots"
        ]) else { return nil }
        func id(_ key: String) -> String? {
            fields[key]?.string(limit: 257).flatMap(AgentProvider.grokBuild.validatedSessionID)
        }
        guard let conversation = id("conversation_id"), let generation = id("generation_id"),
              let hook = fields["hook_event_name"]?.string() else { return nil }
        let child = hook == "subagentStart" || hook == "subagentStop"
        let parent = child ? (id("parent_conversation_id") ?? conversation) : nil
        guard let session = child ? id("subagent_id") : conversation, session != parent else { return nil }
        let kind: Kind
        switch hook {
        case "beforeSubmitPrompt", "subagentStart": kind = .start
        case "stop", "subagentStop": kind = .finish
        case "afterMCPExecution": kind = .progress
        default: return nil
        }
        var event = Self(kind: kind, session: session, generation: generation, at: at, parent: parent)
        if child, let type = fields["subagent_type"]?.string(), ["generalPurpose", "explore", "shell"].contains(type) { event.childType = type }
        switch kind {
        case .start:
            if let roots = try? fields["workspace_roots"]?.elements(maximumCount: 1),
               let root = roots.first?.string(limit: 4097) {
                let path = workspacePath(root)
                if path.utf8.count <= 4096,
                   LocalHarnessProgressSetup.validPath(path), !path.hasPrefix("//"), !path.contains("\u{FFFD}"),
                   !path.contains("?") || files.metadata(URL(fileURLWithPath: path, isDirectory: true))?.isDirectory == true {
                    event.workspace = path
                }
            }
            event.model = fields["model"]?.string(limit: 120)
            event.transcript = GrokBuildTranscript.capture(path: fields["transcript_path"]?.string(limit: 4097),
                home: home, conversation: parent ?? conversation, child: child ? session : nil, files: files)
        case .finish:
            guard let status = fields["status"]?.string().flatMap(Outcome.init(rawValue:)) else { return nil }
            event.outcome = status
            if child, let ms = fields["duration_ms"]?.integer(), (0...86_400_000).contains(ms) { event.duration = Double(ms) / 1000 }
        case .progress:
            guard fields["tool_name"]?.matchesStringLiteral(CodexProgressEvidence.tool) == true,
                  fields["mcp_server_name"]?.matchesStringLiteral(CodexProgressEvidence.server) == true,
                  let percent = CodexProgressEvidence.percentInToolArguments(fields["tool_input"]),
                  let result = fields["result_json"]?.string(limit: 2048),
                  let reply = try? JSONFieldView.document(Data(result.utf8)).fields(["isError", "content"]),
                  reply["isError"] == nil || reply["isError"]?.boolean() == false,
                  let items = try? reply["content"]?.elements(maximumCount: 1), let first = items.first,
                  let item = try? first.fields(["type", "text"]), item["type"]?.matchesStringLiteral("text") == true,
                  CodexProgressEvidence.isReceipt(item["text"]?.string(limit: 256)) else { return nil }
            event.percent = percent
        }
        return event
    }
}

/// Only examine complete records appended to the transcript identified at submit.
/// The editor also rewrites transcripts. A changed file or ambiguous second user
/// record is left to the generation-tagged lifecycle hooks.
struct GrokBuildTranscript: Codable, Equatable, Sendable {
    let components: [String]
    let identity: String?
    let offset: UInt64

    private static func sameComponent(_ lhs: String, _ rhs: String) -> Bool {
        grokBuildWindowsPaths ? lhs.caseInsensitiveCompare(rhs) == .orderedSame : lhs == rhs
    }

    static func capture(path: String?, home: URL, conversation: String, child: String?, files: any PlatformFileSystem) -> Self? {
        let projects = home.appendingPathComponent("projects", isDirectory: true)
        let layouts = [[conversation + ".jsonl"], [conversation, conversation + ".jsonl"]]
        func anchor(_ parts: [String], allowMissing: Bool = false) -> Self? {
            let candidate = Self(components: parts, identity: nil, offset: 0)
            guard let file = candidate.url(in: home, files: files) else { return nil }
            guard let stamp = files.metadata(file) else { return allowMissing ? candidate : nil }
            guard stamp.isRegularFile else { return nil }
            return Self(components: parts, identity: stamp.identity, offset: stamp.size)
        }
        func parentTranscript() -> Self? {
            if let path, LocalHarnessProgressSetup.validPath(path) {
                let parts = URL(fileURLWithPath: path, isDirectory: false).pathComponents
                let relative = Array(parts.dropFirst(projects.pathComponents.count))
                if parts.starts(with: projects.pathComponents, by: sameComponent), relative.count >= 3,
                   sameComponent(relative[1], "agent-transcripts"),
                   layouts.contains(Array(relative.dropFirst(2))), let direct = anchor(relative) { return direct }
            }
            // A lossy PowerShell encoding can change any component of the supplied path.
            // An incomplete listing cannot establish that a conversation is unique.
            guard files.metadata(home)?.isDirectory == true, files.metadata(projects)?.isDirectory == true,
                  let entries = try? files.entries(in: projects, maximum: 256) else { return nil }
            var match: Self?
            for project in entries {
                for layout in layouts {
                    if let found = anchor([project.lastPathComponent, "agent-transcripts"] + layout) {
                        guard match == nil else { return nil }
                        match = found
                    }
                }
            }
            return match
        }
        guard let parent = parentTranscript() else { return nil }
        guard let child else { return parent }
        // A child's file may first appear after subagentStart.
        return anchor([parent.components[0], "agent-transcripts", conversation, "subagents", child + ".jsonl"], allowMissing: true)
    }

    func url(in home: URL, files: any PlatformFileSystem) -> URL? {
        guard files.metadata(home)?.isDirectory == true,
              (3...5).contains(components.count), Self.sameComponent(components[1], "agent-transcripts"),
              components.last?.hasSuffix(".jsonl") == true,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 &&
                  !$0.contains("/") && !$0.contains("\\") && !$0.contains(":") }) else { return nil }
        var url = home.appendingPathComponent("projects", isDirectory: true)
        for part in components {
            if let metadata = files.metadata(url), !metadata.isDirectory { return nil }
            url.appendPathComponent(part, isDirectory: false)
        }
        return url
    }

    enum Observation: Equatable { case thinking, tool, responding, ended(GrokBuildEvent.Outcome) }
    static func observation(_ bytes: Data) -> Observation? {
        guard let newline = bytes.lastIndex(of: 10) else { return nil }
        var result: Observation?, sawUser = false
        for line in bytes[..<newline].split(separator: 10) {
            guard let f = try? JSONFieldView.document(Data(line)).fields(["role","type","message","status"]) else { return nil }
            if f["role"]?.matchesStringLiteral("user") == true {
                guard !sawUser else { return nil }
                sawUser = true; result = .thinking
            } else if f["role"]?.matchesStringLiteral("assistant") == true {
                guard let content = try? f["message"]?.fields(["content"])["content"]?.elements(maximumCount: 256) else { continue }
                for block in content {
                    let type = try? block.fields(["type"])["type"]
                    if type?.matchesStringLiteral("tool_use") == true { result = .tool }
                    else if type?.matchesStringLiteral("text") == true { result = .responding }
                }
            } else if f["type"]?.matchesStringLiteral("turn_ended") == true, sawUser {
                switch f["status"]?.string() {
                case "success": result = .ended(.completed)
                case "aborted": result = .ended(.aborted)
                case "error": result = .ended(.error)
                default: break
                }
            }
        }
        return result
    }
}
