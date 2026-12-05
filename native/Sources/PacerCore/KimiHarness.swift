import Foundation

package enum KimiHarness {
    static let definition = LocalHarnessDefinition(descriptor: .init(id: .kimiCode, name: "Kimi Code", symbol: "moon.fill",
        brand: .init(dark: .init(0xEDC85C), light: .init(0x896900), accentLift: 0.52, accentLuminance: 0.16),
        website: URL(string: "https://code.kimi.com"), balance: .quotaWindows, hasRateDisplay: true, hasTaskProgress: true,
        progressConnector: true), platforms: [.macOS, .windows], home: ".kimi-code", environmentKey: "KIMI_CODE_HOME",
        detectsDataDirectory: true, dataFile: "session_index.jsonl", windowsExecutables: ["Programs/Kimi Code/Kimi Code.exe", "Kimi Code/Kimi Code.exe"], macCLIName: "kimi",
        macApplicationNames: ["Kimi Code"], macBundleIdentifiers: ["com.kimi.code.desktop"], macTeamIdentifier: "2J9472RW75",
        conversationScheme: "kimi-code", progressConfigFile: "mcp.json", makeMonitor: { KimiMonitor(io: $0) })

    static func validID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }
    package static func destination(session: String) -> URL? {
        validID(session) ? URL(string: "kimi-code://sessions/" + session) : nil
    }

    struct Entry {
        let id: String
        let directory: URL
        let project: String?
    }

    /// Only accept the session's own directory directly below a workspace in this home.
    static func index(_ bytes: Data, home: URL) -> [Entry] {
        let root = home.appendingPathComponent("sessions").standardizedFileURL.path
        var seen = Set<String>(), result: [Entry] = []
        for line in bytes.split(separator: 10).reversed() {
            guard let f = try? JSONFieldView.document(Data(line), maximumBytes: 64 << 10)
                .fields(["sessionId", "sessionDir", "workDir", "deleted"]),
                  let id = f["sessionId"]?.string(limit: 129), validID(id), !seen.contains(id) else { continue }
            if f["deleted"]?.boolean() == true { seen.insert(id); continue }
            guard let path = f["sessionDir"]?.string(limit: 32768) else { continue }
            let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard directory.lastPathComponent == id, directory.deletingLastPathComponent().deletingLastPathComponent().path == root else { continue }
            seen.insert(id)
            result.append(.init(id: id, directory: directory, project: f["workDir"]?.string(limit: 32768).map { URL(fileURLWithPath: $0).lastPathComponent }))
            if result.count == 256 { break }
        }
        return result
    }
}

actor KimiMonitor: LocalHarnessMonitor, LocalHarnessQuotaSource {
    private let io: LocalHarnessIO
    private var watcher: ActivityLogWatcher?
    private var home: URL?
    private var baseline = Date.distantFuture
    private var generation = UUID()
    private var publish: (@Sendable (HarnessActivity) async -> Void)?
    private var quotaObserver: (@Sendable (LocalQuotaFactory?) async -> Void)?
    private var policy = ActivityRefreshPolicy.collapsed
    private var indexStamp: PlatformFileMetadata?
    private var entries: [KimiHarness.Entry] = []
    private var cursors: [URL: Cursor] = [:]
    private struct Metadata {
        var stamp: PlatformFileMetadata?
        var title: String?
        var parents: [String: String] = [:]
        var roles: [String: String] = [:]

        mutating func read(_ file: URL, files: any PlatformFileSystem) {
            let next = files.metadata(file)
            guard next != stamp else { return }
            self = Self(); stamp = next
            guard next?.isRegularFile == true, let data = try? files.readRegularFile(file, maximumBytes: 256 << 10),
                  let fields = try? JSONFieldView.document(data).fields(["titleKind", "title", "agents"]) else { return }
            if ["generated", "custom"].contains(fields["titleKind"]?.string()) { title = fields["title"]?.string(limit: 240) }
            try? fields["agents"]?.forEachField(maximumCount: 256) { id, value in
                guard KimiHarness.validID(id), let meta = try? value.fields(["type", "parentAgentId", "labels"]) else { return }
                let labels = try? meta["labels"]?.fields(["parentAgentId", "profileName"])
                let parent = labels?["parentAgentId"]?.string() ?? meta["parentAgentId"]?.string()
                if let parent, KimiHarness.validID(parent) { parents[id] = parent }
                else if meta["type"]?.matchesStringLiteral("sub") == true { parents[id] = "main" }
                roles[id] = labels?["profileName"]?.string(limit: 80)
            }
        }
    }
    private var metadata: [String: Metadata] = [:]
    private var previous: HarnessActivity?

    private struct Cursor {
        var stamp: PlatformFileMetadata?
        var historicalThrough = Date.distantPast
        var offset: UInt64 = 0
        var skippingLine = false
        var caughtUp = false
        var wire = KimiWire()

        mutating func read(_ url: URL, files: any PlatformFileSystem) {
            guard let next = files.metadata(url), next.isRegularFile, next != stamp || !caughtUp else { return }
            if let prior = stamp, next.identity != prior.identity || next.size < prior.size ||
                    (next.size == prior.size && next != prior) { self = Self() }
            let maximum = 4 << 20
            if stamp == nil, next.size > UInt64(maximum) {
                offset = next.size - UInt64(maximum); skippingLine = true
            }
            guard let data = try? files.read(url, offset: offset, maximumBytes: maximum) else { return }
            stamp = next
            caughtUp = next.size - offset <= UInt64(data.count)
            guard let end = data.lastIndex(of: 10) else {
                // Discard an oversized line without retaining any of its text.
                // A partial last line below the limit is reread when the file grows.
                if data.count == maximum { offset += UInt64(data.count); skippingLine = true; wire = KimiWire() }
                return
            }
            let begin = skippingLine ? (data.firstIndex(of: 10)! + 1) : data.startIndex
            skippingLine = false
            if begin <= end {
                for line in data[begin..<end].split(separator: 10) { wire.consume(Data(line)) }
            }
            offset += UInt64(end + 1)
        }
    }

    init(io: LocalHarnessIO) { self.io = io }

    func observeQuota(_ observer: @escaping @Sendable (LocalQuotaFactory?) async -> Void) { quotaObserver = observer }

    func start(home: URL, policy: ActivityRefreshPolicy, publish: @escaping @Sendable (HarnessActivity) async -> Void) async {
        stop()
        self.home = home.standardizedFileURL; self.policy = policy; self.publish = publish; baseline = io.now()
        let version = generation
        watcher = ActivityLogWatcher(files: io.files, events: io.events, interval: policy.interval, fileExtensions: nil) { [weak self] _ in
            Task { await self?.refresh(version: version) }
        }
        await refresh(version: version)
        if generation == version, let read = io.kimiQuota {
            let clock = io.now
            await quotaObserver? { home, _, _, output in KimiQuotaCoordinator(home: home, read: read, clock: clock, output: output) }
        }
    }

    func stop() {
        generation = UUID(); watcher?.stop(); watcher = nil; home = nil; publish = nil
        indexStamp = nil; entries = []; cursors = [:]; metadata = [:]; previous = nil
    }

    func updatePolicy(_ policy: ActivityRefreshPolicy) async {
        guard policy != self.policy else { return }
        self.policy = policy; await refresh()
    }
    func refresh() async { await refresh(version: generation) }

    private func refresh(version: UUID) async {
        guard version == generation, let home, let publish else { return }
        let files = io.files
        let index = home.appendingPathComponent("session_index.jsonl")
        let receipts = KimiSetup.directory(home)
        var watches = [home, index, receipts]
        var snapshot = HarnessActivity(status: files.metadata(home)?.isDirectory == true ? .ready : .missing)
        let stamp = files.metadata(index)
        if stamp != indexStamp {
            if let stamp, stamp.isRegularFile {
                let from = stamp.size - min(stamp.size, 2 << 20)
                if let data = try? files.read(index, offset: from, maximumBytes: 2 << 20) {
                    let begin = from == 0 ? 0 : (data.firstIndex(of: 10).map { $0 + 1 } ?? data.count)
                    let end = data.lastIndex(of: 10) ?? 0
                    entries = begin <= end ? KimiHarness.index(Data(data[begin..<end]), home: home) : []
                    indexStamp = stamp
                } else { snapshot.status = .unavailable }
            } else { entries = []; indexStamp = nil }
        }
        let permissions = KimiSetup.pending(in: receipts, files: files)
        var visited = Set<URL>()
        var visitedSessions = Set<String>()
        for entry in entries {
            let agents = entry.directory.appendingPathComponent("agents")
            guard files.metadata(home.appendingPathComponent("sessions"))?.isDirectory == true,
                  files.metadata(entry.directory.deletingLastPathComponent())?.isDirectory == true,
                  files.metadata(entry.directory)?.isDirectory == true, files.metadata(agents)?.isDirectory == true,
                  let dirs = try? files.entries(in: agents, maximum: 256) else { continue }
            var refreshedMetadata = false
            for directory in dirs where KimiHarness.validID(directory.lastPathComponent) && files.metadata(directory)?.isDirectory == true {
                let wire = directory.appendingPathComponent("wire.jsonl")
                guard let file = files.metadata(wire), file.isRegularFile,
                      io.now().timeIntervalSince(file.modified) < 86400 else { continue }
                visited.insert(wire)
                cursors[wire, default: Cursor()].read(wire, files: files)
                let agent = directory.lastPathComponent
                if !refreshedMetadata {
                    metadata[entry.id, default: Metadata()].read(entry.directory.appendingPathComponent("state.json"), files: files)
                    visitedSessions.insert(entry.id); refreshedMetadata = true
                }
                if previous == nil, let last = cursors[wire]?.wire.last { cursors[wire]?.historicalThrough = max(baseline, last) }
                let cutoff = max(baseline, cursors[wire]?.historicalThrough ?? baseline)
                let meta = metadata[entry.id]
                guard let (task, requests) = cursors[wire]?.wire.project(session: entry.id, agent: agent, permissions: permissions,
                    baseline: cutoff, title: agent == "main" ? meta?.title : nil, project: entry.project,
                    parent: meta?.parents[agent], role: meta?.roles[agent]) else { continue }
                snapshot.activities.append(task); snapshot.requests += requests
                snapshot.conversationURLs[task.id] = KimiHarness.destination(session: entry.id)
                watches.append(wire)
            }
        }
        metadata = metadata.filter { visitedSessions.contains($0.key) }
        cursors = cursors.filter { visited.contains($0.key) }
        snapshot.activities.sort { $0.id < $1.id }; snapshot.requests.sort { $0.id < $1.id }
        watcher?.update(watches, interval: policy.interval)
        watcher?.poll(after: snapshot.activities.contains { $0.phase == .running || $0.phase == .waitingForInput } ? policy.interval : 15)
        if snapshot != previous { previous = snapshot; await publish(snapshot) }
    }
}
