import Foundation

public struct CodexHookTarget: Hashable, Sendable {
    public let home: URL
    public let enabled: Bool
    public let customExecutable: String

    public init(home: URL, enabled: Bool, customExecutable: String = "") {
        self.home = URL(fileURLWithPath: home.standardizedFileURL.path, isDirectory: true)
        self.enabled = enabled
        self.customExecutable = customExecutable
    }
}

public enum CodexHookTrigger: Sendable {
    case startup, targetChanged, clock, scheduledRetry, settingsOpened, filesChanged, trustFileChanged, retry, update, codexLaunched, wake
}

public struct CodexHookUpdate: Equatable, Sendable {
    public let target: CodexHookTarget
    public let revision: UInt64
    public let status: CodexHookStatus
    public let hookCount: Int
    public let updateAvailable: Bool
}

public struct CodexHookFailure: Codable, Equatable, Sendable {
    public enum Stage: String, Codable, Sendable {
        case initialize, schemaProbe, configRead, marketplaceAdd, pluginInstall, pluginUninstall, marketplaceRemove, hooksList, localVerify

        var method: Method {
            switch self {
            case .initialize: .initialize
            case .configRead: .configRead
            case .marketplaceAdd: .marketplaceAdd
            case .pluginInstall: .pluginInstall
            case .pluginUninstall: .pluginUninstall
            case .marketplaceRemove: .marketplaceRemove
            case .hooksList: .hooksList
            case .schemaProbe, .localVerify: .none
            }
        }
    }

    public enum Category: String, Error, Codable, Sendable {
        case timeout, network, disconnected, server, invalidResponse, scopeErrors, ownership, storage, missing, unavailable
    }

    public enum Method: String, Codable, Sendable {
        case none, initialize
        case configRead = "config/read", marketplaceAdd = "marketplace/add", marketplaceRemove = "marketplace/remove"
        case pluginInstall = "plugin/install", pluginUninstall = "plugin/uninstall", hooksList = "hooks/list"
    }

    public enum Code: Int, Codable, Sendable {
        case methodNotFound = -32601, internalError = -32603, invalidRequest = -32600, invalidParams = -32602
        case parseError = -32700, serverError = -32000, other = 0

        public init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            self = (try? value.decode(Int.self)).flatMap(Self.init(rawValue:)) ?? .other
        }

        public func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            if self == .other { try value.encode("other") } else { try value.encode(rawValue) }
        }
    }

    public let stage: Stage
    public let category: Category
    public let method: Method
    public let code: Code
    public let elapsedMs: Int
    public let attempt: Int

    init(stage: Stage, error: Error, elapsed: TimeInterval, attempt: Int) {
        var stage = stage
        var category = (error as? Category) ?? .invalidResponse
        var code = Code.other
        if let rpc = error as? CodexClientError {
            switch rpc {
            case .missingExecutable, .executableNotFound, .launchFailed:
                stage = .initialize
                category = .unavailable
            case .timeout(let method, _):
                if method == "initialize" { stage = .initialize }
                category = .timeout
            case .server(let method, let number, _):
                if method == "initialize" { stage = .initialize }
                code = number.flatMap(Code.init(rawValue:)) ?? .other
                category = rpc.isNetworkFailure ? .network : .server
            case .invalidReply(let method, _):
                if method == "initialize" { stage = .initialize }
            default:
                if rpc.isTransient { category = .disconnected }
            }
        }
        self.stage = stage
        self.category = category
        self.method = stage.method
        self.code = code
        self.elapsedMs = Int(max(0, elapsed) * 1000)
        self.attempt = min(3, max(1, attempt))
    }

    var confirmedStatus: CodexHookStatus? {
        switch (stage, category, code) {
        case (.hooksList, .server, .methodNotFound), (.pluginInstall, .server, .methodNotFound),
             (.pluginUninstall, .server, .methodNotFound), (.marketplaceRemove, .server, .methodNotFound),
             (.marketplaceAdd, .server, .methodNotFound): .needsCodexUpdate
        case (.pluginInstall, .server, _), (.localVerify, .ownership, _), (.localVerify, .storage, _),
             (.hooksList, .missing, _): .installFailed
        default: nil
        }
    }
}

public enum CodexHookOutcome: Equatable, Sendable {
    case confirmed(CodexHookStatus, set: CodexHookSet?, supportsCompaction: Bool?)
    case removed
    case inconclusive(CodexHookFailure)
    case cancelled
}

public struct CodexHookTrustFileStamp: Equatable, Sendable {
    public let modified: Date
    public let size: UInt64

    public init(modified: Date, size: UInt64) {
        self.modified = modified
        self.size = size
    }
}

public protocol CodexHookPlatform: Sendable {
    var files: any CodexHookInspectionFiles { get }
    var paths: CodexHookPathRule { get }
    var storage: any ClaudeHookStorage { get }
    var launcher: any CodexHookLauncher { get }
    var executables: any ExecutablePlatform { get }
    func executable(for target: CodexHookTarget) -> URL?
    func prepareForRepair(home: URL) async throws
    func hostFacts(home: URL) -> CodexHookHostFacts?
    func makeClient(home: URL, executable: URL, timeout: TimeInterval) -> CodexClient
    func trustFileStamp(home: URL) -> CodexHookTrustFileStamp?
    func record(_ failure: CodexHookFailure)
}

public extension CodexHookPlatform {
    func prepareForRepair(home: URL) async throws {}

    func trustFileStamp(home: URL) -> CodexHookTrustFileStamp? {
        files.metadata(CodexHookTrustWatch.trustFile(home: home)).map { .init(modified: $0.modified, size: $0.size) }
    }
}
