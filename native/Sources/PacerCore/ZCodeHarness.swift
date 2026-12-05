import Foundation

package enum ZCodeHarness {
    package static let definition = LocalHarnessDefinition(descriptor: .init(id: .zcode, name: "ZCode", symbol: "z.square",
        brand: .init(dark: .init(0xF19BBC), light: .init(0xA33162), accentLift: 0.75, accentLuminance: 0.24),
        website: URL(string: "https://zcode.z.ai/"), balance: .quotaWindows, hasRateDisplay: true, hasTaskProgress: true,
        progressConnector: true), platforms: [.macOS, .windows], home: ".zcode",
        dataFile: "cli/db/db.sqlite", windowsExecutables: ["Programs/ZCode/ZCode.exe", "ZCode/ZCode.exe"], macCLIName: "zcode", macApplicationNames: ["ZCode"],
        macBundleIdentifiers: ["dev.zcode.app"], macTeamIdentifier: "8A5X4JJ39T", conversationScheme: "zcode",
        progressConfigFile: "cli/config.json", makeMonitor: { ZCodeMonitor(io: $0) })

    package static func databaseOverride(_ environment: [String: String]) -> String? {
        let paths = Set(["ZCODE_SESSION_DB_PATH", "ZCODE_SESSION_DB"].compactMap { environment[$0] }.filter { !$0.isEmpty })
        // Swift's environment dictionary cannot recover Node's insertion order.
        return paths.count > 1 ? "" : paths.first
    }

    static func databaseLocation(home: URL, environmentPath: String?, config: Data?) throws -> URL? {
        var path = environmentPath
        if path == nil, let config {
            let root = try JSONFieldView.document(config, maximumBytes: 1 << 20).fields(["storage"])
            if let storage = root["storage"], let value = try storage.fields(["sessionDbPath"])["sessionDbPath"] {
                guard let configured = value.string(limit: 32769) else { throw JSONFieldView.Failure.malformed }
                path = configured
            }
        }
        guard let path else { return nil }
        guard !path.isEmpty, path.utf8.count <= 32768, !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw JSONFieldView.Failure.malformed
        }
        if path.hasPrefix("~/") { return home.deletingLastPathComponent().appendingPathComponent(String(path.dropFirst(2)), isDirectory: false) }
        guard (path as NSString).isAbsolutePath || path.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil else {
            throw JSONFieldView.Failure.malformed
        }
        return URL(fileURLWithPath: path, isDirectory: false)
    }

    package static func destination(workspace: String?) -> URL? {
        guard let workspace, workspace.utf8.count <= 32768, !workspace.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              (workspace.hasPrefix("/") && !workspace.hasPrefix("//")) ||
              workspace.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil else { return nil }
        var url = URLComponents()
        url.scheme = "zcode"; url.host = "workspace"; url.path = "/open"
        url.queryItems = [.init(name: "path", value: workspace)]
        // URLSearchParams on the receiver decodes a literal plus as a space.
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return url.url
    }

    package static func validDestination(_ url: URL) -> Bool {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        return query?.count == 1 && query?.first?.name == "path" && destination(workspace: query?.first?.value) == url
    }
}

actor ZCodeMonitor: LocalHarnessMonitor, LocalHarnessQuotaSource {
    let io: LocalHarnessIO
    private var configStamp: PlatformFileMetadata?
    private var watcher: ActivityLogWatcher?
    private var store: ZCodeStore?
    private var baseline = Date.distantFuture
    private var generation = UUID()
    private var publish: (@Sendable (HarnessActivity) async -> Void)?
    private var quotaObserver: (@Sendable (LocalQuotaFactory?) async -> Void)?
    private var policy = ActivityRefreshPolicy.collapsed
    private var previous: HarnessActivity?
    private var stamps: [PlatformFileMetadata?] = []
    private var initialRead = true
    private var historicalThrough: [String: Date] = [:]
    init(io: LocalHarnessIO) { self.io = io }
    func observeQuota(_ observer: @escaping @Sendable (LocalQuotaFactory?) async -> Void) { quotaObserver = observer }
    func start(home: URL, policy: ActivityRefreshPolicy, publish: @escaping @Sendable (HarnessActivity) async -> Void) async {
        stop()
        self.store = .init(home: home, files: io.files)
        self.publish = publish; self.policy = policy; baseline = io.now()
        let version = generation
        watcher = ActivityLogWatcher(files: io.files, events: io.events, interval: policy.interval, fileExtensions: nil) { [weak self] _ in
            Task { await self?.refresh(version) }
        }
        await refresh(version)
        if generation == version, let read = io.zcodeQuota {
            let clock = io.now
            await quotaObserver? { home, _, _, output in ZCodeQuotaCoordinator(home: home, read: read, clock: clock, output: output) }
        }
    }
    func stop() {
        generation = UUID(); watcher?.stop(); watcher = nil; store = nil; previous = nil; publish = nil; stamps = []; configStamp = nil; initialRead = true; historicalThrough = [:]
    }
    func refresh() async { await refresh(generation) }
    func updatePolicy(_ policy: ActivityRefreshPolicy) async { self.policy = policy; await refresh() }

    private func refresh(_ version: UUID) async {
        guard version == generation, var store, let publish else { return }
        let config = store.home.appendingPathComponent("cli/config.json")
        let stamp = io.files.metadata(config)
        if stamps.isEmpty || configStamp != stamp {
            do {
                let bytes = try io.zcodeDatabasePath == nil && stamp != nil ? io.files.readRegularFile(config, maximumBytes: 1 << 20) : nil
                let path = try ZCodeHarness.databaseLocation(home: store.home, environmentPath: io.zcodeDatabasePath, config: bytes)
                if store.override != path { initialRead = true; stamps = []; historicalThrough = [:]; baseline = io.now() }
                store.override = path; self.store = store; configStamp = stamp
            } catch {
                watcher?.update([store.home, config.deletingLastPathComponent(), config], interval: policy.interval)
                watcher?.poll(after: 15)
                stamps = []
                let snapshot = HarnessActivity(status: .unavailable)
                if previous != snapshot { previous = snapshot; await publish(snapshot) }
                return
            }
        }
        let db = store.database, directory = db.deletingLastPathComponent()
        let receipts = ZCodeSetup.directory(store.home)
        let files = [db, URL(fileURLWithPath: db.path + "-wal"), URL(fileURLWithPath: db.path + "-shm"), receipts]
        watcher?.update([store.home, config.deletingLastPathComponent(), config, directory] + files, interval: policy.interval)
        let active = previous?.activities.contains { $0.phase == .running || $0.phase == .waitingForInput } == true
        watcher?.poll(after: active ? policy.interval : 15)
        let next = files.map(io.files.metadata)
        guard next != stamps else { return }
        var snapshot = HarnessActivity(status: .ready)
        do {
            let turns = try store.turns(since: io.now().addingTimeInterval(-86400))
            for var turn in turns {
                if let receipt = ZCodeHook.progress(for: turn, home: store.home, files: io.files),
                   receipt.at > (turn.progress?.at ?? .distantPast) { turn.progress = receipt }
                if initialRead { historicalThrough[turn.session] = max(baseline, turn.last) }
                let cutoff = historicalThrough[turn.session] ?? baseline
                let (task, requests) = turn.project(baseline: cutoff)
                snapshot.activities.append(task); snapshot.requests += requests
                snapshot.conversationURLs[task.id] = ZCodeHarness.destination(workspace: turn.workspace)
            }
            let visible = Set(turns.map(\.session))
            historicalThrough = historicalThrough.filter { visible.contains($0.key) }
            initialRead = false; stamps = next
        } catch ReadOnlySQLite.Failure.missing {
            snapshot.status = .missing
            initialRead = false; stamps = next
        } catch {
            snapshot = previous ?? snapshot; snapshot.status = .unavailable
        }
        if snapshot != previous { previous = snapshot; await publish(snapshot) }
    }
}
