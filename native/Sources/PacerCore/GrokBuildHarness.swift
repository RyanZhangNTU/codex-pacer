import Foundation

package enum GrokBuildHarness {
    static let definition = LocalHarnessDefinition(descriptor: .init(id: .grokBuild, name: "Grok Build", symbol: "cube",
        brand: .init(dark: .init(0xCCD5DC), light: .init(0x53616A), accentLift: 0.82, accentLuminance: 0.26),
        website: URL(string: "https://x.ai/build"), hasTaskProgress: true, progressConnector: true),
        platforms: [.macOS, .windows], home: ".cursor", detectsDataDirectory: true, dataFile: "hooks.json",
        windowsExecutables: ["Programs/cursor/Cursor.exe", "cursor/Cursor.exe"],
        macApplicationNames: ["Grok Build", "Cursor"], macBundleIdentifiers: ["com.todesktop.230313mzl4w4u92"],
        macTeamIdentifier: "VDXQ22DGB9", progressConfigFile: "mcp.json", makeMonitor: { GrokBuildMonitor(io: $0) })

    struct Turn {
        let session: String
        let generation: String
        let start: Date
        let first: GrokBuildEvent?
        let finish: GrokBuildEvent?
        let progress: GrokBuildEvent?
        var key: String { session + ":" + generation }

        init?(_ events: [GrokBuildEvent]) {
            guard let event = events.first else { return nil }
            first = events.filter { $0.kind == .start }.min { $0.at < $1.at }
            finish = events.filter { $0.kind == .finish }.min { $0.at < $1.at }
            progress = events.filter { $0.kind == .progress }.max { $0.at < $1.at }
            guard let start = first?.at ?? finish.flatMap({ end in end.duration.map { end.at.addingTimeInterval(-$0) } }) else { return nil }
            self.start = start; session = event.session; generation = event.generation
        }

        func task(transcript: GrokBuildTranscript.Observation?, modified: Date?, baseline: Date) -> SessionActivity {
            var state: SessionActivity.ObservedTurnState = .working(progress == nil ? .starting : .working)
            if let transcript {
                switch transcript {
                case .thinking: state = .working(.thinking)
                case .tool: state = .working(.tool)
                case .responding: state = .working(.responding)
                case .ended(let outcome): state = outcome.state
                }
            }
            if let outcome = finish?.outcome { state = outcome.state }
            let last = max(start, finish?.at ?? max(progress?.at ?? start, modified ?? start))
            var task = SessionActivity.observedSession(provider: .grokBuild, session: session, stage: .thinking, at: start)
            task.applyObservedTurn(state, id: generation, started: start, at: last, live: last > baseline, model: first?.model)
            if let workspace = first?.workspace {
                let project = URL(fileURLWithPath: workspace).lastPathComponent
                task.applyObservedTitle(project, project: project)
            }
            if let parent = first?.parent ?? finish?.parent {
                task.updateParent(parent)
                task.subagentDisplay = .init(role: nil, typeName: first?.childType ?? finish?.childType)
            }
            if let progress, let percent = progress.percent { task.reportProgress(percent, at: progress.at, turnID: generation) }
            return task
        }
    }

    /// Replayed receipts or two clients reporting a generation describe one turn.
    /// A late stop for an older generation cannot replace the latest submission.
    static func latestTurns(_ events: [GrokBuildEvent]) -> [Turn] {
        let sessions = Dictionary(grouping: events, by: \.session)
        return sessions.keys.sorted().compactMap { session in
            Dictionary(grouping: sessions[session] ?? [], by: \.generation).values.compactMap(Turn.init)
                .max { ($0.start, $0.generation) < ($1.start, $1.generation) }
        }
    }
}

actor GrokBuildMonitor: LocalHarnessMonitor {
    private let io: LocalHarnessIO
    private var home: URL?
    private var watcher: ActivityLogWatcher?
    private var generation = UUID()
    private var baseline = Date.distantFuture
    private var historicalThrough: [String: Date] = [:]
    private var initialScan = true
    private var policy = ActivityRefreshPolicy.collapsed
    private var publish: (@Sendable (HarnessActivity) async -> Void)?
    private var previous: HarnessActivity?
    private var receipts: [URL: GrokBuildEvent] = [:]
    private struct Tail {
        let anchor: GrokBuildTranscript
        let stamp: PlatformFileMetadata
        let observation: GrokBuildTranscript.Observation?
    }
    private var tails: [URL: Tail] = [:]

    init(io: LocalHarnessIO) { self.io = io }
    func start(home: URL, policy: ActivityRefreshPolicy, publish: @escaping @Sendable (HarnessActivity) async -> Void) async {
        stop()
        self.home = home; self.policy = policy; self.publish = publish; baseline = io.now()
        let version = generation
        watcher = ActivityLogWatcher(files: io.files, events: io.events, interval: policy.interval, fileExtensions: nil) { [weak self] _ in
            Task { await self?.refresh(version) }
        }
        await refresh(version)
    }
    func stop() {
        generation = UUID(); watcher?.stop(); watcher = nil; home = nil; publish = nil; previous = nil
        receipts.removeAll(); tails.removeAll(); historicalThrough.removeAll(); initialScan = true
    }
    func updatePolicy(_ policy: ActivityRefreshPolicy) async { self.policy = policy; await refresh() }
    func refresh() async { await refresh(generation) }

    private func refresh(_ version: UUID) async {
        guard version == generation, let home, let publish else { return }
        let files = io.files, folder = GrokBuildSetup.directory(home)
        var watches = [home, folder]
        var snapshot = HarnessActivity(status: files.metadata(home)?.isDirectory == true ? .ready : .missing)
        do {
            if files.metadata(folder)?.isDirectory == true {
                let entries = try files.entries(in: folder, maximum: 2048).filter { GrokBuildEvent.isReceiptName($0.lastPathComponent) }
                let current = Set(entries)
                receipts = receipts.filter { current.contains($0.key) }
                for file in entries where receipts[file] == nil {
                    let data = try files.readRegularFile(file, maximumBytes: 8192)
                    if let event = try? JSONDecoder().decode(GrokBuildEvent.self, from: data),
                       AgentProvider.grokBuild.validatedSessionID(event.session) == event.session,
                       AgentProvider.grokBuild.validatedSessionID(event.generation) == event.generation { receipts[file] = event }
                }
            } else { receipts.removeAll() }
            let cutoff = io.now().addingTimeInterval(-86400)
            var liveFiles = Set<URL>()
            let turns = GrokBuildHarness.latestTurns(receipts.values.filter { $0.at >= cutoff })
            for turn in turns {
                var tail: Tail?
                if turn.finish == nil, let anchor = turn.first?.transcript, let url = anchor.url(in: home, files: files) {
                    watches.append(url); watches.append(url.deletingLastPathComponent())
                    liveFiles.insert(url)
                    tail = readTail(anchor, url: url, start: turn.start)
                }
                let modified = tail?.observation == nil ? nil : tail?.stamp.modified
                if initialScan {
                    historicalThrough[turn.key] = [turn.start, turn.finish?.at, turn.progress?.at, modified].compactMap { $0 }.max()
                }
                let through = max(baseline, historicalThrough[turn.key] ?? baseline)
                var task = turn.task(transcript: tail?.observation, modified: modified, baseline: through)
                if task.phase == .running, (task.lastObserved ?? turn.start) <= through { task.markSourceUnavailable() }
                snapshot.activities.append(task)
                if let workspace = turn.first?.workspace {
                    snapshot.conversationURLs[task.id] = URL(fileURLWithPath: workspace, isDirectory: true)
                }
            }
            initialScan = false
            let visible = Set(turns.map(\.key))
            historicalThrough = historicalThrough.filter { visible.contains($0.key) }
            tails = tails.filter { liveFiles.contains($0.key) }
        } catch {
            snapshot = previous ?? snapshot; snapshot.status = .unavailable
            for index in snapshot.activities.indices where snapshot.activities[index].phase == .running {
                snapshot.activities[index].markSourceUnavailable()
            }
        }
        watcher?.update(watches, interval: policy.interval)
        watcher?.poll(after: snapshot.activities.contains { $0.phase == .running } ? policy.interval : 15)
        if previous != snapshot { previous = snapshot; await publish(snapshot) }
    }

    private func readTail(_ anchor: GrokBuildTranscript, url: URL, start: Date) -> Tail? {
        guard let stamp = io.files.metadata(url), stamp.isRegularFile, stamp.modified >= start,
              anchor.identity == nil || stamp.identity == anchor.identity, stamp.size > anchor.offset,
              stamp.size - anchor.offset <= 2 << 20 else { return nil }
        if let cached = tails[url], cached.stamp == stamp, cached.anchor == anchor { return cached }
        let boundary = anchor.offset == 0 ? 0 : anchor.offset - 1
        guard let bytes = try? io.files.readRegularFile(url, from: boundary, maximumBytes: (2 << 20) + 1),
              bytes.count == stamp.size - boundary, io.files.metadata(url) == stamp,
              anchor.offset == 0 || bytes.first == 10 else { return nil }
        var observation = GrokBuildTranscript.observation(anchor.offset == 0 ? bytes : Data(bytes.dropFirst()))
        // Reused transcript lines have no generation ID. Only a fresh file
        // with a single observed input can independently settle this turn.
        if case .ended = observation, anchor.offset != 0 || (stamp.created ?? .distantPast) < start { observation = nil }
        let tail = Tail(anchor: anchor, stamp: stamp, observation: observation)
        tails[url] = tail
        return tail
    }
}

extension DemoScenario {
    package static func grokBuildTask(stage: DemoTaskStage, at now: Date) -> HarnessActivity {
        let start = now.addingTimeInterval(-36), session = "demo-grok-build", turn = "demo-generation"
        let parent = GrokBuildEvent(kind: .start, session: session, generation: turn, at: start)
        var events = [parent]
        if stage == .tool || stage == .responding {
            events.append(.init(kind: .start, session: "demo-grok-child", generation: turn, at: start.addingTimeInterval(7), parent: session, childType: "explore"))
        }
        if stage == .responding || stage == .completed {
            events.append(.init(kind: .progress, session: session, generation: turn, at: now.addingTimeInterval(-2), percent: 65))
        }
        if stage == .completed { events.append(.init(kind: .finish, session: session, generation: turn, at: now, outcome: .completed)) }
        return HarnessActivity(activities: GrokBuildHarness.latestTurns(events).map {
            let observation: GrokBuildTranscript.Observation = stage == .tool ? .tool : stage == .responding ? .responding : .thinking
            var task = $0.task(transcript: observation, modified: nil, baseline: .distantPast)
            if $0.session == session { task.applyObservedTitle(L10n.text("demo.review_notes"), project: nil) }
            return task
        }, status: .ready)
    }
}
