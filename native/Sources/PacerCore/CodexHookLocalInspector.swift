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
    /// Check execute permission on macOS and the launcher's referenced Python executable on Windows.
    public let launcherUsable: Bool
    public let runtimeAvailable: Bool
    public let programSHA256: String?
    public let programCurrent: Bool
    public let policySnapshot: Data

    public init(launcherSHA256: String?, launcherUsable: Bool, runtimeAvailable: Bool, programSHA256: String?, policySnapshot: Data, programCurrent: Bool = true) {
        self.launcherSHA256 = launcherSHA256
        self.launcherUsable = launcherUsable
        self.runtimeAvailable = runtimeAvailable
        self.programSHA256 = programSHA256
        self.programCurrent = programCurrent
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
        capture(home: home, executable: executable, expected: hookSet, stored: stored, host: host).check
    }

    public func fingerprint(home: URL, executable: CodexExecutableIdentity?, hookSet: CodexHookSet,
                            host: CodexHookHostFacts?) throws -> CodexHookFingerprint {
        let snapshot = capture(home: home, executable: executable, expected: hookSet, stored: nil, host: host)
        if let candidate = snapshot.candidate { return candidate }
        switch snapshot.check {
        case .needsRepair(let reason): throw reason
        case .needsVerification(let reason): throw reason
        case .cannotConfirm(let reason): throw reason
        case .verified: throw CodexHookUncertainty.unreadableInput
        }
    }

    /// Read the same inputs for approved, pending and damaged installations. Even when
    /// one fact prevents verification, a change to another must wake the coordinator.
    func capture(home: URL, executable: CodexExecutableIdentity?, expected: CodexHookSet? = nil,
                 stored: CodexHookFingerprint?, host: CodexHookHostFacts?) -> CodexHookLocalSnapshot {
        let layout = CodexHookPlugin.Layout(home: home)
        let digest: (Data) -> String = ClaudeQuotaDecoder.digest
        let configURL = home.appendingPathComponent("config.toml")
        let configResult: Result<CodexHookConfig, CodexHookUncertainty>
        var fields = [String]()
        do {
            let bytes = try read(configURL)
            configResult = CodexHookConfigReader.parse(bytes)
            if case .failure = configResult { fields.append(digest(bytes)) }
        } catch let error as CocoaError where error.code == .fileReadTooLarge {
            configResult = .failure(.unsupportedConfig)
        } catch {
            // metadata alone cannot distinguish a missing first-run config from access denied.
            if files.metadata(configURL) == nil,
               let names = try? files.namesIncludingHidden(in: home, limit: 4096),
               names.count < 4096, !names.contains(where: { $0.caseInsensitiveCompare("config.toml") == .orderedSame }) {
                configResult = .success(CodexHookConfig())
                fields.append("no-config")
            } else { configResult = .failure(.unreadableInput) }
        }

        let directories = [home.appendingPathComponent("pacer", isDirectory: true),
                           layout.root.deletingLastPathComponent()] + layout.directories
        let validDirectories = directories.map { files.metadata($0)?.isDirectory == true }
        fields += validDirectories.map { $0 ? "directory" : "-" }
        let safeDirectories = Set(zip(directories, validDirectories).compactMap { $0.1 ? $0.0.standardizedFileURL.path : nil })
        func sourceFile(_ file: URL) -> Data? {
            var parent = file.deletingLastPathComponent()
            while parent.path != home.path {
                guard safeDirectories.contains(parent.standardizedFileURL.path) else { return nil }
                let next = parent.deletingLastPathComponent()
                guard next.path != parent.path else { return nil }
                parent = next
            }
            return try? read(file)
        }
        let ownerBytes = sourceFile(layout.owner), indexBytes = sourceFile(layout.marketplace)
        let manifestBytes = sourceFile(layout.manifest), hookBytes = sourceFile(layout.hooks)
        fields += [ownerBytes, indexBytes, manifestBytes, hookBytes].map { $0.map(digest) ?? "-" }
        let cachePathValid = layout.cacheDirectories.dropLast().allSatisfy { files.metadata($0)?.isDirectory == true }
        fields.append(String(cachePathValid))
        let cachedHooks = cachePathValid ? try? read(layout.cachedHooks) : nil
        let installed = cachedHooks.map { (try? CodexHookSet(installed: $0)) ?? .legacy }
        let set = expected ?? installed ?? .legacy
        let cache = Result { try cachedFiles(home: home, layout: layout, hooks: cachedHooks, facts: &fields) }
        fields += [cachedHooks.map(digest) ?? "-", set.rawValue, executable?.normalizedPath ?? "-",
                   String(executable?.size ?? 0), String(executable?.modifiedTicks ?? 0), executable?.fileIdentity ?? "-",
                   executable?.version ?? "-", host?.launcherSHA256 ?? "-", host?.programSHA256 ?? "-",
                   host.map { digest($0.policySnapshot) } ?? "-", host.map { String($0.runtimeAvailable) } ?? "-"]
        let config = try? configResult.get()
        let configDigest = config?.digest(for: set) ?? "-"
        let ownsMarket = config?.sourceType == "local" && config?.source.map { paths.matches($0, layout.root) } == true
        let cacheState: CodexHookCacheState
        switch cache {
        case .success(let cached):
            cacheState = cached.manifest == manifestBytes && cached.hooks == hookBytes ? .current : .stale
        case .failure(is CodexHookRepairReason): cacheState = .missing
        case .failure(is CodexHookVerificationReason): cacheState = .stale
        default: cacheState = .unknown
        }
        let candidate: CodexHookFingerprint?
        let check: CodexHookLocalCheck
        do {
            guard let host else { throw CodexHookUncertainty.unreadableInput }
            guard host.launcherUsable, let launcher = host.launcherSHA256?.lowercased() else { throw CodexHookRepairReason.missingLauncher }
            guard let executable else { throw CodexHookUncertainty.unreadableInput }
            guard host.runtimeAvailable else { throw CodexHookRepairReason.missingRuntime }
            guard host.programCurrent, let program = host.programSHA256?.lowercased() else { throw CodexHookRepairReason.missingProgram }
            let config = try configResult.get()
            guard CodexHookFingerprint.isDigest(launcher), CodexHookFingerprint.isDigest(program),
                  !executable.normalizedPath.isEmpty else { throw CodexHookUncertainty.unsupportedInput }
            let cached = try cache.get()
            guard config.pluginEnabled == true, config.hooks != false, config.plugins != false, ownsMarket else {
                throw CodexHookVerificationReason.fingerprintChanged
            }
            for key in set.stateKeys {
                guard let entry = config.trust[key], entry.trustedHash != nil, entry.trustedContentHash != nil,
                      entry.enabled != false else { throw CodexHookVerificationReason.trustIncomplete }
            }
            guard validDirectories.allSatisfy({ $0 }), let owner = ownerBytes, let index = indexBytes,
                  let manifest = manifestBytes, let hooks = hookBytes else { throw CodexHookUncertainty.unreadableInput }
            guard owner == CodexHookPlugin.ownerMarker, try validIndex(index), try validManifest(manifest),
                  try validManifest(cached.manifest), hooks == cached.hooks else { throw CodexHookVerificationReason.fingerprintChanged }
            guard let decoded = try? CodexHookSet(installed: hooks) else { throw CodexHookUncertainty.unsupportedInput }
            guard set == decoded else { throw CodexHookVerificationReason.fingerprintChanged }
            let fp = CodexHookFingerprint(schemaVersion: CodexHookFingerprint.currentSchemaVersion, executable: executable,
                pluginVersion: CodexHookPlugin.version, hookSet: set, configSHA256: configDigest,
                policySHA256: digest(host.policySnapshot), marketplaceSHA256: CompletionDismissalStore.digest([digest(index), digest(manifest), digest(hooks)]),
                cachedManifestSHA256: digest(cached.manifest), cachedHooksSHA256: digest(cached.hooks),
                cacheListingSHA256: cached.listing, launcherSHA256: launcher, programSHA256: program)
            candidate = fp
            check = fp == stored ? .verified(fp) : .needsVerification(stored == nil ? .notYetVerified : .fingerprintChanged)
        } catch {
            candidate = nil
            switch error {
            case let reason as CodexHookRepairReason: check = .needsRepair(reason)
            case let reason as CodexHookVerificationReason: check = .needsVerification(reason)
            case let reason as CodexHookUncertainty: check = .cannotConfirm(reason)
            default: check = .cannotConfirm(.unreadableInput)
            }
        }
        fields += [cacheState.rawValue, configDigest, String(config?.hasPlugin == true), String(config?.hasMarketplace == true),
                   executable?.changeTicks.map { String($0) } ?? "-", host.map { String($0.launcherUsable) } ?? "-",
                   host.map { String($0.programCurrent) } ?? "-"]
        return .init(key: CompletionDismissalStore.digest(fields), stored: stored, check: check, candidate: candidate, installed: installed,
                     config: config, ownsMarket: ownsMarket, cache: cacheState)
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

    private func requireNames(_ expected: Set<String>, in directory: URL, facts: inout [String]) throws {
        try requireCacheDirectory(directory)
        let names = try cacheNames(in: directory, limit: expected.count + 1)
        facts.append(CompletionDismissalStore.digest(names.sorted()))
        guard names.isSubset(of: expected) else { throw CodexHookVerificationReason.fingerprintChanged }
        guard names == expected else { throw CodexHookRepairReason.missingCache }
    }

    private func cachedFiles(home: URL, layout: CodexHookPlugin.Layout, hooks: Data?, facts: inout [String]) throws -> (manifest: Data, hooks: Data, listing: String) {
        let hookDir = layout.cachedHooks.deletingLastPathComponent()
        let version = hookDir.deletingLastPathComponent()
        let versions = version.deletingLastPathComponent()
        let manifestDir = version.appendingPathComponent(".codex-plugin", isDirectory: true)
        var ancestor = home
        for component in ["plugins", "cache", CodexHookPlugin.market] {
            ancestor.appendPathComponent(component, isDirectory: true)
            try requireCacheDirectory(ancestor)
        }
        try requireNames([CodexHookPlugin.version], in: versions, facts: &facts)
        try requireNames([".codex-plugin", "hooks"], in: version, facts: &facts)
        try requireNames(["plugin.json"], in: manifestDir, facts: &facts)
        try requireNames(["hooks.json"], in: hookDir, facts: &facts)
        let manifest = try read(manifestDir.appendingPathComponent("plugin.json"))
        facts.append(ClaudeQuotaDecoder.digest(manifest))
        guard let hooks else { throw CodexHookUncertainty.unreadableInput }
        let listing = CompletionDismissalStore.digest([
            CodexHookPlugin.version, ".codex-plugin/", ".codex-plugin/plugin.json", String(manifest.count),
            "hooks/", "hooks/hooks.json", String(hooks.count)
        ])
        return (manifest, hooks, listing)
    }
}

enum CodexHookCacheState: String, Sendable { case missing, current, stale, unknown }

struct CodexHookLocalSnapshot: Sendable {
    let key: String
    let stored: CodexHookFingerprint?
    let check: CodexHookLocalCheck
    let candidate: CodexHookFingerprint?
    let installed: CodexHookSet?
    let config: CodexHookConfig?
    let ownsMarket: Bool
    let cache: CodexHookCacheState
}
