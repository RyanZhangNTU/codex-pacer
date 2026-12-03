import Foundation

extension CodexHookSet {
    public var stateKeys: [String] {
        events.map { event in
            var label = ""
            for letter in event.rawValue {
                if letter.isUppercase && !label.isEmpty { label.append("_") }
                label += letter.lowercased()
            }
            return "\(CodexHookPlugin.id):hooks/hooks.json:\(label):0:0"
        }
    }
}

public struct CodexExecutableIdentity: Codable, Hashable, Sendable {
    public let normalizedPath: String
    public let size: UInt64
    /// 100-nanosecond ticks since the Unix epoch, at the precision of the file port.
    public let modifiedTicks: Int64
    public let fileIdentity: String?
    public let version: String?

    public init(normalizedPath: String, size: UInt64, modifiedTicks: Int64, fileIdentity: String?, version: String?) {
        self.normalizedPath = normalizedPath
        self.size = size
        self.modifiedTicks = modifiedTicks
        self.fileIdentity = fileIdentity
        self.version = version
    }

    public static func read(_ url: URL, files: any PlatformFileSystem, platform: any ExecutablePlatform) -> Self? {
        guard let info = files.metadata(url, followingSymbolicLinks: true), info.isRegularFile else { return nil }
        // Convert the fractional second before adding the Unix epoch offset, which
        // otherwise rounds distinct Date values to the same tick on modern files.
        let interval = info.modified.timeIntervalSinceReferenceDate
        let seconds = interval.rounded(.down)
        guard let whole = Int64(exactly: (seconds + Date.timeIntervalBetween1970AndReferenceDate) * 10_000_000),
              let fraction = Int64(exactly: ((interval - seconds) * 10_000_000).rounded()) else { return nil }
        let (ticks, overflow) = whole.addingReportingOverflow(fraction)
        let path = platform.executableIdentity(url)
        guard !overflow, !path.isEmpty else { return nil }
        return Self(normalizedPath: path, size: info.size, modifiedTicks: ticks,
                    fileIdentity: info.identity.isEmpty ? nil : info.identity, version: nil)
    }
}

public struct CodexHookFingerprint: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public let schemaVersion: Int
    public let executable: CodexExecutableIdentity
    public let pluginVersion: String
    public let hookSet: CodexHookSet
    public let configSHA256: String
    public let policySHA256: String
    public let marketplaceSHA256: String
    public let cachedManifestSHA256: String
    public let cachedHooksSHA256: String
    public let cacheListingSHA256: String
    public let launcherSHA256: String
    public let programSHA256: String

    static func isDigest(_ string: String) -> Bool {
        string.utf8.count == 64 && string.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    var isValid: Bool {
        schemaVersion == Self.currentSchemaVersion && !executable.normalizedPath.isEmpty && !pluginVersion.isEmpty &&
        [configSHA256, policySHA256, marketplaceSHA256, cachedManifestSHA256, cachedHooksSHA256,
         cacheListingSHA256, launcherSHA256, programSHA256].allSatisfy(Self.isDigest)
    }
}

enum CodexHookBytes {
    static func read(_ url: URL, files: any PlatformFileSystem, maximum: Int) throws -> Data {
        guard let info = files.metadata(url), info.isRegularFile else { throw CocoaError(.fileReadUnknown) }
        guard info.size <= UInt64(maximum) else { throw CocoaError(.fileReadTooLarge) }
        let data = try files.read(url, offset: 0, maximumBytes: Int(info.size) + 1)
        guard data.count == Int(info.size), files.metadata(url) == info else { throw CocoaError(.fileReadUnknown) }
        return data
    }
}
