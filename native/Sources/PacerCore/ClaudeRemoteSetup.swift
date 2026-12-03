import Foundation
import CryptoKit

/// Installs Pacer's additive Claude hooks on an SSH host. The island runs it
/// automatically for reachable hosts that already have Claude (see
/// `ClaudeRemoteAutoSetup`); Settings can also retry it. It never creates a
/// Claude home in automatic mode and rewrites nothing that is already current.
public actor ClaudeRemoteSetup {
    /// Result for the SSH skill only. Ordinary Claude monitoring has its own status.
    public enum DelegationStatus: String, Codable, Sendable {
        case off, ready, codexMissing, signedOut, probeFailed, pluginConflict
        var problemKey: String? {
            switch self {
            case .off, .ready: return nil
            case .codexMissing: return "connections.host.codex_missing"
            case .signedOut: return "connections.host.codex_signed_out"
            case .pluginConflict: return "connections.host.plugin_conflict"
            case .probeFailed: return "connections.host.codex_check"
            }
        }
        public var blocked: Bool { self != .off && self != .ready }
    }

    /// Only runner choices travel to SSH. Paths and quota belong to the machine running Codex.
    public struct Delegation: Equatable, Sendable {
        public let settings: ClaudeCodexDelegation.Settings
        public init(settings: ClaudeCodexDelegation.Settings, remoteCodexHome: String?) {
            var portable = settings
            portable.codex = nil; portable.command = nil; portable.quotaFloor = nil
            // Discovery uses this spelling when Desktop has no explicit home hint.
            portable.codexHome = remoteCodexHome == "~/.codex" ? nil : remoteCodexHome
            self.settings = portable
        }
        public func digest(adapter: String) -> String {
            var data = Data(adapter.utf8); data.append(0)
            if let resources = ClaudeRemoteSetup.delegationResourceDigest { data.append(resources) }
            data.append(settings.data())
            return CompletionDismissalStore.hex(SHA256.hash(data: data))
        }
    }

    public enum Failure: Error, LocalizedError, Equatable, Sendable {
        case invalidTarget, unavailableResources, connectionFailed, invalidSettings
        case unsafePath, changedSettings, setupFailed, timedOut, cancelled, invalidResponse, missingHome

        public var errorDescription: String? {
            switch self {
            case .invalidTarget: return "Choose a valid configured SSH alias for Claude monitoring."
            case .unavailableResources: return "The Claude monitoring setup resources are unavailable."
            case .connectionFailed: return "Could not connect to the SSH host using its existing authentication and known host key."
            case .invalidSettings: return "Remote Claude settings must contain valid JSON; existing settings were preserved."
            case .unsafePath: return "Remote Claude monitoring cannot use symlinks or files owned by another user."
            case .changedSettings: return "Remote Claude settings changed during setup; retry after the other edit finishes."
            case .setupFailed: return "Could not configure remote Claude monitoring. Check the host's Python 3.6 or newer and configuration permissions."
            case .timedOut: return "Remote Claude monitoring setup timed out."
            case .cancelled: return "Remote Claude monitoring setup was cancelled."
            case .invalidResponse: return "The remote Claude monitoring setup response could not be read."
            case .missingHome: return "Claude is not installed for this SSH user; monitoring was not added."
            }
        }
    }

    private let executable: URL
    private let installationDirectory: URL
    private let timeout: TimeInterval
    private let validDestination: @Sendable (String) -> Bool
    private let validIdentityFile: (@Sendable (String) -> Bool)?
    /// Builds a setup command from the target, `requireHome`, whether the
    /// progress ring is on and whether the run is `automatic`.
    private let argumentBuilder: (@Sendable (RemoteActivityTarget, Bool, Bool, Bool) throws -> [String])?
    /// Places another installer's command for a target, as `run(target:command:)`
    /// uses it. Without one, the command runs over the target's validated SSH route.
    private let commandBuilder: (@Sendable (RemoteActivityTarget, String) throws -> [String])?
    private let makeOperation: @Sendable (URL, [String]) -> any ClaudeRemoteSetupOperation
    private var operations: [UUID: any ClaudeRemoteSetupOperation] = [:]

    public init(executable: URL, timeout: TimeInterval = 15, installationDirectory: URL? = nil,
                makeOperation: @escaping @Sendable (URL, [String]) -> any ClaudeRemoteSetupOperation,
                validDestination: @escaping @Sendable (String) -> Bool,
                validIdentityFile: (@Sendable (String) -> Bool)? = nil,
                argumentBuilder: (@Sendable (RemoteActivityTarget, Bool, Bool, Bool) throws -> [String])? = nil,
                commandBuilder: (@Sendable (RemoteActivityTarget, String) throws -> [String])? = nil) {
        self.executable = executable
        self.installationDirectory = installationDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodexPacerIsland", isDirectory: true)
        self.timeout = timeout.isFinite ? min(15, max(0.05, timeout)) : 15
        self.makeOperation = makeOperation
        self.validDestination = validDestination
        self.validIdentityFile = validIdentityFile
        self.argumentBuilder = argumentBuilder
        self.commandBuilder = commandBuilder
    }

    /// `requireHome` is set for automatic setup so a host without Claude is skipped.
    /// `progressRing` installs the ring's switch and Pacer's plugin there, or removes them.
    /// `automatic` marks a run nobody asked for: telemetry keys the user removed
    /// stay removed. A custom `argumentBuilder` receives it too.
    @discardableResult public func install(target: RemoteActivityTarget, requireHome: Bool = false, progressRing: Bool = false,
                                           automatic: Bool = false, delegation: Delegation? = nil) async throws -> ClaudeHookInstaller.Status {
        let arguments: [String]
        if let argumentBuilder { arguments = try argumentBuilder(target, requireHome, progressRing, automatic) }
        else { arguments = try Self.arguments(target: target, requireHome: requireHome, progressRing: progressRing, automatic: automatic,
                                              validDestination: validDestination, validIdentityFile: validIdentityFile) }
        // WSL uses its existing hook-only command and keeps stdin for its supervisor.
        let result: (data: Data, exitStatus: Int32)
        if target.id.hasPrefix(ConnectionSource.wslPrefix) {
            result = try await run(arguments)
        } else {
            let owner = try Self.installationID(in: installationDirectory)
            result = try await run(arguments, input: Self.delegationInput(delegation, installationID: owner))
        }
        return try Self.status(data: result.data, exitStatus: result.exitStatus)
    }

    /// Runs another installer's `command` on `target` with the same transport,
    /// deadline and cancellation, and returns its single response unparsed.
    public func run(target: RemoteActivityTarget, command: String) async throws -> (data: Data, exitStatus: Int32) {
        let arguments: [String]
        if let commandBuilder { arguments = try commandBuilder(target, command) }
        else {
            guard let route = target.sshArguments(validDestination: validDestination, validIdentityFile: validIdentityFile) else { throw Failure.invalidTarget }
            arguments = route + [command]
        }
        return try await run(arguments)
    }

    private func run(_ arguments: [String], input: Data = Data()) async throws -> (data: Data, exitStatus: Int32) {
        let identifier = UUID()
        let operation = makeOperation(executable, arguments)
        operations[identifier] = operation
        defer { operations.removeValue(forKey: identifier); operation.close() }
        return try await withTaskCancellationHandler {
            if Task.isCancelled { throw Failure.cancelled }
            try operation.start(input: input)
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while true {
                if Task.isCancelled { throw Failure.cancelled }
                if let failure = operation.failure { throw failure }
                if let result = try operation.result() { return result }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    operation.abort(.timedOut)
                    throw Failure.timedOut
                }
                do { try await Task.sleep(nanoseconds: 20_000_000) }
                catch { throw Failure.cancelled }
            }
        } onCancel: {
            operation.abort(.cancelled)
        }
    }

    /// Quit and a discarded Settings action close only this actor's subprocesses.
    public func shutdown() {
        for operation in operations.values { operation.abort(.cancelled) }
        operations.removeAll()
    }

    public static func arguments(target: RemoteActivityTarget, requireHome: Bool = false, progressRing: Bool = false, automatic: Bool = false,
                                 validDestination: (String) -> Bool, validIdentityFile: ((String) -> Bool)? = nil) throws -> [String] {
        guard let arguments = target.sshArguments(validDestination: validDestination, validIdentityFile: validIdentityFile) else { throw Failure.invalidTarget }
        return arguments + [try command(requireHome: requireHome, progressRing: progressRing, automatic: automatic, delegationOnStdin: true)]
    }
    /// Hosts with another transport can use the same additive installer. The
    /// SSH uses its standard Claude home. WSL supplies its verified root and keeps stdin for cancellation.
    public static func command(home: String = "~/.claude", requireHome: Bool = false, progressRing: Bool = false, automatic: Bool = false,
                               delegationOnStdin: Bool = false) throws -> String {
        guard !home.isEmpty, home.utf8.count <= 4096, !home.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw Failure.invalidTarget }
        let (installer, hook) = try resources()
        // SSH keeps its original default. Other transports must select their
        // bound Claude root; a Codex target is never a Claude home.
        var request: [String: Any] = ["home": home, "hook": hook.base64EncodedString()]
        if delegationOnStdin { request["delegationOnStdin"] = true }
        if requireHome { request["requireHome"] = true }
        if automatic { request["automatic"] = true }
        // Off is stated too, so a host that had the ring loses its switch and plugin.
        request["progressRing"] = progressRing
        if progressRing { request["progressServer"] = try progressServer().base64EncodedString() }
        let payload = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
        let command = "python3 -u -c 'import base64;exec(base64.b64decode(\"\(installer.base64EncodedString())\").decode())' \(payload.base64EncodedString())"
        return command
    }

    /// Identifies the shipped installer and hook, and whether the progress ring
    /// is on. A host configured with another digest is brought current
    /// automatically after an update or when the ring is switched.
    public static func adapterDigest(progressRing: Bool = false) throws -> String {
        let (installer, hook) = try resources()
        var bytes = installer; bytes.append(0); bytes.append(hook)
        if progressRing { bytes.append(0); bytes.append(try progressServer()); bytes.append(contentsOf: Array("progress-ring".utf8)) }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static let runner = ClaudeCodexDelegation.runnerScript()
    private static let skillTemplate = Bundle.module.url(forResource: "claude_codex_skill", withExtension: "md")
        .flatMap { try? Data(contentsOf: $0) }

    private static let delegationResourceDigest: Data? = {
        guard let runner, let skillTemplate else { return nil }
        var data = runner; data.append(0); data.append(skillTemplate)
        return Data(SHA256.hash(data: data))
    }()

    /// SSH pairings use a random ID shared by every Claude home on this installation.
    static func installationID(in directory: URL) throws -> UUID {
        let file = directory.appendingPathComponent("ssh-delegation-id")
        func read() -> UUID? {
            (try? String(contentsOf: file, encoding: .utf8)).flatMap { UUID(uuidString: $0) }
        }
        if let saved = read() { return saved }
        let id = UUID()
        let temporary = directory.appendingPathComponent(".ssh-delegation-id-" + id.uuidString)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(id.uuidString.utf8).write(to: temporary, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: temporary) }
            // Publish the complete ID. A move to an existing file fails.
            try FileManager.default.moveItem(at: temporary, to: file)
            return id
        } catch {
            // Another setup may have created the ID first.
            guard let saved = read() else { throw Failure.setupFailed }
            return saved
        }
    }

    /// The SSH process receives EOF after this document. A truncated or oversized
    /// document is an error, never an instruction to disable the skill.
    static func delegationInput(_ delegation: Delegation?, installationID: UUID) throws -> Data {
        var envelope: [String: Any] = ["installationID": installationID.uuidString.lowercased(), "delegation": NSNull()]
        if let delegation {
            guard let runner, let skillTemplate else { throw Failure.unavailableResources }
            let settings = try JSONSerialization.jsonObject(with: delegation.settings.data())
            envelope["delegation"] = ["settings": settings, "runner": runner.base64EncodedString(), "skill": skillTemplate.base64EncodedString()]
        }
        let body = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
        let length = Data("\(body.count)\n".utf8)
        guard length.count + body.count <= 1 << 20 else { throw Failure.invalidSettings }
        return length + body
    }

    static func progressServer() throws -> Data {
        guard let url = L10n.sharedResourceBundle.url(forResource: "claude_progress_mcp", withExtension: "py"),
              let server = try? Data(contentsOf: url), !server.isEmpty else { throw Failure.unavailableResources }
        return server
    }

    static func resources() throws -> (installer: Data, hook: Data) {
        guard let installerURL = Bundle.module.url(forResource: "claude_remote_setup", withExtension: "py"),
              let hookURL = Bundle.module.url(forResource: "claude_hook", withExtension: "py"),
              let installer = try? Data(contentsOf: installerURL), !installer.isEmpty,
              let hook = try? Data(contentsOf: hookURL), !hook.isEmpty else { throw Failure.unavailableResources }
        return (installer, hook)
    }

    static func status(data: Data, exitStatus: Int32) throws -> ClaudeHookInstaller.Status {
        guard data.count <= 4096 else { throw Failure.invalidResponse }
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw exitStatus == 0 ? Failure.invalidResponse : Failure.connectionFailed
        }
        if let error = value["error"] as? String {
            switch error {
            case "invalidSettings": throw Failure.invalidSettings
            case "unsafePath": throw Failure.unsafePath
            case "changedSettings": throw Failure.changedSettings
            case "missingHome": throw Failure.missingHome
            default: throw Failure.setupFailed
            }
        }
        guard exitStatus == 0 else { throw Failure.connectionFailed }
        var delegation = DelegationStatus.off
        if let raw = value["delegation"] {
            guard let name = raw as? String, let status = DelegationStatus(rawValue: name) else { throw Failure.invalidResponse }
            delegation = status
        }
        var keys = ["hooksConfigured", "telemetryConfigured", "statusLineConfigured", "telemetryConflict", "telemetryConflictReason"]
        if value["delegation"] != nil { keys.append("delegation") }
        let fields = try? JSONFieldView.document(data).fields(Set(keys))
        guard Set(value.keys) == Set(keys),
              let hooks = fields?["hooksConfigured"]?.boolean(), let telemetry = fields?["telemetryConfigured"]?.boolean(),
              let line = fields?["statusLineConfigured"]?.boolean(), let conflict = fields?["telemetryConflict"]?.boolean(),
              let reason = fields?["telemetryConflictReason"]?.string(limit: 16).flatMap(ClaudeTelemetryConflict.init(rawValue:)),
              conflict == (reason != .none) else { throw Failure.invalidResponse }
        var status = ClaudeHookInstaller.Status(hooksConfigured: hooks, telemetryConfigured: telemetry, statusLineConfigured: line,
                                                telemetryConflictReason: reason)
        status.delegation = delegation
        return status
    }
}

public protocol ClaudeRemoteSetupOperation: Sendable {
    var failure: ClaudeRemoteSetup.Failure? { get }
    func start(input: Data) throws
    func result() throws -> (data: Data, exitStatus: Int32)?
    func abort(_ failure: ClaudeRemoteSetup.Failure)
    func close()
}
