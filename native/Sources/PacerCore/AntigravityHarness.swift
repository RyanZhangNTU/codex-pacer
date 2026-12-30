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
        provider == .claude || (provider == .opencode && parentThreadID == nil) || launchedByEmbeddingApp || (provider == .antigravity && AntigravitySession.isCLI(threadID))
    }
}

actor AntigravityMonitor: LocalHarnessMonitor, LocalHarnessQuotaSource {
    private var quotaObserver: (@Sendable (LocalQuotaFactory?) async -> Void)?
    func observeQuota(_ observer: @escaping @Sendable (LocalQuotaFactory?) async -> Void) {
        quotaObserver = observer
    }

    private struct Cached {
        /// The conversation's files on this Mac; nil for one on an SSH host.
        struct Files {
            let db: URL
            let wal: URL
            let shm: URL
            let log: URL
        }
        let files: Files?
        var blockedLogDirectory: URL?
        var retryTrajectory = false
        var needsInspection = false
        /// A host conversation: the record last applied, its file and whether its program holds it.
        var record: UInt64 = 0
        var identity: String?
        var live: Bool?
        init(_ store: AntigravityStore, id: String) {
            let db = store.conversationURL(id)
            files = Files(db: db, wal: URL(fileURLWithPath: db.path + "-wal", isDirectory: false),
                          shm: URL(fileURLWithPath: db.path + "-shm", isDirectory: false), log: store.transcriptURL(id))
        }
        init() { files = nil }
        func databaseStamps(_ files: any PlatformFileSystem) -> [PlatformFileMetadata?] {
            guard let paths = self.files else { return [] }
            return [files.metadata(paths.db), files.metadata(paths.wal), files.metadata(paths.shm)]
        }
        mutating func updateTranscript(files: any PlatformFileSystem) -> Bool {
            guard let log = self.files?.log else { return false }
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
        /// What History has of it so far.
        var history: AntigravityHistory?
        var cursor: AntigravityHistoryCursor?
        var historyStamps: [PlatformFileMetadata?]?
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
        func owns(_ activity: SessionActivity) -> Bool {
            activity.sourceHostID == nil && AntigravitySession.isCLI(activity.threadID) == (owner == .cli)
        }
    }

    private struct Part {
        var status: HarnessSourceStatus
        var root: Root?
        var activities: [SessionActivity] = []
        var requests: [PendingAttentionRequest] = []
        var missed: MissedProgressConversation?
        var watched: [URL] = []
    }

    /// One folder on an SSH host, as its helper last sent it, and the projection's state.
    private struct HostRoot {
        let owner: AntigravityStore.Owner
        let scope: String
        var status: HarnessSourceStatus?
        var rows: [AntigravityStore.Summary] = []
        var records: [String: (revision: UInt64, record: AntigravityRemoteFrame.Record?)] = [:]
        /// A root and its history can arrive in one read. Wait for the island
        /// to project the children before deciding how their parents ended.
        var background: Set<String>?
        /// The host's clock at its last frame; its times are compared with this.
        var now: Date?
        var connection: UUID?
        var cache: [String: Cached] = [:]
        var watermark: Date?

        init(owner: AntigravityStore.Owner, host: String) {
            self.owner = owner
            scope = CompletionDismissalStore.digest(["antigravity-host", host, owner.label])
        }
        func owns(_ activity: SessionActivity, host: String) -> Bool {
            activity.sourceHostID == host && AntigravitySession.isCLI(activity.threadID) == (owner == .cli)
        }
    }

    /// An SSH host's helper: one ssh process that reads both folders there.
    private struct Host {
        let target: RemoteActivityTarget
        var identity = UUID()
        var process: (any ChildProcessConnection)?
        var buffer = Data()
        var startedAt: Date?
        var lastFrame: Date?
        var retryAt: Date?
        var failures = 0
        /// Whether the host has either folder; nil until its helper says.
        var found: Bool?
        var roots: [AntigravityStore.Owner: HostRoot] = [:]
        /// Its tasks in History: whose data the helper reads there, and the conversations by thread.
        var history: RemoteHistoryConnection?
        var handshake: RemoteHistoryHandshake?
        var ticket: RemoteHistoryTicket?
        var request = 0
        var pending: [AntigravityStore.Owner: [AntigravityRemoteFrame.History]] = [:]
        var pendingRead: Bool?
        var conversations: [String: (history: AntigravityHistory, begun: Bool)] = [:]
        init(target: RemoteActivityTarget) { self.target = target }

        /// What came before the ticket happened while nobody listened.
        func record(_ rows: [HistoryObservation]) {
            guard let ticket, !rows.isEmpty else { return }
            if ticket.resume != nil {
                var missed = HistoryBatch()
                missed.rows = rows.filter { $0.at < ticket.since }
                ticket.recover(missed)
            }
            var batch = HistoryBatch()
            batch.rows = rows
            ticket.submit(batch)
        }
        mutating func receive(_ part: AntigravityRemoteFrame.History) {
            guard part.request == request, let ticket, ticket.isCurrent else { return }
            if let root = roots[part.owner], root.background == nil {
                pending[part.owner, default: []].append(part)
                return
            }
            func thread(_ id: String) -> String { part.owner == .cli ? AntigravitySession.cli(id) : id }
            let id = thread(part.id)
            var item = conversations[id] ?? (.init(thread: id, parent: part.parent.map(thread), project: part.project, owner: part.owner), false)
            let background = part.background || roots[part.owner]?.background?.contains(id) == true
            var rows = item.history.consume(part.records, background: background)
            if !item.begun, !part.more {
                item.begun = true
                if let standing = item.history.standing(at: ticket.since) { rows.append(standing) }
            }
            conversations[id] = item
            record(rows)
        }
        /// Ends the runs whose own records do not say how they ended.
        mutating func settle(_ rows: [AntigravityStore.Summary], owner: AntigravityStore.Owner, shown: [SessionActivity]) {
            let tasks = Dictionary(shown.compactMap { row in row.threadID.map { ($0, row) } }, uniquingKeysWith: { first, _ in first })
            roots[owner]?.background = Set(shown.compactMap { $0.currentBackgroundWait == nil ? nil : $0.threadID })
            guard answering, let ticket, ticket.isCurrent else { return }
            for part in pending.removeValue(forKey: owner) ?? [] { receive(part) }
            for row in rows {
                let id = owner == .cli ? AntigravitySession.cli(row.id) : row.id
                guard var item = conversations[id], item.begun, item.history.isOpen else { continue }
                let task = tasks[id], last = roots[owner]?.records[row.id]?.record?.trajectory?.last?.index
                record(item.history.conclude(background: row.background || row.running || task?.currentBackgroundWait != nil,
                                             task: task, now: ticket.now, latestStep: last))
                conversations[id] = item
            }
        }
        var answering: Bool { process != nil && lastFrame != nil }
        var source: AntigravityProjection.Source { .init(id: target.id, name: target.name) }
    }

    private let io: LocalHarnessIO
    private var history: HistorySource?
    private var remoteHistory: RemoteHistoryFactory?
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
    /// SSH hosts the platform asked for, and their helpers while this monitor runs.
    private var remoteTargets: [RemoteActivityTarget] = []
    private var hosts: [String: Host] = [:]
    /// The progress ring for host tasks, unknown until the app says, and each host's plugin setup.
    private var remoteRing: Bool?
    private var setups: [String: Setup] = [:]
    private struct Setup {
        var identity = UUID()
        var process: (any ChildProcessConnection)?
        var output = Data()
        /// What the last finished run installed or removed.
        var digest: String?
        var retryAt: Date?
    }
    private var revision: UInt64 = 0
    private static let maximumHosts = 8
    /// The feed's store takes at most this many tasks from one source.
    static let maximumRows = 512

    init(io: LocalHarnessIO, schedule: @escaping ActivityLogWatcher.Schedule = ActivityLogWatcher.dispatchAfter) {
        self.io = io; self.schedule = schedule
    }

    func record(in history: HistorySource?, remote: RemoteHistoryFactory?) { self.history = history; remoteHistory = remote }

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
        guard generation == current else { return }
        syncHosts()
        await refresh(ifCurrent: current)
    }

    /// Windows and the Mac's default volumes compare folder names without case.
    private static func sameFolder(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.path.compare(b.standardizedFileURL.path, options: [.literal, .caseInsensitive]) == .orderedSame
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
        for id in Array(hosts.keys) { close(id, failed: false) }
        hosts.removeAll()
        for setup in setups.values { setup.process?.close() }
        setups = setups.mapValues { Setup(digest: $0.process == nil ? $0.digest : nil) }
        defer { client = nil }
        return client
    }
    func stop() async {
        let old = reset()
        history = nil; remoteHistory = nil
        await old?.revoke()
    }
    func updatePolicy(_ policy: ActivityRefreshPolicy) async {
        guard policy != self.policy else { return }
        self.policy = policy
        // Helpers read their hosts as often as this Mac reads its own folders.
        if var data = try? JSONSerialization.data(withJSONObject: ["interval": policy.interval]) {
            data.append(10)
            for host in hosts.values { try? host.process?.write(data) }
        }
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
        maintainHosts()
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
        let active = previous?.activities.contains { $0.sourceHostID == nil && [.running, .waitingForInput].contains($0.phase) } == true ||
            cached.contains { $0.summary?.running == true || $0.summary?.background == true }
        var delay: TimeInterval?
        if let retry = hosts.values.compactMap({ $0.process == nil ? $0.retryAt : nil }).min() {
            delay = max(1, retry.timeIntervalSince(io.now()) + 1)
        }
        if dirty || !disagreements.isEmpty || retryFiles || active {
            watcher?.poll(after: min(policy.interval, delay ?? .infinity))
        } else {
            watcher?.poll(after: min(hubGeneration == nil ? 60 : 15, delay ?? .infinity), requiresDiscovery: true)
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
            guard let part = await reconcile(root, session: root.owner == .app ? session : nil, catalogSession: session, generation: current, rechecking: rechecking),
                  current == generation else { return nil }
            parts.append(part)
        }
        guard !dirty, disagreements.isEmpty || !rechecking.isEmpty else { return nil }
        guard let remote = await reconcileHosts(session: session, generation: current), current == generation else { return nil }
        let statuses = Set(parts.map(\.status))
        let ready = statuses.contains(.ready) || remote.parts.contains { $0.status == .ready }
        var value = HarnessActivity(status: ready ? .ready : statuses.contains(.incompatible) ? .incompatible
                                    : statuses.contains(.unavailable) ? .unavailable : .missing)
        value.scope = scope
        for index in parts.indices {
            value.activities += parts[index].activities
            value.requests += parts[index].requests
            if let missed = parts[index].missed { value.missedProgressConversation = missed }
            guard var root = parts[index].root else { continue }
            // A folder confirmed empty or absent is a baseline too, so the CLI's first
            // task can still announce its ending.
            if root.watermark == nil, parts[index].status == .ready || (parts[index].status == .missing && root.owner == .cli) {
                root.watermark = io.now()
            }
            if root.owner == .app { app = root } else { cli = root }
        }
        for part in remote.parts {
            value.activities += part.activities
            value.requests += part.requests
        }
        value.remoteStatuses = remote.statuses
        let progressToolAt = [app, cli].compactMap { $0?.lastProgressToolAt }.max()
        if value.requestsProgressApproval || (value.missedProgressConversation?.firstInputAt ?? .distantPast) <= (progressToolAt ?? .distantPast) {
            value.missedProgressConversation = nil
        }
        Self.cap(&value)
        urls = Self.unique(parts.flatMap(\.watched)); watcher?.update(urls, interval: policy.interval)
        return value
    }

    /// The feed's store refuses a source past its row limit, so keep live tasks first,
    /// then the most recent, each with the parents it shows under.
    static func cap(_ value: inout HarnessActivity, limit: Int = maximumRows) {
        guard value.activities.count > limit || value.requests.count > limit else { return }
        func key(_ host: String?, _ thread: String?) -> String { (host ?? "") + "\u{0}" + (thread ?? "") }
        let byThread = Dictionary(value.activities.map { (key($0.sourceHostID, $0.threadID), $0) }, uniquingKeysWith: { first, _ in first })
        func live(_ row: SessionActivity) -> Bool { [.running, .waitingForInput].contains(row.phase) }
        let ranked = value.activities.sorted { a, b in
            if live(a) != live(b) { return live(a) }
            let left = a.lastObserved ?? a.phaseChangedAt ?? .distantPast, right = b.lastObserved ?? b.phaseChangedAt ?? .distantPast
            return left == right ? a.id < b.id : left > right
        }
        var kept = Set<String>(), rows: [SessionActivity] = []
        for activity in ranked {
            var chain: [SessionActivity] = [], seen = Set<String>(), item: SessionActivity? = activity
            while let current = item, !kept.contains(current.id), seen.insert(current.id).inserted, chain.count < 64 {
                chain.append(current)
                item = current.parentThreadID.flatMap { byThread[key(current.sourceHostID, $0)] }
            }
            guard rows.count + chain.count <= limit else { continue }
            for row in chain { kept.insert(row.id); rows.append(row) }
        }
        value.activities = rows
        let threads = Set(rows.map { key($0.sourceHostID, $0.threadID) })
        value.requests = Array(value.requests.filter { threads.contains(key($0.sourceHostID, $0.threadID)) }.prefix(limit))
    }

    /// Conversations with their ancestors, deepest first. Orphans, cycles and paths
    /// deeper than the grouping layer can resolve are parked.
    private static func families(_ rows: [AntigravityStore.Summary]) -> [(AntigravityStore.Summary, [String])] {
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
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
        return family
    }

    /// One folder's pass. Nil abandons the whole pass: a newer generation, or files
    /// that changed while they were read.
    private func reconcile(_ initial: Root, session: UInt64?, catalogSession: UInt64?, generation current: UInt64, rechecking: Set<String>) async -> Part? {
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
            var part = Part(status: .unavailable, root: root)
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
        var family = Self.families(rows)
        var next: [String: Cached] = [:], watched = baseURLs(store)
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
        for (row, parents) in family {
            guard var item = next[row.id] else { continue }
            if selected.contains(row.id), let files = item.files { watched += [files.db, files.wal, files.log] }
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
            if let catalogSession, let client, let id = latestPlanner.flatMap({ item.transcript.records[$0]?.model }) ?? item.metadata.call?.modelID {
                item.metadata.catalog = await client.modelCatalog(for: id, session: catalogSession)
                guard current == generation else { return nil }
            }
            next[row.id] = item
        }
        let projected = project(family, cache: &next, owner: store.owner, scope: root.scope, source: nil, watermark: root.watermark,
                                holders: holders, now: io.now())
        if let session, let client {
            guard await client.isCurrent(session, checkDirectory: true) else { if current == generation { dirty = true }; return nil }
            guard current == generation else { return nil }
        }
        // SQL and Connect are independent snapshots. Reconcile a changed request
        // before publishing, including when no server was available for the pass.
        if summaryFiles.map({ io.files.metadata($0) }) != summaryStamps, (try? store.summaries(includeDatabaseDates: false)) != rows {
            dirty = true; return nil
        }
        record(family.map(\.0), store: store, activities: projected.activities, cache: &next)
        var part = Part(status: .ready)
        part.activities = projected.activities; part.requests = projected.requests
        // Only the App's history can show a missed report: the CLI often omits its model's tool list.
        if store.owner == .app { part.missed = projected.missed }
        if let at = projected.progressToolAt { root.lastProgressToolAt = max(root.lastProgressToolAt ?? .distantPast, at) }
        root.summaryCache = (summaryStamps, rows)
        root.cache = next
        part.root = root
        part.watched = watched
        return part
    }

    /// What the conversations' databases have since the last pass. One that nobody
    /// has worked in since the reader began is left alone.
    private func record(_ rows: [AntigravityStore.Summary], store: AntigravityStore, activities: [SessionActivity], cache: inout [String: Cached]) {
        guard let history else { return }
        let shown = Dictionary(activities.compactMap { row in row.threadID.map { ($0, row) } }, uniquingKeysWith: { first, _ in first })
        var batch = HistoryBatch()
        func thread(_ id: String) -> String { store.owner == .cli ? AntigravitySession.cli(id) : id }
        for row in rows {
            let task = shown[thread(row.id)]
            let background = row.background || task?.currentBackgroundWait != nil
            guard var item = cache[row.id], item.history != nil || row.updated.historyMS >= history.since ||
                    row.running || background || task?.phase == .running || task?.phase == .waitingForInput else { continue }
            let changed = item.historyStamps != item.stamps
            guard changed || item.history?.isOpen == true else { continue }
            do {
                if item.history == nil {
                    let origin = try store.historyOrigin(row.id)
                    item.history = .init(thread: thread(row.id), parent: (origin.parent ?? row.parent).map(thread), project: origin.project, owner: store.owner)
                }
                let baseline = item.cursor == nil
                // A run can have ended before attachment while its children still work.
                let since = background ? min(row.inputTime?.historyMS ?? 0, history.since) : history.since
                let records = changed ? try store.history(row.id, from: &item.cursor, since: since) : .init()
                item.historyStamps = item.stamps
                batch.rows += records.isEmpty
                    ? item.history?.conclude(background: background || row.running, task: task, now: io.now().historyMS) ?? []
                    : item.history?.consume(records, background: background) ?? []
                if baseline, let standing = item.history?.standing(at: history.since) { batch.rows.append(standing) }
            } catch {
                // The next pass reads on from the same place.
                if error as? AntigravityStore.Failure == .retrySoon { retryFiles = true }
            }
            cache[row.id] = item
        }
        history.submit(batch)
    }

    private struct Projected {
        var activities: [SessionActivity] = []
        var requests: [PendingAttentionRequest] = []
        var missed: MissedProgressConversation?
        var progressToolAt: Date?
    }

    /// Projects one folder's conversations, children before their parents, and drops
    /// those whose parents are not shown. `now` is the clock of the folder's machine.
    private func project(_ family: [(AntigravityStore.Summary, [String])], cache next: inout [String: Cached],
                         owner: AntigravityStore.Owner, scope: String, source: AntigravityProjection.Source?, watermark: Date?,
                         holders: (checked: Set<String>, live: [String: Int32])?, now: Date) -> Projected {
        let prior = Dictionary((previous?.activities ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func thread(_ id: String) -> String { owner == .cli ? AntigravitySession.cli(id) : id }
        var childEnd: [String: Date] = [:], unconfirmedParents = Set<String>(), activeParents = Set<String>()
        var out = Projected()
        for (row, parents) in family {
            guard var item = next[row.id] else { continue }
            // A host's records are rechecked by its helper.
            if source == nil, item.metadata.conflictingState { disagreements.insert(row.id) }
            if item.metadata.conflictingFamily { next[row.id] = item; continue }
            var result = AntigravityProjection.project(row, trajectory: item.trajectory, transcript: item.transcript, live: item.metadata,
                dependent: activeParents.contains(row.id), unconfirmedDependent: unconfirmedParents.contains(row.id),
                watermark: item.gap ?? watermark, turnCache: &item.turn, witnessed: item.witnessed,
                previous: prior[AgentProvider.antigravity.activityID(sessionID: thread(row.id), sourceHostID: source?.id)],
                dependentEnded: childEnd[row.id], scope: scope, owner: owner, source: source)
            // A turn whose program no longer holds its files cannot still be running or waiting.
            if let holders, holders.checked.contains(row.id), holders.live[row.id] == nil,
               [.running, .waitingForInput].contains(result.activity.phase) {
                result.activity.markSourceUnavailable(); result.request = nil
            }
            if source == nil, result.needsRecheck { disagreements.insert(row.id) }
            if [.running, .waitingForInput].contains(result.activity.phase) {
                activeParents.formUnion(parents); item.witnessed = result.activity.turnID
            } else if result.activity.phase == .unknown {
                if row.running || row.background || unconfirmedParents.contains(row.id) { unconfirmedParents.formUnion(parents) }
                item.witnessed = nil; item.gap = now
            } else if let ended = result.activity.phaseChangedAt {
                for parent in parents { childEnd[parent] = max(childEnd[parent] ?? ended, ended) }
            }
            // Report and approval evidence counts from every folder.
            let miss = item.progressToolHistory.observe(row, trajectory: item.trajectory, transcript: item.transcript, live: item.metadata)
            if let miss, miss.firstInputAt > (out.missed?.firstInputAt ?? .distantPast) { out.missed = miss }
            if let at = item.progressToolHistory.lastProgressToolAt { out.progressToolAt = max(out.progressToolAt ?? .distantPast, at) }
            next[row.id] = item
            out.activities.append(result.activity)
            if let request = result.request { out.requests.append(request) }
        }
        let visible = Set(out.activities.compactMap(\.threadID))
        let orphans = Set(family.compactMap { row, parents in
            parents.contains(where: { !visible.contains(thread($0)) }) ? thread(row.id) : nil
        })
        out.activities.removeAll { $0.threadID.map(orphans.contains) == true }
        out.requests.removeAll { orphans.contains($0.threadID) }
        return out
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
        Self.apply(evidence, to: &live, trajectory: trajectory, row: row)
    }

    /// What a conversation's own records say, read here or by a host's helper.
    private static func apply(_ evidence: AntigravityStore.CLIEvidence, to live: inout AntigravityProjection.Enrichment,
                              trajectory: AntigravityStore.Trajectory, row: AntigravityStore.Summary) {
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

    // MARK: SSH hosts

    func updateRemoteTargets(_ targets: [RemoteActivityTarget]) async {
        guard io.antigravityRemote != nil, targets != remoteTargets else { return }
        remoteTargets = targets
        guard publish != nil else { return }
        syncHosts()
        await refresh()
    }

    /// With the ring on, hosts with Antigravity get Pacer's progress plugin;
    /// with it off, hosts Pacer set up lose it.
    func updateRemoteProgress(_ enabled: Bool) async {
        guard io.antigravityRemote != nil, enabled != remoteRing else { return }
        remoteRing = enabled
        // A run for the other state finishes first, then the host is set up again.
        maintainSetups()
    }

    /// Starts helpers for new hosts and stops those no longer asked for, at most eight.
    private func syncHosts() {
        guard let remote = io.antigravityRemote, publish != nil else { return }
        var wanted: [String: RemoteActivityTarget] = [:]
        for target in remoteTargets where wanted.count < Self.maximumHosts && wanted[target.id] == nil && remote.sshArguments(target) != nil {
            wanted[target.id] = target
        }
        for (id, host) in hosts where wanted[id] != host.target { close(id, failed: false); hosts[id] = nil }
        for (id, setup) in setups where wanted[id] == nil {
            setup.process?.close()
            // A host that comes back is checked again.
            setups[id] = nil
        }
        for (id, target) in wanted where hosts[id] == nil { hosts[id] = Host(target: target) }
        maintainHosts()
    }

    /// Restarts helpers that are due and stops those that went quiet: a helper writes
    /// a status line every 15 seconds.
    private func maintainHosts() {
        guard publish != nil else { return }
        let now = io.now()
        for id in hosts.keys.sorted() {
            guard let host = hosts[id] else { continue }
            if host.process != nil, let last = host.lastFrame ?? host.startedAt, now.timeIntervalSince(last) > 45 { close(id, failed: true) }
            if hosts[id]?.process == nil, (hosts[id]?.retryAt ?? .distantPast) <= now { connect(id) }
        }
        maintainSetups()
    }

    /// One setup run at a time per host, on hosts whose helper answers and found
    /// Antigravity there. A failed run waits 15 minutes.
    private func maintainSetups() {
        guard publish != nil, let remote = io.antigravityRemote, let ring = remoteRing, let digest = AntigravityRemoteProgress.digest(enabled: ring),
              let command = AntigravityRemoteProgress.command(enabled: ring) else { return }
        let now = io.now()
        for (id, host) in hosts.sorted(by: { $0.key < $1.key }) where host.answering && host.found == true {
            let setup = setups[id] ?? Setup()
            guard setup.process == nil, setup.digest != digest, (setup.retryAt ?? .distantPast) <= now,
                  let arguments = remote.sshArguments(host.target) else { continue }
            let identity = UUID()
            do {
                let process = try remote.processes.launch(ChildProcessRequest(executable: remote.sshExecutable, arguments: arguments + [command],
                    environment: ProcessInfo.processInfo.environment), output: { [weak self] bytes in
                        await self?.receiveSetup(bytes, host: id, identity: identity)
                    }, ended: { [weak self] in await self?.endSetup(host: id, identity: identity, digest: digest) })
                setups[id] = Setup(identity: identity, process: process, digest: setup.digest)
            } catch {
                setups[id] = Setup(digest: setup.digest, retryAt: now.addingTimeInterval(900))
            }
        }
    }

    private func receiveSetup(_ bytes: Data, host id: String, identity: UUID) {
        guard let setup = setups[id], setup.identity == identity, setup.process != nil else { return }
        // One short reply line; anything longer is refused when the run ends.
        let room = max(0, 4097 - setup.output.count)
        setups[id]?.output.append(bytes.prefix(room))
    }

    private func endSetup(host id: String, identity: UUID, digest: String) {
        guard var setup = setups[id], setup.identity == identity, setup.process != nil else { return }
        setup.process?.close(); setup.process = nil
        let line = setup.output.split(separator: 10).first.map { Data($0) } ?? Data()
        setup.output = Data()
        if AntigravityRemoteProgress.status(line) != nil {
            // A host where someone else's plugin stays is checked again after an update.
            setup.digest = digest; setup.retryAt = nil
        } else {
            setup.retryAt = io.now().addingTimeInterval(900)
        }
        setups[id] = setup
        maintainSetups()
    }

    private func connect(_ id: String) {
        guard var host = hosts[id], host.process == nil, let remote = io.antigravityRemote,
              let arguments = remote.sshArguments(host.target), !AntigravityRemoteProbe.script.isEmpty else { return }
        let identity = UUID()
        do {
            let process = try remote.processes.launch(ChildProcessRequest(executable: remote.sshExecutable,
                arguments: arguments + [AntigravityRemoteProbe.command(interval: policy.interval)],
                environment: ProcessInfo.processInfo.environment), output: { [weak self] bytes in
                    await self?.receive(bytes, host: id, identity: identity)
                }, ended: { [weak self] in await self?.ended(host: id, identity: identity) })
            host.history = remoteHistory?.connect(host.target, id: identity)
            host.identity = identity; host.process = process; host.buffer = Data()
            host.startedAt = io.now(); host.lastFrame = nil; host.retryAt = nil
        } catch {
            host.failures += 1
            host.retryAt = io.now().addingTimeInterval(Self.backoff(host.failures))
        }
        hosts[id] = host
    }

    /// An unreachable host is a normal state: 30 seconds, doubling to 15 minutes.
    private static func backoff(_ failures: Int) -> TimeInterval {
        min(900, 30 * pow(2, Double(min(max(failures, 1) - 1, 10))))
    }

    private func close(_ id: String, failed: Bool) {
        guard var host = hosts[id] else { return }
        // The platform owns stdin EOF, which ends the helper, and termination.
        host.process?.close()
        // Its last frame is where the next connection has to go on.
        host.history?.close(last: host.lastFrame)
        host.history = nil; host.handshake = nil; host.ticket = nil; host.conversations = [:]
        host.pending = [:]; host.pendingRead = nil
        host.process = nil; host.buffer = Data(); host.identity = UUID(); host.lastFrame = nil
        if failed {
            host.failures += 1
            host.retryAt = io.now().addingTimeInterval(Self.backoff(host.failures))
        }
        hosts[id] = host
    }

    private func ended(host id: String, identity: UUID) async {
        guard hosts[id]?.identity == identity, hosts[id]?.process != nil else { return }
        close(id, failed: true)
        await refresh()
    }

    private func receive(_ bytes: Data, host id: String, identity: UUID) async {
        guard var host = hosts[id], host.identity == identity, host.process != nil else { return }
        host.buffer.append(bytes)
        guard host.buffer.count <= 16 << 20 else {
            hosts[id] = host; close(id, failed: true); await refresh(); return
        }
        var changed = false
        while let end = host.buffer.firstIndex(of: 10) {
            let line = Data(host.buffer[host.buffer.startIndex..<end])
            host.buffer.removeSubrange(host.buffer.startIndex...end)
            guard let frame = AntigravityRemoteFrame.decode(line) else { continue }
            if host.lastFrame == nil { changed = true }
            host.lastFrame = io.now(); host.failures = 0
            switch frame {
            case .status(let app, let cli, _, _, _):
                if host.found != (app || cli) { host.found = app || cli; changed = true }
            case .root(let value):
                revision &+= 1
                var root = host.roots[value.owner] ?? HostRoot(owner: value.owner, host: id)
                if root.connection != identity {
                    // Changes made while no helper watched are history.
                    root.connection = identity; root.watermark = nil
                }
                root.now = value.now ?? root.now
                if !value.retrying {
                    root.status = value.status
                    var records: [String: (revision: UInt64, record: AntigravityRemoteFrame.Record?)] = [:]
                    for row in value.rows {
                        if let record = row.record { records[row.summary.id] = (revision, record) }
                        else if let old = root.records[row.summary.id] { records[row.summary.id] = old }
                    }
                    root.rows = value.rows.map(\.summary); root.records = records
                    root.background = nil
                }
                host.roots[value.owner] = root
                changed = true
            case .historyHello(let value):
                host.ticket?.reset(); host.ticket = nil
                host.pending = [:]; host.pendingRead = nil
                host.handshake = host.history.flatMap { RemoteHistoryHandshake(value, opened: $0.opened, now: $0.now, known: host.handshake?.offset ?? 0) }
            case .history(let part): host.receive(part)
            case .historyRead(let request, let complete):
                if request == host.request, host.ticket?.resume != nil {
                    if !host.pending.isEmpty { host.pendingRead = complete }
                    else { host.ticket?.recovered(complete: complete) }
                }
            }
        }
        hosts[id] = host
        if host.handshake != nil, host.ticket?.isCurrent != true {
            await attachHistory(id, identity: identity)
            guard let current = hosts[id], current.identity == identity else { return }
            host = current
        }
        // A host without either folder parks its helper and looks again in 30 minutes.
        if host.found == false {
            close(id, failed: false)
            hosts[id]?.retryAt = io.now().addingTimeInterval(1800); hosts[id]?.roots = [:]
            changed = true
        }
        if changed { await refresh() }
    }

    /// Asks the helper for what the tasks did since the last connection, and from now on.
    private func attachHistory(_ id: String, identity: UUID) async {
        guard remoteHistory?.recordsAntigravity == true, let history = hosts[id]?.history, let hello = hosts[id]?.handshake else { return }
        let ticket = await history.attach(.antigravity, root: hello.root, version: 1, earliest: hello.at + hello.offset, offset: hello.offset)
        guard let ticket, var host = hosts[id], host.identity == identity, host.handshake?.root == hello.root, host.ticket?.isCurrent != true else {
            ticket?.reset(); return
        }
        host.ticket = ticket; host.request += 1; host.conversations = [:]
        if var data = try? JSONSerialization.data(withJSONObject: ["history": ["id": host.request, "since": ticket.resume ?? ticket.since]]) {
            data.append(10)
            try? host.process?.write(data)
        }
        hosts[id] = host
    }

    /// Each host folder's tasks, and each host's status for the Connections page.
    private func reconcileHosts(session: UInt64?, generation current: UInt64) async -> (parts: [Part], statuses: [String: RuntimeStreamStatus])? {
        var parts: [Part] = [], statuses: [String: RuntimeStreamStatus] = [:]
        for id in hosts.keys.sorted() {
            guard let host = hosts[id] else { continue }
            var status = RuntimeStreamStatus()
            status.sourceName = host.target.name
            status.connected = host.answering
            status.watchingLogs = host.answering
            if host.answering || host.found == false { status.remoteHostOnline = true }
            status.sourceAvailable = host.found
            for owner in [AntigravityStore.Owner.app, .cli] {
                guard let initial = host.roots[owner] else { continue }
                guard let (part, root) = await reconcile(host: host, root: initial, session: session, generation: current),
                      current == generation, !dirty, hosts[id]?.identity == host.identity else { return nil }
                // A catalog read can suspend while the helper sends another frame,
                // disconnects or is removed. Keep even a partial frame in its buffer.
                hosts[id]?.roots[owner] = root
                hosts[id]?.settle(root.rows, owner: owner, shown: part.activities)
                parts.append(part)
                status.attachedThreads += part.activities.count
            }
            if let complete = hosts[id]?.pendingRead {
                hosts[id]?.pendingRead = nil
                hosts[id]?.ticket?.recovered(complete: complete)
            }
            statuses[id] = status
        }
        return (parts, statuses)
    }

    private func reconcile(host: Host, root initial: HostRoot, session: UInt64?, generation current: UInt64) async -> (Part, HostRoot)? {
        var root = initial
        guard let status = root.status, status == .ready else {
            root.watermark = nil; root.cache = [:]
            var part = Part(status: root.status ?? .unavailable)
            part.activities = previous?.activities.filter { root.owns($0, host: host.target.id) }.map { old in
                var row = old
                if [.running, .waitingForInput].contains(row.phase) { row.markSourceUnavailable() }
                return row
            } ?? []
            return (part, root)
        }
        let now = root.now ?? io.now()
        let family = Self.families(root.rows)
        var next: [String: Cached] = [:]
        for (row, _) in family {
            var item = root.cache[row.id] ?? Cached()
            if let entry = root.records[row.id], entry.revision != item.record {
                item.record = entry.revision
                let record = entry.record, trajectory = record?.trajectory
                let replaced = item.trajectory?.id != trajectory?.id ||
                    (trajectory?.last?.index ?? -1) < (item.trajectory?.last?.index ?? -1) || item.identity != record?.identity
                if replaced { item.progressToolHistory = .init() }
                if replaced || item.trajectory?.anchor?.index != trajectory?.anchor?.index ||
                    item.trajectory?.anchor?.type != trajectory?.anchor?.type {
                    item.metadata = .init(); item.transcript = .init(); item.witnessed = nil; item.turn = nil
                }
                item.trajectory = trajectory; item.identity = record?.identity; item.live = record?.live
                item.transcript = AntigravityTranscript(records: record?.transcript ?? [])
                item.metadata.fresh = false; item.metadata.runState = nil
                if let trajectory, let evidence = record?.evidence {
                    let assembled = AntigravityStore.assemble(evidence.steps, trajectory: trajectory, owner: root.owner)
                    var value = AntigravityStore.CLIEvidence()
                    value.steps = assembled.steps
                    value.calls = AntigravityStore.matchCalls(evidence.calls, planners: assembled.steps)
                    value.child = evidence.child; value.conflictingFamily = evidence.conflictingFamily
                    Self.apply(value, to: &item.metadata, trajectory: trajectory, row: row)
                }
            }
            let latestPlanner = item.trajectory?.tail.last {
                $0.type == 15 && AntigravityProjection.Status(database: $0.status, owner: root.owner)?.settled == true
            }?.index ?? item.metadata.planner?.index
            if let session, let client,
               let id = latestPlanner.flatMap({ item.transcript.records[$0]?.model }) ?? item.metadata.call?.modelID {
                item.metadata.catalog = await client.modelCatalog(for: id, session: session)
                guard current == generation, !dirty else { return nil }
            }
            item.summary = row
            next[row.id] = item
        }
        // The helper says whether the program writing each open conversation still runs.
        var holders: (checked: Set<String>, live: [String: Int32]) = ([], [:])
        for (id, item) in next {
            if !host.answering { holders.checked.insert(id) }
            else if let live = item.live { holders.checked.insert(id); if live { holders.live[id] = 1 } }
        }
        if root.watermark == nil { root.watermark = now }
        let projected = project(family, cache: &next, owner: root.owner, scope: root.scope, source: host.source,
                                watermark: root.watermark, holders: holders, now: now)
        root.cache = next
        var part = Part(status: .ready)
        part.activities = projected.activities; part.requests = projected.requests
        return (part, root)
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
