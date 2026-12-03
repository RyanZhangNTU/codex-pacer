import Foundation

public struct CodexHookVerificationStore: Sendable {
    private let directory: URL
    private let files: any PlatformFileSystem
    private let storage: any ClaudeHookStorage
    private let maximumBytes = 4 * 1024 * 1024

    public init(home: URL, files: any PlatformFileSystem, storage: any ClaudeHookStorage) {
        directory = home.appendingPathComponent("pacer/codex-hooks", isDirectory: true)
        self.files = files
        self.storage = storage
    }

    private var verified: URL { directory.appendingPathComponent("verified-v1.json") }
    private var capabilities: URL { directory.appendingPathComponent("capabilities-v1.json") }

    public func load() throws -> CodexHookFingerprint? {
        guard let data = try read(verified),
              let fingerprint = try? JSONDecoder().decode(CodexHookFingerprint.self, from: data),
              fingerprint.isValid else { return nil }
        return fingerprint
    }

    public func save(_ fingerprint: CodexHookFingerprint) throws {
        guard fingerprint.isValid else { throw CodexHookUncertainty.unsupportedInput }
        try write(fingerprint, to: verified)
    }

    public func remove() throws {
        try validate(verified)
        if storage.exists(verified) { try storage.remove(verified) }
    }

    private struct Capabilities: Codable {
        struct Entry: Codable {
            let executable: CodexExecutableIdentity
            let supportsCompaction: Bool
        }
        var schemaVersion = 1
        var entries: [Entry] = []

        init() {}
        init?(_ data: Data) {
            guard let decoded = try? JSONDecoder().decode(Self.self, from: data), decoded.schemaVersion == 1,
                  Set(decoded.entries.map(\.executable)).count == decoded.entries.count else { return nil }
            self = decoded
        }
    }

    public func supportsCompaction(for executable: CodexExecutableIdentity) throws -> Bool? {
        guard let data = try read(capabilities), let cache = Capabilities(data) else { return nil }
        return cache.entries.first { $0.executable == executable }?.supportsCompaction
    }

    // Multiple store instances in a host may add different identities to the same file.
    private static let capabilityLock = NSLock()
    public func save(supportsCompaction: Bool, for executable: CodexExecutableIdentity) throws {
        Self.capabilityLock.lock()
        defer { Self.capabilityLock.unlock() }
        var cache = try read(capabilities).flatMap { Capabilities($0) } ?? Capabilities()
        cache.entries.removeAll { $0.executable == executable }
        cache.entries.append(.init(executable: executable, supportsCompaction: supportsCompaction))
        try write(cache, to: capabilities)
    }

    private func validate(_ url: URL) throws {
        try storage.validate(directory.deletingLastPathComponent())
        try storage.validate(directory)
        try storage.validate(url)
        guard !storage.isDirectory(url) else { throw ClaudeHookInstaller.Failure.unsafePath }
    }

    private func read(_ url: URL) throws -> Data? {
        try validate(url)
        guard storage.exists(url) else { return nil }
        do { return try CodexHookBytes.read(url, files: files, maximum: maximumBytes) }
        catch let error as CocoaError where error.code == .fileReadTooLarge { return nil }
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try validate(url)
        if !storage.exists(directory) { try storage.createDirectory(directory, permissions: 0o700) }
        try storage.replace(url, with: data, permissions: 0o600)
    }
}
