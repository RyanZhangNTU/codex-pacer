import Foundation

package enum MiniMaxHarness {
    package static let definition = LocalHarnessDefinition(descriptor: .init(id: .miniMax, name: "MiniMax Code", symbol: "waveform",
        brand: .init(dark: .init(0xB2DE78), light: .init(0x517719), accentLift: 0.54, accentLuminance: 0.16),
        website: URL(string: "https://agent.minimax.io/download"), balance: .quotaWindows, hasRateDisplay: true,
        hasTaskProgress: true, progressConnector: true), platforms: [.macOS, .windows], home: ".minimax",
        dataFile: "v2/sqlite/runtime-state.sqlite", windowsExecutables: ["Programs/MiniMax Code/MiniMax Code.exe", "MiniMax Code/MiniMax Code.exe"], macCLIName: "mcode",
        macApplicationNames: ["MiniMax Code", "MiniMax Agent", "MiniMax"], macBundleIdentifiers: ["com.minimax.agent", "com.minimax.agent.cn"],
        macTeamIdentifier: "6A268D27Y7", progressConfigFile: "mcp.json", makeMonitor: { MiniMaxMonitor(io: $0) })

    static func environmentHome(_ environment: [String: String]) -> String? {
        for key in ["MINIMAX_DATA_DIR", "MAVIS_DATA_DIR"] {
            if let path = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty { return path }
        }
        return nil
    }
}

actor MiniMaxMonitor: LocalHarnessMonitor, LocalHarnessQuotaSource {
    private let io: LocalHarnessIO
    private var watcher: ActivityLogWatcher?
    private var store: MiniMaxStore?
    private var version = UUID()
    private var publish: (@Sendable (HarnessActivity) async -> Void)?
    private var quotaObserver: (@Sendable (LocalQuotaFactory?) async -> Void)?
    private var baseline = Date.distantFuture
    private var first = true
    private var historical: [String: Date] = [:]
    private var previous: HarnessActivity?
    private var policy = ActivityRefreshPolicy.collapsed
    private var stamps: [PlatformFileMetadata?] = []
    private var cached: [MiniMaxStore.Turn] = []
    private struct PermissionSnapshot {
        let turnID: String
        let stamps: [URL: PlatformFileMetadata]
        let requests: [PendingAttentionRequest]
    }
    private var permissions: [String: PermissionSnapshot] = [:]

    init(io: LocalHarnessIO) { self.io = io }
    func observeQuota(_ observer: @escaping @Sendable (LocalQuotaFactory?) async -> Void) { quotaObserver = observer }
    func start(home: URL, policy: ActivityRefreshPolicy, publish: @escaping @Sendable (HarnessActivity) async -> Void) async {
        stop()
        store = MiniMaxStore(home: home, files: io.files)
        self.policy = policy
        self.publish = publish
        baseline = io.now()
        let generation = version
        watcher = ActivityLogWatcher(files: io.files, events: io.events, interval: policy.interval, fileExtensions: nil) { [weak self] _ in
            Task { await self?.refresh(generation) }
        }
        await refresh(generation)
        if version == generation, let read = io.miniMaxQuota {
            let clock = io.now
            await quotaObserver? { home, _, _, output in MiniMaxQuotaCoordinator(home: home, read: read, clock: clock, output: output) }
        }
    }
    func stop() {
        version = UUID(); watcher?.stop(); watcher = nil; store = nil; publish = nil
        previous = nil; stamps = []; cached = []; historical = [:]; permissions = [:]; first = true
    }
    func updatePolicy(_ policy: ActivityRefreshPolicy) async { self.policy = policy; await refresh() }
    func refresh() async { await refresh(version) }

    private func refresh(_ generation: UUID) async {
        guard version == generation, let store, let publish else { return }
        let db = store.database, now = io.now()
        let dbFiles = [db, URL(fileURLWithPath: db.path + "-wal"), URL(fileURLWithPath: db.path + "-shm")]
        let next = dbFiles.map(io.files.metadata)
        var watched = [store.home, db.deletingLastPathComponent()] + dbFiles
        var snapshot = HarnessActivity(status: .ready)
        do {
            // An active turn's renewable lease can expire even without another write.
            if next != stamps || cached.contains(where: { ($0.leaseUntil ?? .distantFuture) <= now }) {
                cached = try store.turns(at: now); stamps = next
            }
            let logs = store.home.appendingPathComponent("v2/observability/logs/sessions")
            var currentPermissions: [String: PermissionSnapshot] = [:]
            for var turn in cached {
                if turn.active {
                    let files = MiniMaxPermissions.logs(for: turn, root: logs, files: io.files)
                    watched += files + [logs.appendingPathComponent(turn.session)]
                    var logStamps: [URL: PlatformFileMetadata] = [:]
                    for file in files { logStamps[file] = io.files.metadata(file) }
                    if let saved = permissions[turn.session], saved.turnID == turn.id, saved.stamps == logStamps {
                        turn.requests += saved.requests
                        currentPermissions[turn.session] = saved
                    } else {
                        let questions = turn.requests.count
                        MiniMaxPermissions.apply(files, to: &turn, files: io.files)
                        currentPermissions[turn.session] = PermissionSnapshot(turnID: turn.id, stamps: logStamps,
                            requests: Array(turn.requests.dropFirst(questions)))
                    }
                }
                if first { historical[turn.session] = max(baseline, turn.last, turn.requests.map(\.detectedAt).max() ?? baseline) }
                let (row, requests) = turn.project(baseline: historical[turn.session] ?? baseline)
                snapshot.activities.append(row)
                snapshot.requests += requests
            }
            permissions = currentPermissions
            first = false
        } catch ReadOnlySQLite.Failure.missing {
            snapshot.status = .missing; cached = []; stamps = []; first = false
        } catch ReadOnlySQLite.Failure.incompatible {
            snapshot.status = .incompatible; stamps = []
        } catch {
            snapshot = previous ?? snapshot; snapshot.status = .unavailable; stamps = []
        }
        watcher?.update(watched, interval: policy.interval)
        watcher?.poll(after: cached.contains(where: \.active) ? policy.interval : 15)
        if previous != snapshot { previous = snapshot; await publish(snapshot) }
    }
}
