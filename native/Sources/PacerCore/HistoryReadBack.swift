import Foundation

/// The logs of a service on this Mac from when one reader stopped, `loss`, to
/// when the current one began, `bind`.
struct HistoryUnread {
    let loss, bind: Int
    static let attempts = 3
    static let longest = 30 * HistoryShard.span
    /// A reader can have been a little behind the logs when it stopped.
    static let overlap = 300_000
}

/// What a read-back works with.
struct HistoryReadBackScope {
    let part: HistoryUnread
    let home: URL
    let source: UUID
    let key: HistoryKey
    let generation: String
    let retention: HistoryRetention
    /// When the service was first followed. The import reads what was before.
    let since: Int
}

/// The current reader of each service's logs, known without a turn on the recorder's queue.
final class HistoryReaders: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [AgentProvider: UUID] = [:]
    subscript(provider: AgentProvider) -> UUID? {
        get { lock.withLock { ids[provider] } }
        set { lock.withLock { ids[provider] = newValue } }
    }
}

extension HistoryRecorder {
    /// Records what the logs on this Mac say of the time in which nobody
    /// followed them. Call it once the new readers have found what is running.
    package func readBack(_ sources: HistoryImportSources) {
        importQueue.async {
            for provider in HistoryImportFile.providers {
                self.store.files.withImportBatch { HistoryReadBack(self, provider: provider, sources: sources)?.run() }
            }
        }
    }
}

/// Reads one service's logs of the time between two readers. The import has its
/// own boundary, before the first reader, and never reads this time.
final class HistoryReadBack {
    private let recorder: HistoryRecorder
    private let provider: AgentProvider
    private let sources: HistoryImportSources
    private let home: URL
    private let source: UUID
    private let part: HistoryUnread
    private let parts: HistoryImportParts
    private let reader: HistoryImportReader
    /// Facts count from here on, up to the start of this read.
    private let since, until: Int
    private var files = [HistoryImportFile](), rollouts = [URL](), found = Set<String>()
    private var incomplete = false
    private var stored: Stored
    private var owners = CodexHistoryGraph(), reviews = Set<String>(), guardians = Set<String>()
    /// The turns that the logs show without a break, with their requests.
    private var whole = [String: Set<String>](), broken = Set<String>()

    /// What the recorder has of this service's turns already.
    private struct Stored {
        struct Reply: Hashable {
            let session: String
            let at: Int
            let tokens: HistoryTokens
        }
        struct Run {
            let id: String
            let span: ClosedRange<Int>
        }
        var followed: HistoryFollowed
        var requests = Set<String>(), replies = Set<Reply>()
        var runs = [String: [Run]](), compactions = [String: [Int]]()
        /// Where Claude last compacted, by conversation and model and by model alone.
        var windows = [String: (at: Int, capacity: Int)]()
    }

    init?(_ recorder: HistoryRecorder, provider: AgentProvider, sources: HistoryImportSources) {
        guard let unread = recorder.queue.sync(execute: { recorder.unreadPart(provider) }) else { return nil }
        self.recorder = recorder; self.provider = provider; self.sources = sources
        home = unread.home; source = unread.source; part = unread.part
        let stopping = { [readers = recorder.readers, source = unread.source] in readers[provider] != source }
        parts = HistoryImportParts(recorder: recorder, generation: unread.generation, retention: unread.retention,
                                   key: unread.key, stopping: stopping)
        reader = HistoryImportReader(files: sources.files, batch: recorder.store.files, stopping: stopping)
        until = recorder.clock().historyMS
        since = max(unread.part.loss - HistoryUnread.overlap, unread.since,
                    HistoryStore.day(until) - (unread.retention.rawValue - 1) * HistoryShard.span)
        stored = Stored(followed: .init(loss: unread.part.loss, bind: unread.part.bind))
    }

    func run() {
        do {
            for root in HistoryImportFile.roots(provider, home: home, sources: sources) { find(root, depth: 0) }
            if provider == .claude, !files.isEmpty {
                let excluded = sources.excludedClaude(home)
                files.removeAll { excluded.contains($0.parent ?? $0.thread) }
            }
            if incomplete || !files.isEmpty { try ordered { $0.attemptReadBack(self.provider) } }
            if !files.isEmpty {
                try load()
                try publish(read())
            }
            if incomplete { throw HistoryImportReadError.unavailable }
            try ordered { $0.finishReadBack(self.provider, of: self.part, whole: self.whole) }
        } catch is CancellationError {
            // Another reader has begun, or the record was cleared.
        } catch {
            try? ordered { $0.failReadBack(self.provider) }
        }
    }

    /// A turn on the recorder's queue while this reader is still the current one.
    private func ordered(_ body: (HistoryRecorder) -> Void) throws {
        try parts.ordered { _ in
            guard recorder.reads(provider, for: source) else { throw CancellationError() }
            body(recorder)
        }
    }

    private func find(_ directory: URL, depth: Int) {
        guard depth < 32, !parts.stopping() else { return }
        guard let children = try? HistoryImportFile.entries(directory, root: depth == 0, files: sources.files) else {
            incomplete = true
            return
        }
        // A rollout precedes its compressed copy.
        for url in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            recorder.store.files.withImportBatch {
                guard let info = sources.files.metadata(url) else { incomplete = true; return }
                if info.isDirectory { find(url, depth: depth + 1); return }
                guard info.isRegularFile, info.size > 0, info.size <= UInt64(Int64.max) else { return }
                if provider == .codex { rollouts.append(url) }
                guard HistoryImportFile.modified(url, info, provider: provider, files: sources.files) >= since, let file = file(url, info), found.insert(file.id).inserted else { return }
                files.append(file)
            }
        }
    }
    private func file(_ url: URL, _ info: PlatformFileMetadata) -> HistoryImportFile? {
        guard let (thread, parent) = HistoryImportFile.conversation(url, provider: provider, sources: sources) else { return nil }
        let compressed = provider == .codex && url.pathExtension == "zst"
        return .init(provider: provider, home: home, url: url, info: info,
                     id: HistoryImportFile.id(url, home: home, provider: provider, key: parts.key), thread: thread, parent: parent,
                     checkpoint: .init(identity: "", size: info.size, modified: info.modified, text: compressed ? 0 : nil))
    }

    private func load() throws {
        var begun = [String: Int](), partial = Set<String>(), before = Set<String>()
        for day in stride(from: HistoryStore.day(since) - HistoryShard.span, through: HistoryStore.day(until), by: HistoryShard.span) {
            for (live, value, data) in try parts.ordered({ $0.parts(day) }) {
                guard value != nil || data != nil else { throw HistoryImportReadError.unavailable }
                recorder.store.files.withImportBatch {
                    guard let rows = value ?? data.flatMap({ try? HistoryShard.decode($0, base: day) }) else { return }
                    for s in rows.segments.values where s.provider == provider && s.isLocal {
                        let facts = s.facts
                        begun[s.id] = min(s.start, begun[s.id] ?? s.start)
                        if s.incomplete { partial.insert(s.id) }
                        if facts.contains(where: { $0 < part.loss }) { before.insert(s.id) }
                        if live, facts.contains(where: { $0 >= part.bind }) { stored.followed.again.insert(s.id) }
                        for r in s.requests.values {
                            stored.requests.insert(r.id)
                            stored.replies.insert(.init(session: s.session, at: r.at, tokens: r.tokens))
                            guard live, provider == .claude, let model = r.model, let capacity = r.capacity else { continue }
                            for id in [s.session + model, model] where r.at >= stored.windows[id]?.at ?? 0 { stored.windows[id] = (r.at, capacity) }
                        }
                        if s.parent != nil, s.last >= since { stored.runs[s.session, default: []].append(.init(id: s.id, span: s.start...max(s.start, s.last))) }
                        for c in s.compactions { stored.compactions[s.session, default: []].append(c.at) }
                    }
                }
            }
        }
        stored.followed.known = before.filter { begun[$0].map { $0 < part.loss } == true && !partial.contains($0) }
    }

    private func read() throws -> [Int: [HistoryDay]] {
        var chunks = [Int: [HistoryDay]]()
        for found in files {
            var file = found.current(sources.files, key: parts.key)
            file.checkpoint.offset = beginning(of: file)
            let parser = HistoryImportParser(file: file, key: parts.key, floor: 0, until: until, since: since, followed: stored.followed)
            do {
                try recorder.store.files.withImportBatch {
                    try reader.read(file, parser: parser) { _ in
                        for (day, facts) in parser.days { chunks[day, default: []].append(facts) }
                        parser.drain()
                    }
                }
            } catch HistoryImportReadError.unavailable { incomplete = true }
            catch HistoryImportReadError.damaged {}
            if parts.stopping() { throw CancellationError() }
            if let owner = parser.owner { observe(owner) }
        }
        resolve()
        return chunks
    }

    /// Where to begin in a long conversation: before a record that is older
    /// than this time, with enough of the log to know whose turn it is in.
    private func beginning(of file: HistoryImportFile) -> UInt64 {
        let margin: UInt64 = 8 << 20, block = 1 << 20
        guard provider == .claude, file.info.size > 2 * margin else { return 0 }
        func line(after offset: UInt64) -> (offset: UInt64, rest: Data)? {
            guard let bytes = try? reader.readBytes(file, offset: offset, count: min(block, Int(file.info.size - offset))),
                  let end = bytes.firstIndex(of: 10) else { return nil }
            return (offset + UInt64(end - bytes.startIndex) + 1, bytes[(end + 1)...])
        }
        var distance = margin
        while distance + margin < file.info.size {
            if let next = line(after: file.info.size - distance),
               let at = HistoryImportReader.firstTimestamp(next.rest, whole: false), at.historyMS < since {
                // A picture can fill several blocks.
                for step in 0..<UInt64(16) {
                    let offset = file.info.size - distance - margin
                    if step * UInt64(block) <= offset, let start = line(after: offset - step * UInt64(block)) { return start.offset }
                }
                return 0
            }
            distance *= 2
        }
        return 0
    }

    private func observe(_ owner: HistoryImportOwner) {
        if let parent = owner.parent { owners.parents[owner.session] = parent }
        if owner.ignored { owners.ignored.insert(owner.session) }
        if owner.delegated { owners.delegated.insert(owner.session) }
        if owner.review { reviews.insert(owner.session) }
        if owner.guardian { guardians.insert(owner.session) }
    }
    /// A thread takes after its ancestors, whose own logs need not have changed.
    private func resolve() {
        guard provider == .codex else { return }
        lazy var logs: [String: URL] = {
            let session = parts.key.session(.codex, home: home)
            return Dictionary(rollouts.compactMap { url in
                HistoryImportFile.conversation(url, provider: .codex, sources: sources).map { (session($0.thread), url) }
            }, uniquingKeysWith: { first, _ in first })
        }()
        var known = Set(files.map { parts.key.session(.codex, home: home, thread: $0.thread) })
        for _ in 0..<64 {
            let missing = Set(owners.parents.values).subtracting(known)
            if missing.isEmpty || parts.stopping() { break }
            for session in missing {
                known.insert(session)
                guard let url = logs[session] else { continue }
                guard let info = sources.files.metadata(url) else { incomplete = true; continue }
                if let file = file(url, info), let owner = owner(of: file) { observe(owner) }
            }
        }
        owners.resolve()
    }
    /// The first record of a rollout says whose thread it is.
    private func owner(of file: HistoryImportFile) -> HistoryImportOwner? {
        let limit = 1 << 20
        guard var text = try? reader.readBytes(file, offset: 0, count: min(limit, Int(file.info.size))) else {
            incomplete = true
            return nil
        }
        if file.compressed { text = ZstdStream.beginning(of: text, limit: limit) }
        let parser = HistoryImportParser(file: file, key: parts.key, floor: 0, until: until)
        var line = HistoryImportLine()
        text.withUnsafeBytes { raw in
            line.append(UnsafeRawBufferPointer(rebasing: raw[..<HistoryImportLine.find(10, in: raw, from: 0)]), complete: true)
        }
        line.finish(parser)
        return parser.skipped.isEmpty ? parser.owner : nil
    }

    private func publish(_ chunks: [Int: [HistoryDay]]) throws {
        for (day, facts) in chunks.sorted(by: { $0.key < $1.key }) {
            try publish(facts[...], of: day, slice: "")
            let names = try parts.ordered { $0.importParts(day) }
            if names.count > 8 { try parts.consolidate(day, names: names[...]) }
        }
        for id in broken { whole[id] = nil }
    }
    private func publish(_ facts: ArraySlice<HistoryDay>, of day: Int, slice: String) throws {
        var value = HistoryDay()
        for s in HistoryDay.joinedImports(Array(facts)).segments.values {
            guard let s = kept(s) else { continue }
            value.segments[s.id] = s
            if s.partial { broken.insert(s.id) } else { whole[s.id, default: []].formUnion(s.requests.keys) }
        }
        guard !value.segments.isEmpty else { return }
        do {
            let token = parts.key.digest("read-back", provider.rawValue, String(part.loss), slice).replacingOccurrences(of: "/", with: "_")
            let name = "import.\(parts.generation).\(day).\(token)"
            // Two incomplete reads can miss different files.
            if incomplete, let prior = try parts.ordered({ try $0.importParts(day).contains(name) ? $0.files.read(name) : nil }) {
                value = .joinedImports([try HistoryShard.decode(prior, base: day), value])
            }
            let bytes = try HistoryShard.encode(value, base: day)
            try parts.ordered {
                guard recorder.reads(provider, for: source) else { throw CancellationError() }
                try $0.publishImport(bytes, day: day, name: name)
            }
        } catch HistoryShard.Failure.oversized where facts.count > 1 {
            let mid = facts.index(facts.startIndex, offsetBy: facts.count / 2)
            try publish(facts[..<mid], of: day, slice: slice + "0")
            try publish(facts[mid...], of: day, slice: slice + "1")
        }
    }

    /// What is new of a turn. The readers name some turns after the moment they
    /// met them, a resumed subagent's run for one, so its facts can be stored
    /// under another name.
    private func kept(_ segment: HistorySegment) -> HistorySegment? {
        var s = segment
        if provider == .codex {
            guard !owners.ignored.contains(s.session), !reviews.contains(s.session) || owners.delegated.contains(s.session),
                  s.link(owners, guardian: guardians.contains(s.session)) else { return nil }
        }
        s.requests = s.requests.filter { id, r in
            stored.requests.contains(id) || !stored.replies.contains(.init(session: s.session, at: r.at, tokens: r.tokens))
        }
        // The log does not say up to where Claude fills its context.
        for (id, r) in s.requests where provider == .claude {
            guard let model = r.model, let limit = r.capacity else { continue }
            let window = (stored.windows[s.session + model] ?? stored.windows[model])?.capacity ?? ClaudeCompactWindow.auto(limit: limit)
            if r.context ?? 0 <= window { s.requests[id]?.capacity = window }
        }
        let told = stored.compactions[s.session] ?? []
        s.compactions.removeAll { c in told.contains { $0 != c.at && abs($0 - c.at) <= 10_000 } }
        let runs = (stored.runs[s.session] ?? []).filter { $0.id != s.id }.map(\.span)
        if s.parent != nil, !runs.isEmpty {
            func inside(_ at: Int) -> Bool { runs.contains { $0.contains(at) } }
            s.marks.removeAll { inside($0.at) }
            s.compactions.removeAll { inside($0.at) }
            s.tools = s.tools.filter { _, tool in (tool.start ?? tool.end).map(inside) != true }
        }
        return s.requests.isEmpty && s.tools.isEmpty && s.marks.isEmpty && s.compactions.isEmpty ? nil : s
    }
}
