import Foundation

public struct CodexHookConfig: Equatable, Sendable {
    public struct Trust: Equatable, Sendable {
        public fileprivate(set) var trustedHash: String?
        public fileprivate(set) var trustedContentHash: String?
        public fileprivate(set) var enabled: Bool?
    }

    public fileprivate(set) var hooks: Bool?
    public fileprivate(set) var plugins: Bool?
    public fileprivate(set) var pluginEnabled: Bool?
    public fileprivate(set) var sourceType: String?
    public fileprivate(set) var source: String?
    public fileprivate(set) var autoUpdate: Bool?
    public fileprivate(set) var trust: [String: Trust] = [:]

    var digest: String {
        func flag(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? "-" }
        func string(_ value: String?) -> String { value.map { "+" + $0 } ?? "-" }
        var fields = [flag(hooks), flag(plugins), flag(pluginEnabled), string(sourceType), string(source), flag(autoUpdate)]
        for key in trust.keys.sorted() {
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
        case "features":
            if path.count == 1 { return .features }
            guard path[1] != "hooks", path[1] != "plugins" else { throw CodexHookUncertainty.unsupportedConfig }
        case "plugins", "marketplaces":
            if path.count == 1 { return .ancestor }
            let plugin = path[0] == "plugins"
            if path[1] == (plugin ? CodexHookPlugin.id : CodexHookPlugin.market) {
                guard path.count == 2 else { throw CodexHookUncertainty.unsupportedConfig }
                return plugin ? .plugin : .marketplace
            }
        case "hooks":
            if path.count == 1 || path == ["hooks", "state"] { return .ancestor }
            if path[1] == "state", path.count >= 3 {
                let key = path[2]
                if key == CodexHookPlugin.id || key.hasPrefix(CodexHookPlugin.id + ":") {
                    guard path.count == 3, keys.contains(key) else { throw CodexHookUncertainty.unsupportedConfig }
                    return .trust(key)
                }
            }
        default: break
        }
        return .unrelated
    }
}

private struct Parser {
    var tokens: CodexHookTOML
    var config = CodexHookConfig()
    var table = Table.unrelated
    var path: [String] = []
    var definedTables: Set<[String]> = []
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
                table = try Table.scope(path)
                if table != .unrelated {
                    guard !array, definedTables.insert(path).inserted else { throw CodexHookUncertainty.unsupportedConfig }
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
            // Assigning an ancestor seals it, even when the value is an empty inline table.
            if path.isEmpty || table == .ancestor {
                guard try Table.scope(path + [key]) == .unrelated else { throw invalid }
            }
            if table == .ancestor, keys.count == 1, !definedFields.insert(key).inserted { throw invalid }
        case .features:
            guard keys.count == 1, definedFields.insert(key).inserted else { throw invalid }
            if key == "hooks" { config.hooks = try value.boolean() }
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
