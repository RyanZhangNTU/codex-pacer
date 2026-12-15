import Foundation

/// The stdio server acknowledges estimates from a harness. An optional Codex
/// Durable registration also delivers the accepted receipt to a mailbox.
public struct TaskProgressReporter {
    public static let argument = "--codex-progress-mcp"
    package static let durableArgument = "--durable"
    package static let localHarnessArgument = "--task-progress-mcp"
    private static let limit = 1024 * 1024
    private static let requestPrefix = try! NSRegularExpression(pattern:
        #"^[ \t\r]*\{[ \t\r]*(?:"(?:jsonrpc|method)"[ \t\r]*:[ \t\r]*"[^"\\\x00-\x1f]{0,64}"[ \t\r]*,[ \t\r]*)*"# +
        #""id"[ \t\r]*:[ \t\r]*(?:-?(?:0|[1-9][0-9]{0,14})|"[A-Za-z0-9._:-]{1,256}")[ \t\r]*,"#)
    private let instructions: String
    private let flag: URL?
    private var localFlagEnabled: ((URL) -> Bool)?
    private let capturesDurableReceipts: Bool
    private var pending = Data()
    private var discarding = false
    private var durableReceipts: [DurableProgressReceipt] = []

    public init(home: URL) { self.init(home: home, capturesDurableReceipts: false) }
    package init(home: URL, capturesDurableReceipts: Bool) {
        flag = CodexProgressSetup.flag(home)
        instructions = ProgressPrompt.toolDescription + ProgressPrompt.codexTransportHint
        self.capturesDurableReceipts = capturesDurableReceipts
    }

    private init(localHarnessFlag: URL?) {
        flag = localHarnessFlag
        instructions = ProgressPrompt.toolDescription
        capturesDurableReceipts = false
    }

    @discardableResult package static func serveLocalHarnessIfRequested(
        arguments: [String], flagEnabled: ((URL) -> Bool)? = nil, read: () throws -> Data?
    ) -> Bool {
        guard arguments.count >= 2, arguments[1] == localHarnessArgument else { return false }
        let flag: URL?
        switch arguments.count {
        case 2: flag = nil
        case 4 where arguments[2] == LocalHarnessProgressSetup.managedArgument && LocalHarnessProgressSetup.validPath(arguments[3]):
            flag = URL(fileURLWithPath: arguments[3])
        default: return true
        }
        var reporter = Self(localHarnessFlag: flag)
        reporter.localFlagEnabled = flagEnabled
        do {
            while let bytes = try read(), !bytes.isEmpty {
                for reply in try reporter.receive(bytes) {
                    try FileHandle.standardOutput.write(contentsOf: reply)
                }
            }
        } catch { }
        return true
    }

    package mutating func takeDurableReceipts() -> [DurableProgressReceipt] {
        defer { durableReceipts.removeAll(keepingCapacity: true) }
        return durableReceipts
    }

    public mutating func receive(_ bytes: Data) throws -> [Data] {
        var replies: [Data] = []
        for byte in bytes {
            if byte == 10 {
                if let reply = discarding ? oversizedResponse() : response(pending) {
                    replies.append(try JSONSerialization.data(withJSONObject: reply) + Data([10]))
                }
                pending.removeAll(keepingCapacity: true)
                discarding = false
            } else if pending.count < Self.limit {
                pending.append(byte)
            } else {
                discarding = true
            }
        }
        return replies
    }

    private func oversizedResponse() -> [String: Any]? {
        // Match one code unit per byte, then decode only through the top-level id.
        let bytes = pending.prefix(4096)
        let prefix = String(decoding: bytes.map { UInt16($0) }, as: UTF16.self)
        guard let match = Self.requestPrefix.firstMatch(in: prefix, range: NSRange(location: 0, length: bytes.count)) else { return nil }
        let header = bytes.prefix(match.range.length - 1) + Data("}".utf8)
        guard let request = try? JSONSerialization.jsonObject(with: header) as? [String: Any], let id = request["id"] else { return nil }
        return ["jsonrpc": "2.0", "id": id, "error": ["code": -32600, "message": "Request too large"]]
    }

    private var enabled: Bool {
        guard let flag else { return true }
        if let localFlagEnabled { return localFlagEnabled(flag) }
        guard let facts = try? FileManager.default.attributesOfItem(atPath: flag.path),
              facts[.type] as? FileAttributeType == .typeRegular,
              (facts[.size] as? NSNumber)?.intValue == CodexProgressSetup.on.count,
              let input = try? FileHandle(forReadingFrom: flag) else { return false }
        defer { try? input.close() }
        return (try? input.read(upToCount: CodexProgressSetup.on.count + 1)) == CodexProgressSetup.on
    }

    private mutating func response(_ data: Data) -> [String: Any]? {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              message["jsonrpc"] as? String == "2.0", let id = message["id"],
              id is String || id is NSNumber, let method = message["method"] as? String else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]
        var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
        switch method {
        case "initialize":
            let protocolVersion = params["protocolVersion"] as? String ?? ""
            let supported = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]
            var result: [String: Any] = ["protocolVersion": supported.contains(protocolVersion) ? protocolVersion : "2025-06-18",
                "capabilities": ["tools": [String: String]()],
                "serverInfo": ["name": CodexProgressEvidence.server, "version": "2.0.0"]]
            if enabled { result["instructions"] = instructions }
            reply["result"] = result
        case "ping": reply["result"] = [String: String]()
        case "tools/list":
            let tool: [String: Any] = ["name": CodexProgressEvidence.tool, "description": instructions,
                "inputSchema": ["type": "object", "properties": ["percent": ["type": "integer", "minimum": 0, "maximum": 100]],
                                "required": ["percent"], "additionalProperties": false],
                "annotations": ["readOnlyHint": true, "openWorldHint": false]]
            reply["result"] = ["tools": enabled ? [tool] : []]
        case "tools/call":
            let active = enabled
            let percent = CodexProgressEvidence.percent(params["arguments"] as? [String: Any])
            let valid = active && params["name"] as? String == CodexProgressEvidence.tool && percent != nil
            if valid, capturesDurableReceipts, let percent, let receipt = DurableProgressReceipt(parameters: params, percent: percent),
               durableReceipts.count < 64 {
                durableReceipts.append(receipt)
            }
            let text = valid ? CodexProgressEvidence.acknowledgment : active ? "Expected an integer from 0 to 100." : "Pacer task progress is disabled."
            reply["result"] = ["content": [["type": "text", "text": text]], "isError": !valid]
        default: reply["error"] = ["code": -32601, "message": "Method not found"]
        }
        return reply
    }
}

public typealias CodexProgressReporter = TaskProgressReporter

public enum CodexProgressSetupStatus: String, Codable, Sendable {
    case settingUp, ready, missingCLI, conflict, failed
    case disconnected

    /// Registration can be healthy while a loaded thread still has a closed pipe.
    /// Only the client that owns that connection can reload it.
    public func displayed(for activities: [SessionActivity]) -> Self {
        self == .ready && activities.contains(where: { $0.codexProgressDisconnected }) ? .disconnected : self
    }
}

/// Orders the enabled flag between a switch that was turned off and a setup
/// still waiting for Codex. Turning off revokes the flag at once, so connected
/// reporters stop even if the host quits before the registration is removed,
/// and an older setup can no longer write the flag back.
public final class CodexProgressSwitchGate: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0

    public init() {}

    /// Starts a setup request. Earlier requests can no longer enable reporting.
    public func begin() -> Int {
        lock.lock(); defer { lock.unlock() }
        current += 1
        return current
    }

    /// Starts a request and removes the enabled flag from `homes` before any
    /// setup still in flight can finish.
    public func revoke(_ homes: [URL], storage: any ClaudeHookStorage) -> Int {
        lock.lock(); defer { lock.unlock() }
        current += 1
        for home in homes { CodexProgressSetup.removeFlag(home: home, storage: storage) }
        return current
    }

    /// Starts the request for a switch change. Reporting stops at once in a
    /// profile the switch leaves: turned off, or replaced by another home.
    public func change(home: URL, wanted: Bool, previous: URL?, storage: any ClaudeHookStorage) -> Int {
        var homes = wanted ? [] : [home]
        if let previous, previous != home { homes.append(previous) }
        return homes.isEmpty ? begin() : revoke(homes, storage: storage)
    }

    /// Runs `write` only while `request` is the latest one.
    func enable(_ request: Int, _ write: () throws -> Void) rethrows -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard request == current else { return false }
        try write()
        return true
    }
}

public enum CodexProgressSetup {
    public struct Target: Equatable, Sendable {
        public let home: URL
        public let executable: String
        public let enabled: Bool
        public init(home: URL, executable: String, enabled: Bool) { self.home = home; self.executable = executable; self.enabled = enabled }
    }
    static let on = Data("on\n".utf8)
    static func folder(_ home: URL) -> URL { home.appendingPathComponent("pacer/codex-progress", isDirectory: true) }
    private static func native(_ home: URL) -> URL { folder(home).appendingPathComponent("native", isDirectory: true) }
    static func flag(_ home: URL) -> URL { native(home).appendingPathComponent("enabled") }

    public static func wasConfigured(in home: URL) -> Bool {
        FileManager.default.fileExists(atPath: native(home).path)
    }

    /// Removes this profile's enabled flag when it is Pacer's, with the same
    /// path checks as setup. Reporters already connected stop accepting estimates.
    static func removeFlag(home: URL, storage: any ClaudeHookStorage) {
        let flag = flag(home)
        do {
            for path in [home, home.appendingPathComponent("pacer"), folder(home), native(home), flag] { try storage.validate(path) }
            if storage.exists(flag), try storage.read(flag) == on { try storage.remove(flag) }
        } catch {}
    }

    /// Same owned-file checks as the local Claude setup. The profile must
    /// already exist, and a failed setup can never enable a cached server.
    /// With a `gate`, the flag is written only while `request` is its latest.
    public static func apply(home: URL, reporter: CodexProgressCommand?, storage: any ClaudeHookStorage, checkOnly: Bool = false,
                             gate: CodexProgressSwitchGate? = nil, request: Int = 0,
                             owns: @Sendable (CodexProgressCommand) -> Bool,
                             client: @Sendable () -> CodexClient?) async -> CodexProgressSetupStatus? {
        do {
            let enabled = reporter != nil
            let folder = folder(home), directory = native(home), flag = flag(home)
            let config = home.appendingPathComponent("config.toml")
            for path in [home, home.appendingPathComponent("pacer"), folder, directory, flag] { try storage.validate(path) }
            guard storage.isDirectory(home) else { return enabled ? .failed : nil }
            if storage.exists(flag), try storage.read(flag) != on { return .failed }
            guard enabled || storage.exists(directory) else { return nil }
            if !checkOnly, !enabled, storage.exists(flag) { try storage.remove(flag) }
            try storage.validate(config)
            guard enabled || storage.exists(config) else { return nil }
            guard let client = client() else { return .missingCLI }
            // Record that this profile may contain a registration before the
            // RPC, so a later disable can clean up after an interrupted setup.
            if !checkOnly, enabled, !storage.exists(directory) { try storage.createDirectory(directory, permissions: 0o700) }
            let status: CodexProgressSetupStatus
            do {
                status = try await client.setProgressReporter(reporter, checkOnly: checkOnly, owns: owns)
            } catch {
                await client.shutdown()
                throw error
            }
            await client.shutdown()
            if status != .ready {
                if !checkOnly, storage.exists(flag), try storage.read(flag) == on { try storage.remove(flag) }
                return status
            }
            if !checkOnly, enabled, !storage.exists(flag) {
                let write = { try storage.replace(flag, with: on, permissions: 0o600) }
                // The switch was turned off meanwhile and revoked reporting: keep it off.
                if let gate { guard try gate.enable(request, write) else { return nil } } else { try write() }
            }
            return enabled ? .ready : nil
        } catch { return .failed }
    }
}

public struct CodexProgressCommand: Codable, Equatable, Sendable {
    public let executable: String
    public let arguments: [String]
    private static let owner = ["PACER_CODEX_PROGRESS_OWNER": "codex-pacer-progress-v2"]
    /// Codex defers MCP tools for models whose metadata supports tool search: the
    /// tool waits behind `tool_search`, and code-mode models are not told about it
    /// unless an experiment describes deferred tools. A provider that uses an OpenAI
    /// model name gets that metadata from Codex's bundled catalog, so such models
    /// never reported. Omitting the deferred surface keeps the tool in the request's
    /// tool list, or in the list of tools that code-mode scripts can call. Codex
    /// versions without this setting ignore it.
    static let omittedSurfaces = ["deferred"]

    public init(executable: URL, arguments: [String]) {
        self.executable = executable.path; self.arguments = arguments
    }

    public static func native(executable: URL, home: URL) -> Self {
        .init(executable: executable, arguments: [CodexProgressReporter.argument, home.path])
    }
    package static func durable(executable: URL, home: URL) -> Self {
        .init(executable: executable, arguments: [CodexProgressReporter.argument, home.path, CodexProgressReporter.durableArgument])
    }

    public func isNative(named name: String, home: URL) -> Bool {
        URL(fileURLWithPath: executable).lastPathComponent.caseInsensitiveCompare(name) == .orderedSame &&
            arguments == [CodexProgressReporter.argument, home.path]
    }

    package var value: [String: Any] { ["command": executable, "args": arguments, "env": Self.owner, "omit_tools_from": Self.omittedSurfaces] }

    /// Recognizes Pacer's entry, including the earlier shape without
    /// `omit_tools_from`, so setup can update it in place. Any other change makes
    /// it someone else's entry.
    init?(ownedEntry: Any) {
        guard let entry = ownedEntry as? [String: Any], entry["env"] as? [String: String] == Self.owner,
              entry.count == (entry["omit_tools_from"] == nil ? 3 : 4),
              entry["omit_tools_from"].map({ $0 as? [String] == Self.omittedSurfaces }) ?? true,
              let command = entry["command"] as? String, !command.isEmpty, let arguments = entry["args"] as? [String] else { return nil }
        executable = command; self.arguments = arguments
    }

    /// Whether `entry` already registers this command with the current settings.
    func isRegistered(by entry: Any) -> Bool {
        CodexProgressCommand(ownedEntry: entry) == self && (entry as? [String: Any])?["omit_tools_from"] != nil
    }
}
