import Foundation

public struct ClaudeSSHRoute: Equatable, Sendable {
    public init(hostname: String, user: String, port: Int) {
        self.hostname = hostname; self.user = user; self.port = port
    }
    public let hostname: String
    public let user: String
    public let port: Int
}


public enum ClaudeDesktopRecords {
    public struct Record: Equatable, Sendable {
        public let desktopID: String, cliID: String
        public let isLocal: Bool
        public let cloudIDs: Set<String>
    }
    /// Hosts may supply several package roots; mixed active accounts cannot
    /// borrow each other's local mappings or mirror exclusions.
    /// Exact CLI lookups return every match so callers can reject ambiguity.
    public static func load(configFiles: [URL], files: any PlatformFileSystem, matchingCLI sessionID: String? = nil) -> [Record] {
        struct Config: Decodable { let lastKnownAccountUuid: String? }
        var seen = Set<URL>(), bases: [(URL, UUID)] = []
        for file in configFiles where seen.insert(file.standardizedFileURL).inserted {
            guard let bytes = ClaudeCredentialStore.boundedData(at: file, files: files),
                  let config = try? JSONDecoder().decode(Config.self, from: bytes),
                  let text = config.lastKnownAccountUuid, let account = UUID(uuidString: text) else { continue }
            bases.append((file.deletingLastPathComponent(), account))
        }
        guard Set(bases.map { $0.1 }).count == 1 else { return [] }
        let cliID = sessionID.flatMap(UUID.init(uuidString:))?.uuidString.lowercased()
        guard sessionID == nil || cliID != nil else { return [] }
        return desktopMetadata(directories: bases.map { $0.0 }, files: files, limit: cliID == nil ? 1024 : nil,
                               matchingCLI: cliID).compactMap { row in
            guard let cli = row.canonicalCLI else { return nil }
            let cloud = (row.bridgeSessionIds ?? []) + [row.remoteControlSpawn?.ccrSessionId].compactMap { $0 }
            return Record(desktopID: row.sessionId, cliID: cli, isLocal: row.sshConfig == nil && row.wslConfig == nil,
                cloudIDs: Set(cloud.map(ClaudeCloudProjectState.bareID)))
        }
    }
    public static func localSessionID(for sessionID: String, records: [Record]) -> String? {
        guard let uuid = UUID(uuidString: sessionID) else { return nil }
        let local = records.filter { $0.cliID == uuid.uuidString.lowercased() && $0.isLocal }
        let ids = Set(local.map(\.desktopID))
        return ids.count == 1 ? ids.first : nil
    }
    public struct SourceTarget: Sendable {
        public let id: String
        public let host: String
        public let port: Int?
        public let hasValidArguments: Bool
        public init(id: String, host: String, port: Int?, hasValidArguments: Bool) {
            self.id = id; self.host = host; self.port = port; self.hasValidArguments = hasValidArguments
        }
    }
    /// Desktop mirrors SSH/WSL transcripts into its default local Claude home.
    /// Exclude only a unique active-profile remote context; never infer a host
    /// from a UUID shared by independently observed local/SSH sessions.
    public static func remoteMirrorSessionIDs(claudeHome: URL,
                                             defaultClaudeHome: URL, directory: URL, files: any PlatformFileSystem) -> Set<String> {
        remoteMirrorSessionIDs(claudeHome: claudeHome, defaultClaudeHome: defaultClaudeHome, directories: [directory], files: files)
    }
    public static func remoteMirrorSessionIDs(claudeHome: URL,
                                             defaultClaudeHome: URL, directories: [URL], files: any PlatformFileSystem) -> Set<String> {
        guard claudeHome.standardizedFileURL == defaultClaudeHome.standardizedFileURL else { return [] }
        let records = Dictionary(grouping: desktopMetadata(directories: directories, files: files), by: { $0.canonicalCLI! })
        return Set(records.compactMap { id, contexts in
            guard contexts.count == 1, let context = contexts.first,
                  (context.sshConfig != nil) != (context.wslConfig != nil) else { return nil }
            if let ssh = context.sshConfig {
                guard !ssh.sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, ssh.sshHost.utf8.count <= 256,
                      !ssh.sshHost.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                      ssh.sshPort.map({ (1...65_535).contains($0) }) ?? true else { return nil }
            }
            return id
        })
    }

    /// Prefer an existing Desktop context only when its stored host route agrees
    /// with the source that supplied the observed CLI session. An SSH activity
    /// never borrows a local session's UUID or a connection's display name.
    public static func desktopSessionID(for sessionID: String, sourceHostID: String?, directory: URL, files: any PlatformFileSystem, sourceTarget: SourceTarget? = nil,
                                resolve: @escaping @Sendable (String, Int?) async -> ClaudeSSHRoute?) async -> String? {
        guard sessionID.count == 36, let session = UUID(uuidString: sessionID) else { return nil }
        let candidates = await Task.detached(priority: .utility) {
            desktopMetadata(directories: [directory], files: files, matchingCLI: session.uuidString.lowercased())
        }.value
        guard !Task.isCancelled else { return nil }
        if sourceHostID == nil {
            let local = candidates.filter { $0.sshConfig == nil && $0.wslConfig == nil }
            return Set(local.map(\.sessionId)).count == 1 ? local.first?.sessionId : nil
        }
        let prefix = "remote-ssh-discovered:"
        guard let sourceHostID, sourceHostID.hasPrefix(prefix) else { return nil }
        let alias = String(sourceHostID.dropFirst(prefix.count))
        guard alias.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,128}\z"#, options: .regularExpression) != nil,
              sourceTarget.map({ $0.id == sourceHostID && $0.hasValidArguments }) ?? true,
              let target = await resolve(sourceTarget?.host ?? alias, sourceTarget?.port) else { return nil }
        let remote = candidates.filter { $0.sshConfig != nil && $0.wslConfig == nil }
        guard remote.count <= 4 else { return nil }
        var matches = Set<String>()
        for metadata in remote {
            guard !Task.isCancelled else { return nil }
            guard let connection = metadata.sshConfig,
                  let route = await resolve(connection.sshHost, connection.sshPort), route == target else { continue }
            matches.insert(metadata.sessionId)
        }
        return matches.count == 1 ? matches.first : nil
    }

    private struct DesktopSSHConfig: Decodable, Sendable { let sshHost: String; let sshPort: Int? }
    private struct DesktopContextMarker: Decodable, Sendable {
        private enum Keys: String, CodingKey { case distribution }
        init(from decoder: Decoder) throws { _ = try decoder.container(keyedBy: Keys.self) }
    }
    private struct DesktopRemoteSpawn: Decodable, Sendable { let ccrSessionId: String? }
    private struct DesktopSessionMetadata: Decodable, Sendable {
        let sessionId: String
        let cliSessionId: String?
        let sshConfig: DesktopSSHConfig?
        let wslConfig: DesktopContextMarker?
        let bridgeSessionIds: [String]?
        let remoteControlSpawn: DesktopRemoteSpawn?
        var canonicalCLI: String? { cliSessionId.flatMap(UUID.init(uuidString:))?.uuidString.lowercased() }
    }

    /// Cloud IDs of the sessions Desktop runs on this Mac, without their type
    /// prefix: a Project thread bound to one is already followed as a local task.
    public static func cloudSessionIDs(directory: URL, files: any PlatformFileSystem) -> Set<String> {
        Set(desktopMetadata(directories: [directory], files: files).flatMap { ($0.bridgeSessionIds ?? []) + [$0.remoteControlSpawn?.ccrSessionId].compactMap { $0 } }
            .map(ClaudeCloudProjectState.bareID))
    }

    // ID lookups and mirror exclusions need all matches, including older
    // records that could make an otherwise unique mapping ambiguous.
    private static func desktopMetadata(directories: [URL], files: any PlatformFileSystem, limit: Int? = nil,
                                        matchingCLI: String? = nil) -> [DesktopSessionMetadata] {
        struct DesktopConfig: Decodable { let lastKnownAccountUuid: String? }
        let maximumBytes = 2 * 1024 * 1024
        let scan = sessionCache.beginScan()
        var records: [(file: URL, name: String, stamp: PlatformFileMetadata, base: String)] = []
        var inventories: [String: Set<String>] = [:]
        for base in Set(directories.map(\.standardizedFileURL)) {
            guard let data = ClaudeCredentialStore.boundedData(at: base.appendingPathComponent("config.json"), files: files),
                  let config = try? JSONDecoder().decode(DesktopConfig.self, from: data),
                  let account = config.lastKnownAccountUuid, UUID(uuidString: account) != nil else { continue }
            let root = base.appendingPathComponent("claude-code-sessions").appendingPathComponent(account)
            guard files.metadata(root)?.isDirectory == true, let organizations = try? files.entries(in: root) else { continue }
            var complete = true, seen = Set<String>()
            for org in organizations where UUID(uuidString: org.lastPathComponent) != nil {
                guard let directory = files.metadata(org) else { complete = false; continue }
                guard directory.isDirectory else { continue }
                guard let listings = try? files.entries(in: org) else { complete = false; continue }
                for file in listings {
                    guard file.pathExtension == "json", file.lastPathComponent.hasPrefix("local_") else { continue }
                    let name = file.deletingPathExtension().lastPathComponent
                    guard UUID(uuidString: String(name.dropFirst("local_".count))) != nil else { continue }
                    seen.insert(file.path)
                    guard let stamp = files.metadata(file), stamp.isRegularFile, stamp.size <= maximumBytes else { continue }
                    records.append((file, name, stamp, base.path))
                }
            }
            if complete { inventories[base.path] = seen }
        }
        // The inventory includes older paths even when the payload reads are capped.
        sessionCache.prune(keeping: inventories, scan: scan)
        var result: [DesktopSessionMetadata] = []
        for (file, name, stamp, base) in records.sorted(by: { $0.stamp.modified > $1.stamp.modified }) {
            guard let record = sessionCache.value(for: file, signature: stamp, base: base, scan: scan, read: {
                guard let data = try? files.read(file, offset: 0, maximumBytes: maximumBytes + 1),
                      data.count <= maximumBytes else { return nil }
                return try? JSONDecoder().decode(DesktopSessionMetadata.self, from: data)
            }), record.sessionId == name, let cli = record.canonicalCLI, matchingCLI == nil || matchingCLI == cli else { continue }
            result.append(record)
            if result.count == limit { break }
        }
        return result
    }

    /// Discovery and the cloud monitor look at the same session files several
    /// times a minute; an unchanged file (same identity, size and time) is not
    /// read or decoded again.
    private static let sessionCache = SessionMetadataCache()
    private final class SessionMetadataCache: @unchecked Sendable {
        private struct Entry {
            let signature: PlatformFileMetadata
            let value: DesktopSessionMetadata?
            let base: String
            var scan: UInt64
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]
        private var latestScan: UInt64 = 0

        func beginScan() -> UInt64 {
            lock.lock(); defer { lock.unlock() }
            latestScan &+= 1
            return latestScan
        }

        func prune(keeping inventories: [String: Set<String>], scan: UInt64) {
            guard !inventories.isEmpty else { return }
            lock.lock(); defer { lock.unlock() }
            entries = entries.filter { path, entry in
                // An older inventory cannot evict a record a newer pass used.
                guard entry.scan <= scan, let seen = inventories[entry.base] else { return true }
                return seen.contains(path)
            }
        }

        func value(for file: URL, signature: PlatformFileMetadata, base: String, scan: UInt64,
                   read: () -> DesktopSessionMetadata?) -> DesktopSessionMetadata? {
            lock.lock(); defer { lock.unlock() }
            let path = file.path
            if let entry = entries[path], entry.signature == signature {
                if entry.scan < scan { entries[path]?.scan = scan }
                return entry.value
            }
            let value = read()
            // A superseded scan cannot repopulate a slot after a newer inventory pruned it.
            if scan == latestScan, entries[path] != nil || entries.count < 8192 {
                entries[path] = Entry(signature: signature, value: value, base: base, scan: scan)
            }
            return value
        }
    }

}
