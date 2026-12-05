import Foundation
import PacerCore
import PacerEngineSupport
import WinSDK

public enum WindowsLocalHarnessProgressCleanup {
    public struct Failure: Error {
        fileprivate static let localHarness: Int32 = 16, kimi: Int32 = 32, zcode: Int32 = 64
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
        let inherited = definition.resolveHome(override: environment.first {
            $0.key.caseInsensitiveCompare(definition.homeEnvironmentKey) == .orderedSame
        }?.value, isAbsolute: { $0.dropFirst().hasPrefix(":\\") || $0.dropFirst().hasPrefix(":/") }, userHome: profile)
        // The runtime index also contains homes for other providers.
        let receiptFolder = provider == .zcode ? "pacer-zcode" : "pacer-kimi"
        let storage = WindowsLocalProfileStorage()
        let candidates = [definition.defaultHome(userHome: profile), inherited] + [configured].compactMap { $0 } +
            recorded.filter { storage.exists($0.appendingPathComponent(receiptFolder)) }
        var seen = Set<String>()
        return candidates.map(\.standardizedFileURL).filter { seen.insert($0.path.lowercased()).inserted }
    }

    public static func unregister(executable: String, runtimeRoot: String, fixtureRoot: String, checkOnly: Bool,
                                  configuredKimiHome: URL? = nil, configuredZCodeHome: URL? = nil) throws {
        let storage = WindowsLocalProfileStorage()
        let paths = WindowsCodexProgressPaths(root: URL(fileURLWithPath: runtimeRoot, isDirectory: true))
        let runtime = WindowsClaudeRuntimeStore(codexProgressRoot: paths.root)
        let recorded = try runtime.withLock { try runtime.homes(including: []) }
        let environment = ProcessInfo.processInfo.environment
        var failures: Int32 = 0
        var hookPaths = Set<String>()
        for provider in [AgentProvider.kimiCode, .zcode] {
            let homes = hookHomes(provider, profile: FileManager.default.homeDirectoryForCurrentUser, environment: environment,
                                  configured: provider == .zcode ? configuredZCodeHome : configuredKimiHome, recorded: recorded, fixtureRoot: fixtureRoot)
            for home in homes {
                hookPaths.insert(home.standardizedFileURL.path.lowercased())
                let anchored = WindowsProgressPluginStorage(profile: home, requiresOwnedRoot: true)
                do {
                    if provider == .zcode {
                        try ZCodeSetup.uninstall(home: home, executable: executable,
                            hookCommand: WindowsZCode.hookCommand(executable: executable, home: home), storage: anchored, checkOnly: checkOnly)
                    } else {
                        try KimiSetup.uninstall(home: home, executable: executable,
                            hookCommand: WindowsKimiCode.hookCommand(executable: executable, home: home), storage: anchored, checkOnly: checkOnly,
                            owns: { paths.ownsLocalHarness($0, arguments: $1, home: $2) })
                    }
                } catch { failures |= provider == .zcode ? Failure.zcode : Failure.kimi }
            }
        }
        for definition in HarnessRegistry.localHarnesses where definition.platforms.contains(.windows) {
            if [.kimiCode, .zcode].contains(definition.descriptor.id) { continue }
            if definition.installsProgressPlugin {
                let profile = fixtureRoot.isEmpty ? FileManager.default.homeDirectoryForCurrentUser : URL(fileURLWithPath: fixtureRoot, isDirectory: true)
                let target = LocalHarnessProgressSetup.Target(pluginProfile: profile, reporter: executable, enabled: false)
                if LocalHarnessProgressSetup.apply(target, storage: WindowsProgressPluginStorage(), checkOnly: checkOnly, matchNativeReporter: true,
                        owns: { paths.ownsLocalHarness($0, arguments: $1, home: $2) }) != nil { failures |= Failure.localHarness }
                continue
            }
            guard let config = definition.progressConfigFile else { continue }
            let home = definition.resolveHome(override: environment.first { $0.key.caseInsensitiveCompare(definition.homeEnvironmentKey) == .orderedSame }?.value,
                isAbsolute: { $0.dropFirst().hasPrefix(":\\") || $0.dropFirst().hasPrefix(":/") })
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
