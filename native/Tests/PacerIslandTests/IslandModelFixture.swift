import Foundation
import XCTest
import PacerCore
import PacerMacSupport
import PacerTestSupport
@testable import PacerIsland

extension XCTestCase {
    /// Every fixture owns its installation and homes, including fixtures that only draw views.
    @MainActor func makeIslandModel(demo: Bool = false, initiallyExpanded: Bool = false, demoClock: @escaping () -> Date = { Date() },
        demoArguments: [String]? = [], defaults supplied: UserDefaults? = nil, installation: ProviderInstallationDetection? = nil,
        historyDirectory: URL? = nil, antigravityAppSettings: MacAntigravityAppSettings? = nil,
        claudeQuotaReads: ClaudeQuotaReadDependencies? = nil, completionDismissalStore: CompletionDismissalStore? = nil,
        claudeMonitor: ClaudeActivityMonitor = ClaudeActivityMonitor(), claudeRemoteSetup: ClaudeRemoteSetup = ClaudeRemoteSetup(),
        deepseekMonitor: DeepSeekActivityMonitor = DeepSeekActivityMonitor(), durableMonitor: MacDurableMonitor = MacDurableMonitor(),
        codexHooks: CodexHookHostDependencies? = nil) -> IslandModel {
        let domain = testDefaultsName("island-model")
        let root = URL(fileURLWithPath: domain).deletingLastPathComponent()
        addTeardownBlock { removeTestDefaults(domain) }
        let defaults = supplied ?? UserDefaults(suiteName: domain)!
        for key in ["codexHome", "claudeHome", "deepseekHome"] where defaults.string(forKey: key) == nil {
            defaults.set(root.appendingPathComponent(key).path, forKey: key)
        }
        var homes = defaults.dictionary(forKey: IslandModel.harnessHomesKey) as? [String: String] ?? [:]
        for definition in HarnessRegistry.localHarnesses where homes[definition.descriptor.id.rawValue] == nil {
            homes[definition.descriptor.id.rawValue] = definition.defaultHome(userHome: root).path
        }
        defaults.set(homes, forKey: IslandModel.harnessHomesKey)
        let model = IslandModel(demo: demo, initiallyExpanded: initiallyExpanded, demoClock: demoClock, demoArguments: demoArguments,
            defaults: defaults, installation: installation ?? IslandModel.demoInstallation(demoArguments),
            historyDirectory: historyDirectory ?? root.appendingPathComponent("history"),
            antigravityAppSettings: antigravityAppSettings ?? .init(directory: root.appendingPathComponent("Antigravity")),
            claudeQuotaReads: claudeQuotaReads, completionDismissalStore: completionDismissalStore,
            claudeMonitor: claudeMonitor, claudeRemoteSetup: claudeRemoteSetup, deepseekMonitor: deepseekMonitor,
            durableMonitor: durableMonitor, codexHooks: codexHooks)
        model.desktopApplicationResolver = { _ in nil }
        return model
    }
}
