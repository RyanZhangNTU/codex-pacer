import Foundation

package protocol HistoryOriginalFiles: PlatformFileSystem {
    /// Revalidate the file and its directory chain on the open handle.
    func original(_ file: URL, under home: URL, identity: String, offset: UInt64, limit: Int) throws -> Data
}

/// A subagent's name, as Claude Code or Codex described it when it started.
package struct HistoryAgentName: Sendable, Equatable {
    package let title: String?
    package let type: String?
    package init(title: String?, type: String?) { self.title = title; self.type = type }
    /// A Codex subagent goes by its task name, with its nickname after it.
    init(_ display: SubagentDisplay, provider: AgentProvider) {
        self.init(title: display.title, type: provider == .codex && display.title != nil ? display.nameTag : display.typeTag)
    }
}

/// These ephemeral UI values deliberately have no Codable, log or cache path.
package struct HistoryLiveDetail: Sendable {
    package var title: String?
    package var commands: [String: String] = [:]
    /// By the subagent's History id.
    package var agents: [String: HistoryAgentName] = [:]
    package init(title: String? = nil) { self.title = title }
}

/// A task that runs now, by its service and thread.
package struct HistoryLiveCandidate: Sendable, Hashable {
    package let provider: AgentProvider
    package let thread: String
    package let id: String
    /// It runs on an SSH or WSL host.
    package let remote: Bool
    package init(provider: AgentProvider, thread: String, id: String, remote: Bool = false) {
        self.provider = provider; self.thread = thread; self.id = id; self.remote = remote
    }
    /// Nil for a subagent, or a task whose thread is not known yet.
    package init?(_ activity: SessionActivity) {
        guard activity.parentThreadID == nil, let thread = activity.historyThread ?? activity.threadID else { return nil }
        self.init(provider: activity.provider, thread: thread, id: activity.id, remote: activity.sourceHostID != nil)
    }
}

/// The threads that run now and where their transcripts are, by History id,
/// so a page that stays open looks for each file once.
private final class HistoryTranscripts: @unchecked Sendable {
    private let lock = NSLock()
    private var threads: [String: String] = [:]
    private var files: [String: URL] = [:]

    func thread(_ id: String) -> String? { lock.withLock { threads[id] } }
    func file(_ id: String) -> URL? { lock.withLock { files[id] } }
    func remember(threads new: [String: String]) {
        lock.withLock {
            threads = new
            files = files.filter { new[$0.key] != nil }
        }
    }
    func remember(_ file: URL?, for id: String) { lock.withLock { files[id] = file } }
}

/// Titles of tasks on SSH and WSL hosts, whose transcripts stay there. The
/// island knows them while the tasks run; they are kept as long as Pacer runs.
package final class HistoryHostTitles: @unchecked Sendable {
    static let limit = 256
    private let lock = NSLock()
    private var titles: [HistoryLiveCandidate: String] = [:]
    private var order: [HistoryLiveCandidate] = []
    package init() {}

    package func note(_ activities: [SessionActivity]) {
        for activity in activities where activity.sourceHostID != nil {
            guard let title = activity.title, let task = HistoryLiveCandidate(activity) else { continue }
            lock.withLock {
                guard titles.updateValue(title, forKey: task) == nil else { return }
                order.append(task)
                if order.count > Self.limit { titles[order.removeFirst()] = nil }
            }
        }
    }
    /// By the task's History id.
    fileprivate func find(_ rows: [HistorySegment], in recorder: HistoryRecorder) async -> [String: String] {
        let known = lock.withLock { titles }
        guard !known.isEmpty, !rows.isEmpty else { return [:] }
        let shown = Dictionary(known.map { ($0.key.id, $0.value) }, uniquingKeysWith: { first, _ in first })
        let ids = await recorder.remoteTaskIDs(Array(known.keys))
        return Dictionary(rows.compactMap { row in ids[row.session].flatMap { shown[$0] }.map { (row.session, $0) } }, uniquingKeysWith: { first, _ in first })
    }
}

package struct HistoryDetailLookup: Sendable {
    let recorder: HistoryRecorder
    let homes: [AgentProvider: URL]
    let antigravityCLI: URL?
    let files: any HistoryOriginalFiles
    let hostTitles: HistoryHostTitles?
    private let transcripts = HistoryTranscripts()
    package init(recorder: HistoryRecorder, homes: [AgentProvider: URL], antigravityCLI: URL? = nil, files: any HistoryOriginalFiles,
                 hostTitles: HistoryHostTitles? = nil) {
        self.recorder = recorder; self.homes = homes; self.antigravityCLI = antigravityCLI; self.files = files; self.hostTitles = hostTitles
    }
    package func titles(for visible: [HistorySegment], hideProjectNames: Bool) async -> [String: String] {
        guard !hideProjectNames, !Task.isCancelled else { return [:] }
        // A collaboration run's first message is Claude's brief, so its row keeps the folder name.
        let shown = visible.prefix(60).filter { $0.origin == .direct }, rows = shown.filter(\.isLocal)
        let details = await resolve(rows, commands: false)
        var titles = await hostTitles?.find(shown.filter { !$0.isLocal }, in: recorder) ?? [:]
        guard !Task.isCancelled else { return [:] }
        for row in rows { titles[row.session] = details[row.session]?.title ?? row.project }
        return titles
    }
    /// The first segment is the task's main conversation; segments of other
    /// conversations are its subagents, which get their names.
    package func detail(for segments: [HistorySegment], hideProjectNames: Bool) async -> HistoryLiveDetail {
        guard !hideProjectNames, let first = segments.first, !Task.isCancelled else { return .init() }
        guard first.isLocal else { return .init(title: await hostTitles?.find([first], in: recorder)[first.session]) }
        let task = segments.prefix(512).filter { $0.isLocal && $0.session == first.session }
        var agents: [String: HistorySegment] = [:]
        // Without its main conversation, the first subagent is named as well.
        for segment in segments where segment.isLocal && (segment.session != first.session || first.parent != nil) && agents.count < 256 {
            if let earlier = agents[segment.session], earlier.start <= segment.start { continue }
            agents[segment.session] = segment
        }
        let result = await resolve(task, commands: true, agents: Array(agents.values))
        guard !Task.isCancelled else { return .init() }
        var detail = result[first.session] ?? .init(title: first.project)
        if first.origin == .delegated { detail.title = first.project }
        // A Codex subagent's own rollout says what started it, also when the
        // main conversation's rollout is gone.
        if first.provider == .codex, !agents.isEmpty, let home = homes[.codex], let key = await recorder.lookupKey() {
            detail.agents = codexAgents(Array(agents.values), home: home, key: key)
        } else if first.provider == .antigravity, !agents.isEmpty, let home = homes[.antigravity], let key = await recorder.lookupKey() {
            detail.agents = antigravityAgents(Set(agents.keys), home: home, key: key)
        }
        return detail
    }

    /// Maps the tasks that run now to their History ids, so a page can show
    /// the same live readings as the island.
    package func liveTaskIDs(_ sessions: [HistoryLiveCandidate]) async -> [String: String] {
        guard !sessions.isEmpty, let key = await recorder.lookupKey() else { return [:] }
        let remote = sessions.prefix(256).filter(\.remote)
        var ids = remote.isEmpty ? [:] : await recorder.remoteTaskIDs(remote)
        var threads: [String: String] = [:]
        for session in sessions.prefix(256) where !session.remote {
            guard let home = homes[session.provider] else { continue }
            let id = key.session(session.provider, home: home, thread: session.thread)
            ids[id] = session.id
            threads[id] = session.thread
        }
        transcripts.remember(threads: threads)
        return ids
    }

    /// What a running task's open calls run and what its subagents are called,
    /// for a page that asks again and again: the transcript is found once, and
    /// only its end is read.
    package func running(_ id: String, segments: [HistorySegment], calls: Set<String>, agents: Set<String>,
                         hideProjectNames: Bool) async -> HistoryLiveDetail {
        let task = segments.filter { $0.isLocal && $0.session == id }
        guard !hideProjectNames, !Task.isCancelled, let provider = (task.first ?? segments.first { $0.isLocal })?.provider,
              let home = homes[provider], let key = await recorder.lookupKey() else { return .init() }
        var live = HistoryLiveDetail()
        if provider == .codex, !agents.isEmpty {
            live.agents = codexAgents(segments.filter { $0.isLocal && agents.contains($0.session) }, home: home, key: key)
        } else if provider == .antigravity, !agents.isEmpty {
            live.agents = antigravityAgents(agents, home: home, key: key)
        }
        guard !task.isEmpty, !calls.isEmpty || provider == .claude && !agents.isEmpty,
              let source = transcript(id, provider: provider, home: home, key: key) else { return live }
        if provider == .claude, !agents.isEmpty { live.agents = claudeAgents(of: source.url, home: home, key: key, wanted: agents) }
        guard !calls.isEmpty else { return live }
        // A call that runs now is near the end; a job can have started long before.
        for limit in [.deepseek, .antigravity].contains(provider) ? [8 << 20] : [512 << 10, 8 << 20] {
            guard !Task.isCancelled, let meta = files.metadata(source.url), meta.isRegularFile,
                  read(source, meta: meta, provider: provider, home: home, limit: limit, task: task, key: key, commands: true, into: &live) != nil
            else { break }
            if calls.allSatisfy({ live.commands[$0] != nil }) { return live }
            if meta.size <= UInt64(limit) { break }
        }
        // The conversation may go on in another file; look for it again next time.
        transcripts.remember(nil, for: id)
        return live
    }

    private func transcript(_ id: String, provider: AgentProvider, home: URL, key: HistoryKey) -> Transcript? {
        let thread = transcripts.thread(id)
        if let thread, let file = transcripts.file(id), files.metadata(file)?.isRegularFile == true { return .init(url: file, thread: thread) }
        var found: Transcript?
        if provider == .claude, let thread, provider.validatedSessionID(thread) == thread {
            // Claude Code names the file after the thread, so only the folders are listed.
            guard let folders = try? files.entries(in: home.appendingPathComponent("projects")) else { return nil }
            found = folders.map { $0.appendingPathComponent(thread + ".jsonl") }
                .compactMap { url in files.metadata(url).flatMap { $0.isRegularFile ? (url, $0.modified) : nil } }
                .max { $0.1 < $1.1 }.map { .init(url: $0.0, thread: thread) }
        } else if let source = find([id], provider: provider, home: home, key: key)[id], let url = source.url {
            found = .init(url: url, thread: source.thread)
        }
        if let found { transcripts.remember(found.url, for: id) }
        return found
    }

    /// Titles show on one line. A first message that spans lines keeps its
    /// first non-empty line.
    package static func titleLine(_ text: String?) -> String? {
        let line = text?.split(whereSeparator: \.isNewline).lazy
            .map { $0.components(separatedBy: .controlCharacters).joined(separator: " ").trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        return line.map { String($0.prefix(240)) }
    }

    private struct Transcript { let url: URL, thread: String }
    private struct Conversation { let thread: String, title: String?, url: URL? }

    /// The conversations of these tasks, by History id.
    private func find(_ wanted: Set<String>, provider: AgentProvider, home: URL, key: HistoryKey) -> [String: Conversation] {
        let digest = key.session(provider, home: home)
        guard provider != .codex else {
            var ids: [String: String] = [:]
            let known = SessionIndex.conversations(home: home, count: wanted.count) { thread in
                let id = digest(thread)
                guard wanted.contains(id) else { return false }
                ids[thread] = id
                return !Task.isCancelled
            }
            return Dictionary(known.compactMap { row in
                ids[row.thread].map { ($0, Conversation(thread: row.thread, title: Self.titleLine(row.title), url: rollout(row.rollout, home: home))) }
            }, uniquingKeysWith: { first, _ in first })
        }
        guard provider != .antigravity else {
            var found: [String: Conversation] = [:]
            for store in antigravityStores(home) {
                let mine = conversations(of: store, digest: digest).filter { wanted.contains($0.key) }
                let titles = (try? store.historyTitles(mine.values.map(\.id))) ?? [:]
                for (id, item) in mine { found[id] = Conversation(thread: item.thread, title: Self.titleLine(titles[item.id]), url: store.conversationURL(item.id)) }
            }
            return found
        }
        // Claude Code and WorkBuddy name a transcript after its conversation and DeepSeek
        // a folder, so every name is checked and no file is opened for it. One
        // that went on in another folder counts where it was written last.
        guard let folders = try? files.entries(in: home.appendingPathComponent(provider == .deepseek ? "sessions" : "projects")) else { return [:] }
        var found: [String: (Conversation, Date)] = [:]
        for folder in folders {
            guard !Task.isCancelled else { return [:] }
            guard files.metadata(folder)?.isDirectory == true, let entries = try? files.entries(in: folder) else { continue }
            for entry in entries {
                let thread = provider == .deepseek ? DeepSeekSessionLog.sessionID(entry.lastPathComponent)
                    : entry.pathExtension != "jsonl" ? nil : provider == .claude ? provider.validatedSessionID(entry.deletingPathExtension().lastPathComponent)
                    : UUID(uuidString: entry.deletingPathExtension().lastPathComponent).map { _ in entry.deletingPathExtension().lastPathComponent }
                guard let thread, case let id = digest(thread), wanted.contains(id) else { continue }
                let url = provider == .deepseek ? entry.appendingPathComponent(DeepSeekSessionReader.logName) : entry
                guard let meta = files.metadata(url), meta.isRegularFile, found[id].map({ $0.1 < meta.modified }) ?? true else { continue }
                found[id] = (Conversation(thread: thread, title: nil, url: url), meta.modified)
            }
        }
        guard provider != .claude, provider != .deepseek, !found.isEmpty else { return found.mapValues(\.0) }
        let titles = WorkBuddyTitles.read(home: home, files: files, sessions: found.values.map(\.0.thread))
        return found.mapValues { .init(thread: $0.0.thread, title: Self.titleLine(titles[$0.0.thread]), url: $0.0.url) }
    }

    private func antigravityStores(_ home: URL) -> [AntigravityStore] {
        let cli = antigravityCLI.map { AntigravityStore(home: $0, files: files, owner: .cli) }
        let app = AntigravityStore(home: home, files: files)
        return cli.map { $0.home.standardizedFileURL == app.home.standardizedFileURL ? [$0] : [app, $0] } ?? [app]
    }
    /// A folder's conversations by their History ids.
    private func conversations(of store: AntigravityStore, digest: (String) -> String) -> [String: (id: String, thread: String)] {
        let entries = (try? files.entries(in: store.conversationsDirectory)) ?? []
        return Dictionary(entries.compactMap { entry in
            guard entry.pathExtension == "db", let id = AntigravityStore.uuid(entry.deletingPathExtension().lastPathComponent) else { return nil }
            let thread = store.owner == .cli ? AntigravitySession.cli(id) : id
            return (digest(thread), (id, thread))
        }, uniquingKeysWith: { first, _ in first })
    }
    private func antigravityAgents(_ wanted: Set<String>, home: URL, key: HistoryKey) -> [String: HistoryAgentName] {
        var names: [String: HistoryAgentName] = [:]
        for store in antigravityStores(home) where names.count < wanted.count {
            for (id, item) in conversations(of: store, digest: key.session(.antigravity, home: home)) where wanted.contains(id) {
                guard !Task.isCancelled else { return names }
                if let display = try? store.historyAgent(item.id) { names[id] = HistoryAgentName(display, provider: .antigravity) }
            }
        }
        return names
    }
    /// Antigravity's calls go by their run and step.
    private func antigravityCommands(_ source: Transcript, session: String, key: HistoryKey, into live: inout HistoryLiveDetail) -> Int? {
        let cli = AntigravitySession.cliConversation(source.thread)
        let store = AntigravityStore(home: source.url.deletingLastPathComponent().deletingLastPathComponent(), files: files, owner: cli == nil ? .app : .cli)
        guard let found = try? store.historyCommands(cli ?? source.thread, limit: 4096) else { return nil }
        for item in found {
            live.commands[key.digest("tool", key.digest("segment", session, item.execution), String(item.step))] =
                item.command.components(separatedBy: .controlCharacters).joined(separator: " ")
        }
        return 0
    }

    /// Where a Codex rollout is now: archiving a conversation moves its file,
    /// and Codex compresses one that has not been written to for some days.
    private func rollout(_ file: URL, home: URL) -> URL? {
        let archived = home.appendingPathComponent("archived_sessions").appendingPathComponent(file.lastPathComponent)
        return [file, archived].flatMap { [$0, $0.appendingPathExtension("zst")] }.first { files.metadata($0)?.isRegularFile == true }
    }

    private func resolve(_ rows: [HistorySegment], commands: Bool, agents: [HistorySegment] = []) async -> [String: HistoryLiveDetail] {
        guard let key = await recorder.lookupKey() else { return [:] }
        var details: [String: HistoryLiveDetail] = [:]
        var remaining = 8 << 20
        for (provider, selected) in Dictionary(grouping: rows, by: \.provider) {
            guard let home = homes[provider] else { continue }
            let grouped = Dictionary(grouping: selected, by: \.session)
            for (id, source) in find(Set(grouped.keys), provider: provider, home: home, key: key) {
                guard !Task.isCancelled else { return [:] }
                guard let task = grouped[id] else { continue }
                var live = HistoryLiveDetail(title: source.title ?? task.first?.project)
                if let url = source.url {
                    if provider == .claude, !agents.isEmpty {
                        live.agents = claudeAgents(of: url, home: home, key: key, wanted: Set(agents.map(\.session)))
                    }
                    let limit = min(remaining, commands ? 8 << 20 : 128 << 10)
                    if commands || provider != .codex, limit > 0, let meta = files.metadata(url), meta.isRegularFile {
                        remaining -= read(.init(url: url, thread: source.thread), meta: meta, provider: provider, home: home, limit: limit,
                                          task: task, key: key, commands: commands, into: &live) ?? 0
                    }
                }
                details[id] = live
            }
        }
        return Task.isCancelled ? [:] : details
    }

    /// Reads the last `limit` bytes of a transcript and returns how many there
    /// were; nil when it can't be read. DeepSeek's compressed logs only read
    /// from their start.
    private func read(_ source: Transcript, meta: PlatformFileMetadata, provider: AgentProvider, home: URL, limit: Int,
                      task: [HistorySegment], key: HistoryKey, commands: Bool, into live: inout HistoryLiveDetail) -> Int? {
        if provider == .antigravity {
            guard commands, let session = task.first?.session else { return 0 }
            return antigravityCommands(source, session: session, key: key, into: &live)
        }
        let bytes: Data, cut: Bool
        if provider == .codex, source.url.pathExtension == "zst" {
            guard let end = compressedEnd(of: source.url, meta: meta, home: home, limit: limit) else { return nil }
            (bytes, cut) = end
        } else {
            cut = provider != .deepseek && meta.size > UInt64(limit)
            guard let end = try? files.original(source.url, under: home, identity: meta.identity,
                                                offset: cut ? meta.size - UInt64(limit) : 0, limit: limit) else { return nil }
            bytes = end
        }
        let lines: [Data]
        if provider == .deepseek {
            guard let decoded = try? ZstdFrameDecoder.decode(bytes, maxDecodedBytes: limit),
                  let header = decoded.lines.first, case let .header(info)? = DeepSeekSessionLog.parse(header)?.event,
                  info.session == source.thread else { return nil }
            lines = decoded.lines
        } else {
            // Limit both byte volume and work for a file made of tiny lines.
            lines = bytes.split(separator: 10, maxSplits: 8192, omittingEmptySubsequences: false)
                .dropFirst(cut ? 1 : 0).dropLast().filter { $0.count <= 1 << 20 }
        }
        for line in lines {
            guard !Task.isCancelled else { break }
            project(Data(line), provider: provider, thread: source.thread, task: task, key: key, commands: commands, into: &live)
        }
        return bytes.count
    }

    /// The last `limit` bytes of a compressed rollout's text, and whether more came before them.
    private func compressedEnd(of file: URL, meta: PlatformFileMetadata, home: URL, limit: Int) -> (Data, Bool)? {
        guard let stream = try? ZstdStream() else { return nil }
        var text = Data(), cut = false, offset: UInt64 = 0
        func trim() { if text.count > limit { text = Data(text.suffix(limit)); cut = true } }
        while offset < meta.size {
            guard !Task.isCancelled,
                  let bytes = try? files.original(file, under: home, identity: meta.identity, offset: offset, limit: 2 << 20), !bytes.isEmpty,
                  (try? stream.decode(bytes) { text.append(contentsOf: $0); if text.count > 2 * limit { trim() } }) != nil else { return nil }
            offset += UInt64(bytes.count)
        }
        trim()
        return stream.ended ? (text, cut) : nil
    }

    /// Claude Code describes each subagent beside its transcript, under
    /// `<session>/subagents`, or a Workflow run's folder there.
    private func claudeAgents(of transcript: URL, home: URL, key: HistoryKey, wanted: Set<String>) -> [String: HistoryAgentName] {
        let folder = transcript.deletingPathExtension().appendingPathComponent("subagents")
        guard files.metadata(folder)?.isDirectory == true else { return [:] }
        var folders = [folder]
        let runs = folder.appendingPathComponent("workflows")
        if files.metadata(runs)?.isDirectory == true, let entries = try? files.entries(in: runs, maximum: 256) {
            folders += entries.prefix(64).filter { files.metadata($0)?.isDirectory == true }
        }
        var names: [String: HistoryAgentName] = [:]
        for dir in folders {
            guard let entries = try? files.entries(in: dir, maximum: 4096) else { continue }
            for entry in entries {
                let file = entry.lastPathComponent
                guard !Task.isCancelled, names.count < wanted.count else { return names }
                guard file.hasPrefix("agent-"), file.hasSuffix(".meta.json"),
                      let thread = ClaudeActivityRecord.identifier(String(file.dropFirst(6).dropLast(10))) else { continue }
                let id = key.session(.claude, home: home, thread: thread)
                guard wanted.contains(id), let meta = files.metadata(entry), meta.isRegularFile, meta.size <= 16_384,
                      let bytes = try? files.original(entry, under: home, identity: meta.identity, offset: 0, limit: 16_384),
                      let fields = try? JSONFieldView.document(bytes, maximumBytes: 16_384).fields(["agentType", "description"]) else { continue }
                let display = SubagentDisplay(claudeType: fields["agentType"]?.string(limit: 256),
                                              description: fields["description"]?.string(limit: 1024))
                names[id] = HistoryAgentName(display, provider: .claude)
            }
        }
        return names
    }

    /// Codex's database says what started a subagent. Without an entry there,
    /// the first line of its own rollout does; rollouts sit in folders by the
    /// day they began.
    private func codexAgents(_ agents: [HistorySegment], home: URL, key: HistoryKey) -> [String: HistoryAgentName] {
        let wanted = Set(agents.map(\.session)), digest = key.session(.codex, home: home)
        var names: [String: HistoryAgentName] = [:], ids: [String: String] = [:]
        func name(_ id: String, _ source: [String: Any]?, header: [String: Any] = [:]) {
            let subagent = (source?["subagent"] ?? source?["subAgent"]) as? [String: Any]
            guard let spawn = (subagent?["thread_spawn"] ?? subagent?["threadSpawn"]) as? [String: Any] else { return }
            names[id] = HistoryAgentName(SubagentDisplay(spawn: spawn, header: header), provider: .codex)
        }
        for row in SessionIndex.conversations(home: home, count: wanted.count, wanted: { thread in
            let id = digest(thread)
            guard wanted.contains(id) else { return false }
            ids[thread] = id
            return true
        }) {
            guard let id = ids[row.thread], let source = row.source else { continue }
            name(id, try? JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any])
        }
        guard names.count < wanted.count else { return names }
        var days: [String] = []
        let calendar = Calendar(identifier: .gregorian)
        for agent in agents {
            for shift in [-1, 0, 1] {
                let parts = calendar.dateComponents([.year, .month, .day], from: (agent.start + shift * 86_400_000).historyDate)
                guard let year = parts.year, let month = parts.month, let day = parts.day else { continue }
                let path = String(format: "%04d/%02d/%02d", year, month, day)
                if !days.contains(path) { days.append(path) }
            }
        }
        for path in days.prefix(12) {
            let folder = home.appendingPathComponent("sessions").appendingPathComponent(path)
            guard files.metadata(folder)?.isDirectory == true, let entries = try? files.entries(in: folder, maximum: 4096) else { continue }
            for entry in entries where entry.pathExtension == "jsonl" {
                guard !Task.isCancelled, names.count < wanted.count else { return names }
                guard let thread = CodexRolloutName.threadID(of: entry) else { continue }
                let id = digest(thread)
                guard wanted.contains(id), names[id] == nil, let meta = files.metadata(entry), meta.isRegularFile,
                      let bytes = try? files.original(entry, under: home, identity: meta.identity, offset: 0, limit: 65_536),
                      let line = bytes.split(separator: 10, maxSplits: 1, omittingEmptySubsequences: false).first,
                      let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      row["type"] as? String == "session_meta", let payload = row["payload"] as? [String: Any] else { continue }
                name(id, payload["source"] as? [String: Any], header: payload)
            }
        }
        return names
    }

    private func project(_ line: Data, provider: AgentProvider, thread: String, task: [HistorySegment],
                         key: HistoryKey, commands: Bool, into live: inout HistoryLiveDetail) {
        if provider == .deepseek, DeepSeekSessionLog.type(of: line) == DeepSeekSessionLog.serverSearch { return }
        guard let doc = try? JSONFieldView.document(line, maximumBytes: 1 << 20),
              let row = try? doc.fields(["type", "sessionId", "customTitle", "sessionTitle", "message", "payload", "data", "isSidechain",
                                          "name", "callId", "arguments"]) else { return }
        func add(_ call: String?, _ command: String?) {
            guard let call, live.commands.count < 512, let command, !command.isEmpty else { return }
            let text = command.components(separatedBy: .controlCharacters).joined(separator: " ")
            for segment in task {
                let hash = key.digest("tool", segment.id, call)
                if segment.tools[hash] != nil { live.commands[hash] = text; return }
            }
        }
        if provider == .claude {
            guard row["sessionId"]?.string().map({ $0 == thread }) ?? true, row["isSidechain"]?.boolean() != true else { return }
            if let title = Self.titleLine((row["customTitle"] ?? row["sessionTitle"])?.string(limit: 240)) { live.title = title }
            guard commands, row["type"]?.string() == "assistant",
                  let items = try? row["message"]?.fields(["content"])["content"]?.elements(maximumCount: 128) else { return }
            for item in items {
                guard let fields = try? item.fields(["type", "id", "name", "input"]), fields["type"]?.string() == "tool_use",
                      fields["name"]?.string() == "Bash" else { continue }
                add(fields["id"]?.string(), (try? fields["input"]?.fields(["command"]))?["command"]?.string(limit: 512))
            }
        } else if provider == .codex {
            guard let p = try? row["payload"]?.fields(["type", "name", "title", "arguments", "input", "call_id", "id"]) else { return }
            if row["type"]?.string() == "session_meta", p["id"]?.string() == thread,
               let title = Self.titleLine(p["title"]?.string(limit: 240)) { live.title = title }
            guard commands, row["type"]?.string() == "response_item", let name = p["name"]?.string() else { return }
            if p["type"]?.string() == "custom_tool_call", name == "exec" {
                add(p["call_id"]?.string(), p["input"]?.string(limit: 16_384).flatMap(Self.scriptCommand).map { String($0.prefix(512)) })
            } else if p["type"]?.string() == "function_call", ["exec_command", "shell_command"].contains(name),
                      let arguments = p["arguments"]?.string(limit: 16_384),
                      let fields = try? JSONFieldView.document(Data(arguments.utf8)).fields(["cmd", "command"]) {
                add(p["call_id"]?.string(), (fields["cmd"] ?? fields["command"])?.string(limit: 512))
            }
        } else if provider == .workbuddy || provider == .workbuddyAI {
            guard commands, row["sessionId"]?.string() == thread, row["type"]?.string() == "function_call", row["name"]?.string() == "Bash",
                  let raw = row["arguments"] else { return }
            let arguments = raw.isObject ? raw : raw.string(limit: 64 << 10).flatMap { try? JSONFieldView.document(Data($0.utf8), maximumBytes: 64 << 10) }
            add(row["callId"]?.string(), (try? arguments?.fields(["command"]))?["command"]?.string(limit: 512))
        } else if provider == .deepseek {
            guard let data = try? row["data"]?.fields(["title", "name", "callId", "arguments"]) else { return }
            if row["type"]?.string() == "session/title", let title = Self.titleLine(data["title"]?.string(limit: 240)) { live.title = title }
            if commands, row["type"]?.string() == "tool/call", data["name"]?.string() == "bash" {
                add(data["callId"]?.string(), (try? data["arguments"]?.fields(["command"]))?["command"]?.string(limit: 512))
            }
        }
    }

    /// Codex calls its tools from a script. One that only runs a command goes
    /// by that command; one that does more has no name of its own.
    static func scriptCommand(_ script: String) -> String? {
        let whole = NSRange(script.startIndex..., in: script)
        guard let pattern = try? NSRegularExpression(pattern: #"\btools\.(\w+)\s*\("#) else { return nil }
        let calls = pattern.matches(in: script, range: whole).compactMap { match in
            Range(match.range(at: 1), in: script).map { ($0, String(script[$0])) }
        }.filter { $0.1 != "mcp__pacer_progress__report_progress" }
        guard calls.count == 1, let (name, tool) = calls.first, tool == "exec_command",
              let key = script.range(of: #"\bcmd["']?\s*:\s*["'`]"#, options: .regularExpression, range: name.upperBound..<script.endIndex) else { return nil }
        let quote = script[script.index(before: key.upperBound)]
        var text = "", rest = script[key.upperBound...]
        while let next = rest.popFirst(), next != quote {
            if next == "\\", let escaped = rest.popFirst() { text.append(escaped == "n" || escaped == "t" ? " " : escaped) }
            else { text.append(next) }
        }
        return text
    }
}

/// Command group labels exist only for the duration of the detail view.
/// Never attach these to a serializable summary or to a stored tool.
package struct HistoryLiveTool: Sendable {
    package let name: String?
    package let mode: HistoryToolSummary.Mode
    package let count: Int
    package let totalMS, longestMS: Int?
}

extension HistoryTaskPage {
    package func liveTools(commands: [String: String]) -> [HistoryLiveTool] {
        var rows: [HistoryLiveTool] = []
        let calls = Dictionary(grouping: lanes.filter { $0.kind == .tool || $0.kind == .background }, by: \.tool)
        for group in tools {
            let matched = (calls[group.name] ?? []).filter { ($0.kind == .background) == (group.mode == .background) }
            // Retain the authoritative totals when a duration is unknown, an
            // invocation straddles midnight or the lane projection was clipped.
            guard !commands.isEmpty, group.mode != .unknown, matched.count == group.count, group.measured == group.count,
                  matched.reduce(0, { $0 + ($1.end - $1.start) }) == group.totalMS else {
                rows.append(.init(name: group.name, mode: group.mode, count: group.count,
                                  totalMS: group.totalMS, longestMS: group.longestMS))
                continue
            }
            for (name, items) in Dictionary(grouping: matched, by: { commands[$0.id] ?? $0.tool }) {
                let durations = items.map { $0.end - $0.start }
                rows.append(.init(name: name, mode: group.mode, count: items.count,
                                  totalMS: durations.reduce(0, +), longestMS: durations.max()))
            }
        }
        return rows.sorted {
            if $0.totalMS != $1.totalMS { return ($0.totalMS ?? -1) > ($1.totalMS ?? -1) }
            return ($0.name ?? "", $0.mode.rawValue) < ($1.name ?? "", $1.mode.rawValue)
        }
    }
}
