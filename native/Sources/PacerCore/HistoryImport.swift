import Foundation

package struct HistoryImportSources: Sendable {
    package let homes: [AgentProvider: [URL]]
    /// The agy CLI's own folder. Its conversations belong to the App's folder.
    package let antigravityCLI: URL?
    let files: any PlatformFileSystem
    let currentCycles: [AgentProvider: QuotaCycleHistory]
    let excludedClaude: @Sendable (URL) -> Set<String>

    package init(homes: [AgentProvider: [URL]], antigravityCLI: URL? = nil, files: any PlatformFileSystem,
                 currentCycles: [AgentProvider: QuotaCycleHistory] = [:],
                 excludedClaude: @escaping @Sendable (URL) -> Set<String> = { _ in [] }) {
        self.homes = homes; self.antigravityCLI = antigravityCLI; self.files = files
        self.currentCycles = currentCycles; self.excludedClaude = excludedClaude
    }
}

package struct HistoryImportEstimate: Codable, Sendable {
    package var bytes: Int64 = 0
    package var files = 0
    package var providers = Set<AgentProvider>()
    package var started = false
    package var stopped = false
    package var completed: HistoryImportResult?
    package var interrupted: HistoryImportResult?
    package var available: Bool { files > 0 || stopped }
}

package struct HistoryImportProgress: Codable, Sendable {
    package enum Phase: String, Codable, Sendable { case reading, linking }
    package var phase: Phase = .reading
    package var bytes: Int64 = 0
    package var total: Int64
    package var files = 0
    package var fileCount: Int
}

package struct HistoryImportResult: Codable, Sendable {
    package var first: Int?
    package var last: Int?
    package var tasks = 0
    package var requests = 0
    package var skippedFiles = [String: Int]()
    package var skippedLines = [String: Int]()
    package var unlinkedCycles = [String: Int]()
    package var duration: TimeInterval = 0
    package var stopped = false
    package var deepSeekSkip: String?
    mutating func cover(_ at: Int) {
        first = min(at, first ?? at); last = max(at, last ?? at)
    }
}

package enum HistoryImportEvent: Sendable {
    case progress(HistoryImportProgress)
    case finished(HistoryImportResult)
    case failed
}

/// The worker never owns a recorder queue turn while scanning or encoding.
final class HistoryImportControl: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false, cancelled = false
    private var last: HistoryImportProgress?
    private var listeners = [UUID: AsyncStream<HistoryImportEvent>.Continuation]()
    func begin() -> Bool {
        lock.withLock {
            guard !active else { return false }
            active = true; cancelled = false
            return true
        }
    }
    func stop() { lock.withLock { cancelled = true } }
    var running: Bool { lock.withLock { active } }
    var stopping: Bool { lock.withLock { cancelled } }
    func report(_ event: HistoryImportEvent) {
        let targets = lock.withLock {
            if case .progress(let p) = event { last = p }
            else { active = false; last = nil }
            return Array(listeners.values)
        }
        for target in targets { target.yield(event) }
    }
    func events() -> AsyncStream<HistoryImportEvent> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { listener in
            let id = UUID()
            lock.withLock {
                listeners[id] = listener
                if let last { listener.yield(.progress(last)) }
            }
            listener.onTermination = { [weak self] _ in
                self?.lock.withLock { self?.listeners[id] = nil }
            }
        }
    }
}

extension HistoryRecorder {
    package func importEvents() -> AsyncStream<HistoryImportEvent> { imports.events() }
    package func stopImport() { imports.stop() }
    // Called inside the host's existing shutdown deadline alongside the live flush.
    package func finishImportOnQuit() async {
        let events = importEvents()
        stopImport()
        guard imports.running else { return }
        for await event in events {
            if case .progress = event { continue }
            return
        }
    }
    package func estimateImport(_ sources: HistoryImportSources) async throws -> HistoryImportEstimate {
        try await withCheckedThrowingContinuation { next in
            DispatchQueue.global(qos: .utility).async {
                next.resume(with: Result { try HistoryImportJob(self, sources: sources).estimate })
            }
        }
    }
    @discardableResult
    package func startImport(_ sources: HistoryImportSources) async throws -> HistoryImportResult {
        guard imports.begin() else { throw HistoryShard.Failure.unavailable }
        return try await withCheckedThrowingContinuation { next in
            importQueue.async {
                let result = Result { try HistoryImportJob(self, sources: sources, starting: true).run() }
                // Even an import that stopped or failed has stored some of it.
                self.rollupCache.noteBackfill()
                switch result {
                case .success(let value): self.imports.report(.finished(value))
                case .failure: self.imports.report(.failed)
                }
                next.resume(with: result)
            }
        }
    }
}

struct HistoryImportFile {
    let provider: AgentProvider
    let home, url: URL
    let info: PlatformFileMetadata
    let id, thread: String
    let parent: String?
    var checkpoint: HistoryImportCheckpoint
    var remaining: Int64 { Int64(info.size - checkpoint.offset) }
    /// Codex compresses the rollouts of older conversations.
    var compressed: Bool { provider == .codex && url.pathExtension == "zst" }

    /// Codex can compress a rollout after the scan has found it.
    func current(_ files: any PlatformFileSystem, key: HistoryKey) -> Self {
        guard provider == .codex, !compressed, files.metadata(url) == nil else { return self }
        let url = url.appendingPathExtension("zst")
        guard let info = files.metadata(url), info.isRegularFile, info.size > 0 else { return self }
        return .init(provider: provider, home: home, url: url, info: info, id: id, thread: thread, parent: parent,
                     checkpoint: checkpoint.moved(to: key.digest("import-inode", info.identity), info, compressed: true))
    }

    /// The services whose own logs can be read back and imported.
    static let providers: [AgentProvider] = [.codex, .claude, .deepseek, .antigravity, .workbuddy, .workbuddyAI]
    /// The folders below which a service keeps its logs.
    static func roots(_ provider: AgentProvider, home: URL, sources: HistoryImportSources) -> [URL] {
        switch provider {
        case .codex: [home.appendingPathComponent("sessions"), home.appendingPathComponent("archived_sessions")]
        case .deepseek: [home.appendingPathComponent("sessions")]
        case .antigravity: [home, sources.antigravityCLI].compactMap { $0?.appendingPathComponent("conversations") }
        default: [home.appendingPathComponent("projects")]
        }
    }
    /// A service need not have created every log root (such as archived_sessions).
    static func entries(_ directory: URL, root: Bool, files: any PlatformFileSystem) throws -> [URL] {
        if let info = files.metadata(directory) {
            guard info.isDirectory else { return [] }
            return try files.entries(in: directory)
        }
        guard root else { throw HistoryImportReadError.unavailable }
        do { return try files.entries(in: directory) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return [] }
    }
    /// Whose log this is, by its place and name. Nil for any other file.
    static func conversation(_ url: URL, provider: AgentProvider, sources: HistoryImportSources) -> (thread: String, parent: String?)? {
        let log = provider == .codex && url.pathExtension == "zst" ? url.deletingPathExtension() : url
        let name = log.deletingPathExtension().lastPathComponent, folder = url.deletingLastPathComponent()
        var thread: String?, parent: String?
        if provider == .deepseek {
            guard url.lastPathComponent == DeepSeekSessionReader.logName else { return nil }
            thread = DeepSeekSessionLog.sessionID(folder.lastPathComponent)
        } else if provider == .antigravity {
            guard url.pathExtension == "db", let id = AntigravityStore.uuid(name) else { return nil }
            let cli = sources.antigravityCLI?.standardizedFileURL.path == folder.deletingLastPathComponent().standardizedFileURL.path
            thread = cli ? AntigravitySession.cli(id) : id
        } else if log.pathExtension == "jsonl" {
            if provider == .codex {
                guard name.hasPrefix("rollout-") else { return nil }
                thread = CodexRolloutName.threadID(in: name)
            } else if provider != .claude {
                thread = UUID(uuidString: name).map { _ in name }
            } else if let agents = ClaudeActivityRecord.subagentFolder(folder) {
                parent = ClaudeActivityRecord.identifier(agents.deletingLastPathComponent().lastPathComponent)
                guard parent != nil else { return nil }
                thread = ClaudeActivityRecord.identifier(name.hasPrefix("agent-") ? String(name.dropFirst(6)) : name)
            } else { thread = ClaudeActivityRecord.identifier(name) }
        }
        return thread.map { ($0, parent) }
    }
    /// When something was last written to it. A database's newest records are in a file beside it.
    static func modified(_ url: URL, _ info: PlatformFileMetadata, provider: AgentProvider, files: any PlatformFileSystem) -> Int {
        guard provider == .antigravity, let log = files.metadata(URL(fileURLWithPath: url.path + "-wal")) else { return info.modified.historyMS }
        return max(info.modified, log.modified).historyMS
    }
    /// Archiving moves a rollout without changing its file name, and
    /// compressing it only adds to the name.
    static func id(_ url: URL, home: URL, provider: AgentProvider, key: HistoryKey) -> String {
        let log = provider == .codex && url.pathExtension == "zst" ? url.deletingPathExtension() : url
        return key.digest("import-file", provider.rawValue, home.standardizedFileURL.path, provider == .codex ? log.lastPathComponent : url.path)
    }
}

/// Keep exclusions and parent edges even for files that produced no requests
/// (or no segments). All identifiers here are installation-local digests.
struct HistoryImportOwner: Codable {
    let session: String
    let parent: String?
    let delegated, ignored, review, guardian: Bool
}

struct HistoryImportCheckpoint: Codable {
    let identity: String
    let size: UInt64
    let modified: Date
    var offset: UInt64 = 0
    /// Only for a compressed file: where in its text to go on. `offset` then
    /// stays at the start until all of it was read.
    var text: UInt64?
    var cursor: HistoryImportCursor?
    var countedSession: String?
    var recentRequests: [String]?
    var owner: HistoryImportOwner?
    // Older Codex checkpoints lack this field. Replay only speeds through the
    // old text position (the whole file if finished), then import normally.
    var speedOnlyThrough: UInt64?
    var stagedRequests: Int?

    /// Where to go on once the same text has grown or is in another file.
    func moved(to identity: String, _ info: PlatformFileMetadata, compressed: Bool) -> Self {
        let position = text ?? offset
        return .init(identity: identity, size: info.size, modified: info.modified, offset: compressed ? 0 : position,
                     text: compressed ? position : nil, cursor: cursor, countedSession: countedSession,
                     recentRequests: recentRequests, owner: owner, speedOnlyThrough: speedOnlyThrough, stagedRequests: stagedRequests)
    }
}

private struct HistoryImportJournal: Codable {
    var files: [String: HistoryImportCheckpoint] = [:]
    var result = HistoryImportResult()
    // A log can move to another project folder between attempts.
    var unreadable: [String: String]? // rollout or session digest -> file digest
    var summary: HistoryImportResult {
        var summary = result
        if let unreadable { summary.skippedFiles["unreadable", default: 0] += unreadable.count }
        return summary
    }
    var finished = false
    var boundaries: [String: Int] = [:]
    var stages: [String: String] = [:] // part -> HMAC of rollout
}

final class HistoryImportJob {
    let recorder: HistoryRecorder
    let sources: HistoryImportSources
    let generation: String
    let key: HistoryKey
    let floor: Int
    let now: Int
    let retention: HistoryRetention
    private var journal: HistoryImportJournal
    private var candidates = [HistoryImportFile]()
    private(set) var estimate = HistoryImportEstimate()
    private var progress = HistoryImportProgress(total: 0, fileCount: 0)
    private var reported: UInt64 = 0, saved: UInt64 = 0
    private let began = DispatchTime.now().uptimeNanoseconds
    private var seen = Set<String>()
    private var tasks = Set<String>(), requests = Set<String>()
    private var speeds = [Int: [String: HistorySpeed]]()
    private var anchors = HistoryImportQuota()
    private var reader: HistoryImportReader {
        HistoryImportReader(files: sources.files, batch: recorder.store.files, stopping: { [recorder] in recorder.imports.stopping },
                            report: { [unowned self] in report(bytes: $0) })
    }

    init(_ recorder: HistoryRecorder, sources: HistoryImportSources, starting: Bool = false) throws {
        self.recorder = recorder; self.sources = sources
        let (epoch, status, secret, live, data) = try recorder.queue.sync {
            let store = recorder.store
            guard let key = store.key else { throw HistoryShard.Failure.unavailable }
            let data = try store.checkpoint()
            return (store.generation, store.status, key, store.live, data)
        }
        generation = epoch; key = secret; retention = status.retention
        now = recorder.clock().historyMS
        floor = HistoryStore.day(now) - (retention.rawValue - 1) * HistoryShard.span
        journal = try data.map { try JSONDecoder().decode(HistoryImportJournal.self, from: $0) } ?? .init()
        journal.result.skippedFiles["directory"] = nil
        for provider in HistoryImportFile.providers {
            let homes = sources.homes[provider] ?? []
            guard !homes.isEmpty else { continue }
            let saved = journal.boundaries[provider.rawValue]
            journal.boundaries[provider.rawValue] = min(live[provider.rawValue] ?? now, saved ?? now)
            for home in homes where home.isFileURL {
                for root in HistoryImportFile.roots(provider, home: home, sources: sources) {
                    recorder.store.files.withImportBatch {
                        discover(root, home: home, provider: provider, depth: 0, starting: starting)
                    }
                }
            }
        }
        if starting { journal.unreadable = nil }
        estimate.started = data != nil
        estimate.stopped = estimate.started && (!journal.finished || journal.result.skippedFiles["directory"] != nil)
        if estimate.stopped { estimate.interrupted = journal.summary }
        else if journal.finished && candidates.isEmpty { estimate.completed = journal.result }
        progress = .init(total: estimate.bytes, fileCount: estimate.files)
    }

    private func discover(_ directory: URL, home: URL, provider: AgentProvider, depth: Int, starting: Bool) {
        let fs = sources.files
        guard depth < 32 else { return }
        guard let children = try? HistoryImportFile.entries(directory, root: depth == 0, files: fs) else {
            journal.result.skippedFiles["directory", default: 0] += 1
            return
        }
        // Extract each path component once. Repeated URL conversions during
        // sorting otherwise live in the worker's pool for the entire scan.
        let entries = children.map { ($0.lastPathComponent, $0) }.sorted { $0.0 < $1.0 }
        for (_, url) in entries {
            if starting && recorder.imports.stopping { return }
            recorder.store.files.withImportBatch {
                inspect(url, home: home, provider: provider, depth: depth, starting: starting)
            }
        }
    }

    private func inspect(_ url: URL, home: URL, provider: AgentProvider, depth: Int, starting: Bool) {
        guard let info = sources.files.metadata(url) else {
            journal.result.skippedFiles["directory", default: 0] += 1
            return
        }
        if info.isDirectory {
            discover(url, home: home, provider: provider, depth: depth + 1, starting: starting)
            return
        }
        guard info.isRegularFile, info.size > 0, info.size <= UInt64(Int64.max),
              HistoryImportFile.modified(url, info, provider: provider, files: sources.files) >= floor else { return }
        guard let (thread, parent) = HistoryImportFile.conversation(url, provider: provider, sources: sources) else { return }
        let compressed = provider == .codex && url.pathExtension == "zst"
        let id = HistoryImportFile.id(url, home: home, provider: provider, key: key)
        guard seen.insert(id).inserted else { return }
        let identity = key.digest("import-inode", info.identity)
        let prior = journal.unreadable?[provider == .codex ? id : key.session(provider, home: home, thread: thread)]
        if let prior, prior != id, journal.files[id] == nil {
            guard seen.insert(prior).inserted else { return }
            journal.files[id] = journal.files.removeValue(forKey: prior)
        }
        let retry = prior != nil && journal.files[id] != nil
        var cp = HistoryImportCheckpoint(identity: identity, size: info.size, modified: info.modified,
                                         text: compressed ? 0 : nil, speedOnlyThrough: provider == .codex ? 0 : nil)
        if let old = journal.files[id], provider == .codex, old.speedOnlyThrough == nil {
            cp.countedSession = old.countedSession; cp.owner = old.owner
            cp.stagedRequests = old.stagedRequests; cp.recentRequests = old.recentRequests
            cp.speedOnlyThrough = old.offset == old.size ? .max : old.text ?? old.offset
        } else if let old = journal.files[id] {
            // The same text in another file: compressed since, or continued and no longer compressed.
            let converted = compressed || old.text != nil
            if old.identity == identity && old.size <= info.size || converted || retry {
                // Appends after a completed scan are the live reader's responsibility.
                if old.offset == old.size { return }
                if compressed || (old.text ?? old.offset) <= info.size,
                   old.size < info.size || old.modified == info.modified || converted || retry {
                    cp = old.moved(to: identity, info, compressed: compressed)
                }
            }
        }
        let file = HistoryImportFile(provider: provider, home: home, url: url, info: info, id: id,
                                     thread: thread, parent: parent, checkpoint: cp)
        // A completed checkpoint wins even on hosts without birth times.
        // Keep an unreadable or undated prefix eligible for the normal reader.
        let boundary = journal.boundaries[provider.rawValue] ?? now
        if !retry, (cp.speedOnlyThrough ?? 0) == 0, let first = began(file, near: boundary), first.historyMS >= boundary { return }
        candidates.append(file)
        estimate.bytes += file.remaining; estimate.files += 1; estimate.providers.insert(provider)
    }

    /// When a log was begun. The creation date of a compressed rollout is the
    /// time of its compression, but its name has the local day, which will do
    /// away from the boundary.
    private func began(_ file: HistoryImportFile, near boundary: Int) -> Date? {
        guard file.compressed else { return file.info.created ?? reader.firstTimestamp(in: file) }
        let day = SessionActivity.parseDate(file.url.lastPathComponent.dropFirst(8).prefix(10) + "T00:00:00Z")
        if let day, abs(day.historyMS - boundary) > 2 * HistoryShard.span { return day }
        return reader.firstTimestamp(in: file)
    }

    private var parts: HistoryImportParts {
        HistoryImportParts(recorder: recorder, generation: generation, retention: retention, key: key,
                           stopping: { [recorder] in recorder.imports.stopping }, report: { [unowned self] in report() })
    }
    private func ordered<T>(_ body: (HistoryStore) throws -> T) throws -> T { try parts.ordered(body) }
    private func save(force: Bool = false) throws {
        let tick = DispatchTime.now().uptimeNanoseconds
        guard force || tick - saved >= 1_000_000_000 else { return }
        try repairSpeeds()
        let bytes = try JSONEncoder().encode(journal)
        try ordered { try $0.saveCheckpoint(bytes) }
        saved = tick
    }
    // Commit corrections before the journal advances. A retry changes nothing.
    private func repairSpeeds() throws {
        for (day, byRequest) in speeds {
            let stages = journal.stages.keys.filter { $0.hasPrefix("\(generation).\(day).") }.map { "stage." + $0 }
            for name in try ordered({ $0.importParts(day) }) + stages {
                try recorder.store.files.withImportBatch {
                    let bytes = try ordered { try $0.files.read(name) }
                    var part = try HistoryShard.decode(bytes, base: day)
                    var changed = false
                    for (id, segment) in part.segments where segment.provider == .codex {
                        for (key, request) in segment.requests where request.speed == .unspecified {
                            guard let speed = byRequest[key] else { continue }
                            part.segments[id]?.requests[key]?.speed = speed
                            changed = true
                        }
                    }
                    guard changed else { return }
                    let data = try HistoryShard.encode(part, base: day)
                    try ordered {
                        if name.hasPrefix("stage.") { try $0.files.replace(name, with: data) }
                        else { try $0.publishImport(data, day: day, name: name) }
                    }
                }
            }
        }
        speeds.removeAll()
    }
    private func report(bytes: Int = 0) {
        progress.bytes += Int64(bytes)
        let tick = DispatchTime.now().uptimeNanoseconds
        guard tick - reported >= 250_000_000 else { return }
        recorder.imports.report(.progress(progress))
        reported = tick
    }

    // Older manifests have no per-service start. Every bind already wrote
    // a provider gap, so recover that boundary during the manual job only.
    private func reconcileLiveParts() throws {
        for (day, part) in try ordered({ $0.liveParts }) {
            if recorder.imports.stopping { break }
            try recorder.store.files.withImportBatch {
                let (active, data) = try ordered { $0.livePart(day, part: part) }
                guard let rows = active ?? data.flatMap({ try? HistoryShard.decode($0, base: day) }) else { return }
                for (provider, gaps) in rows.gaps {
                    guard let first = gaps.min(), let upper = journal.boundaries[provider.rawValue] else { continue }
                    journal.boundaries[provider.rawValue] = min(first, upper)
                }
                for q in rows.quota { anchors.observe(q) }
            }
        }
    }

    func run() throws -> HistoryImportResult {
        if recorder.imports.stopping {
            var result = journal.result
            result.stopped = true
            return result
        }
        if !estimate.available { return HistoryImportResult() }
        let speedsOnly = journal.finished && candidates.allSatisfy { $0.checkpoint.speedOnlyThrough == .max }
        tasks = Set(journal.files.values.compactMap(\.countedSession))
        journal.finished = false
        if journal.files.isEmpty {
            journal.result.deepSeekSkip = sources.homes[.deepseek]?.isEmpty != false ? "disabled" : "noTimestampedLogs"
        }
        report()
        var exclusions = [URL: Set<String>]()
        do {
            try reconcileLiveParts()
            try save(force: true)
            for found in candidates {
                if recorder.imports.stopping { break }
                let file = found.current(sources.files, key: key)
                journal.files[file.id] = file.checkpoint
                if file.provider == .claude {
                    if exclusions[file.home] == nil {
                        recorder.store.files.withImportBatch { exclusions[file.home] = sources.excludedClaude(file.home) }
                    }
                    if exclusions[file.home]?.contains(file.parent ?? file.thread) == true {
                        finish(file); continue
                    }
                }
                requests = Set(file.checkpoint.recentRequests ?? [])
                let parser = HistoryImportParser(file: file, key: key, floor: floor,
                    until: journal.boundaries[file.provider.rawValue] ?? now)
                do {
                    try recorder.store.files.withImportBatch {
                        try reader.read(file, parser: parser) { try checkpoint(file, parser: parser, offset: $0) }
                    }
                } catch HistoryImportReadError.unavailable {
                    if journal.unreadable == nil { journal.unreadable = [:] }
                    let log = file.provider == .codex ? file.id : key.session(file.provider, home: file.home, thread: file.thread)
                    journal.unreadable?[log] = file.id
                    continue
                } catch HistoryImportReadError.damaged {
                    journal.result.skippedFiles["unreadable", default: 0] += 1
                }
                if recorder.imports.stopping { break }
                finish(file)
                try save()
            }
            if !recorder.imports.stopping && !speedsOnly {
                progress.phase = .linking
                report()
                try repairSpeeds()
                try recorder.store.files.withImportBatch { try linkQuota() }
                try consolidateImports()
            }
            journal.finished = !recorder.imports.stopping && journal.unreadable == nil && journal.result.skippedFiles["directory"] == nil
            journal.result.stopped = !journal.finished
            journal.result.duration += Double(DispatchTime.now().uptimeNanoseconds - began) / 1e9
            try save(force: true)
            return journal.summary
        } catch is CancellationError {
            var result = journal.result
            result.stopped = true
            return result
        }
    }

    private func finish(_ file: HistoryImportFile) {
        var cp = journal.files[file.id] ?? file.checkpoint
        cp.offset = file.info.size; cp.cursor = nil; cp.recentRequests = nil
        if file.provider == .codex { cp.speedOnlyThrough = 0 }
        journal.files[file.id] = cp
        progress.files += 1
    }

    private func checkpoint(_ file: HistoryImportFile, parser: HistoryImportParser, offset: UInt64) throws {
        var cp = journal.files[file.id] ?? file.checkpoint
        if let end = cp.speedOnlyThrough, end > 0 {
            for (day, part) in parser.days {
                for segment in part.segments.values {
                    for request in segment.requests.values where request.speed != .unspecified {
                        speeds[day, default: [:]][request.id] = request.speed
                    }
                }
            }
            if offset >= end { cp.speedOnlyThrough = 0 }
            parser.drain()
        } else {
            cp.owner = parser.owner
        }
        var recent = cp.recentRequests ?? []
        for (day, part) in parser.days {
            let token = key.digest("import-part", file.id, String(offset)).replacingOccurrences(of: "/", with: "_")
            let partID = generation + "." + String(day) + "." + token
            let data = try HistoryShard.encode(part, base: day)
            if file.provider == .codex {
                try ordered { try $0.files.replace("stage." + partID, with: data) }
                journal.stages[partID] = file.id
            } else {
                try ordered { try $0.publishImport(data, day: day, name: "import." + partID) }
            }
            for s in part.segments.values {
                journal.result.cover(s.start); journal.result.cover(s.last)
                if file.provider == .deepseek && !s.requests.isEmpty { journal.result.deepSeekSkip = nil }
                if !s.accountingOnly, cp.owner?.guardian != true, s.parent == nil, tasks.insert(s.session).inserted {
                    cp.countedSession = s.session
                    journal.result.tasks += 1
                }
                for id in s.requests.keys where requests.insert(id).inserted {
                    journal.result.requests += 1
                    if file.provider == .codex { cp.stagedRequests = (cp.stagedRequests ?? 0) + 1 }
                    recent.append(id)
                }
            }
        }
        for (reason, n) in parser.skipped { journal.result.skippedLines[reason, default: 0] += n }
        cp.recentRequests = Array(recent.suffix(64))
        if file.compressed { cp.text = offset } else { cp.offset = offset }
        cp.cursor = parser.resume
        journal.files[file.id] = cp
        parser.drain()
        try save()
    }
}

/// Import parts as a worker beside the recorder's queue writes them.
struct HistoryImportParts {
    let recorder: HistoryRecorder
    let generation: String
    let retention: HistoryRetention
    let key: HistoryKey
    let stopping: () -> Bool
    var report: () -> Void = {}

    func ordered<T>(_ body: (HistoryStore) throws -> T) throws -> T {
        try recorder.queue.sync {
            let store = recorder.store
            guard store.generation == generation, store.status.retention == retention else { throw CancellationError() }
            return try body(store)
        }
    }

    /// Publish before unlinking inputs. Until the last unlink, a cold read
    /// folds the replacement and any surviving fragments by the same IDs.
    func consolidate(_ day: Int, names: ArraySlice<String>) throws {
        guard names.count > 1, !stopping() else { return }
        do {
            try recorder.store.files.withImportBatch {
                var parts = [HistoryDay](), size = 0
                for name in names {
                    if stopping() { return }
                    report()
                    let bytes = try ordered { try $0.files.read(name) }
                    size += bytes.count
                    guard size <= 2 * HistoryShard.maximum else { throw HistoryShard.Failure.oversized }
                    let part = try HistoryShard.decode(bytes, base: day)
                    parts.append(part)
                }
                let bytes = try HistoryShard.encode(.joinedImports(parts), base: day)
                if stopping() { return }
                let token = key.digest("import-merge", names.joined(separator: "\n")).replacingOccurrences(of: "/", with: "_")
                let replacement = "import.\(generation).\(day).merged-\(token)"
                try ordered { try $0.publishImport(bytes, day: day, name: replacement) }
                for name in names {
                    if stopping() { return }
                    try ordered { try $0.retireImport(name, day: day, replacedBy: replacement) }
                }
            }
        } catch HistoryShard.Failure.oversized {
            // Respect the store's 2 MiB per-file limit even on exceptional days.
            let mid = names.index(names.startIndex, offsetBy: names.count / 2)
            try consolidate(day, names: names[..<mid])
            try consolidate(day, names: names[mid...])
        }
    }
}

extension HistoryImportJob {
    private func consolidateImports() throws {
        for day in try ordered({ $0.importDays }) {
            if recorder.imports.stopping { return }
            try parts.consolidate(day, names: ordered { $0.importParts(day) }[...])
        }
    }

    private func linkQuota() throws {
        var graph = anchors
        var owners = CodexHistoryGraph()
        for checkpoint in journal.files.values {
            guard let owner = checkpoint.owner else { continue }
            if let parent = owner.parent { owners.parents[owner.session] = parent }
            if owner.ignored { owners.ignored.insert(owner.session) }
            if owner.delegated { owners.delegated.insert(owner.session) }
        }
        let account = recorder.queue.sync { recorder.verifiedAccount(.codex) }
        for provider in [AgentProvider.codex, .claude, .antigravity] {
            guard let verified = provider == .codex ? account : recorder.queue.sync(execute: { recorder.verifiedAccount(provider) }),
                  let upper = journal.boundaries[provider.rawValue] else { continue }
            for window in verified.windows {
                guard let minutes = window.durationMinutes, let reset = window.resetsAt?.historyMS else { continue }
                graph.observe(.init(provider: provider, scope: verified.scope, window: key.digest("window", window.id),
                                    minutes: minutes, reset: reset, at: now, used: 0))
            }
            guard let history = sources.currentCycles[provider], let identity = history.accountScope,
                  sources.homes[provider]?.contains(where: {
                      key.digest("quota", provider.rawValue, $0.standardizedFileURL.path, identity) == verified.scope
                  }) == true else { continue }
            var parts = [Int: HistoryDay]()
            for cycle in history.cycles where cycle.resetsAt.historyMS > now {
                let window = key.digest("window", cycle.id), group = provider.quotaGroups?.group(ofWindow: cycle.id)
                for point in cycle.points {
                    let at = point.timestamp.historyMS, deadline = cycle.resetsAt.historyMS
                    guard at >= floor, at < upper, at < deadline, deadline - at <= 7 * HistoryShard.span,
                          (0...100).contains(point.remaining) else { continue }
                    let q = HistoryQuota(provider: provider, scope: verified.scope, window: window, minutes: 10080,
                        reset: deadline, at: at, used: 100 - point.remaining, group: group,
                        serviceWide: group != nil || cycle.id.hasPrefix(provider.rawValue + "/"), plan: verified.plan)
                    graph.observe(q); parts[HistoryStore.day(at), default: .init()].quota.append(q)
                    journal.result.cover(at)
                }
            }
            for (day, part) in parts {
                let data = try HistoryShard.encode(part, base: day)
                let token = verified.scope.replacingOccurrences(of: "/", with: "_")
                try ordered { try $0.publishImport(data, day: day, name: "import.\(generation).\(day).cycle-\(token)") }
            }
        }
        func stage(_ name: String) throws -> (Int, HistoryDay) {
            let fields = name.split(separator: ".")
            guard fields.count == 3, fields[0] == generation, let day = Int(fields[1]) else { throw HistoryShard.Failure.corrupt }
            let bytes = try ordered { try $0.files.read("stage." + name) }
            return (day, try HistoryShard.decode(bytes, base: day))
        }
        // A later block of the same rollout can identify the account for all its requests.
        let ready = journal.unreadable.map { unreadable in
            let pending = Set(unreadable.values)
            return journal.stages.filter { !pending.contains($0.value) }
        } ?? journal.stages
        // Read v2 stages too. Finished files in an interrupted old job
        // already dropped their cursors, so the shard may be the only source.
        var sessions = [String: String]()
        var reviews = Set<String>(), guardians = Set<String>(), legacyCounted = Set<String>()
        for (name, file) in ready {
            if recorder.imports.stopping { return }
            report()
            try recorder.store.files.withImportBatch {
                let (day, part) = try stage(name)
                guard day >= floor else { return }
                for q in part.quota { graph.observe(q, file: file) }
                for s in part.segments.values {
                    sessions[file] = s.session
                    owners.observe(s)
                    if s.accountingOnly { guardians.insert(s.session) }
                    if journal.files[file]?.owner == nil, s.parent == nil, s.origin == .direct, !s.accountingOnly {
                        legacyCounted.insert(s.session)
                    }
                }
            }
        }
        owners.resolve()
        let stagedFiles = Set(ready.values)
        var excluded = Set<String>(), counted = Set<String>(), roots = Set<String>()
        var dropped = 0
        for file in stagedFiles {
            let checkpoint = journal.files[file]
            if let session = checkpoint?.countedSession { counted.insert(session) }
            if let owner = checkpoint?.owner {
                sessions[file] = owner.session
                if owner.review { reviews.insert(owner.session) }
                if owner.guardian { guardians.insert(owner.session) }
            }
        }
        for file in stagedFiles {
            if let session = sessions[file] {
                if owners.ignored.contains(session) || (reviews.contains(session) && !owners.delegated.contains(session)) {
                    excluded.insert(file)
                    dropped += journal.files[file]?.stagedRequests ?? 0
                }
                if excluded.contains(file) || guardians.contains(session) { graph.files[file] = nil }
            }
        }
        graph.cycles = graph.files.values.reduce(into: []) { $0.formUnion($1) }
        if let account { graph.resolve(scope: account.scope) { recorder.imports.stopping } }
        for (name, file) in ready {
            if recorder.imports.stopping { return }
            report()
            try recorder.store.files.withImportBatch {
                let (day, original) = try stage(name)
                guard day >= floor else { return }
                guard !excluded.contains(file) else { return }
                var part = original
                part.quota = part.quota.compactMap { row in
                    guard graph.files[file] != nil, let account, graph.linked.contains(.init(row)) else { return nil }
                    var q = row; q.scope = account.scope
                    journal.result.cover(q.at)
                    return q
                }
                let scope = graph.linkedFiles.contains(file) ? account?.scope : nil
                for id in Array(part.segments.keys) {
                    guard var s = part.segments.removeValue(forKey: id) else { continue }
                    let guardian = guardians.contains(s.session)
                    guard s.link(owners, guardian: guardian) else { continue }
                    if !guardian { roots.insert(owners.root(of: s.session)) }
                    for request in s.requests.keys { s.requests[request]?.scope = scope }
                    part.segments[id] = s
                }
                let data = try HistoryShard.encode(part, base: day)
                try ordered { try $0.publishImport(data, day: day, name: "import." + name) }
            }
        }
        // Reconcile provisional counts only after the entire graph linked.
        // Older finished checkpoints didn't keep their counted session.
        let previous = Set(journal.files.compactMap { stagedFiles.contains($0.key) ? nil : $0.value.countedSession })
        journal.result.tasks += roots.subtracting(previous).count - counted.union(legacyCounted).count
        for file in stagedFiles {
            let root = sessions[file].map(owners.root(of:))
            journal.files[file]?.countedSession = root.flatMap { roots.contains($0) ? $0 : nil }
            journal.files[file]?.stagedRequests = nil
        }
        journal.result.requests -= dropped
        for c in graph.cycles.subtracting(graph.linked) {
            let reason = account == nil ? "unverified" : graph.conflicts.contains(c) ? "conflict" : "unlinked"
            journal.result.unlinkedCycles[reason, default: 0] += 1
        }
        // Make the completed checkpoint durable before dropping staging data.
        if ready.count == journal.stages.count { journal.stages.removeAll() }
        else { for name in ready.keys { journal.stages[name] = nil } }
        try save(force: true)
        for name in ready.keys { try ordered { try? $0.files.remove("stage." + name) } }
    }
}
