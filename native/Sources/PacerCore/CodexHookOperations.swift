import Foundation

typealias CodexHookClientFactory = @Sendable (URL, URL) -> any CodexHookRPC

struct CodexHookObservation: Sendable {
    let local: CodexHookLocalSnapshot
    let identity: CodexExecutableIdentity?
    let supportsCompaction: Bool?
    let liveKey: String
    var key: String { key(attesting: local.stored) }

    func key(attesting fingerprint: CodexHookFingerprint?) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let attestation = fingerprint.flatMap { try? encoder.encode($0) }.map(ClaudeQuotaDecoder.digest)
        return CompletionDismissalStore.digest([liveKey, attestation ?? "-"])
    }
}

struct CodexHookAttempt: Sendable {
    var outcome: CodexHookOutcome
    var diagnostic: CodexHookFailure?
    /// The observation immediately before hooks/list, after any repair.
    var before: CodexHookObservation?
}

/// The round timer reads the stage while the RPC task is suspended.
final class CodexHookAttemptStage: @unchecked Sendable {
    private let lock = NSLock()
    private var stage: CodexHookFailure.Stage = .localVerify
    func enter(_ stage: CodexHookFailure.Stage) { lock.withLock { self.stage = stage } }
    var current: CodexHookFailure.Stage { lock.withLock { stage } }
}

struct CodexHookOperations: Sendable {
    let home: URL
    let executable: URL?
    let platform: any CodexHookPlatform
    let factory: CodexHookClientFactory
    let clock: @Sendable () -> TimeInterval
    let stage = CodexHookAttemptStage()

    var layout: CodexHookPlugin.Layout { .init(home: home) }
    var store: CodexHookVerificationStore { .init(home: home, files: platform.files, storage: platform.storage) }

    func observe() -> CodexHookObservation {
        let id = executable.flatMap { CodexExecutableIdentity.read($0, files: platform.files, platform: platform.executables) }
        let local = CodexHookLocalInspector(files: platform.files, paths: platform.paths)
            .capture(home: home, executable: id, stored: try? store.load(), host: platform.hostFacts(home: home))
        // For projected TOML, the installed set's digest already includes all relevant trust edits.
        let stamp = local.config == nil ? platform.trustFileStamp(home: home) : nil
        let support = id.flatMap { try? store.supportsCompaction(for: $0) }
        let key = CompletionDismissalStore.digest([local.key, stamp.map { String($0.modified.timeIntervalSinceReferenceDate) } ?? "-",
                                                  stamp.map { String($0.size) } ?? "-", support.map { String($0) } ?? "-"])
        return .init(local: local, identity: id, supportsCompaction: support, liveKey: key)
    }

    private struct Fault: Error {
        let stage: CodexHookFailure.Stage
        let cause: Error
        var before: CodexHookObservation?
    }

    func attempt(_ initial: CodexHookObservation, remove: Bool, trigger: CodexHookTrigger, number: Int) async -> CodexHookAttempt {
        let start = clock()
        stage.enter(.localVerify)
        let client = executable.map { factory(home, $0) }
        let result: CodexHookAttempt = await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                if !remove {
                    guard let executable, platform.executables.isExecutableFile(executable) else {
                        throw Fault(stage: .initialize, cause: CodexClientError.missingExecutable)
                    }
                }
                try validateOwnedPaths()
                if remove {
                    try await uninstall(client: client)
                    return CodexHookAttempt(outcome: .removed)
                }
                return try await verify(initial, trigger: trigger, client: client)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return .init(outcome: .cancelled) }
                let fault = error as? Fault
                let cause: Error
                if case ClaudeHookInstaller.Failure.unsafePath = error { cause = CodexHookFailure.Category.storage }
                else { cause = fault?.cause ?? error }
                let failure = CodexHookFailure(stage: fault?.stage ?? .localVerify, error: cause,
                                               elapsed: clock() - start, attempt: number)
                let evidence = fault?.before ?? initial
                let outcome = failure.confirmedStatus.map {
                    CodexHookOutcome.confirmed($0, set: evidence.local.installed, supportsCompaction: evidence.supportsCompaction)
                } ?? .inconclusive(failure)
                return .init(outcome: outcome, diagnostic: failure, before: evidence)
            }
        } onCancel: {
            if let client { Task { await client.closeHookClient() } }
        }
        await client?.closeHookClient()
        return result
    }

    private func verify(_ initial: CodexHookObservation, trigger: CodexHookTrigger, client: (any CodexHookRPC)?) async throws -> CodexHookAttempt {
        var observation = initial
        var support = initial.supportsCompaction
        var repaired = false
        let verifyOnly = trigger == .trustFileChanged
        let local = initial.local
        let hostNeedsRepair: Bool
        switch local.check {
        case .needsRepair(.missingLauncher), .needsRepair(.missingRuntime), .needsRepair(.missingProgram): hostNeedsRepair = true
        default: hostNeedsRepair = false
        }
        let registrationNeedsRepair = local.config.map {
            local.cache == .missing || local.cache == .stale || $0.pluginEnabled != true || !local.ownsMarket ||
                (trigger == .update && local.installed != .full)
        } ?? false
        var repair = !verifyOnly && (hostNeedsRepair || registrationNeedsRepair)
        while true {
            try Task.checkCancellation()
            if repair {
                guard local.cache != .unknown else { throw CodexHookFailure.Category.invalidResponse }
                try await confirmUserLayer(client)
                if support == nil { support = await compactionSupport(initial.identity) }
                try Task.checkCancellation()
                if support == nil, local.installed == .full || trigger == .update {
                    throw Fault(stage: .schemaProbe, cause: CodexHookFailure.Category.invalidResponse)
                }
                try await repairPlugin(client, support: support, update: trigger == .update)
                observation = observe()
                repaired = true
            }
            try Task.checkCancellation()
            if !repaired, !verifyOnly, observation.local.config != nil, observation.local.installed == .legacy, support == nil {
                support = await compactionSupport(initial.identity)
                observation = observe()
                if observation.local.installed != .legacy { throw CodexHookFailure.Category.invalidResponse }
            }
            let report: CodexHookReport
            do {
                let bytes = try await request(.hooksList(home), client)
                report = try CodexClient.decodeHookReport(bytes, home: home, paths: platform.paths)
            } catch {
                throw Fault(stage: .hooksList, cause: (error as? Fault)?.cause ?? error, before: observation)
            }
            // Without a readable cache, ask Codex which set it actually exposes.
            let expected = observation.local.installed ?? report.reportedSet
            let status: CodexHookStatus
            switch report.classify(expected: expected) {
            case .running: status = .running
            case .needsApproval(let count): status = .needsApproval(count: count)
            case .inconclusive:
                let category: CodexHookFailure.Category = report.errorCount > 0 ? .scopeErrors : .invalidResponse
                throw Fault(stage: .hooksList, cause: category)
            case .missing:
                if verifyOnly { throw Fault(stage: .hooksList, cause: CodexHookFailure.Category.invalidResponse) }
                if repaired { throw Fault(stage: .hooksList, cause: CodexHookFailure.Category.missing, before: observation) }
                repair = true
                continue
            }
            if !repaired, trigger == .update, expected == .legacy, support != false {
                repair = true
                continue
            }
            return .init(outcome: .confirmed(status, set: expected, supportsCompaction: support), before: observation)
        }
    }

    private func compactionSupport(_ identity: CodexExecutableIdentity?) async -> Bool? {
        guard let identity, let executable else { return nil }
        stage.enter(.schemaProbe)
        return await CodexHookCapabilityCache.shared.support(for: identity, store: store) {
            let probe = factory(home, executable)
            let result = await withTaskCancellationHandler {
                await probe.probeHookCapability()
            } onCancel: { Task { await probe.closeHookClient() } }
            await probe.closeHookClient()
            return result
        }
    }

    private func validateOwnedPaths() throws {
        stage.enter(.localVerify)
        let storage = platform.storage
        let cacheRoot = layout.cachedHooks.deletingLastPathComponent().deletingLastPathComponent()
        var directories = [home.appendingPathComponent("pacer"), layout.root.deletingLastPathComponent()] + layout.directories
        directories += layout.cacheDirectories
        let files = [layout.owner, layout.marketplace, layout.manifest, layout.hooks, layout.cachedHooks,
                     cacheRoot.appendingPathComponent(".codex-plugin/plugin.json")]
        do {
            for url in directories + files { try storage.validate(url) }
            for directory in directories where storage.exists(directory) {
                guard storage.isDirectory(directory) else { throw CodexHookFailure.Category.storage }
            }
            guard !files.contains(where: storage.isDirectory) else { throw CodexHookFailure.Category.storage }
        } catch { throw CodexHookFailure.Category.storage }
        if storage.exists(layout.root) {
            guard storage.exists(layout.owner) else { throw CodexHookFailure.Category.ownership }
            guard try storage.read(layout.owner) == CodexHookPlugin.ownerMarker else { throw CodexHookFailure.Category.ownership }
        }
    }

    private func request(_ operation: CodexHookRequest, _ client: (any CodexHookRPC)?) async throws -> Data {
        try Task.checkCancellation()
        guard let client else { throw Fault(stage: .initialize, cause: CodexClientError.missingExecutable) }
        stage.enter(operation.stage)
        do {
            let bytes = try await client.hookRequest(operation)
            try Task.checkCancellation()
            return bytes
        } catch { throw Fault(stage: operation.stage, cause: error) }
    }

    private struct Registration {
        let plugin: Bool
        let marketplace: Bool
        let ownsMarketplace: Bool
    }

    @discardableResult
    private func confirmUserLayer(_ client: (any CodexHookRPC)?) async throws -> Registration? {
        do {
            let bytes = try await request(.configRead, client)
            let fields = try JSONFieldView.document(bytes).fields(["layers", "config"])
            guard let layers = fields["layers"], !layers.isNull else {
                guard fields["config"]?.isObject == true else { throw CodexClientError.invalidResponse }
                return nil
            }
            var users = 0
            var registration: Registration?
            for layer in try layers.elements(maximumCount: 64) {
                let fields = try layer.fields(["disabledReason", "name", "config"])
                if fields["disabledReason"]?.string() != nil { continue }
                let name = try fields["name"]?.fields(["type", "file"])
                let config = try fields["config"]?.fields(["marketplaces", "plugins"])
                let market = try config?["marketplaces"]?.fields([CodexHookPlugin.market])[CodexHookPlugin.market]
                let plugin = try config?["plugins"]?.fields([CodexHookPlugin.id])[CodexHookPlugin.id]
                if name?["type"]?.string() == "user" {
                    guard let file = name?["file"]?.string(limit: 32768),
                          platform.paths.matches(file, CodexHookTrustWatch.trustFile(home: home)) else { throw CodexClientError.invalidResponse }
                    users += 1
                    if config != nil {
                        let entry = try market?.fields(["source", "source_type"])
                        let source = entry?["source"]?.string(limit: 32768)
                        let owned = entry?["source_type"]?.string() == "local" && source.map { platform.paths.matches($0, layout.root) } == true
                        registration = .init(plugin: plugin != nil, marketplace: market != nil, ownsMarketplace: owned)
                    }
                } else {
                    guard market == nil, plugin == nil else { throw CodexClientError.invalidResponse }
                }
            }
            guard users == 1 else { throw CodexClientError.invalidResponse }
            return registration
        } catch let fault as Fault {
            if case let CodexClientError.server(method, code, message) = fault.cause, method == "config/read" {
                let unsupportedField = code == -32600 && message.lowercased().contains("includelayers")
                if code == -32601 || code == -32602 || unsupportedField { return nil }
            }
            throw fault
        } catch { throw Fault(stage: .configRead, cause: error) }
    }

    /// A timed-out writer may already have committed. Only its local postcondition
    /// allows the attempt to continue on a fresh connection.
    private func mutate(_ operation: CodexHookRequest, _ client: (any CodexHookRPC)?,
                        completed: () throws -> Bool) async throws {
        // Codex writes its user config. Keep the host's path checks even when our TOML projection is unavailable.
        let config = CodexHookTrustWatch.trustFile(home: home)
        do {
            try platform.storage.validate(config)
            guard !platform.storage.isDirectory(config) else { throw CodexHookFailure.Category.storage }
        } catch { throw Fault(stage: .localVerify, cause: CodexHookFailure.Category.storage) }
        let before = observe()
        do {
            let bytes = try await request(operation, client)
            if case .marketplaceAdd(let root) = operation {
                let reply = try JSONFieldView.document(bytes).fields(["marketplaceName", "installedRoot"])
                guard reply["marketplaceName"]?.string() == CodexHookPlugin.market,
                      let installed = reply["installedRoot"]?.string(limit: 32768), platform.paths.matches(installed, root) else {
                    throw CodexClientError.invalidResponse
                }
            }
        } catch let fault as Fault {
            if case CodexClientError.timeout = fault.cause, !Task.isCancelled, (try? completed()) == true { return }
            throw Fault(stage: fault.stage, cause: fault.cause, before: before)
        } catch { throw Fault(stage: operation.stage, cause: error) }
    }

    private func repairPlugin(_ client: (any CodexHookRPC)?, support: Bool?, update: Bool) async throws {
        try Task.checkCancellation()
        try validateOwnedPaths()
        stage.enter(.localVerify)
        try await platform.prepareForRepair(home: home)
        try Task.checkCancellation()
        let written = try CodexHookSetup.writePlugin(home: home, launcher: platform.launcher, storage: platform.storage,
                                                     supportsCompaction: support, update: update)
        var local = observe().local
        guard local.cache != .unknown else { throw CodexHookFailure.Category.invalidResponse }
        let installRequestedWithoutConfig = local.config == nil
        if !local.ownsMarket {
            try await mutate(.marketplaceAdd(layout.root), client) { observe().local.ownsMarket }
            local = observe().local
        }
        guard local.config == nil || local.ownsMarket, local.cache != .unknown else { throw CodexHookFailure.Category.invalidResponse }
        if installRequestedWithoutConfig || local.cache != .current || local.config?.pluginEnabled != true {
            if local.cache != .current, try cacheExists() {
                try await mutate(.pluginUninstall, client) { try observe().local.config?.hasPlugin == false && !cacheExists() }
            }
            try await mutate(.pluginInstall(layout.marketplace), client) {
                let installed = observe().local
                return installed.installed == written.set && installed.cache == .current && installed.config?.pluginEnabled == true
            }
        }
        let installed = observe().local
        if case .needsRepair = installed.check { throw CodexHookFailure.Category.invalidResponse }
        guard installed.installed == written.set, installed.cache == .current,
              installed.config == nil || (installed.config?.pluginEnabled == true && installed.ownsMarket) else {
            throw Fault(stage: .pluginInstall, cause: CodexClientError.invalidResponse)
        }
    }

    private func cacheExists() throws -> Bool {
        let versions = layout.cachedHooks.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        do { return try !platform.files.namesIncludingHidden(in: versions, limit: 1).isEmpty }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return false }
    }

    private func uninstall(client: (any CodexHookRPC)?) async throws {
        let local = observe().local
        let cached = try cacheExists()
        if local.config?.hasPlugin != false || local.config?.hasMarketplace != false || cached {
            let userLayer = try await confirmUserLayer(client)
            let registration = local.config.map { Registration(plugin: $0.hasPlugin, marketplace: $0.hasMarketplace,
                                                               ownsMarketplace: local.ownsMarket) } ?? userLayer
            let uninstall = registration?.plugin != false || cached
            let removeMarket = registration?.marketplace != false
            guard registration?.marketplace != true || registration?.ownsMarketplace == true,
                  (!uninstall && !removeMarket) || registration?.ownsMarketplace == true || platform.storage.exists(layout.root) else {
                throw CodexHookFailure.Category.invalidResponse
            }
            if uninstall {
                try await mutate(.pluginUninstall, client) { try observe().local.config?.hasPlugin == false && !cacheExists() }
            }
            if removeMarket {
                try await mutate(.marketplaceRemove, client) { observe().local.config?.hasMarketplace == false }
            }
        }
        try Task.checkCancellation()
        let remaining = observe().local.config
        guard remaining?.hasPlugin != true, remaining?.hasMarketplace != true, try !cacheExists() else {
            throw CodexHookFailure.Category.invalidResponse
        }
        try validateOwnedPaths()
        let storage = platform.storage
        for file in [layout.hooks, layout.manifest, layout.marketplace] where storage.exists(file) {
            try storage.remove(file)
        }
        for dir in layout.directories.dropFirst().reversed() where storage.exists(dir) {
            guard try platform.files.namesIncludingHidden(in: dir, limit: 1).isEmpty else { throw CodexHookFailure.Category.invalidResponse }
            try storage.remove(dir)
        }
        if storage.exists(layout.root) {
            guard try platform.files.namesIncludingHidden(in: layout.root, limit: 2) == [layout.owner.lastPathComponent] else {
                throw CodexHookFailure.Category.invalidResponse
            }
            try storage.remove(layout.root)
        }
        try platform.launcher.remove(home: home)
        try store.remove()
        guard !storage.exists(layout.root), let facts = platform.hostFacts(home: home),
              facts.launcherSHA256 == nil, facts.programSHA256 == nil, try store.load() == nil else {
            throw CodexHookFailure.Category.invalidResponse
        }
    }
}
