import Foundation

package enum OpenCodeHarness {
    package static let definition = LocalHarnessDefinition(
        descriptor: .init(id: .opencode, name: "OpenCode", symbol: "chevron.left.forwardslash.chevron.right",
                          brand: .init(dark: .init(0x9AA7FF), light: .init(0x4658C7), accentLift: 0.5, accentLuminance: 0.14),
                          website: URL(string: "https://opencode.ai/"), balance: .quotaWindows,
                          hasRateDisplay: true, hasTaskProgress: true, progressConnector: true),
        platforms: [.macOS, .windows], home: ".local/share/opencode", dataFile: "opencode.db",
        windowsExecutables: ["opencode/bin/opencode.exe", "Programs/opencode/bin/opencode.exe"],
        macApplicationNames: ["OpenCode"], macBundleIdentifiers: ["ai.opencode.desktop"], macTeamIdentifier: "5NZ4Q7NXJ4",
        installsOpenCodePlugin: true, cliCommand: "opencode",
        makeMonitor: { OpenCodeMonitor(io: $0) })
}

extension OpenCodeHarness {
    /// OpenCode Desktop opens `<scheme>://session/<id>`; ids must start with
    /// `ses` and contain only URL-safe id characters. Pacer never synthesizes
    /// a link from a title or a path.
    package static func isValidSessionID(_ session: String) -> Bool {
        guard session.utf8.count > 3, session.utf8.count <= 256, session.hasPrefix("ses"), !session.contains("..") else { return false }
        return session.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || byte == 46 || byte == 95 || byte == 45
        }
    }

    package static func conversationURL(for session: String) -> URL? {
        guard isValidSessionID(session) else { return nil }
        return URL(string: "opencode://session/" + session)
    }
}

actor OpenCodeMonitor: LocalHarnessMonitor, LocalHarnessQuotaSource {
    private struct PendingEvent: Sendable {
        let id: String
        let session: String
        let at: Date
        let kind: PendingAttentionRequest.Kind
    }
    private struct ProgressSample: Sendable {
        let id: String
        let percent: Int
        let at: Date
    }
    private struct OutputSample: Sendable {
        let id: String
        let tokens: Int
        let at: Date
    }
    private struct ContextReading: Sendable {
        let used: Int
        let capacity: Int
        let at: Date
    }
    private struct CompactionState: Sendable {
        var activeAt: Date?
        var lastEnd: Date?
    }
    private struct StepLimit: Sendable {
        let limit: Int
    }

    private let io: LocalHarnessIO
    private var quotaObserver: (@Sendable (LocalQuotaFactory?) async -> Void)?
    private var home: URL?
    private var publish: (@Sendable (HarnessActivity) async -> Void)?
    private var startedAt: Date?
    private var lastObservation: HarnessActivity?
    private var lastSuccess: Date?
    private var reading = false
    private var probe: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var policy = ActivityRefreshPolicy.collapsed

    private var journalOffsets: [String: UInt64] = [:]
    private var seenKeys = Set<String>()
    private var seenOrder: [String] = []
    private var pendingPermissions: [String: PendingEvent] = [:]
    private var pendingForms: [String: PendingEvent] = [:]
    private var progressSamples: [String: ProgressSample] = [:]
    private var outputSamples: [String: [OutputSample]] = [:]
    private var contextReadings: [String: ContextReading] = [:]
    private var compactionStates: [String: CompactionState] = [:]
    private var stepLimits: [String: StepLimit] = [:]
    private var witnessedTurns = Set<String>()
    private var databaseStamp: [String: PlatformFileMetadata?]?

    init(io: LocalHarnessIO) { self.io = io }

    func observeQuota(_ observer: @escaping @Sendable (LocalQuotaFactory?) async -> Void) {
        quotaObserver = observer
    }

    func start(home: URL, policy: ActivityRefreshPolicy, publish: @escaping @Sendable (HarnessActivity) async -> Void) async {
        probe?.cancel(); probe = nil
        generation &+= 1
        self.home = home; self.policy = policy; self.publish = publish
        startedAt = io.now(); lastObservation = nil; lastSuccess = nil
        journalOffsets = [:]; seenKeys = []; seenOrder = []
        pendingPermissions = [:]; pendingForms = [:]; progressSamples = [:]; outputSamples = [:]
        contextReadings = [:]; compactionStates = [:]; stepLimits = [:]; witnessedTurns = []; databaseStamp = nil
        if let host = io.openCode {
            await quotaObserver? { home, credential, history, output in
                OpenCodeGoQuotaCoordinator(host: host, home: home, credential: credential, history: history, output: output)
            }
        } else {
            await quotaObserver?(nil)
        }
        let current = generation
        probe = Task { [weak self] in
            while !Task.isCancelled {
                let delay: UInt64 = 600_000_000
                do { try await Task.sleep(nanoseconds: delay) } catch { break }
                await self?.refresh(ifCurrent: current)
            }
        }
        await refresh()
    }

    func refresh() async { await refresh(force: true) }
    private func refresh(ifCurrent current: UInt64) async { guard current == generation else { return }; await refresh(force: false) }

    func updatePolicy(_ policy: ActivityRefreshPolicy) { self.policy = policy }

    func stop() async {
        generation &+= 1
        probe?.cancel(); probe = nil
        home = nil; publish = nil; startedAt = nil; lastObservation = nil
        journalOffsets = [:]; pendingPermissions = [:]; pendingForms = [:]
        progressSamples = [:]; outputSamples = [:]; contextReadings = [:]; compactionStates = [:]; stepLimits = [:]
        witnessedTurns = []; databaseStamp = nil
    }

    private func refresh(force: Bool) async {
        guard let home, let publish, !reading else { return }
        reading = true
        defer { reading = false }
        let generationAtStart = generation
        let now = io.now()
        let journalChanged = readJournal(home: home, now: now)
        let db = home.appendingPathComponent(OpenCodeHarness.definition.dataFile)
        let wal = home.appendingPathComponent(db.lastPathComponent + "-wal")
        let shm = home.appendingPathComponent(db.lastPathComponent + "-shm")
        let stamp = ["db": io.files.metadata(db), "wal": io.files.metadata(wal), "shm": io.files.metadata(shm)]
        let staleRead = databaseStamp == nil || now.timeIntervalSince(lastSuccess ?? .distantPast) > 5
        let dbChanged = stamp != dictionary(databaseStamp) || staleRead
        guard force || journalChanged || dbChanged else { return }
        databaseStamp = stamp

        guard let homeInfo = io.files.metadata(home), homeInfo.isDirectory else {
            await publishActivity(HarnessActivity(status: .missing), to: publish)
            return
        }
        guard let dbInfo = io.files.metadata(db), dbInfo.isRegularFile else {
            await publishActivity(HarnessActivity(status: .missing), to: publish)
            return
        }
        let store = OpenCodeStore(url: db)
        let read = store.read(now: now)
        guard generation == generationAtStart else { return }
        switch read {
        case .snapshot(let snapshot):
            let active = Set(snapshot.sessions.filter { $0.isRunning }.map(\.id))
            prunePending(active: active, now: now)
            let activity = project(snapshot, now: now)
            lastSuccess = now
            lastObservation = activity
            await publishActivity(activity, to: publish)
        case .incompatible:
            await publishActivity(HarnessActivity(status: .incompatible), to: publish)
        case .unavailable:
            if let lastObservation, let lastSuccess, now.timeIntervalSince(lastSuccess) < 10 {
                var kept = lastObservation
                kept.activities = kept.activities.filter { [.running, .waitingForInput].contains($0.phase) }
                await publishActivity(kept, to: publish)
            } else {
                await publishActivity(HarnessActivity(status: .unavailable), to: publish)
            }
        }
    }

    private func publishActivity(_ activity: HarnessActivity, to publish: @escaping @Sendable (HarnessActivity) async -> Void) async {
        await publish(activity)
    }

    private func dictionary(_ value: [String: PlatformFileMetadata?]?) -> [String: PlatformFileMetadata?] { value ?? [:] }

    // MARK: - Plugin journal

    private func readJournal(home: URL, now: Date) -> Bool {
        let directory = home.appendingPathComponent("pacer/opencode", isDirectory: true)
        guard let entries = try? io.files.entries(in: directory, maximum: 64), !entries.isEmpty else { return false }
        let files = entries.filter { $0.lastPathComponent.hasPrefix("journal-") && $0.pathExtension == "jsonl" }
        var changed = false
        for file in files {
            guard let info = io.files.metadata(file), info.isRegularFile else { continue }
            let key = file.path
            var offset = journalOffsets[key] ?? 0
            if info.size < offset { offset = 0 }
            guard info.size > offset else { journalOffsets[key] = offset; continue }
            let want = Int(min(UInt64(512 * 1024), info.size - offset))
            guard want > 0, let data = try? io.files.read(file, offset: offset, maximumBytes: want),
                  let lastNewline = data.lastIndex(of: 0x0A) else { continue }
            let complete = data.prefix(through: lastNewline)
            journalOffsets[key] = offset + UInt64(complete.count)
            changed = true
            for line in complete.split(separator: 0x0A) {
                guard let record = OpenCodeJournal.parse(Data(line)) else { continue }
                apply(record, now: now)
            }
        }
        let existing = Set(files.map(\.path))
        journalOffsets = journalOffsets.filter { existing.contains($0.key) }
        return changed
    }

    private func remember(_ key: String) -> Bool {
        guard !seenKeys.contains(key) else { return false }
        seenKeys.insert(key); seenOrder.append(key)
        if seenOrder.count > 20_000 {
            let drop = seenOrder.prefix(5_000)
            for value in drop { seenKeys.remove(value) }
            seenOrder.removeFirst(5_000)
        }
        return true
    }

    private func apply(_ record: OpenCodeJournalRecord, now: Date) {
        guard let identity = record.identity, remember(identity) else { return }
        switch record {
        case .progress(_, let session, let percent, let at):
            if at >= (progressSamples[session]?.at ?? .distantPast) {
                progressSamples[session] = .init(id: identity, percent: percent, at: at)
            }
        case .output(_, let session, let tokens, let at, _):
            var samples = outputSamples[session] ?? []
            if let last = samples.last, at < last.at { samples.removeAll { $0.at > at } }
            samples.append(.init(id: identity, tokens: max(0, tokens), at: at))
            if samples.count > 160 { samples.removeFirst(samples.count - 160) }
            outputSamples[session] = samples
        case .stepStarted(_, let session, _, let limit):
            if let limit, limit > 0 { stepLimits[session] = .init(limit: limit) }
        case .stepEnded(_, let session, let at, let tokens):
            guard let tokens, let limit = stepLimits[session]?.limit, limit > 0, tokens.used >= 0, tokens.used <= limit * 16 else { return }
            contextReadings[session] = .init(used: tokens.used, capacity: limit, at: at)
        case .compactionStarted(_, let session, let at):
            var state = compactionStates[session] ?? .init()
            state.activeAt = max(state.activeAt ?? .distantPast, at)
            compactionStates[session] = state
        case .compactionEnded(_, let session, let at, _):
            var state = compactionStates[session] ?? .init()
            state.activeAt = nil
            state.lastEnd = max(state.lastEnd ?? .distantPast, at)
            compactionStates[session] = state
        case .permissionAsked(let id, let session, let at):
            pendingPermissions[id] = .init(id: id, session: session, at: at, kind: .approval)
        case .permissionReplied(let id, _, _):
            pendingPermissions.removeValue(forKey: id)
        case .formCreated(let id, let session, let at):
            pendingForms[id] = .init(id: id, session: session, at: at, kind: .input)
        case .formClosed(let id, _, _):
            pendingForms.removeValue(forKey: id)
        case .executionStarted(_, let session, _):
            outputSamples.removeValue(forKey: session)
        case .executionEnded, .deleted:
            break
        }
    }

    private func prunePending(active: Set<String>, now: Date) {
        pendingPermissions = pendingPermissions.filter { active.contains($0.value.session) || now.timeIntervalSince($0.value.at) < 3 }
        pendingForms = pendingForms.filter { active.contains($0.value.session) || now.timeIntervalSince($0.value.at) < 3 }
    }

    private func pending(for session: String) -> [PendingEvent] {
        (Array(pendingPermissions.values) + Array(pendingForms.values)).filter { $0.session == session }.sorted { $0.at < $1.at }
    }

    // MARK: - Projection

    private func project(_ snapshot: OpenCodeStore.Snapshot, now: Date) -> HarnessActivity {
        var observation = HarnessActivity(status: .ready)
        let started = startedAt ?? now
        for row in snapshot.sessions {
            guard row.isRunning || now.timeIntervalSince(row.updatedAt) < OpenCodeStore.activityLifetime else { continue }
            let detail = snapshot.details[row.id] ?? .init()
            let pending = pending(for: row.id)
            let runningFreshly = row.isRunning && now.timeIntervalSince(row.updatedAt) <= 30 * 60
            let staleRunning = row.isRunning && !runningFreshly
            let turnStart = row.startedAt
            let turnKey = "\(row.id)#\(row.busy ?? row.updated)"
            let witnessed = witnessedTurns.contains(turnKey)
            if row.isRunning, witnessedTurns.count < 4_096 { witnessedTurns.insert(turnKey) }
            let live = witnessed || row.isRunning || turnStart >= started
            let stage = stage(for: row, detail: detail, running: runningFreshly)
            let observedAt = row.isRunning ? min(now, max(row.updatedAt, max(detail.part?.updated ?? row.updatedAt, detail.assistant?.updated ?? row.updatedAt))) : min(now, row.updatedAt)
            let changedAt: Date
            let state: SessionActivity.ObservedTurnState
            if let first = pending.first {
                state = .waiting(first.kind)
                changedAt = first.at
            } else if runningFreshly {
                state = .working(stage)
                changedAt = observedAt
            } else if staleRunning {
                state = .interrupted(failed: false)
                changedAt = row.updatedAt.addingTimeInterval(30 * 60)
            } else {
                switch row.outcome {
                case "succeeded": state = .finished
                case "failed": state = .interrupted(failed: true)
                case "interrupted": state = .interrupted(failed: false)
                default:
                    guard now.timeIntervalSince(row.updatedAt) < 5 else { continue }
                    state = .finished
                }
                changedAt = min(now, row.timeIdle.map(OpenCodeStore.date) ?? row.updatedAt)
            }
            let model = modelInfo(row: row, assistant: detail.assistant)
            var task = SessionActivity.observedSession(provider: .opencode, session: row.id, stage: stage, at: changedAt)
            let project = row.directory.flatMap { URL(fileURLWithPath: $0).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }
            task.applyObservedTitle(row.title, project: project)
            if let parent = row.parentID {
                task.updateParent(parent)
                task.subagentDisplay = SubagentDisplay(role: row.agent ?? detail.assistant?.agent ?? "subagent", typeName: nil)
            }
            task.applyObservedTurn(state, id: turnKey, started: turnStart, at: live ? observedAt : changedAt, live: live,
                                   model: model.name, effort: model.effort)

            // The agent's own estimates. The plugin's journal is fresher than the
            // SQLite record while a tool call is still settling.
            var progress: ProgressSample?
            if let fromJournal = progressSamples[row.id], fromJournal.at >= turnStart { progress = fromJournal }
            if let fromDatabase = detail.progress, fromDatabase.at >= turnStart,
               (progress?.at ?? .distantPast) <= fromDatabase.at {
                progress = .init(id: "db-progress", percent: fromDatabase.percent, at: fromDatabase.at)
            }
            if let progress { task.reportProgress(progress.percent, at: progress.at, turnID: turnKey) }

            // Context: measured tokens from the latest completed step, with the
            // model window OpenCode reported for it.
            var compaction = compactionStates[row.id] ?? .init()
            if let database = detail.compaction {
                if database.status == "running" {
                    compaction.activeAt = max(compaction.activeAt ?? .distantPast, database.created)
                } else {
                    if compaction.activeAt == nil { compaction.activeAt = nil }
                    compaction.lastEnd = max(compaction.lastEnd ?? .distantPast, database.updated)
                }
            }
            if let active = compaction.activeAt, active >= turnStart {
                task.context.preCompact(turn: turnKey, at: active)
            }
            if let ended = compaction.lastEnd, ended >= turnStart {
                task.context.postCompact(turn: turnKey, at: ended)
            }
            if let reading = contextReadings[row.id], reading.at >= turnStart,
               reading.at > (compaction.activeAt ?? .distantPast) {
                task.context.measure(TaskContextLevel(used: reading.used, capacity: reading.capacity, at: reading.at))
            }
            for sample in outputSamples[row.id] ?? [] where sample.at >= turnStart {
                task.observeOpenCodeOutput(total: sample.tokens, at: sample.at)
            }

            observation.activities.append(task)
            if let session = task.threadID, let url = OpenCodeHarness.conversationURL(for: session) {
                observation.conversationURLs[task.id] = url
            }
            for event in pending {
                observation.requests.append(PendingAttentionRequest(
                    id: "opencode:\(event.kind == .approval ? "permission" : "form"):\(event.id)",
                    threadID: row.id, sourceHostID: nil, sourceName: nil, kind: event.kind,
                    detectedAt: event.at, provider: .opencode, suppressesNotice: event.at < started))
            }
        }
        return observation
    }

    private func stage(for row: OpenCodeStore.SessionRow, detail: OpenCodeStore.SessionDetail, running: Bool) -> ActivityStage {
        guard running else { return .starting }
        if let part = detail.part {
            switch part.type {
            case "reasoning": return .thinking
            case "text": return .responding
            case "tool": return .tool
            default: break
            }
        }
        if let assistant = detail.assistant {
            if assistant.finish == "tool-calls" { return .tool }
            if assistant.firstToken == nil { return .starting }
            return .responding
        }
        return .starting
    }

    private func modelInfo(row: OpenCodeStore.SessionRow, assistant: OpenCodeStore.AssistantRow?) -> (name: String?, effort: String?) {
        var id: String?
        var variant: String?
        if let raw = row.model, let data = raw.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] {
            id = ModelDisplay.sanitizedModel(object["id"] ?? object["modelID"])
            variant = ModelDisplay.sanitizedEffort(object["variant"])
        } else if let raw = row.model {
            id = ModelDisplay.sanitizedModel(raw)
        }
        if id == nil, let assistant {
            id = ModelDisplay.sanitizedModel(assistant.modelID)
            variant = ModelDisplay.sanitizedEffort(assistant.variant)
        }
        return (id.map { ModelDisplay.name($0, provider: .opencode) }, variant)
    }
}
