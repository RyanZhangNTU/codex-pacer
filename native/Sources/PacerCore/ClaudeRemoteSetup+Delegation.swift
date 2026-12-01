import Foundation

extension ClaudeRemoteSetup {
    static let delegationLedgerScript = Bundle.module.url(forResource: "claude_delegation_ledger", withExtension: "py")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    /// A receipt acknowledges the marker. The reader publishes the runner's ending.
    public func stopDelegation(target: RemoteActivityTarget, reference: ClaudeCodexDelegation.RunReference) async throws -> Bool {
        guard case let .ssh(source, session, runID) = reference, target.id == source, ConnectionSource.isSSHSourceID(source),
              session.utf8.count <= 128, AgentProvider.claude.validatedSessionID(session) != nil,
              runID.utf8.count == 64, runID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw Failure.invalidTarget }
        guard let ledger = Self.delegationLedgerScript,
              let url = Bundle.module.url(forResource: "claude_delegation_stop", withExtension: "py"),
              let stop = try? String(contentsOf: url, encoding: .utf8) else { throw Failure.unavailableResources }
        let program = Data((ledger + "\n" + stop).utf8).base64EncodedString()
        let payload = try JSONEncoder().encode([session, runID]).base64EncodedString()
        let command = "python3 -u -c 'import base64;exec(base64.b64decode(\"\(program)\").decode())' \(payload)"
        let result = try await self.run(target: target, command: command)
        guard result.exitStatus == 0 else { throw Failure.connectionFailed }
        guard result.data.count <= 64, let fields = try? JSONFieldView.document(result.data).fields(["delivered"]),
              let delivered = fields["delivered"]?.boolean() else { throw Failure.invalidResponse }
        return delivered
    }
}
