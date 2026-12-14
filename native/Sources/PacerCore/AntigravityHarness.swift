import Foundation

enum AntigravityHarness {
    static let definition = LocalHarnessDefinition(descriptor: .init(id: .antigravity, name: "Antigravity", symbol: "a.circle",
        brand: .init(dark: .init(0xA5CAFF), light: .init(0x285CAD), accentLift: 0.32, accentLuminance: 0.105),
        website: URL(string: "https://antigravity.google/"), balance: .quotaWindows, hasRateDisplay: true,
        hasTaskProgress: true, progressConnector: true, quotaGroups: AntigravityQuotaGroup.options),
        platforms: [.macOS, .windows], home: ".gemini/antigravity", detectsDataDirectory: true, dataFile: "conversation_summaries.db",
        windowsExecutables: ["antigravity/Antigravity.exe", "Programs/antigravity/Antigravity.exe"],
        macApplicationNames: ["Antigravity"], macBundleIdentifiers: ["com.google.antigravity"], macTeamIdentifier: "EQHXZ8M8AV",
        installsProgressPlugin: true,
        cliCommand: "agy", cliHome: ".gemini/antigravity-cli", windowsCLIExecutables: ["agy/bin/agy.exe"],
        makeMonitor: { AntigravityMonitor(io: $0) })
}

/// CLI conversations get their own session spelling, so a task, its requests and its
/// route never mix with the App's. The UUID itself stays raw in SQL and file names.
package enum AntigravitySession {
    package static let cliPrefix = "cli-"
    package static func cli(_ id: String) -> String { cliPrefix + id }
    package static func isCLI(_ session: String?) -> Bool { cliConversation(session) != nil }
    /// The conversation UUID of a CLI session, nil for any other spelling.
    package static func cliConversation(_ session: String?) -> String? {
        guard let session, session.hasPrefix(cliPrefix) else { return nil }
        let id = String(session.dropFirst(cliPrefix.count))
        return AntigravityStore.uuid(id) == id ? id : nil
    }
    /// The files an agy process holds open while a CLI conversation runs: the
    /// conversation's presence lock (roots only) and its database.
    package static func cliFiles(_ session: String, cliHome: URL) -> [URL]? {
        guard let id = cliConversation(session) else { return nil }
        return [cliHome.appendingPathComponent("presence/\(id).lock", isDirectory: false),
                cliHome.appendingPathComponent("conversations/\(id).db", isDirectory: false)]
    }
}

extension SessionActivity {
    /// A task whose app Pacer finds from the process running it: a terminal or
    /// another embedding app. An Antigravity CLI task runs in a terminal.
    package var tracksHostApplication: Bool {
        provider == .claude || launchedByEmbeddingApp || (provider == .antigravity && AntigravitySession.isCLI(threadID))
    }
}

actor AntigravityMonitor: LocalHarnessMonitor, LocalHarnessQuotaSource {
    private var quotaObserver: (@Sendable (LocalQuotaFactory?) async -> Void)?
    func observeQuota(_ observer: @escaping @Sendable (LocalQuotaFactory?) async -> Void) {
        quotaObserver = observer
    }

    private struct Cached {
        let db: URL
        let wal: URL
        let shm: URL
        let log: URL
        var blockedLogDirectory: URL?
        var retryTrajectory = false
        var needsInspection = false
        init(_ store: AntigravityStore, id: String) {
            db = store.conversationURL(id)
            wal = URL(fileURLWithPath: db.path + "-wal", isDirectory: false)
            shm = URL(fileURLWithPath: db.path + "-shm", isDirectory: false)
            log = store.transcriptURL(id)
        }
        func databaseStamps(_ files: any PlatformFileSystem) -> [PlatformFileMetadata?] {
            [files.metadata(db), files.metadata(wal), files.metadata(shm)]
        }
        mutating func updateTranscript(files: any PlatformFileSystem) -> Bool {
            let before = transcript.stamp
            guard let stamp = files.metadata(log), stamp.isRegularFile else {
                transcript = .init()
                return before != nil
            }
            guard stamp != before else { return false }
            if let blockedLogDirectory, files.metadata(blockedLogDirectory)?.isDirectory != true { return false }
            // A cached tail never authorizes a new read through a replaced ancestor.
            let logs = log.deletingLastPathComponent(), system = logs.deletingLastPathComponent()
            let conversation = system.deletingLastPathComponent(), brain = conversation.deletingLastPathComponent()
            blockedLogDirectory = [brain, conversation, system, logs].first { files.metadata($0)?.isDirectory != true }
            if blockedLogDirectory == nil { transcript.read(log, files: files) }
            else { transcript = .init() }
            return before != transcript.stamp
        }
        var trajectory: AntigravityStore.Trajectory?
        var transcript = AntigravityTranscript()
        var progressToolHistory = AntigravityProjection.ProgressToolHistory()
        var metadata = AntigravityProjection.Enrichment()
        var stamps: [PlatformFileMetadata?] = []
        var summary: AntigravityStore.Summary?
        var turn: AntigravityProjection.Turn?
        var witnessed: String?
        var lastInspection: UInt64 = 0
        var gap: Date?
    }

    /// One data folder: the App's, which has a local service to ask, or the agy CLI's.
    /// Each keeps its own caches and baseline, so one appearing, failing or losing its
    /// service never replays or retires the other's tasks.
    private struct Root {
        let store: AntigravityStore
        let scope: String
        var cache: [String: Cached] = [:]
        var summaryCache: (stamps: [PlatformFileMetadata?], rows: [AntigravityStore.Summary])?
        var watermark: Date?
        var lastProgressToolAt: Date?

        init(_ store: AntigravityStore) {
            self.store = store
            scope = CompletionDismissalStore.digest(["antigravity-home", store.home.standardizedFileURL.path])
        }
        var owner: AntigravityStore.Owner { store.owner }
        func thread(_ id: String) -> String { owner == .cli ? AntigravitySession.cli(id) : id }
        func owns(_ activity: SessionActivity) -> Bool { AntigravitySession.isCLI(activity.threadID) == (owner == .cli) }
    }

    private struct Part {
        var root: Root
        var status: HarnessSourceStatus
        var activities: [SessionActivity] = []
        var requests: [PendingAttentionRequest] = []
        var missed: MissedProgressConversation?
        var watched: [URL] = []
    }

    private let io: LocalHarnessIO
    private var app: Root?
    private var cli: Root?
    /// The App folder's scope stays the feed's, whichever folders hold tasks.
    private var scope: String?
    private var client: AntigravityLocalClient?
    private var watcher: ActivityLogWatcher?
    private var urls: [URL] = []
    private let schedule: ActivityLogWatcher.Schedule
    private var retryFiles = false
    private var publish: (@Sendable (HarnessActivity) async -> Void)?
    private var generation: UInt64 = 0
    private var reading = false, dirty = false
    private var disagreements = Set<String>()
    private var policy = ActivityRefreshPolicy.collapsed
    private var hubGeneration: UInt64?
    private var pass: UInt64 = 0
    private var previous: HarnessActivity?

    init(io: LocalHarnessIO, schedule: @escaping ActivityLogWatcher.Schedule = ActivityLogWatcher.dispatchAfter) {
        self.io = io; self.schedule = schedule
    }

    func start(home: URL, policy: ActivityRefreshPolicy, publish: @escaping @Sendable (HarnessActivity) async -> Void) async {
        let old = reset()
        let current = generation
        await old?.revoke()
        guard generation == current else { return }
        let store = AntigravityStore(home: home, files: io.files)
        scope = Root(store).scope
        let cliStore = io.antigravityCLIHome.map { AntigravityStore(home: $0, files: io.files, owner: .cli) }
        // A chosen App folder that is the CLI's own is read once, as the CLI's.
        if let cliStore, Self.sameFolder(cliStore.home, store.home) {
            app = nil
        } else {
            app = Root(store)
            client = AntigravityLocalClient(home: home, io: io)
        }
        cli = cliStore.map(Root.init)
        self.policy = policy; self.publish = publish
        let watcher = ActivityLogWatcher(files: io.files, events: io.events, interval: policy.interval, maximumDirectoryWatches: 5,
                                         fileExtensions: nil, schedule: schedule) { [weak self] discover in
            Task { await self?.refresh(ifCurrent: current, discover: discover) }
        }
        self.watcher = watcher
        urls = baseURLs()
        watcher.update(urls, interval: policy.interval)
        _ = await watcher.activeWatchCount()
        await refresh(ifCurrent: current)
    }

    private static func sameFolder(_ a: URL, _ b: URL) -> Bool {
        let left = a.standardizedFileURL.path, right = b.standardizedFileURL.path
        #if os(Windows)
        return left.lowercased() == right.lowercased()
        #else
        return left == right
        #endif
    }

    private func baseURLs(_ store: AntigravityStore) -> [URL] {
        var directory = store.home
        while io.files.metadata(directory)?.isDirectory != true {
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path || parent.path.isEmpty { break }
            directory = parent
        }
        // Only the App writes a hub for its local service.
        let daemon = store.owner == .app ? [store.home.appendingPathComponent("daemon", isDirectory: true)] : []
        return [directory] + daemon + [store.conversationsDirectory, store.summariesURL, sidecar(store.summariesURL)]
    }

    private func baseURLs() -> [URL] {
        Self.unique([app, cli].compactMap { $0 }.flatMap { baseURLs($0.store) })
    }

    private static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    private func sidecar(_ url: URL) -> URL { URL(fileURLWithPath: url.path + "-wal", isDirectory: false) }

    private func reset() -> AntigravityLocalClient? {
        generation &+= 1; reading = false; dirty = false
        watcher?.stop(); watcher = nil
        app = nil; cli = nil; scope = nil; publish = nil; previous = nil; hubGeneration = nil
        defer { client = nil }
        return client
    }
    func stop() async { await reset()?.revoke() }
    func updatePolicy(_ policy: ActivityRefreshPolicy) async {
        guard policy != self.policy else { return }
        self.policy = policy
        await refresh()
    }
    private func refresh(ifCurrent current: UInt64, discover: Bool = false) async {
        guard current == generation else { return }
        // A new conversation DB can appear while the open summary DB and WAL
        // still have their old Windows timestamps.
        if discover { app?.summaryCache = nil; cli?.summaryCache = nil }
        await refresh()
    }
    func refresh() async {
        guard app != nil || cli != nil, let publish else { return }
        if reading {
            dirty = true
            if let client, let hubGeneration { _ = await client.isCurrent(hubGeneration) }
            return
        }
        reading = true
        let current = generation
        disagreements.removeAll()
        var attempts = 0, rechecked = false
        repeat {
            attempts += 1
            dirty = false
            let retryIDs = disagreements
            disagreements.removeAll(); retryFiles = false
            let observation = await reconcile(generation: current, rechecking: retryIDs)
            guard current == generation else { return }
            if !disagreements.isEmpty && !rechecked {
                rechecked = true
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard current == generation else { return }
                continue
            }
            if let observation, !dirty, observation != previous { previous = observation; await publish(observation) }
            guard current == generation else { return }
            if !dirty || attempts >= 3 { break }
        } while true
        reading = false
        let cached = [app, cli].compactMap { $0 }.flatMap { $0.cache.values }
        let active = previous?.activities.contains { [.running, .waitingForInput].contains($0.phase) } == true ||
            cached.contains { $0.summary?.running == true || $0.summary?.background == true }
        if dirty || !disagreements.isEmpty || retryFiles || active {
            watcher?.poll(after: policy.interval)
        } else {
            watcher?.poll(after: hubGeneration == nil ? 60 : 15, requiresDiscovery: true)
        }
    }

    private func reconcile(generation current: UInt64, rechecking: Set<String>) async -> HarnessActivity? {
        var session: UInt64?
        if app != nil, let client {
            session = await client.discover()
            guard current == generation else { return nil }
            if session != hubGeneration {
                // A new or lost service rebaselines the App's tasks only.
                if var root = app {
                    root.watermark = nil
                    for key in root.cache.keys { root.cache[key]?.metadata = .init(); root.cache[key]?.witnessed = nil; root.cache[key]?.gap = nil }
                    app = root
                }
                hubGeneration = session
                if let session {
                    await quotaObserver? { home, credential, history, output in
                        AntigravityQuotaCoordinator(client: client, session: session, home: home, credential: credential,
                                                    history: history, output: output)
                    }
                } else { await quotaObserver?(nil) }
                guard current == generation else { return nil }
            }
        }
        var parts: [Part] = []
        for root in [app, cli].compactMap({ $0 }) {
            guard let part = await reconcile(root, session: root.owner == .app ? session : nil, generation: current, rechecking: rechecking),
                  current == generation else { return nil }
            parts.append(part)
        }
        guard !dirty, disagreements.isEmpty || !rechecking.isEmpty else { return nil }
        let statuses = Set(parts.map(\.status))
        var value = HarnessActivity(status: statuses.contains(.ready) ? .ready : statuses.contains(.incompatible) ? .incompatible
                                    : statuses.contains(.unavailable) ? .unavailable : .missing)
        value.scope = scope
        for index in parts.indices {
            value.activities += parts[index].activities
            value.requests += parts[index].requests
            if let missed = parts[index].missed { value.missedProgressConversation = missed }
            // A folder confirmed empty or absent is a baseline too, so the CLI's first
            // task can still announce its ending.
            if parts[index].root.watermark == nil,
               parts[index].status == .ready || (parts[index].status == .missing && parts[index].root.owner == .cli) {
                parts[index].root.watermark = io.now()
            }
            if parts[index].root.owner == .app { app = parts[index].root } else { cli = parts[index].root }
        }
        let progressToolAt = parts.compactMap(\.root.lastProgressToolAt).max()
        if value.requestsProgressApproval || (value.missedProgressConversation?.firstInputAt ?? .distantPast) <= (progressToolAt ?? .distantPast) {
            value.missedProgressConversation = nil
        }
        urls = Self.unique(parts.flatMap(\.watched)); watcher?.update(urls, interval: policy.interval)
        return value
    }

    /// One folder's pass. Nil abandons the whole pass: a newer generation, or files
    /// that changed while they were read.
    private func reconcile(_ initial: Root, session: UInt64?, generation current: UInt64, rechecking: Set<String>) async -> Part? {
        var root = initial
        let store = root.store
        let summaryFiles = [store.summariesURL, sidecar(store.summariesURL),
                            URL(fileURLWithPath: store.summariesURL.path + "-shm", isDirectory: false),
                            URL(fileURLWithPath: store.summariesURL.path + "-journal", isDirectory: false)]
        let summaryStamps = summaryFiles.map { io.files.metadata($0) }
        let rows: [AntigravityStore.Summary]
        do {
            if let summaryCache = root.summaryCache, summaryCache.stamps == summaryStamps { rows = summaryCache.rows }
            else { rows = try store.summaries(includeDatabaseDates: false) }
        } catch {
            if error as? AntigravityStore.Failure == .retrySoon { retryFiles = true }
            root.watermark = nil; root.cache = [:]; root.summaryCache = nil
            var part = Part(root: root, status: .unavailable)
            if let failure = error as? AntigravityStore.Failure {
                switch failure { case .missing: part.status = .missing; case .incompatible: part.status = .incompatible; default: break }
            }
            part.activities = previous?.activities.filter(root.owns).map { old in
                var row = old
                if [.running, .waitingForInput].contains(row.phase) { row.markSourceUnavailable() }
                return row
            } ?? []
            part.watched = baseURLs(store)
            return part
        }
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Park orphans, cycles and paths deeper than the grouping layer can resolve.
        func ancestors(_ row: AntigravityStore.Summary) -> [String]? {
            var path: [String] = [], item = row
            while let parent = item.parent {
                guard path.count < 63, parent != row.id, !path.contains(parent), let next = byID[parent] else { return nil }
                path.append(parent); item = next
            }
            return item.depth == 0 ? path : nil
        }
        var family = [(AntigravityStore.Summary, [String])]()
        for row in byID.values { if let parents = ancestors(row) { family.append((row, parents)) } }
        // Read children first so an idle parent cannot end before its owned descendants.
        family.sort { $0.1.count == $1.1.count ? $0.0.id < $1.0.id : $0.1.count > $1.1.count }
        var next: [String: Cached] = [:], activeParents = Set<String>(), watched = baseURLs(store)
        pass &+= 1
        var hot = [AntigravityStore.Summary]()
        for index in family.indices {
            var row = family[index].0
            var item = root.cache[row.id] ?? Cached(store, id: row.id)
            let stamps = item.databaseStamps(io.files)
            if let db = stamps[0], db.isRegularFile { row.updated = max(row.updated, db.modified) }
            family[index].0 = row
            let filesChanged = item.stamps != stamps
            let changed = row != item.summary || filesChanged
            if changed || item.retryTrajectory || rechecking.contains(row.id) {
                item.retryTrajectory = false
                let trajectory: AntigravityStore.Trajectory?
                do { trajectory = try store.trajectory(row) }
                catch {
                    trajectory = nil
                    item.retryTrajectory = error as? AntigravityStore.Failure == .unavailable || error as? AntigravityStore.Failure == .retrySoon
                    if item.retryTrajectory { retryFiles = true }
                }
                let replaced = item.trajectory?.id != trajectory?.id ||
                    (trajectory?.last?.index ?? -1) < (item.trajectory?.last?.index ?? -1) ||
                    item.stamps.first.flatMap({ $0?.identity }) != stamps[0]?.identity
                if replaced { item.progressToolHistory = .init() }
                if replaced || item.trajectory?.anchor?.index != trajectory?.anchor?.index ||
                    item.trajectory?.anchor?.type != trajectory?.anchor?.type {
                    item.metadata = .init(); item.transcript = .init(); item.witnessed = nil; item.turn = nil
                }
                item.trajectory = trajectory
            }
            let transcriptChanged = item.updateTranscript(files: io.files)
            if item.summary != nil && (changed || transcriptChanged) { item.needsInspection = true }
            let open = item.trajectory?.unresolved.isEmpty == false
            // An idle summary can lag an input or a completed tool before the next
            // planner is written. Historical completed planners need no API poll.
            let lacksEnding = item.trajectory?.last.map { last in
                let status = AntigravityProjection.Status(database: last.status, owner: store.owner)
                return status != .canceled && !(last.type == 15 && status == .done)
            } ?? false
            let settled = item.trajectory?.tail.last {
                $0.type == 15 && AntigravityProjection.Status(database: $0.status, owner: store.owner)?.settled == true
            }
            let needsFinalCall = root.watermark.map { row.updated > $0 } == true &&
                settled.map { $0.index != item.metadata.fetchedPlanner } == true
            if needsFinalCall || row.running || row.background || open || lacksEnding || item.metadata.runState == .running ||
                item.needsInspection || item.metadata.conflictingState {
                hot.append(row)
            }
            // The App's service supplies live state; the CLI's evidence comes from its files.
            if changed || (store.owner == .app && session == nil) { item.metadata.fresh = false; item.metadata.runState = nil }
            item.stamps = stamps; item.summary = row
            next[row.id] = item
        }
        hot.sort { lhs, rhs in
            let a = next[lhs.id]?.lastInspection ?? 0, b = next[rhs.id]?.lastInspection ?? 0
            return a == b ? lhs.updated > rhs.updated : a < b
        }
        let selected = Set(hot.prefix(16).map(\.id))
        let holders = cliHolders(family: family, cache: next, store: store)
        let prior = Dictionary((previous?.activities ?? []).map { ($0.threadID ?? $0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var childEnd: [String: Date] = [:], unconfirmedParents = Set<String>()
        var part = Part(root: root, status: .ready)
        var progressToolAt = root.lastProgressToolAt
        for (row, parents) in family {
            guard var item = next[row.id] else { continue }
            if selected.contains(row.id) { watched += [item.db, item.wal, item.log] }
            if selected.contains(row.id), let trajectory = item.trajectory {
                if store.owner == .cli {
                    item.lastInspection = pass; item.needsInspection = false
                    enrichCLI(&item.metadata, store: store, row: row, trajectory: trajectory, root: parents.last ?? row.id)
                    if item.databaseStamps(io.files) != item.stamps { dirty = true; return nil }
                } else if let session, let client, let id = UUID(uuidString: row.id) {
                    item.lastInspection = pass; item.needsInspection = false
                    await enrich(&item.metadata, row: row, trajectory: trajectory, id: id,
                                 root: parents.last ?? row.id, client: client, session: session)
                    guard current == generation else { return nil }
                    if item.databaseStamps(io.files) != item.stamps { dirty = true; return nil }
                }
            }
            let latestPlanner = item.trajectory?.tail.last {
                $0.type == 15 && AntigravityProjection.Status(database: $0.status, owner: store.owner) == .done
            }?.index ?? item.metadata.planner?.index
            if let session, let client, let id = latestPlanner.flatMap({ item.transcript.records[$0]?.model }) ?? item.metadata.call?.modelID {
                item.metadata.catalog = await client.modelCatalog(for: id, session: session)
                guard current == generation else { return nil }
            }
            if item.metadata.conflictingState { disagreements.insert(row.id) }
            if item.metadata.conflictingFamily { next[row.id] = item; continue }
            var result = AntigravityProjection.project(row, trajectory: item.trajectory, transcript: item.transcript, live: item.metadata,
                dependent: activeParents.contains(row.id), unconfirmedDependent: unconfirmedParents.contains(row.id),
                watermark: item.gap ?? root.watermark, turnCache: &item.turn, witnessed: item.witnessed, previous: prior[root.thread(row.id)],
                dependentEnded: childEnd[row.id], scope: root.scope, owner: store.owner)
            // A CLI turn whose agy process is gone cannot still be running or waiting.
            if let holders, holders.checked.contains(row.id), holders.live[row.id] == nil,
               [.running, .waitingForInput].contains(result.activity.phase) {
                result.activity.markSourceUnavailable(); result.request = nil
            }
            if result.needsRecheck { disagreements.insert(row.id) }
            if [.running, .waitingForInput].contains(result.activity.phase) {
                activeParents.formUnion(parents); item.witnessed = result.activity.turnID
            } else if result.activity.phase == .unknown {
                if row.running || row.background || unconfirmedParents.contains(row.id) { unconfirmedParents.formUnion(parents) }
                item.witnessed = nil; item.gap = io.now()
            } else if let ended = result.activity.phaseChangedAt {
                for parent in parents { childEnd[parent] = max(childEnd[parent] ?? ended, ended) }
            }
            // Report and approval evidence counts from either folder. Only the App's
            // history can show a missed report: the CLI often omits its model's tool list.
            let miss = item.progressToolHistory.observe(row, trajectory: item.trajectory, transcript: item.transcript, live: item.metadata)
            if store.owner == .app, let miss, miss.firstInputAt > (part.missed?.firstInputAt ?? .distantPast) { part.missed = miss }
            if let at = item.progressToolHistory.lastProgressToolAt { progressToolAt = max(progressToolAt ?? .distantPast, at) }
            next[row.id] = item
            part.activities.append(result.activity)
            if let request = result.request { part.requests.append(request) }
        }
        if let session, let client {
            guard await client.isCurrent(session, checkDirectory: true) else { if current == generation { dirty = true }; return nil }
            guard current == generation else { return nil }
        }
        // SQL and Connect are independent snapshots. Reconcile a changed request
        // before publishing, including when no server was available for the pass.
        if summaryFiles.map({ io.files.metadata($0) }) != summaryStamps, (try? store.summaries(includeDatabaseDates: false)) != rows {
            dirty = true; return nil
        }
        let visible = Set(part.activities.compactMap(\.threadID))
        let orphans = Set(family.compactMap { row, parents in
            parents.contains(where: { !visible.contains(root.thread($0)) }) ? root.thread(row.id) : nil
        })
        part.activities.removeAll { $0.threadID.map(orphans.contains) == true }
        part.requests.removeAll { orphans.contains($0.threadID) }
        root.lastProgressToolAt = progressToolAt
        root.summaryCache = (summaryStamps, rows)
        root.cache = next
        part.root = root
        part.watched = watched
        return part
    }

    /// The agy processes holding each open-looking CLI conversation: its root's presence
    /// lock or its own database. Nil for the App's folder or a host that cannot look.
    private func cliHolders(family: [(AntigravityStore.Summary, [String])], cache: [String: Cached],
                            store: AntigravityStore) -> (checked: Set<String>, live: [String: Int32])? {
        guard store.owner == .cli, let host = io.antigravity else { return nil }
        var files: [String: [URL]] = [:]
        for (row, parents) in family {
            guard let trajectory = cache[row.id]?.trajectory else { continue }
            let open = !trajectory.unresolved.isEmpty || trajectory.tail.contains {
                AntigravityProjection.Status(database: $0.status, owner: .cli)?.settled != true
            }
            if open || row.running || row.background {
                files[row.id] = [store.presenceURL(parents.last ?? row.id), store.conversationURL(row.id)]
            }
        }
        guard !files.isEmpty, let live = host.cliHolders(files) else { return nil }
        return (Set(files.keys), live)
    }

    private func enrichCLI(_ live: inout AntigravityProjection.Enrichment, store: AntigravityStore, row: AntigravityStore.Summary,
                           trajectory: AntigravityStore.Trajectory, root: String) {
        live.fresh = false
        live.runState = nil
        let settled = trajectory.tail.last { $0.type == 15 && AntigravityProjection.Status(database: $0.status, owner: .cli)?.settled == true }
        let evidence: AntigravityStore.CLIEvidence
        do {
            evidence = try store.cliEvidence(row, trajectory: trajectory, root: root,
                                             readCalls: settled.map { $0.index != live.fetchedPlanner } ?? false,
                                             readChild: row.parent != nil && live.child == nil)
        } catch AntigravityStore.Failure.retrySoon {
            retryFiles = true; return
        } catch {
            // An unreadable record leaves the step statuses from SQL in charge.
            return
        }
        live.steps = Dictionary(evidence.steps.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        live.conflictingState = false
        live.fresh = true
        if let first = trajectory.firstPlanner, let visible = live.steps[first]?.viewable { live.firstViewable = visible }
        let planners = evidence.steps.filter { $0.type == 15 && $0.status?.settled == true }.sorted { $0.index < $1.index }
        if let planner = planners.last {
            live.planner = planner
            if let calls = evidence.calls {
                live.responses = planners.compactMap { step in calls[step.index].map { (step, $0) } }
                live.fetchedPlanner = planner.index
            }
        }
        if row.parent != nil {
            if evidence.conflictingFamily { live.conflictingFamily = true }
            else if let child = evidence.child { live.child = child; live.conflictingFamily = false }
        }
    }

    private func enrich(_ live: inout AntigravityProjection.Enrichment, row: AntigravityStore.Summary,
                        trajectory: AntigravityStore.Trajectory, id: UUID, root: String,
                        client: AntigravityLocalClient, session: UInt64) async {
        guard let offset = trajectory.tail.first?.index else { return }
        live.fresh = false
        live.runState = nil
        do {
            do {
                let data = try await client.call(.conversation(id), generation: session)
                let envelope = try JSONFieldView.document(data)
                let record = try (envelope.fields(["conversation"])["conversation"] ?? envelope).fields(["id", "state"])
                guard AntigravityStore.uuid(record["id"]?.string()) == row.id else { live.conflictingState = true; return }
                let state = try record["state"]?.fields(["runState", "updateTime"])
                live.runState = AntigravityStore.RunState(state?["runState"]?.string(), prefix: "RUN_STATE_")
                if let date = AntigravityStore.date(state?["updateTime"]?.string()) { live.updated = date }
            } catch AntigravityLocalClient.Failure.unsupported { }
            let data = try await client.call(.steps(id, offset: offset), generation: session)
            live.conflictingState = true
            var steps = try AntigravityProjection.typedSteps(data, offset: offset, anchor: trajectory.anchor?.index, cascade: row.id, trajectory: trajectory.id)
            guard steps.count == trajectory.tail.count else { return }
            for index in steps.indices {
                let local = trajectory.tail[index]
                guard steps[index].index == local.index, steps[index].type == local.type else { return }
                if steps[index].status == nil { steps[index].status = AntigravityProjection.Status(database: local.status) }
            }
            live.steps = Dictionary(uniqueKeysWithValues: steps.map { ($0.index, $0) })
            live.conflictingState = false
            live.fresh = true
            if let first = trajectory.firstPlanner, let visible = live.steps[first]?.viewable { live.firstViewable = visible }
            let settled = steps.filter { $0.type == 15 && $0.status?.settled == true }
            if let planner = settled.last {
                live.planner = planner
                if live.fetchedPlanner != planner.index {
                    do {
                        let data = try await client.call(.generators(id), generation: session)
                        let calls = try AntigravityProjection.calls(data, planners: settled)
                        live.responses = settled.compactMap { step in calls[step.index].map { (step, $0) } }
                        live.fetchedPlanner = planner.index
                    } catch AntigravityLocalClient.Failure.oversized { live.fetchedPlanner = planner.index }
                    catch AntigravityLocalClient.Failure.unsupported { live.fetchedPlanner = planner.index }
                }
            }
            if row.parent != nil, live.child == nil {
                let data = try await client.call(.metadata(id), generation: session)
                let fields = try JSONFieldView.document(data).fields(["trajectoryId", "metadata"])
                let meta = try fields["metadata"]?.fields(["parentConversationId", "rootConversationId", "subagentSpec"])
                guard AntigravityStore.uuid(fields["trajectoryId"]?.string()) == trajectory.id,
                      AntigravityStore.uuid(meta?["parentConversationId"]?.string()) == row.parent,
                      AntigravityStore.uuid(meta?["rootConversationId"]?.string()) == root else { live.conflictingFamily = true; return }
                live.conflictingFamily = false
                let spec = try meta?["subagentSpec"]?.fields(["role", "typeName"])
                live.child = SubagentDisplay(role: spec?["role"]?.stringPrefix(maximumBytes: 480), typeName: spec?["typeName"]?.string(limit: 48))
            }
        } catch { /* Optional endpoints can disappear independently of the SQLite stores. */ }
    }
}
