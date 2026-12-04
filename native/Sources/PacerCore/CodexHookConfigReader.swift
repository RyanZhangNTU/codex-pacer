import Foundation

public struct CodexHookConfig: Equatable, Sendable {
    public struct Trust: Equatable, Sendable {
        public fileprivate(set) var trustedHash: String?
        public fileprivate(set) var trustedContentHash: String?
        public fileprivate(set) var enabled: Bool?
    }

    public fileprivate(set) var hooks: Bool?
    public fileprivate(set) var plugins: Bool?
    var hasPlugin = false
    var hasMarketplace = false
    public fileprivate(set) var pluginEnabled: Bool?
    public fileprivate(set) var sourceType: String?
    public fileprivate(set) var source: String?
    public fileprivate(set) var autoUpdate: Bool?
    public fileprivate(set) var trust: [String: Trust] = [:]

    func digest(for set: CodexHookSet) -> String {
        func flag(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? "-" }
        func string(_ value: String?) -> String { value.map { "+" + $0 } ?? "-" }
        var fields = [flag(hooks), flag(plugins), flag(pluginEnabled), string(sourceType), string(source), flag(autoUpdate)]
        for key in set.stateKeys.sorted() {
            guard let entry = trust[key] else { continue }
            fields += [key, string(entry.trustedHash), string(entry.trustedContentHash), flag(entry.enabled)]
        }
        return CompletionDismissalStore.digest(fields)
    }
}

public enum CodexHookConfigReader {
    public static let maximumBytes = 4 * 1024 * 1024

    public static func read(home: URL, files: any PlatformFileSystem) -> Result<CodexHookConfig, CodexHookUncertainty> {
        do {
            return parse(try CodexHookBytes.read(home.appendingPathComponent("config.toml"), files: files, maximum: maximumBytes))
        } catch let error as CocoaError where error.code == .fileReadTooLarge {
            return .failure(.unsupportedConfig)
        } catch {
            return .failure(.unreadableInput)
        }
    }

    public static func parse(_ data: Data) -> Result<CodexHookConfig, CodexHookUncertainty> {
        guard data.count <= maximumBytes, let text = String(data: data, encoding: .utf8) else { return .failure(.unsupportedConfig) }
        var parser = Parser(text)
        do { return .success(try parser.parse()) }
        catch { return .failure(.unsupportedConfig) }
    }
}

private enum Table: Equatable {
    case unrelated, ancestor, features, plugin, marketplace, trust(String)

    private static let keys = Set(CodexHookSet.full.stateKeys)

    static func scope(_ path: [String]) throws -> Self {
        switch path.first {
        case "profile": throw CodexHookUncertainty.unsupportedConfig
        case "features":
            if path.count == 1 { return .features }
            guard !["hooks", "codex_hooks", "plugins"].contains(path[1]) else { throw CodexHookUncertainty.unsupportedConfig }
        case "plugins", "marketplaces":
            if path.count == 1 { return .ancestor }
            let plugin = path[0] == "plugins"
            let name = plugin ? CodexHookPlugin.id : CodexHookPlugin.market
            if path[1].trimmingCharacters(in: .whitespacesAndNewlines) == name {
                guard path[1] == name, path.count == 2 else { throw CodexHookUncertainty.unsupportedConfig }
                return plugin ? .plugin : .marketplace
            }
        case "hooks":
            if path.count == 1 || path == ["hooks", "state"] { return .ancestor }
            if path[1] == "state", path.count >= 3 {
                let key = path[2]
                let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed == CodexHookPlugin.id || trimmed.hasPrefix(CodexHookPlugin.id + ":") {
                    guard path.count == 3, keys.contains(key) else { throw CodexHookUncertainty.unsupportedConfig }
                    return .trust(key)
                }
            }
        default: break
        }
        return .unrelated
    }
}

/// Explicit table headers are unique within their enclosing array element.
private final class TableHeaders {
    private enum Kind { case implicit, table, array }
    private var kind = Kind.implicit
    private var children: [String: TableHeaders] = [:]

    func declare(_ path: [String], array: Bool) throws {
        var node = self
        for component in path {
            if let child = node.children[component] { node = child }
            else {
                let child = TableHeaders()
                node.children[component] = child
                node = child
            }
        }
        if array, node.kind == .array {
            node.children.removeAll()
            return
        }
        guard node.kind == .implicit, !array || node.children.isEmpty else { throw CodexHookUncertainty.unsupportedConfig }
        node.kind = array ? .array : .table
    }
}

private struct Parser {
    var tokens: CodexHookTOML
    var config = CodexHookConfig()
    var table = Table.unrelated
    var path: [String] = []
    let headers = TableHeaders()
    var definedFields: Set<String> = []

    init(_ text: String) { tokens = CodexHookTOML(text) }

    mutating func parse() throws -> CodexHookConfig {
        try tokens.skipLayout()
        while !tokens.atEnd {
            if tokens.take("[") {
                let array = tokens.take("[")
                path = try tokens.keyPath()
                try tokens.require("]")
                if array { try tokens.require("]") }
                try headers.declare(path, array: array)
                table = try Table.scope(path)
                if table == .plugin { config.hasPlugin = true }
                if table == .marketplace { config.hasMarketplace = true }
                if table != .unrelated {
                    guard !array else { throw CodexHookUncertainty.unsupportedConfig }
                    if case .trust(let key) = table { config.trust[key] = .init() }
                }
                definedFields.removeAll(keepingCapacity: true)
            } else {
                let keys = try tokens.keyPath()
                try tokens.require("=")
                tokens.spaces()
                let value = try tokens.value()
                try assign(keys, value: value)
            }
            try tokens.endStatement()
            try tokens.skipLayout()
        }
        return config
    }

    private mutating func assign(_ keys: [String], value: CodexHookTOML.Value) throws {
        let invalid = CodexHookUncertainty.unsupportedConfig
        let key = keys[0]
        switch table {
        case .unrelated, .ancestor:
            // The full dotted path decides: a key that reaches a projected table, or
            // assigns an ancestor (even an empty inline table), seals it and is rejected.
            guard try Table.scope(path + keys) == .unrelated else { throw invalid }
            if table == .ancestor, keys.count == 1, !definedFields.insert(key).inserted { throw invalid }
        case .features:
            // Other features may use dotted keys; only the hook and plugin switches are projected.
            if keys.count > 1 {
                guard try Table.scope(path + keys) == .unrelated else { throw invalid }
                return
            }
            guard definedFields.insert(key).inserted else { throw invalid }
            if key == "hooks" || key == "codex_hooks" {
                let enabled = try value.boolean()
                guard config.hooks == nil || config.hooks == enabled else { throw invalid }
                config.hooks = enabled
            }
            if key == "plugins" { config.plugins = try value.boolean() }
        case .plugin, .marketplace, .trust:
            guard keys.count == 1, definedFields.insert(key).inserted else { throw invalid }
            switch (table, key) {
            case (.plugin, "enabled"): config.pluginEnabled = try value.boolean()
            case (.marketplace, "source_type"): config.sourceType = try value.string()
            case (.marketplace, "source"): config.source = try value.string()
            case (.marketplace, "auto_update"): config.autoUpdate = try value.boolean()
            case (.trust(let name), "trusted_hash"): config.trust[name]?.trustedHash = try value.nonemptyString()
            case (.trust(let name), "trusted_content_hash"): config.trust[name]?.trustedContentHash = try value.nonemptyString()
            case (.trust(let name), "enabled"): config.trust[name]?.enabled = try value.boolean()
            default: throw invalid
            }
        }
    }
}
