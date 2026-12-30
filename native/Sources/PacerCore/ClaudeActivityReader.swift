import Foundation

/// Bounded native transcript tailing. Only sanitized records survive a read.
struct ClaudeActivityReader {
    struct Result { let records: [Data]; let watchURLs: [URL]; let available: Bool; let caughtUp: Bool }
    private struct Cursor {
        var identity: String?; var created: Date?; var hasRead = false
        var offset: UInt64 = 0; var fragment = Data(); var session: String; var parent: String?
        var sanitized: Bool; var historicalEnd: UInt64?; var liveAfter: Date?
        var registered = false; var registrationEndedAt: Double?
        var context = ClaudeTranscriptContext(); var discardingOversize = false
        /// `fragment` still holds complete lines, left by the last read's line budget.
        var holdsLines = false
    }
    var projectsHistory = false
    private let files: any PlatformFileSystem
    private let clock: @Sendable () -> Date
    private var cursors: [URL: Cursor] = [:]
    private var registrations = ClaudeTranscriptRegistrations()
    private var observationStarted: Date?
    private var observedFiles: Set<URL> = []
    /// When each followed subagent's `.meta.json` was last read, for its label.
    private var subagentMetaStamps: [URL: Date] = [:]
    static let initialReadBudget = 512 * 1024
    static let appendReadBudget = 128 * 1024
    /// The most one append, or one line of it, may hold. A screenshot or a long tool result takes
    /// more than 1 MiB on one line, and the next reply names that line as its parent.
    static let maximumLiveBacklog = 8 * 1024 * 1024
    static let maximumDirectoryWatches = 99
    private var discoveryDirectories: [URL] = []
    private var transcriptWatches: [URL] = []
    private var rootPaths: [String: [URL]] = [:]
    private(set) var scans = 0
    private(set) var fileReads = 0
    private(set) var bytesRead = 0
    private(set) var transcriptDocumentParses = 0
    var attachedTranscriptCount: Int { cursors.values.filter { !$0.sanitized }.count }
    func transcriptURL(for session: String, home: URL, excluding: Set<String> = []) -> URL? {
        guard let id = ClaudeActivityRecord.identifier(session), !excluding.contains(id) else { return nil }
        // Discovery has already indexed every eligible root, before any cap.
        if let roots = rootPaths[id] {
            let matches = roots.filter { files.metadata($0)?.isRegularFile == true }
            if !matches.isEmpty { return matches.count == 1 ? matches.first : nil }
        }
        let projects = projectDirectories(home.appendingPathComponent("projects"))
        func matching(in directory: URL, prefix: String) -> [URL] {
            entries(directory).filter { file in
                let name = file.deletingPathExtension().lastPathComponent
                return file.pathExtension == "jsonl" && name.hasPrefix(prefix)
                    && ClaudeActivityRecord.identifier(String(name.dropFirst(prefix.count))) == id
                    && files.metadata(file)?.isRegularFile == true
            }
        }
        let roots = projects.flatMap { matching(in: $0, prefix: "") }
        if !roots.isEmpty { return roots.count == 1 ? roots.first : nil }
        let agents = projects.flatMap { project in
            entries(project).filter {
                guard let parent = ClaudeActivityRecord.identifier($0.lastPathComponent) else { return false }
                return !excluding.contains(parent) && directory($0)
            }.flatMap { session in
                let folder = session.appendingPathComponent("subagents")
                return ([folder] + entries(folder.appendingPathComponent("workflows")).filter(directory))
                    .flatMap { matching(in: $0, prefix: "agent-") }
            }
        }
        return agents.count == 1 ? agents.first : nil
    }
    init(files: any PlatformFileSystem, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.files = files; self.clock = clock
    }
    mutating func reset() {
        subagentMetaStamps.removeAll(); rootPaths.removeAll()
        registrations = ClaudeTranscriptRegistrations()
        cursors.removeAll(); discoveryDirectories.removeAll(); transcriptWatches.removeAll(); observationStarted = nil; observedFiles.removeAll()
        scans = 0; fileReads = 0; bytesRead = 0; transcriptDocumentParses = 0
    }
    /// Removing a verified mirror is ownership correction, not a task ending.
    /// If its exclusion later disappears, discovery adds a fresh historical
    /// cursor rather than replaying its previous byte range as live evidence.
    @discardableResult mutating func excludeSessionIDs(_ ids: Set<String>) -> Set<URL> {
        let removed = Set(cursors.compactMap { url, cursor in
            !cursor.sanitized && (ids.contains(cursor.session) || cursor.parent.map(ids.contains) == true) ? url : nil
        })
        for url in removed { cursors.removeValue(forKey: url) }
        return removed
    }
    mutating func read(home: URL, discover: Bool, excludingSessionIDs: Set<String> = [], retaining active: Set<String> = [], now suppliedNow: Date? = nil) -> Result {
        let now = suppliedNow ?? clock()
        let manager = FileManager.default, root = home.appendingPathComponent("projects"), spool = home.appendingPathComponent("pacer")
        let initialObservation = observationStarted == nil
        if initialObservation { observationStarted = now }
        excludeSessionIDs(excludingSessionIDs)
        var records: [Data] = []
        func unavailable(_ cursor: Cursor) -> Data? {
            guard !cursor.sanitized else { return nil }
            return ClaudeActivityRecord.encode(["kind": "unavailable", "origin": "reader", "sessionId": cursor.session, "at": now.timeIntervalSince1970])
        }
        func discontinuity(_ cursor: Cursor) -> Data? {
            guard !cursor.sanitized else { return nil }
            return ClaudeActivityRecord.encode(["kind": "discontinuity", "origin": "reader", "sessionId": cursor.session, "at": now.timeIntervalSince1970])
        }
        func emit(_ rows: [Data], historical: Bool) {
            guard historical else { records += rows; return }
            let values = rows.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            if !values.isEmpty, let frame = ClaudeActivityRecord.encode(["kind": "claudeBatch", "attaching": true, "records": values]) { records.append(frame) }
        }
        var discoveredStamps: [URL: PlatformFileMetadata] = [:]
        typealias Candidate = (url: URL, modified: Date, session: String, parent: String?, owned: Bool)
        if discover {
            var seenFiles: Set<URL> = []
            var workflowRuns: [URL: [URL]] = [:]
            func candidate(_ url: URL, session: String, parent: String? = nil, owned: Bool = false) -> Candidate? {
                guard let stamp = discoveredStamps[url] ?? files.metadata(url), stamp.isRegularFile else { return nil }
                discoveredStamps[url] = stamp
                return (url, stamp.modified, session, parent, owned)
            }
            func agents(in folder: URL, parent: String) -> [Candidate] {
                entries(folder).compactMap { file in
                    let name = file.deletingPathExtension().lastPathComponent
                    guard file.pathExtension == "jsonl", name.hasPrefix("agent-"),
                          let session = ClaudeActivityRecord.identifier(String(name.dropFirst(6))) else { return nil }
                    return candidate(file, session: session, parent: parent)
                }
            }
            func priority(_ row: Candidate) -> Bool { row.owned || active.contains(row.session) }
            scans += 1
            rootPaths.removeAll(keepingCapacity: true)
            let projects = projectDirectories(root).map { project in
                let transcripts = entries(project).compactMap { file -> Candidate? in
                    guard file.pathExtension == "jsonl",
                          let session = ClaudeActivityRecord.identifier(file.deletingPathExtension().lastPathComponent) else { return nil }
                    if excludingSessionIDs.contains(session) { seenFiles.insert(file); return nil }
                    guard let row = candidate(file, session: session) else { return nil }
                    rootPaths[session, default: []].append(file)
                    return row
                }.sorted { $0.modified > $1.modified }
                return (url: project, transcripts: transcripts)
            }.sorted { ($0.transcripts.first?.modified ?? .distantPast) > ($1.transcripts.first?.modified ?? .distantPast) }
            let projectLimit = 64
            var candidates: [Candidate] = []
            for (index, project) in projects.enumerated() {
                let tracked = project.transcripts.filter(priority)
                if index >= projectLimit && tracked.isEmpty { continue }
                let roots = tracked + (index < projectLimit
                    ? Array(project.transcripts.lazy.filter { !priority($0) }.prefix(max(0, 256 - tracked.count))) : [])
                for transcript in roots {
                    candidates.append(transcript)
                    let session = transcript.session
                    let agentFolder = project.url.appendingPathComponent(session + "/subagents")
                    let runs = entries(agentFolder.appendingPathComponent("workflows")).filter(directory).map { run in
                        let rows = agents(in: run, parent: session)
                        return (url: run, agents: rows, newest: rows.map(\.modified).max())
                    }
                    let recentRuns = runs.filter { $0.newest != nil }
                        .sorted { ($0.newest ?? .distantPast) > ($1.newest ?? .distantPast) }.prefix(16)
                    // An empty run can receive its first file without changing
                    // the workflows directory, so reserve a directory watch.
                    let emptyRun = runs.filter { $0.newest == nil }.map { ($0.url, modified($0.url)) }
                        .max { $0.1 < $1.1 }?.0
                    workflowRuns[agentFolder] = Array(([emptyRun].compactMap { $0 } + recentRuns.map(\.url)).prefix(16))
                    let children = (agents(in: agentFolder, parent: session) + recentRuns.flatMap(\.agents))
                        .sorted { $0.modified > $1.modified }.prefix(64)
                    candidates.append(contentsOf: children)
                }
            }
            // A followed subagent can outlive its discovery slot, including
            // when its Workflow run falls out of the latest 16.
            for (url, cursor) in cursors where active.contains(cursor.session) {
                if let row = candidate(url, session: cursor.session, parent: cursor.parent, owned: cursor.sanitized) {
                    candidates.append(row)
                }
            }
            let events = spool.appendingPathComponent("events.jsonl")
            if let hooks = candidate(events, session: "hooks", owned: true) { candidates.append(hooks) }
            var unique: Set<URL> = []
            let recent = candidates.sorted { $0.modified > $1.modified }.filter { unique.insert($0.url).inserted }
            seenFiles.formUnion(unique)
            let pinned = recent.filter(priority)
            let selected = pinned + recent.lazy.filter { !priority($0) }.prefix(max(0, 32 - pinned.count))
            transcriptWatches = selected.filter(\.owned).map(\.url) + selected.filter { !$0.owned }.map(\.url)
            let desired = Set(transcriptWatches)
            for url in Array(cursors.keys) where !desired.contains(url) {
                if let cursor = cursors[url], let row = unavailable(cursor) { records.append(row) }; cursors.removeValue(forKey: url)
            }
            for (url, _, session, parent, sanitized) in selected where cursors[url] == nil {
                let boundary = !initialObservation && !observedFiles.contains(url) ? observationStarted : nil
                cursors[url] = Cursor(session: session, parent: parent, sanitized: sanitized, historicalEnd: nil, liveAfter: boundary)
            }
            // Claude Code describes each subagent beside its transcript: its type
            // and the short description its launch gave. That names its line.
            subagentMetaStamps = subagentMetaStamps.filter { desired.contains($0.key) }
            for (url, _, session, parent, _) in selected {
                guard let parent else { continue }
                let meta = url.deletingPathExtension().appendingPathExtension("meta.json"), stamp = modified(meta)
                guard stamp != .distantPast, subagentMetaStamps[url] != stamp else { continue }
                subagentMetaStamps[url] = stamp
                guard let size = (try? meta.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 16_384,
                      let data = try? Data(contentsOf: meta), let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                let display = SubagentDisplay(claudeType: fields["agentType"] as? String, description: fields["description"] as? String)
                var row: [String: Any] = ["kind": "metadata", "origin": "transcript", "sessionId": session, "parentId": parent,
                                          "at": stamp.timeIntervalSince1970, "subagentMeta": true]
                row["agentType"] = display.typeTag
                row["description"] = display.title
                if let bytes = ClaudeActivityRecord.encode(row) { records.append(bytes) }
            }
            if let registered = registrations.sessions(home: home, files: files) {
                for (url, cursor) in cursors where !cursor.sanitized && cursor.parent == nil {
                    let present = registered.contains(cursor.session)
                    guard present != cursor.registered else { continue }
                    cursors[url]?.registered = present
                    cursors[url]?.registrationEndedAt = present ? nil : now.timeIntervalSince1970
                    if let row = ClaudeActivityRecord.encode(["kind": present ? "registrationStarted" : "registrationEnded",
                            "origin": "reader", "sessionId": cursor.session, "at": now.timeIntervalSince1970]) { records.append(row) }
                }
            }
            for url in seenFiles {
                if observedFiles.count >= 4096 {
                    // Advancing the boundary keeps evicted paths historical.
                    observationStarted = max(observationStarted ?? now, now); observedFiles.removeAll()
                }
                observedFiles.insert(url)
            }
            // Vnode directory watches are not recursive. Retain each selected
            // root's project and nearest existing session/subagent parent so
            // later creation at either level triggers the same discovery path.
            var directories = [home, root, spool, home.appendingPathComponent("sessions")].map(nearestExistingDirectory)
            var runsToWatch: [URL] = []
            for (file, _, session, parent, sanitized) in selected where !sanitized {
                var project = file.deletingLastPathComponent()
                if let parent {
                    // `<session>/subagents/agent-*.jsonl`, or one Workflow run deeper.
                    while project.lastPathComponent != parent, project.pathComponents.count > 2 { project = project.deletingLastPathComponent() }
                    project = project.deletingLastPathComponent()
                    if file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "workflows" {
                        directories.append(nearestExistingDirectory(file.deletingLastPathComponent()))
                    }
                }
                let sessionDirectory = project.appendingPathComponent(parent ?? session)
                let agents = sessionDirectory.appendingPathComponent("subagents")
                directories += [project, sessionDirectory, agents, agents.appendingPathComponent("workflows")].map(nearestExistingDirectory)
                runsToWatch += workflowRuns[agents] ?? []
            }
            directories += projects.prefix(2).map { nearestExistingDirectory($0.url) }
            directories += runsToWatch
            var seen: Set<URL> = []
            discoveryDirectories = Array(directories.filter { seen.insert($0).inserted }.prefix(Self.maximumDirectoryWatches))
        }
        var caughtUp = true, ownedBacklog = false
        // Hooks establish the current turn before transcript endings are
        // correlated. Like the SSH helper, transcripts wait while the owned
        // spool still has complete records, so a later hook prompt cannot
        // reopen a turn whose ending was read first and dropped.
        for url in cursors.keys.sorted(by: { (cursors[$0]?.sanitized == true ? 0 : 1, $0.path) < (cursors[$1]?.sanitized == true ? 0 : 1, $1.path) }) {
            if ownedBacklog, cursors[url]?.sanitized == false { caughtUp = false; continue }
            guard var cursor = cursors[url], let metadata = discoveredStamps[url] ?? files.metadata(url), metadata.isRegularFile,
                  manager.isReadableFile(atPath: url.path) else {
                if let cursor = cursors[url], let row = unavailable(cursor) { records.append(row) }; cursors.removeValue(forKey: url); continue
            }
            // A hook/directory notification can refer to another watched file.
            // Keep existence/readability checks, but do not open every idle
            // transcript merely to seek to EOF and read zero bytes.
            let size = metadata.size, firstRead = !cursor.hasRead
            if cursor.hasRead, cursor.identity == metadata.identity, cursor.created == metadata.created,
               cursor.offset == size, !cursor.holdsLines { continue }
            let reset = firstRead || cursor.identity != metadata.identity || cursor.created != metadata.created || cursor.offset > size
            if reset {
                if !firstRead {
                    cursor.liveAfter = nil
                    if let row = discontinuity(cursor) { records.append(row) }
                } else if let boundary = cursor.liveAfter {
                    // A new path alone does not prove that its records are live.
                    if metadata.created.map({ $0 > boundary }) != true { cursor.liveAfter = nil }
                }
                cursor.identity = metadata.identity; cursor.created = metadata.created; cursor.offset = 0
                cursor.fragment.removeAll(); cursor.historicalEnd = size
                cursor.context = ClaudeTranscriptContext(); cursor.discardingOversize = false
            }
            let budget = reset ? Self.initialReadBudget : Self.appendReadBudget
            // A read budget is not a loss boundary. Desktop can append several
            // hundred KiB of attachments before one small model record; drain
            // those appends in bounded chunks so their ID chain stays intact.
            let maximumGap = reset && cursor.liveAfter == nil ? Self.initialReadBudget : Self.maximumLiveBacklog
            let gap = size - cursor.offset > UInt64(maximumGap)
            if gap {
                cursor.offset = size - UInt64(budget); cursor.fragment.removeAll()
                cursor.context = ClaudeTranscriptContext(); cursor.discardingOversize = false
                // The first read of an older log skips only what came before this reader.
                if let row = discontinuity(cursor) { emit([row], historical: firstRead && cursor.liveAfter == nil) }
            }
            do {
                var fragmentStart = cursor.offset - UInt64(cursor.fragment.count)
                let bytes = try files.read(url, offset: cursor.offset, maximumBytes: budget)
                fileReads += 1; bytesRead += bytes.count; cursor.hasRead = true
                cursor.offset += UInt64(bytes.count); cursor.fragment.append(bytes)
                // A long line arrives over many reads: only new bytes can end it.
                let complete = cursor.holdsLines || bytes.contains(10)
                if gap, let end = cursor.fragment.firstIndex(of: 10) {
                    fragmentStart += UInt64(cursor.fragment.distance(from: cursor.fragment.startIndex, to: end) + 1)
                    cursor.fragment.removeSubrange(...end)
                }
                if cursor.discardingOversize {
                    if let end = cursor.fragment.firstIndex(of: 10) {
                        fragmentStart += UInt64(cursor.fragment.distance(from: cursor.fragment.startIndex, to: end) + 1)
                        cursor.fragment.removeSubrange(...end); cursor.discardingOversize = false
                    } else { fragmentStart += UInt64(cursor.fragment.count); cursor.fragment.removeAll() }
                }
                var lines = 0
                while complete, let end = cursor.fragment.firstIndex(of: 10), lines < 512 {
                    var historical = cursor.historicalEnd.map { fragmentStart < $0 } ?? false
                    let consumed = cursor.fragment.distance(from: cursor.fragment.startIndex, to: end) + 1
                    let line = cursor.fragment.prefix(upTo: end); cursor.fragment.removeSubrange(...end); lines += 1
                    fragmentStart += UInt64(consumed)
                    if line.count > Self.maximumLiveBacklog {
                        cursor.context = ClaudeTranscriptContext()
                        if let row = discontinuity(cursor) { records.append(row) }; continue
                    }
                    let sanitized: [Data]
                    if cursor.sanitized {
                        // Owned hook spool is already sanitized; strict state
                        // validation still rejects extra/invalid records.
                        sanitized = line.count <= 16 * 1024 ? [Data(line)] : []
                        if historical, Self.isNewEvent(sanitized, after: cursor.liveAfter) { historical = false }
                    } else {
                        transcriptDocumentParses += 1
                        if let parsed = ClaudeTranscriptFields(Data(line)) {
                            if historical, let boundary = cursor.liveAfter,
                               let at = parsed.timestamp,
                               at.timeIntervalSince1970 >= boundary.timeIntervalSince1970 - 0.001 { historical = false }
                            let prompt = cursor.context.promptID(for: parsed, sessionID: cursor.session, parentID: cursor.parent)
                            cursor.context.noteStopHookError(parsed)
                            if cursor.parent == nil { cursor.context.noteTimestamp(parsed, session: cursor.session, now: now) }
                            let failuresOnly = cursor.context.stopHookFailuresOnly(parsed)
                            if prompt == nil, cursor.context.awaitedParent != nil {
                                let owned = ClaudeActivityRecord.transcript(parsed, sessionID: cursor.session, parentID: cursor.parent,
                                    promptID: ClaudeTranscriptContext.pendingOwner, stopHookFailuresOnly: failuresOnly, history: projectsHistory)
                                sanitized = ClaudeTranscriptContext.unowned(owned)
                                cursor.context.deferLast(owned, historical: historical)
                            } else {
                                sanitized = ClaudeActivityRecord.transcript(parsed, sessionID: cursor.session, parentID: cursor.parent, promptID: prompt,
                                    stopHookFailuresOnly: failuresOnly, history: projectsHistory)
                                    + ClaudeActivityRecord.costCheckpoint(parsed, sessionID: cursor.session, parentID: cursor.parent,
                                        latestTimestamp: cursor.context.latestTimestamp, fileEndedAt: fragmentStart == size ? metadata.modified : nil,
                                        registered: cursor.registered,
                                        registrationEndedAt: cursor.registrationEndedAt)
                            }
                        } else { sanitized = [] }
                    }
                    emit(sanitized, historical: historical)
                    // A late parent proves the owner of descendants read before it.
                    for release in cursor.context.takeReleased() { emit(release.rows, historical: release.historical) }
                }
                cursor.holdsLines = complete && cursor.fragment.contains(10)
                if cursor.holdsLines || cursor.offset < size { caughtUp = false; if cursor.sanitized { ownedBacklog = true } }
                if cursor.offset >= (cursor.historicalEnd ?? UInt64.max),
                   cursor.fragment.isEmpty || cursor.offset - UInt64(cursor.fragment.count) >= (cursor.historicalEnd ?? UInt64.max) {
                    cursor.historicalEnd = nil; cursor.liveAfter = nil
                }
                if cursor.fragment.count > Self.maximumLiveBacklog {
                    cursor.fragment.removeAll(); cursor.context = ClaudeTranscriptContext(); cursor.discardingOversize = true
                    if let row = discontinuity(cursor) { records.append(row) }
                }
                cursors[url] = cursor
            } catch { if let row = unavailable(cursor) { records.append(row) }; cursors.removeValue(forKey: url) }
        }
        return Result(records: records, watchURLs: transcriptWatches.filter { cursors[$0] != nil } + discoveryDirectories,
            available: manager.isReadableFile(atPath: home.path), caughtUp: caughtUp)
    }
    private static func isNewEvent(_ rows: [Data], after boundary: Date?) -> Bool {
        guard let boundary, let row = rows.first,
              let fields = try? JSONSerialization.jsonObject(with: row) as? [String: Any],
              let at = fields["at"] as? Double, at.isFinite else { return false }
        return at >= boundary.timeIntervalSince1970 - 0.001
    }
    private func projectDirectories(_ root: URL) -> [URL] {
        let resolved = files.resolvedDirectory(root).path + "/"
        return entries(root).filter { directory($0) && files.resolvedDirectory($0).path.hasPrefix(resolved) }
    }
    private func entries(_ url: URL) -> [URL] {
        (try? files.entries(in: url)) ?? []
    }
    private func directory(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    private func nearestExistingDirectory(_ url: URL) -> URL {
        var candidate = url
        while !directory(candidate) {
            let parent = candidate.deletingLastPathComponent()
            if parent == candidate { break }; candidate = parent
        }
        return URL(fileURLWithPath: candidate.path, isDirectory: true)
    }
    private func modified(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
}
