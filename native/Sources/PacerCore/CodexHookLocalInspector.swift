import Foundation

public enum CodexHookRepairReason: Error, Equatable, Sendable {
    case missingCache, missingLauncher, missingRuntime, missingProgram
}

public enum CodexHookVerificationReason: Error, Equatable, Sendable {
    case trustIncomplete, fingerprintChanged, notYetVerified
}

public enum CodexHookUncertainty: Error, Equatable, Sendable {
    case unsupportedConfig, unreadableInput, unsupportedInput
}

public enum CodexHookLocalCheck: Equatable, Sendable {
    case verified(CodexHookFingerprint)
    case needsRepair(CodexHookRepairReason)
    case needsVerification(CodexHookVerificationReason)
    case cannotConfirm(CodexHookUncertainty)
}

public protocol CodexHookInspectionFiles: PlatformFileSystem {
    /// Return up to limit distinct immediate names, including hidden entries. A shorter
    /// result means enumeration finished. Throw fileReadNoSuchFile only for confirmed absence.
    func namesIncludingHidden(in directory: URL, limit: Int) throws -> Set<String>
}

public struct CodexHookHostFacts: Sendable {
    /// A nil digest means the host confirmed the file is missing. If the host cannot
    /// read a file, the runtime status or the policy snapshot, pass nil for the whole snapshot.
    public let launcherSHA256: String?
    public let runtimeAvailable: Bool
    public let programSHA256: String?
    public let policySnapshot: Data

    public init(launcherSHA256: String?, runtimeAvailable: Bool, programSHA256: String?, policySnapshot: Data) {
        self.launcherSHA256 = launcherSHA256
        self.runtimeAvailable = runtimeAvailable
        self.programSHA256 = programSHA256
        self.policySnapshot = policySnapshot
    }
}

public enum CodexHookPathRule: Sendable {
    case macOS, windows

    public func matches(_ source: String, _ expected: URL) -> Bool {
        guard expected.isFileURL, !source.contains("\0") else { return false }
        switch self {
        case .macOS:
            guard source.hasPrefix("/") else { return false }
            return URL(fileURLWithPath: source, isDirectory: true).standardizedFileURL.path.utf8
                .elementsEqual(expected.standardizedFileURL.path.utf8)
        case .windows:
            var spelling = source.replacingOccurrences(of: "/", with: "\\")
            if spelling.hasPrefix(#"\\?\"#) { spelling.removeFirst(4) }
            guard spelling.dropFirst().hasPrefix(#":\"#),
                  let actual = CodexHookSpool.windowsComponents(spelling),
                  let wanted = CodexHookSpool.windowsComponents(expected.path),
                  actual.first?.count == 2, wanted.first?.count == 2, actual.count == wanted.count else { return false }
            return zip(actual, wanted).allSatisfy { left, right in
                left.utf16.count == right.utf16.count && left.compare(right, options: [.literal, .caseInsensitive]) == .orderedSame
            }
        }
    }
}

public struct CodexHookLocalInspector: Sendable {
    private let files: any CodexHookInspectionFiles
    private let paths: CodexHookPathRule

    public init(files: any CodexHookInspectionFiles, paths: CodexHookPathRule) {
        self.files = files
        self.paths = paths
    }

    public func check(home: URL, executable: CodexExecutableIdentity?, hookSet: CodexHookSet,
                      stored: CodexHookFingerprint?, host: CodexHookHostFacts?) -> CodexHookLocalCheck {
        do {
            let current = try fingerprint(home: home, executable: executable, hookSet: hookSet, host: host)
            guard let stored else { return .needsVerification(.notYetVerified) }
            return current == stored ? .verified(current) : .needsVerification(.fingerprintChanged)
        } catch let reason as CodexHookRepairReason { return .needsRepair(reason) }
        catch let reason as CodexHookVerificationReason { return .needsVerification(reason) }
        catch let reason as CodexHookUncertainty { return .cannotConfirm(reason) }
        catch { return .cannotConfirm(.unreadableInput) }
    }

    /// Capture the candidate a successful hooks/list can attest. Capturing it writes nothing.
    public func fingerprint(home: URL, executable: CodexExecutableIdentity?, hookSet: CodexHookSet,
                            host: CodexHookHostFacts?) throws -> CodexHookFingerprint {
        guard let executable, let host else { throw CodexHookUncertainty.unreadableInput }
        let layout = CodexHookPlugin.Layout(home: home)
        let config = try CodexHookConfigReader.read(home: home, files: files).get()
        guard let launcher = host.launcherSHA256?.lowercased() else { throw CodexHookRepairReason.missingLauncher }
        guard host.runtimeAvailable else { throw CodexHookRepairReason.missingRuntime }
        guard let program = host.programSHA256?.lowercased() else { throw CodexHookRepairReason.missingProgram }
        guard CodexHookFingerprint.isDigest(launcher), CodexHookFingerprint.isDigest(program),
              !executable.normalizedPath.isEmpty else { throw CodexHookUncertainty.unsupportedInput }

        let cache = try cachedFiles(home: home, layout: layout)
        guard config.pluginEnabled == true, config.hooks != false, config.plugins != false,
              config.sourceType == "local", let source = config.source, paths.matches(source, layout.root) else {
            throw CodexHookVerificationReason.fingerprintChanged
        }
        for key in hookSet.stateKeys {
            guard let entry = config.trust[key], entry.trustedHash != nil, entry.trustedContentHash != nil,
                  entry.enabled != false else { throw CodexHookVerificationReason.trustIncomplete }
        }

        for dir in [home.appendingPathComponent("pacer", isDirectory: true), layout.root.deletingLastPathComponent()] + layout.directories {
            try requireDirectory(dir)
        }
        guard try read(layout.owner) == CodexHookPlugin.ownerMarker else { throw CodexHookVerificationReason.fingerprintChanged }
        let index = try read(layout.marketplace)
        let manifest = try read(layout.manifest)
        guard try validIndex(index), try validManifest(manifest), try validManifest(cache.manifest) else {
            throw CodexHookVerificationReason.fingerprintChanged
        }
        let hooks = try read(layout.hooks)
        guard hooks == cache.hooks else { throw CodexHookVerificationReason.fingerprintChanged }
        let installed: CodexHookSet
        do { installed = try CodexHookSet(installed: hooks) }
        catch { throw CodexHookUncertainty.unsupportedInput }
        guard hookSet == installed else { throw CodexHookVerificationReason.fingerprintChanged }

        let digest: (Data) -> String = ClaudeQuotaDecoder.digest
        return CodexHookFingerprint(schemaVersion: CodexHookFingerprint.currentSchemaVersion, executable: executable,
                                    pluginVersion: CodexHookPlugin.version, hookSet: hookSet, configSHA256: config.digest,
                                    policySHA256: digest(host.policySnapshot),
                                    marketplaceSHA256: CompletionDismissalStore.digest([digest(index), digest(manifest), digest(hooks)]),
                                    cachedManifestSHA256: digest(cache.manifest), cachedHooksSHA256: digest(cache.hooks),
                                    cacheListingSHA256: cache.listing, launcherSHA256: launcher, programSHA256: program)
    }

    private func requireDirectory(_ url: URL) throws {
        guard files.metadata(url)?.isDirectory == true else { throw CodexHookUncertainty.unreadableInput }
    }

    private func read(_ url: URL) throws -> Data {
        try CodexHookBytes.read(url, files: files, maximum: 4 * 1024 * 1024)
    }

    private func validIndex(_ data: Data) throws -> Bool {
        struct Index: Decodable {
            struct Plugin: Decodable {
                struct Source: Decodable { let source: String, path: String }
                let name: String, source: Source
            }
            let name: String, plugins: [Plugin]
        }
        guard let index = try? JSONDecoder().decode(Index.self, from: data) else { throw CodexHookUncertainty.unsupportedInput }
        let matches = index.plugins.filter { $0.name == CodexHookPlugin.plugin }
        return index.name == CodexHookPlugin.market && matches.count == 1 &&
            matches[0].source.source == "local" && matches[0].source.path == "./plugins/" + CodexHookPlugin.plugin
    }

    private func validManifest(_ data: Data) throws -> Bool {
        struct Manifest: Decodable { let name: String, version: String, hooks: String }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { throw CodexHookUncertainty.unsupportedInput }
        return manifest.name == CodexHookPlugin.plugin && manifest.version == CodexHookPlugin.version && manifest.hooks == "./hooks/hooks.json"
    }

    private func cacheNames(in directory: URL, limit: Int) throws -> Set<String> {
        do { return try files.namesIncludingHidden(in: directory, limit: limit) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            throw CodexHookRepairReason.missingCache
        }
    }

    private func requireCacheDirectory(_ directory: URL) throws {
        guard let metadata = files.metadata(directory) else {
            // The metadata port also returns nil for access errors. Only the throwing
            // listing can distinguish a missing cache from one the host cannot read.
            _ = try cacheNames(in: directory, limit: 1)
            throw CodexHookUncertainty.unreadableInput
        }
        guard metadata.isDirectory else { throw CodexHookUncertainty.unsupportedInput }
    }

    private func requireNames(_ expected: Set<String>, in directory: URL) throws {
        try requireCacheDirectory(directory)
        let names = try cacheNames(in: directory, limit: expected.count + 1)
        guard names.isSubset(of: expected) else { throw CodexHookVerificationReason.fingerprintChanged }
        guard names == expected else { throw CodexHookRepairReason.missingCache }
    }

    private func cachedFiles(home: URL, layout: CodexHookPlugin.Layout) throws -> (manifest: Data, hooks: Data, listing: String) {
        let hookDir = layout.cachedHooks.deletingLastPathComponent()
        let version = hookDir.deletingLastPathComponent()
        let versions = version.deletingLastPathComponent()
        let manifestDir = version.appendingPathComponent(".codex-plugin", isDirectory: true)
        var ancestor = home
        for component in ["plugins", "cache", CodexHookPlugin.market] {
            ancestor.appendPathComponent(component, isDirectory: true)
            try requireCacheDirectory(ancestor)
        }
        try requireNames([CodexHookPlugin.version], in: versions)
        try requireNames([".codex-plugin", "hooks"], in: version)
        try requireNames(["plugin.json"], in: manifestDir)
        try requireNames(["hooks.json"], in: hookDir)
        let manifest = try read(manifestDir.appendingPathComponent("plugin.json"))
        let hooks = try read(layout.cachedHooks)
        let listing = CompletionDismissalStore.digest([
            CodexHookPlugin.version, ".codex-plugin/", ".codex-plugin/plugin.json", String(manifest.count),
            "hooks/", "hooks/hooks.json", String(hooks.count)
        ])
        return (manifest, hooks, listing)
    }
}
