import Foundation
import PacerCore
import WinSDK
import CWindowsSupport

package struct WindowsHarnessApplication: Sendable {
    let provider: AgentProvider
    let scheme: String
    let executable: String
    let publisher: String
    let additionalPublishers: [String]
    let signature: WindowsPublisherSignatureCache
    let notificationAction: String
    let demoTask: @Sendable (DemoTaskStage, Date) -> HarnessActivity
    let demoQuota: (@Sendable (Date) -> QuotaSnapshot)?
    let navigation: @Sendable (_ context: String, _ thread: String?, _ destination: URL?) -> EngineNavigationPlan

    private static let standardRoots = ["LOCALAPPDATA", "ProgramFiles"]
    private let installDirectoryVariable: String?
    private let roots: [String]
    private let partitionsProgramsPaths: Bool
    private let requiresRegisteredHandler: Bool

    private init(_ provider: AgentProvider, scheme: String? = nil, executable: String, publisher: String, additionalPublishers: [String] = [], notificationAction: String,
                 installDirectoryVariable: String?, roots: [String], partitionsProgramsPaths: Bool, requiresRegisteredHandler: Bool,
                 demoTask: @escaping @Sendable (DemoTaskStage, Date) -> HarnessActivity,
                 demoQuota: (@Sendable (Date) -> QuotaSnapshot)? = nil,
                 navigation: @escaping @Sendable (String, String?, URL?) -> EngineNavigationPlan) {
        self.provider = provider
        self.scheme = scheme ?? provider.rawValue
        self.executable = executable
        self.publisher = publisher
        self.additionalPublishers = additionalPublishers
        self.notificationAction = notificationAction
        self.installDirectoryVariable = installDirectoryVariable
        self.roots = roots
        self.partitionsProgramsPaths = partitionsProgramsPaths
        self.requiresRegisteredHandler = requiresRegisteredHandler
        self.demoTask = demoTask
        self.demoQuota = demoQuota
        self.navigation = navigation
        signature = .init(publisher: publisher, additionalPublishers: additionalPublishers)
    }

    static let kimi = Self(.kimiCode, executable: "Kimi Code.exe", publisher: "NOVASCENT PRIVATE LIMITED",
        notificationAction: "openKimiCode", installDirectoryVariable: nil, roots: standardRoots,
        partitionsProgramsPaths: false, requiresRegisteredHandler: true,
        demoTask: { DemoScenario.kimiTask(stage: $0, at: $1) }, demoQuota: { DemoScenario.kimiQuota(at: $0) }) { context, thread, destination in
            WindowsKimiCode.navigation(context: context, thread: thread, destination: destination)
        }

    static let registered = [
        kimi,
        Self(.zcode, executable: "ZCode.exe", publisher: "北京智谱华章科技股份有限公司",
             notificationAction: "openZCode", installDirectoryVariable: "ZCODE_WINDOWS_APP_INSTALL_DIR", roots: standardRoots + ["ProgramFiles(x86)"],
             partitionsProgramsPaths: true, requiresRegisteredHandler: false,
             demoTask: { DemoScenario.zcodeTask(stage: $0, at: $1) }, demoQuota: { DemoScenario.zcodeQuota(at: $0) }) { context, _, destination in
            WindowsZCode.navigation(context: context, destination: destination)
        },
        Self(.grokBuild, scheme: "cursor", executable: "Cursor.exe", publisher: "Anysphere, Inc.",
             notificationAction: "openGrokBuild", installDirectoryVariable: nil, roots: standardRoots,
             partitionsProgramsPaths: true, requiresRegisteredHandler: false,
             demoTask: { DemoScenario.grokBuildTask(stage: $0, at: $1) }) { context, _, destination in
            WindowsGrokBuild.navigation(context: context, destination: destination)
        },
        Self(.miniMax, scheme: "minimax", executable: "MiniMax Code.exe", publisher: "NANONOBLE PTE. LTD.",
             additionalPublishers: ["上海稀宇科技有限公司"], notificationAction: "openMiniMax", installDirectoryVariable: nil,
             roots: standardRoots, partitionsProgramsPaths: true, requiresRegisteredHandler: false,
             demoTask: { DemoScenario.miniMaxTask(stage: $0, at: $1) }, demoQuota: { DemoScenario.miniMaxQuota(at: $0) }) { context, _, _ in
            EngineNavigationPlan(applicationContext: context, provider: .miniMax)
        }
    ]

    static func forProvider(_ provider: AgentProvider) -> Self? {
        registered.first { $0.provider == provider }
    }

    package static func inheritedHome(_ definition: LocalHarnessDefinition, environment: [String: String] = ProcessInfo.processInfo.environment,
                                      userHome: URL = FileManager.default.homeDirectoryForCurrentUser, localDriveOnly: Bool = false) -> URL {
        let variables = Dictionary(environment.map { ($0.key.uppercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        let absolute = localDriveOnly ? WindowsURLHandler.localDrivePath : WindowsCodexExecutableDiscovery.absolute
        return definition.resolveHome(override: definition.environmentHome(variables), isAbsolute: absolute, userHome: userHome)
    }

    func configureHooks(_ target: inout LocalHarnessProgressSetup.Target, enabled: Bool, reporter: String) {
        switch provider {
        case .kimiCode:
            target.kimiHooks = .init(enabled: enabled, command: WindowsKimiCode.hookCommand(executable: reporter, home: target.home))
        case .zcode:
            target.zcodeHooks = WindowsZCode.hookCommand(executable: reporter, home: target.home).map { .init(enabled: enabled, command: $0) }
        case .grokBuild:
            guard WindowsGrokBuild.isUserHome(target.home) else { return }
            target.grokHooks = WindowsGrokBuild.hookCommand(executable: reporter, home: target.home).map { .init(enabled: enabled, command: $0, timeout: 10) }
        default: break
        }
    }

    func sync(_ ticket: ProgressSetupQueue<LocalHarnessProgressSetup.Target>.Ticket) async -> LocalHarnessProgressSetup.State? {
        let storage: @Sendable (URL) -> any ProgressPluginStorage = { WindowsProgressPluginStorage(profile: $0, requiresOwnedRoot: true) }
        switch provider {
        case .kimiCode: return await KimiSetup.sync(ticket, storage: storage)
        case .zcode: return await ZCodeSetup.sync(ticket, storage: storage)
        case .miniMax: return await MiniMaxSetup.sync(ticket, storage: storage)
        case .grokBuild: return await GrokBuildSetup.sync(ticket, storage: storage)
        default: return .init(.failed)
        }
    }

    func applicationInstalled() -> Bool {
        let paths = requiresRegisteredHandler ? registeredApplications() : candidates()
        return paths.contains(where: signature.accepts)
    }

    private func registeredApplications() -> [URL] {
        WindowsURLHandler.paths(scheme: scheme).compactMap { path in
            guard WindowsURLHandler.localDrivePath(path) else { return nil }
            let url = URL(fileURLWithPath: path)
            return url.lastPathComponent.caseInsensitiveCompare(executable) == .orderedSame ? url : nil
        }
    }

    func isInstalledImage(_ url: URL) -> Bool {
        let path = Array(WindowsCodexExecutableDiscovery.path(url.standardizedFileURL).utf16) + [0]
        func matches(_ candidate: URL) -> Bool {
            let expected = Array(WindowsCodexExecutableDiscovery.path(candidate.standardizedFileURL).utf16) + [0]
            return CompareStringOrdinal(path, -1, expected, -1, true) == CSTR_EQUAL
        }
        return candidates().contains(where: matches)
    }

    private func candidates() -> [URL] {
        guard let definition = HarnessRegistry.localHarnesses.first(where: { $0.descriptor.id == provider }) else { return [] }
        return registeredApplications() + Self.locations(definition, environment: ProcessInfo.processInfo.environment)
    }

    static func locations(_ definition: LocalHarnessDefinition, environment: [String: String],
                          acceptsRoot: (String) -> Bool = WindowsURLHandler.localDrivePath) -> [URL] {
        let app = forProvider(definition.descriptor.id)
        var candidates: [URL] = []
        if let app, let variable = app.installDirectoryVariable, let root = WindowsEnvironment.value(variable, in: environment),
           WindowsURLHandler.localDrivePath(root) {
            candidates.append(URL(fileURLWithPath: root).appendingPathComponent(app.executable))
        }
        for key in app?.roots ?? standardRoots {
            guard let root = WindowsEnvironment.value(key, in: environment), acceptsRoot(root) else { continue }
            let locations = definition.windowsExecutables.filter { path in
                app?.partitionsProgramsPaths != true || path.hasPrefix("Programs/") == (key == "LOCALAPPDATA")
            }
            candidates += locations.map { URL(fileURLWithPath: root).appendingPathComponent($0) }
        }
        return candidates
    }
}

final class WindowsPublisherSignatureCache: @unchecked Sendable {
    private let lock = NSLock()
    private var verdicts: [String: (metadata: PlatformFileMetadata, valid: Bool)] = [:]
    private let verify: @Sendable (URL) -> Bool

    convenience init(publisher: String, additionalPublishers: [String] = [],
                     signedBy: @escaping @Sendable (URL, String) -> Bool = { url, name in
                         pacer_signed_by(WindowsFiles.wide(url), Array(name.utf16) + [0]) != 0
                     }) {
        let publishers = [publisher] + additionalPublishers
        self.init { url in publishers.contains { signedBy(url, $0) } }
    }

    init(verify: @escaping @Sendable (URL) -> Bool) { self.verify = verify }

    func accepts(_ url: URL) -> Bool {
        let path = WindowsCodexExecutableDiscovery.path(url.standardizedFileURL).lowercased()
        lock.lock(); defer { lock.unlock() }
        let files = WindowsFileSystem()
        guard let stamp = files.metadata(url, followingSymbolicLinks: false), stamp.isRegularFile else { return false }
        if let verdict = verdicts[path], verdict.metadata == stamp { return verdict.valid }
        let valid = verify(url)
        guard files.metadata(url, followingSymbolicLinks: false) == stamp else { return false }
        if verdicts.count >= 8, verdicts[path] == nil { verdicts.removeAll() }
        verdicts[path] = (stamp, valid)
        return valid
    }
}
