import CryptoKit
import Foundation

/// The SSH hosts the Antigravity module reads: those in Antigravity's own SSH
/// list, then Pacer's other SSH hosts, within the per-host switches and the
/// usual limit. A host Antigravity does not list shows the module only once
/// Antigravity's folders turn up there.
public struct AntigravityRemoteHosts: Equatable, Sendable {
    /// Every host, before the per-host switches and the limit, for the Remote page.
    public let candidates: [RemoteActivityTarget]
    /// The hosts read, in order.
    public let targets: [RemoteActivityTarget]
    /// Hosts in Antigravity's own list.
    public let listed: Set<String>

    public init() { candidates = []; targets = []; listed = [] }

    /// - Parameters:
    ///   - destinations: Antigravity's SSH list, most recent first.
    ///   - pacer: Pacer's SSH hosts, from Codex and Claude. A host on both lists keeps Pacer's row.
    public init(destinations: [String], pacer: [RemoteActivityTarget], monitoring: SSHHostMonitoring,
                validDestination: (String) -> Bool) {
        let known = pacer.filter { ConnectionSource.isSSHSourceID($0.id) }
        var result: [RemoteActivityTarget] = [], listed = Set<String>()
        // One machine reached under several names is read once, under the first.
        func existing(_ target: RemoteActivityTarget) -> RemoteActivityTarget? {
            result.first { $0.id == target.id || $0.sameMachineIDs.contains(target.id) || target.sameMachineIDs.contains($0.id) }
        }
        for destination in destinations.prefix(32) where validDestination(destination) {
            let target = known.first { $0.alias == destination || $0.effectiveSSHHost == destination } ?? Self.target(destination)
            if let kept = existing(target) { listed.insert(kept.id) } else { result.append(target); listed.insert(target.id) }
        }
        for target in known where existing(target) == nil { result.append(target) }
        candidates = result
        targets = monitoring.monitored(result)
        self.listed = listed
    }

    /// A host Antigravity names by an SSH config alias keeps the alias's ID, as
    /// Codex and Claude do; any other destination gets a stable ID of its own.
    static func target(_ destination: String) -> RemoteActivityTarget {
        if destination.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,128}\z"#, options: .regularExpression) != nil {
            return .init(id: ConnectionSource.sshPrefix + destination, name: destination, alias: destination, home: "~/.gemini/antigravity")
        }
        let alias = "antigravity-" + SHA256.hash(data: Data(destination.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return .init(id: ConnectionSource.sshPrefix + alias, name: destination, alias: alias, home: "~/.gemini/antigravity",
                     sshDestination: destination)
    }

    /// The statuses the Remote page and the SSH reminder use: those of listed
    /// hosts, and of other hosts once Antigravity was found there.
    public func visible(_ statuses: [String: RuntimeStreamStatus]) -> [String: RuntimeStreamStatus] {
        statuses.filter { !ConnectionSource.isSSHSourceID($0.key) || listed.contains($0.key) || $0.value.sourceAvailable == true }
    }
}
