import Foundation

public struct CodexHookReport: Sendable {
    public struct Row: Sendable {
        public let key: String
        public let enabled: Bool?
        public let currentHash: String?
        public let trustStatus: String?
    }

    public let scopeFound: Bool
    public let rows: [Row]
    public let errorCount: Int
    public let complete: Bool

    public enum Classification: Equatable, Sendable {
        case running, needsApproval(count: Int), inconclusive, missing
    }

    var reportedSet: CodexHookSet {
        let compaction = Set(CodexHookSet.full.stateKeys).subtracting(CodexHookSet.legacy.stateKeys)
        return rows.contains { compaction.contains($0.key) } ? .full : .legacy
    }

    public func classify(expected: CodexHookSet) -> Classification {
        guard scopeFound, complete else { return .inconclusive }
        let expectedKeys = Set(expected.stateKeys)
        var seen = Set<String>(), pending = 0
        for row in rows {
            guard seen.insert(row.key).inserted, let enabled = row.enabled,
                  let trust = row.trustStatus, ["trusted", "untrusted", "modified"].contains(trust) else { return .inconclusive }
            if expectedKeys.contains(row.key), !enabled || trust != "trusted" { pending += 1 }
        }
        guard expectedKeys.isSubset(of: seen) else { return errorCount == 0 ? .missing : .inconclusive }
        return pending == 0 ? .running : .needsApproval(count: pending)
    }
}

extension CodexClient {
    static func decodeHookReport(_ bytes: Data, home: URL, paths: CodexHookPathRule) throws -> CodexHookReport {
        let root = try JSONFieldView.document(bytes).fields(["data", "nextCursor", "truncated"])
        guard let scopes = root["data"], scopes.isArray else { throw CodexClientError.invalidResponse }
        var found = false, errors = 0, rows = [CodexHookReport.Row]()
        var complete = root["nextCursor"]?.isNull != false && root["truncated"]?.boolean() != true
        for entry in try scopes.elements(maximumCount: 128) {
            let scope = try entry.fields(["cwd", "hooks", "errors", "truncated"])
            guard let cwd = scope["cwd"]?.string(limit: 32768) else { complete = false; continue }
            guard paths.matches(cwd, home) else { continue }
            if found || scope["truncated"]?.boolean() == true { complete = false }
            found = true
            guard let issues = scope["errors"], issues.isArray, let hooks = scope["hooks"], hooks.isArray else {
                complete = false
                continue
            }
            errors += try issues.countElements()
            for hook in try hooks.elements(maximumCount: 512) {
                let row = try hook.fields(["pluginId", "key", "enabled", "currentHash", "trustStatus"])
                let key = row["key"]?.string(limit: 4096)
                guard row["pluginId"]?.string() == CodexHookPlugin.id else {
                    if row["pluginId"] == nil || key?.hasPrefix(CodexHookPlugin.id + ":") == true { complete = false }
                    continue
                }
                guard let key, !key.isEmpty, row["currentHash"]?.isString == true else { complete = false; continue }
                rows.append(.init(key: key, enabled: row["enabled"]?.boolean(), currentHash: row["currentHash"]?.string(),
                                  trustStatus: row["trustStatus"]?.string()))
            }
        }
        return .init(scopeFound: found, rows: rows, errorCount: errors, complete: complete)
    }
}

enum CodexHookRequest: Sendable {
    case configRead, marketplaceAdd(URL), pluginInstall(URL), pluginUninstall, marketplaceRemove, hooksList(URL)

    var stage: CodexHookFailure.Stage {
        switch self {
        case .configRead: .configRead
        case .marketplaceAdd: .marketplaceAdd
        case .pluginInstall: .pluginInstall
        case .pluginUninstall: .pluginUninstall
        case .marketplaceRemove: .marketplaceRemove
        case .hooksList: .hooksList
        }
    }
}

protocol CodexHookRPC: Sendable {
    func hookRequest(_ operation: CodexHookRequest) async throws -> Data
    func probeHookCapability() async -> Bool?
    func closeHookClient() async
}

extension CodexClient: CodexHookRPC {
    func closeHookClient() async { await shutdown() }
}
