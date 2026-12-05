import Foundation
import PacerCore
import PacerEngineSupport
import WinSDK

public enum WindowsLocalHarnessProgressCleanup {
    public struct Failure: Error {
        fileprivate static let localHarness: Int32 = 16, kimi: Int32 = 32, zcode: Int32 = 64, grokBuild: Int32 = 128, miniMax: Int32 = 256
        public let exitCode: Int32
    }

    package static func kimiHomes(profile: URL, environment: [String: String], configured: URL?, recorded: [URL],
                                  fixtureRoot: String) -> [URL] {
        hookHomes(.kimiCode, profile: profile, environment: environment, configured: configured, recorded: recorded, fixtureRoot: fixtureRoot)
    }

    package static func hookHomes(_ provider: AgentProvider, profile: URL, environment: [String: String], configured: URL?,
                                  recorded: [URL], fixtureRoot: String) -> [URL] {
        guard let definition = HarnessRegistry.localHarnesses.first(where: { $0.descriptor.id == provider }) else { return [] }
        if !fixtureRoot.isEmpty {
            return [definition.defaultHome(userHome: URL(fileURLWithPath: fixtureRoot, isDirectory: true))]
        }
        let installationEvidence: String
        switch provider {
        case .miniMax: installationEvidence = "pacer-progress/minimax-installation.json"
        case .grokBuild: installationEvidence = "pacer-grok-build"
        case .zcode: installationEvidence = "pacer-zcode"
        case .kimiCode: installationEvidence = "pacer-kimi"
        default: return []
        }
        let inherited = [definition.defaultHome(userHome: profile),
                         WindowsHarnessApplication.inheritedHome(definition, environment: environment, userHome: profile, localDriveOnly: true)]
        let storage = WindowsLocalProfileStorage()
        let candidates = inherited + [configured].compactMap { $0 } +
            recorded.filter { storage.exists($0.appendingPathComponent(installationEvidence)) }
        var seen = Set<String>()
        return candidates.map(\.standardizedFileURL).filter { seen.insert($0.path.lowercased()).inserted }
    }

    public static func unregister(executable: String, runtimeRoot: String, fixtureRoot: String, checkOnly: Bool,
                                  configuredKimiHome: URL? = nil, configuredZCodeHome: URL? = nil, configuredGrokBuildHome: URL? = nil,
                                  configuredMiniMaxHome: URL? = nil) throws {
        let storage = WindowsLocalProfileStorage()
        let paths = WindowsCodexProgressPaths(root: URL(fileURLWithPath: runtimeRoot, isDirectory: true))
        let runtime = WindowsClaudeRuntimeStore(codexProgressRoot: paths.root)
        let recorded = try runtime.withLock { try runtime.homes(including: []) }
        let environment = ProcessInfo.processInfo.environment
        var failures: Int32 = 0
        var hookPaths = Set<String>()
        let providers: [(AgentProvider, URL?, Int32)] = [(.kimiCode, configuredKimiHome, Failure.kimi),
            (.zcode, configuredZCodeHome, Failure.zcode), (.grokBuild, configuredGrokBuildHome, Failure.grokBuild),
            (.miniMax, configuredMiniMaxHome, Failure.miniMax)]
        for (provider, configured, flag) in providers {
            let homes = hookHomes(provider, profile: FileManager.default.homeDirectoryForCurrentUser, environment: environment,
                                  configured: configured, recorded: recorded, fixtureRoot: fixtureRoot)
            for home in homes {
                hookPaths.insert(home.standardizedFileURL.path.lowercased())
                let anchored = WindowsProgressPluginStorage(profile: home, requiresOwnedRoot: true)
                do {
                    if provider == .miniMax {
                        try MiniMaxSetup.uninstall(home: home, executable: executable, storage: anchored, checkOnly: checkOnly)
                    } else if provider == .grokBuild {
                        guard WindowsGrokBuild.isUserHome(home) else { throw ClaudeHookInstaller.Failure.unsafePath }
                        try GrokBuildSetup.uninstall(home: home, executable: executable,
                            hookCommand: WindowsGrokBuild.hookCommand(executable: executable, home: home), storage: anchored, checkOnly: checkOnly)
                    } else if provider == .zcode {
                        try ZCodeSetup.uninstall(home: home, executable: executable,
                            hookCommand: WindowsZCode.hookCommand(executable: executable, home: home), storage: anchored, checkOnly: checkOnly)
                    } else {
                        try KimiSetup.uninstall(home: home, executable: executable,
                            hookCommand: WindowsKimiCode.hookCommand(executable: executable, home: home), storage: anchored, checkOnly: checkOnly,
                            owns: { paths.ownsLocalHarness($0, arguments: $1, home: $2) })
                    }
                } catch { failures |= flag }
            }
        }
        for definition in HarnessRegistry.localHarnesses where definition.platforms.contains(.windows) {
            if providers.contains(where: { $0.0 == definition.descriptor.id }) { continue }
            if definition.installsProgressPlugin {
                let profile = fixtureRoot.isEmpty ? FileManager.default.homeDirectoryForCurrentUser : URL(fileURLWithPath: fixtureRoot, isDirectory: true)
                let target = LocalHarnessProgressSetup.Target(pluginProfile: profile, reporter: executable, enabled: false)
                if LocalHarnessProgressSetup.apply(target, storage: WindowsProgressPluginStorage(), checkOnly: checkOnly, matchNativeReporter: true,
                        owns: { paths.ownsLocalHarness($0, arguments: $1, home: $2) }) != nil { failures |= Failure.localHarness }
                continue
            }
            guard let config = definition.progressConfigFile else { continue }
            let home = WindowsHarnessApplication.inheritedHome(definition, environment: environment, localDriveOnly: true)
            let homes = fixtureRoot.isEmpty ? Set([home, definition.defaultHome()] + recorded)
                : Set([URL(fileURLWithPath: fixtureRoot, isDirectory: true).appendingPathComponent(definition.home, isDirectory: true)])
            for folder in homes where !hookPaths.contains(folder.standardizedFileURL.path.lowercased()) {
                let target = LocalHarnessProgressSetup.Target(home: folder, configFile: config, reporter: executable, enabled: false,
                                                              ruleDirectory: definition.progressRuleDirectory)
                if LocalHarnessProgressSetup.apply(target, storage: storage, checkOnly: checkOnly, matchNativeReporter: true,
                    owns: { paths.ownsLocalHarness($0, arguments: $1, home: $2) }) != nil { failures |= Failure.localHarness }
                // Pacer's folder goes too once nothing is left in it; anything else keeps it.
                let directory = LocalHarnessProgressSetup.flag(folder).deletingLastPathComponent()
                if !checkOnly, (try? storage.validate(directory)) != nil, storage.isDirectory(directory) {
                    _ = RemoveDirectoryW(WindowsLocalProfileStorage.wide(directory))
                }
            }
        }
        if failures != 0 { throw Failure(exitCode: failures) }
    }
}
