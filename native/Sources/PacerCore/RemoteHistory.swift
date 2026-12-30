import Foundation

/// One factory per awake recorder. Monitors supply the target and connection
/// identity. Only a compatible reader with a verified root can start a ticket.
public final class RemoteHistoryFactory: Sendable {
    private let recorder: HistoryRecorder
    private let id = UUID()

    package init(recorder: HistoryRecorder, providers: Set<AgentProvider>) {
        self.recorder = recorder
        recorder.queue.async { [id] in
            recorder.stopRemoteHistory()
            recorder.remote.factory = id
            recorder.remote.provide(providers)
        }
    }

    package func update(providers: Set<AgentProvider>, resetting: Set<AgentProvider> = []) {
        recorder.queue.async { [recorder, id] in
            guard recorder.remote.factory == id else { return }
            recorder.retireRemote { !providers.contains($0.reader.provider) || resetting.contains($0.reader.provider) }
            recorder.remote.provide(providers)
        }
    }

    /// Call when the user switches a machine on again: what it did meanwhile
    /// is not read later. Nil stands for every machine.
    package func forget(_ target: String?) {
        recorder.queue.async { [recorder] in
            guard let key = recorder.store.key else { return }
            let host = target.map { recorder.remote.resume.hosts[key.digest("history-alias", $0)] ?? "" }
            recorder.remote.forget { host == nil || $0.host == host }
        }
    }

    package func stop() {
        recorder.queue.async { [recorder, id] in
            if recorder.remote.factory == id { recorder.stopRemoteHistory() }
        }
    }

    var recordsCodex: Bool { records(.codex) }
    var recordsClaude: Bool { records(.claude) }
    var recordsAntigravity: Bool { records(.antigravity) }

    private func records(_ provider: AgentProvider) -> Bool {
        recorder.queue.sync {
            recorder.remote.factory == id && recorder.remote.providers.contains(provider) && recorder.store.key != nil
        }
    }

    func connect(_ target: RemoteActivityTarget, id connection: UUID) -> RemoteHistoryConnection {
        recorder.queue.async { [recorder, id] in
            guard recorder.remote.factory == id, let key = recorder.store.key else { return }
            recorder.remote.connections[connection] = RemoteHistoryHost(target, key: key, state: recorder.remote)
        }
        return RemoteHistoryConnection(recorder: recorder, id: connection, opened: recorder.clock().historyMS)
    }
}

enum RemoteHistoryReader: String, Sendable {
    case codex, delegation, claude, antigravity
    var provider: AgentProvider {
        switch self { case .codex, .delegation: .codex; case .claude: .claude; case .antigravity: .antigravity }
    }
}

struct RemoteHistoryHandshake: Sendable {
    let root: String
    /// The host's clock when it wrote this.
    let at: Int
    /// From the host's clock to this Mac's. A few seconds count as none.
    let offset: Int
    /// How much more than `offset` the host's clock may be behind this Mac's.
    let behind: Int

    /// The host wrote the frame between `opened` and `now`, but it can arrive late. So its clock is
    /// taken to be off by as much as `known`, unless that puts the frame outside this time.
    init?(_ frame: [String: Any], opened: Int, now: Int, known: Int = 0) {
        guard TaskContextLevel.count(frame["version"]) == 1,
              let root = frame["root"] as? String, Self.hex(root, count: 64),
              let at = TaskContextLevel.count(frame["at"]) else { return nil }
        self.root = root
        self.at = at
        offset = (min(opened, now) - 5_000...now + 5_000).contains(at + known) ? known : now - at
        behind = max(0, now - at - offset)
    }

    static func hex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct RemoteHistoryConnection: Sendable {
    fileprivate let recorder: HistoryRecorder
    let id: UUID
    let opened: Int
    var now: Int { recorder.clock().historyMS }

    /// Claude can launch on the initial configured alias before discovery
    /// finishes. Pin the first resolved route or the first recording identity.
    func resolved(_ target: RemoteActivityTarget) {
        guard target.historyRoute != nil else { return }
        recorder.queue.async {
            let state = recorder.remote
            guard let current = state.connections[id], let key = recorder.store.key else { return }
            let host = RemoteHistoryHost(target, key: key, state: state)
            guard current.pinned else { state.connections[id] = host; return }
            // The first records of a new machine can arrive before its route.
            // They name it from then on, unless it was recorded earlier.
            guard current.route == nil, let route = host.route, state.resume.hosts[route] == nil else { return }
            let known = recorder.store.snapshots(from: now - 14 * HistoryShard.span, until: now + 1)
                .contains { $0.segments.values.contains { $0.host == route } }
            state.connections[id]?.route = route
            if current.provisional, !known { state.resume.hosts[route] = current.digest }
            else { state.resume.hosts[current.alias] = host.digest }
        }
    }

    /// Call at the capability/baseline boundary, including after a reset.
    /// A new root on this pipe supersedes the previous root for this reader.
    /// `offset`: what the clock of the records it will submit lacks to this Mac's.
    func attach(_ reader: RemoteHistoryReader, root: String, version: Int, earliest: Int = 0, offset: Int = 0) async -> RemoteHistoryTicket? {
        let since = max(earliest, now)
        return await withCheckedContinuation { next in
            recorder.queue.async {
                let state = recorder.remote
                guard let host = state.connections[id], let key = recorder.store.key else { next.resume(returning: nil); return }
                recorder.retireRemote(at: since) { $0.connection == id && $0.reader == reader }
                guard version == 1, !host.retired.contains(reader), state.providers.contains(reader.provider),
                      HistoryMetadata.identifier(root) != nil else { next.resume(returning: nil); return }
                let slot = RemoteHistorySlot(host: host.digest, root: key.digest("history-root", root), reader: reader)
                if let old = state.owners[slot] {
                    // A replaced pipe must not reclaim the slot with a late handshake.
                    state.connections[old.connection]?.retired.insert(reader)
                    recorder.retireRemote(at: since) { $0 === old }
                }
                let owner = RemoteHistoryOwner(connection: id, slot: slot, transport: host.transport, offset: offset,
                                               since: max(since, recorder.store.status.since),
                                               recovery: state.recovery(slot, since: since, floor: recorder.store.status.since))
                if reader.provider == .codex {
                    owner.codex = state.counterpart(slot)?.codex ?? RemoteCodexCoordinator()
                }
                state.connections[id]?.pinned = true
                state.resume.hosts[host.alias] = host.digest
                state.owners[slot] = owner
                state.remember(host)
                state.revision &+= 1
                next.resume(returning: RemoteHistoryTicket(recorder: recorder, owner: owner))
            }
        }
    }

    /// `last`: when the pipe last delivered something. One that died while
    /// this Mac slept is only noticed much later.
    func close(last: Date? = nil) {
        recorder.queue.async {
            recorder.remote.connections[id] = nil
            recorder.retireRemote(at: last.map { min($0.historyMS, now) }) { $0.connection == id }
        }
    }
}

struct RemoteHistoryTicket: Sendable {
    fileprivate let recorder: HistoryRecorder
    fileprivate let owner: RemoteHistoryOwner
    /// Times of a ticket and of what it takes are on the clock of its records.
    var since: Int { owner.since - owner.offset }
    var host: String { owner.slot.host }
    var now: Int { recorder.clock().historyMS - owner.offset }
    /// The host's logs from here to this connection were not all recorded.
    /// A second read of them goes through `recover`, never into the display.
    var resume: Int? { owner.resume.map { $0 - owner.offset } }
    /// A false value requires a fresh baseline. Publication checks ownership
    /// again on the recorder queue even if the reader already checked it.
    var isCurrent: Bool { owner.isCurrent }

    func submit(_ batch: HistoryBatch) {
        guard !batch.rows.isEmpty || !batch.gaps.isEmpty else { return }
        // Bound the backlog to the current decoded frame, as for Codex ranges.
        recorder.queue.sync {
            guard recorder.remote.owners[owner.slot] === owner else { return }
            recorder.recordRemote(batch, owner: owner)
        }
    }

    private func submit(_ batch: HistoryBatch, from cursor: RemoteCodexCoordinator) {
        dispatchPrecondition(condition: .onQueue(recorder.queue))
        guard !batch.rows.isEmpty || !batch.gaps.isEmpty, recorder.remote.owners[owner.slot] === owner else { return }
        recorder.recordRemote(batch, owner: owner, cursor: cursor)
    }

    // Serialize the two input pipes before publication. One bounded frame
    // at a time, on the same FIFO as revocation, with stdout backpressure.
    func accept(_ range: RemoteCodexRange, hello: RemoteHistoryHandshake, reseed: Bool = false) -> Bool {
        recorder.queue.sync {
            guard isCurrent, let codex = owner.codex else { return false }
            var batch = HistoryBatch()
            let attached = max(hello.at, since), covered = resume != nil
            let span = RemoteCodexCoordinator.Span(from: covered ? max(hello.at, since - hello.behind - 1_000) : attached,
                                                   attached: attached, covered: covered)
            guard codex.accept(range, reader: owner.reader, span: span, now: now,
                               reseed: reseed, into: &batch) else { return false }
            submit(batch, from: codex)
            return true
        }
    }

    func follow(_ threads: Set<String>) {
        recorder.queue.sync {
            guard isCurrent else { return }
            recorder.follow(threads, owner: owner)
        }
    }

    func socket(_ events: [[String: Any]], hello: RemoteHistoryHandshake) {
        recorder.queue.sync {
            guard isCurrent, let codex = owner.codex else { return }
            submit(codex.socket(events, since: max(hello.at, since), now: now), from: codex)
        }
    }

    func reset() {
        recorder.queue.async { recorder.retireRemote { $0 === owner } }
    }

    func recover(_ batch: HistoryBatch) {
        guard !batch.rows.isEmpty else { return }
        recorder.queue.sync {
            guard recorder.remote.owners[owner.slot] === owner, owner.recovery != nil else { return }
            recorder.recordRemote(batch, owner: owner, recovered: true)
        }
    }

    /// `complete`: the second read reached everything since `resume`.
    func recovered(complete: Bool) {
        recorder.queue.async {
            guard recorder.remote.owners[owner.slot] === owner else { return }
            recorder.finishRecovery(owner, complete: complete)
        }
    }
}

private struct RemoteHistoryHost {
    let digest: String
    let transport: HistoryTransport
    let name: String
    let alias: String
    let aliases: Set<String>
    var route: String?
    /// Named after the configured alias: nothing else was known about it.
    let provisional: Bool
    var pinned: Bool
    var retired = Set<RemoteHistoryReader>()

    init(_ target: RemoteActivityTarget, key: HistoryKey, state: RemoteHistoryState) {
        let wsl = target.id.hasPrefix(ConnectionSource.wslPrefix)
        transport = wsl ? .wsl : .ssh
        pinned = wsl || target.historyRoute != nil
        alias = key.digest("history-alias", target.id)
        aliases = wsl ? [] : Set(target.sameMachineIDs.map { key.digest("history-alias", $0) })
        route = wsl ? nil : target.historyRoute.map { key.digest("history-host", "ssh", "route:" + $0) }
        // A configured alias can borrow a selected target's identity only
        // while discovery explicitly groups it with that live target. Without
        // one it is the machine it reached last.
        let name = alias, peers = Set(state.connections.values.filter { $0.aliases.contains(name) }.map(\.digest))
        let known = route.map { state.resume.hosts[$0] ?? $0 } ?? (peers.count == 1 ? peers.first : state.resume.hosts[alias])
        provisional = !wsl && known == nil
        digest = wsl ? key.digest("history-host", "wsl", String(target.id.dropFirst(ConnectionSource.wslPrefix.count))) :
            known ?? key.digest("history-host", "ssh", "configured:" + target.id)
        if wsl {
            let prefix = "WSL · "
            let distro = target.name.hasPrefix(prefix) ? String(target.name.dropFirst(prefix.count)) : target.name
            self.name = HistoryMetadata.machine(distro, transport: .wsl) ?? "WSL"
        } else {
            self.name = HistoryMetadata.machine(target.name) ?? HistoryMetadata.machine(target.alias) ?? "SSH"
        }
    }
}

private struct RemoteHistorySlot: Hashable {
    let host, root: String
    let reader: RemoteHistoryReader
    /// Names this reader's position in the store.
    var position: String { [reader.rawValue, host, root].joined(separator: ".") }

    init(host: String, root: String, reader: RemoteHistoryReader) {
        self.host = host; self.root = root; self.reader = reader
    }
    init?(position: String) {
        let parts = position.split(separator: ".").map(String.init)
        guard parts.count == 3, let reader = RemoteHistoryReader(rawValue: parts[0]) else { return nil }
        self.init(host: parts[1], root: parts[2], reader: reader)
    }

    func session(_ raw: String, key: HistoryKey) -> String? {
        let thread: String? = switch reader {
        case .codex, .delegation: UUID(uuidString: raw)?.uuidString.lowercased()
        case .claude: ClaudeActivityRecord.identifier(raw)
        case .antigravity: AntigravitySession.cliConversation(raw) == nil ? AntigravityStore.uuid(raw) : raw
        }
        guard let thread else { return nil }
        return key.digest("history-remote-session", reader.provider.rawValue, host, root, thread)
    }
}

/// Mutable recording state belongs to HistoryRecorder.queue. Readers only
/// observe the revocation flag across queues.
private final class RemoteHistoryOwner: @unchecked Sendable {
    let connection: UUID
    let slot: RemoteHistorySlot
    let transport: HistoryTransport
    let offset: Int
    let since: Int
    let resume: Int?
    /// Recording reaches back to here: through earlier connections when what
    /// happened between them was read later, or still can be.
    var coverage: Int
    var recovery: RemoteHistoryRecovery?
    /// Covered gaps of turns that have shown nothing since.
    var silent: [String: [Int]] = [:]
    var reader: RemoteHistoryReader { slot.reader }
    private let lock = NSLock()
    private var valid = true
    var isCurrent: Bool { lock.withLock { valid } }
    func revoke() { lock.withLock { valid = false } }
    var codex: RemoteCodexCoordinator?
    var open: [String: (session: String, at: Int, thread: String)] = [:]

    init(connection: UUID, slot: RemoteHistorySlot, transport: HistoryTransport, offset: Int, since: Int, recovery: RemoteHistoryRecovery?) {
        self.connection = connection; self.slot = slot; self.transport = transport; self.offset = offset; self.since = since
        self.recovery = recovery
        resume = recovery?.since
        coverage = recovery?.coverage ?? since
    }
}

/// A second read of a host's logs, over what happened while nobody listened.
/// Belongs to HistoryRecorder.queue, like its owner.
private final class RemoteHistoryRecovery {
    /// Readers hold back a reply until all its records arrived, and a slow
    /// connection delivers late: go back a little before the loss.
    static let overlap = 300_000
    static let longest = 30 * HistoryShard.span
    let since, loss, coverage: Int
    init(since: Int, loss: Int, coverage: Int) { self.since = since; self.loss = loss; self.coverage = coverage }
    /// What the first read may have stored in this overlap, by segment.
    var stored: [String: HistorySegment]?
    /// A conversation can be continued in a copy that repeats its replies.
    var requests: [String: String] = [:]
    /// Breaks in the logs themselves. Nothing covers them.
    var gaps: [String: Set<Int>] = [:]
    /// The conversations it found something of.
    var sessions = Set<String>()
}

final class RemoteHistoryState {
    fileprivate var factory: UUID?
    fileprivate var providers = Set<AgentProvider>()
    fileprivate var connections: [UUID: RemoteHistoryHost] = [:]
    fileprivate var owners: [RemoteHistorySlot: RemoteHistoryOwner] = [:]
    fileprivate var names: [String: String] = [:]
    var resume = HistoryResume()
    /// Losses whose part has not been read since, by reader.
    fileprivate var losses: [RemoteHistorySlot: Int] = [:]
    /// Quota readings that count as interrupted only because of such a loss.
    fileprivate var interrupted: [HistoryQuotaReading] = []
    /// Second reads in a row that broke off. One that a host cannot bear must
    /// not take down every connection.
    fileprivate var failures: [RemoteHistorySlot: Int] = [:]
    var revision: UInt64 = 0

    /// What each host did since its last connection is unknown until it is back.
    func open(_ saved: HistoryResume) {
        resume = saved
        for (position, point) in saved.points {
            if let slot = RemoteHistorySlot(position: position) { losses[slot] = point.through }
        }
    }

    /// Every reader that has nothing left to recover is complete up to now.
    func positions(at now: Int) -> HistoryResume {
        for (slot, owner) in owners where owner.recovery == nil { resume.points[slot.position]?.through = now }
        resume.bound()
        return resume
    }

    fileprivate func provide(_ providers: Set<AgentProvider>) {
        self.providers = providers
        forget { !providers.contains($0.reader.provider) }
    }

    fileprivate func forget(where matches: (RemoteHistorySlot) -> Bool) {
        for id in resume.points.keys where RemoteHistorySlot(position: id).map({ matches($0) && owners[$0] == nil }) ?? true {
            resume.points[id] = nil
        }
    }

    fileprivate func recovery(_ slot: RemoteHistorySlot, since: Int, floor: Int) -> RemoteHistoryRecovery? {
        if let point = resume.points[slot.position], point.through <= since, since - point.through < RemoteHistoryRecovery.longest {
            let coverage = max(point.since, floor)
            if failures[slot, default: 0] < 10 {
                return .init(since: max(point.through - RemoteHistoryRecovery.overlap, coverage), loss: point.through, coverage: coverage)
            }
        }
        failures[slot] = nil
        resume.points[slot.position] = .init(since: max(since, floor), through: since)
        return nil
    }

    func lost(_ provider: AgentProvider, after: Int, through: Int) -> Bool {
        losses.contains { $0.key.reader.provider == provider && after < $0.value && $0.value <= through }
    }
    func interrupt(_ reading: HistoryQuotaReading) {
        if interrupted.count >= 256 { interrupted.removeFirst() }
        interrupted.append(reading)
    }
    /// The readings whose losses have all been read since.
    fileprivate func restored() -> [HistoryQuotaReading] {
        let done = interrupted.filter { !lost($0.provider, after: $0.prior, through: $0.at) }
        interrupted.removeAll { !lost($0.provider, after: $0.prior, through: $0.at) }
        return done
    }

    fileprivate func remember(_ host: RemoteHistoryHost) {
        if names.count >= 64, names[host.digest] == nil, let victim = names.keys.first { names[victim] = nil }
        names[host.digest] = host.name
    }

    /// Both Codex readers use the same logical turn IDs. Losing one pipe
    /// must leave the other reader's confirmed turn intact.
    fileprivate func counterpart(_ slot: RemoteHistorySlot) -> RemoteHistoryOwner? {
        guard slot.reader.provider == .codex else { return nil }
        return owners[.init(host: slot.host, root: slot.root, reader: slot.reader == .codex ? .delegation : .codex)]
    }

    func clear() {
        for owner in owners.values { owner.revoke() }
        owners.removeAll(); names.removeAll(); losses.removeAll(); interrupted.removeAll(); failures.removeAll()
        resume = .init()
        revision &+= 1
    }
}

struct HistoryQuotaReading {
    let provider: AgentProvider
    let id: String
    let prior, at: Int
}

extension HistoryRecorder {
    package func remoteDisplayNames() async -> [String: String] {
        await withCheckedContinuation { next in queue.async { next.resume(returning: self.remote.names) } }
    }

    /// Maps tasks on SSH and WSL hosts to their History ids. A thread does not
    /// say which recorded place it belongs to, so it gets an id for each; only
    /// the right one has records.
    func remoteTaskIDs(_ candidates: [HistoryLiveCandidate]) async -> [String: String] {
        await withCheckedContinuation { next in
            queue.async {
                var ids: [String: String] = [:]
                if let key = self.store.key {
                    let places = Set(self.remote.owners.keys)
                        .union(self.remote.resume.points.keys.compactMap(RemoteHistorySlot.init(position:)))
                    for candidate in candidates {
                        for place in places where place.reader.provider == candidate.provider {
                            if let id = place.session(candidate.thread, key: key) { ids[id] = candidate.id }
                        }
                    }
                }
                next.resume(returning: ids)
            }
        }
    }

    fileprivate func stopRemoteHistory() {
        remote.factory = nil
        remote.connections.removeAll()
        retireRemote { _ in true }
    }

    fileprivate func follow(_ threads: Set<String>, owner: RemoteHistoryOwner, loss: Int? = nil) {
        guard let codex = owner.codex, owner.reader == .delegation, threads != codex.followed else { return }
        let other = remote.counterpart(owner.slot), batch = codex.follow(threads, now: clock().historyMS - (other ?? owner).offset)
        if let other, !batch.rows.isEmpty || !batch.gaps.isEmpty {
            recordRemote(batch, owner: other, cursor: codex)
        }
        endRemoteTurns(owner, keeping: threads, loss: loss)
    }

    fileprivate func retireRemote(at loss: Int? = nil, where matches: (RemoteHistoryOwner) -> Bool) {
        for (slot, owner) in remote.owners where matches(owner) {
            let at = loss ?? clock().historyMS
            remote.owners[slot] = nil
            owner.revoke()
            remote.revision &+= 1
            remote.losses[slot] = at
            // An unfinished recovery starts over from the first loss. A closed
            // Mac wakes for moments all night: what sleep broke off is no failure.
            if owner.recovery == nil { remote.resume.points[slot.position]?.through = at }
            else if clock().historyMS - at < 120_000 { remote.failures[slot, default: 0] += 1 }
            if owner.reader == .delegation { follow([], owner: owner, loss: loss) }
            owner.codex?.retire(owner.reader)
            endRemoteTurns(owner, loss: loss)
        }
    }

    private func endRemoteTurns(_ owner: RemoteHistoryOwner, keeping: Set<String> = [], loss: Int? = nil) {
        let slot = owner.slot, other = remote.counterpart(slot)
        let now = clock().historyMS, provider = slot.reader.provider
        for (id, turn) in owner.open where !keeping.contains(turn.thread) {
            owner.open[id] = nil
            if other?.open[id] != nil { continue }
            if let other, other.codex?.follows(turn.thread, reader: other.reader) == true {
                other.open[id] = turn
                continue
            }
            remote.losses[slot] = loss ?? now
            let at = max(loss ?? now, turn.at)
            store.edit(HistoryStore.day(at)) { day in
                if day.segments[id] == nil {
                    day.segments[id] = HistorySegment(id: id, session: turn.session, provider: provider, host: slot.host,
                        start: at, last: at, partial: false, transport: owner.transport)
                }
                guard day.segments[id]?.host == slot.host, day.segments[id]?.provider == provider else { return }
                day.segments[id]?.marks.append(.init(at: at, state: .gap))
                if let last = day.segments[id]?.last, last < at { day.segments[id]?.last = at }
            }
            if store.needsFlush { store.flush(now: now) }
        }
        store.maintain(now: now)
    }

    /// `recovered`: rows of a second read, older than this connection. They say
    /// nothing about what runs now, so only the store takes them.
    fileprivate func recordRemote(_ batch: HistoryBatch, owner: RemoteHistoryOwner, cursor: RemoteCodexCoordinator? = nil,
                                  recovered: Bool = false) {
        guard let key = store.key else { return }
        var batch = batch
        batch.shift(by: owner.offset)
        let now = clock().historyMS, slot = owner.slot, provider = owner.reader.provider
        let retained = max(store.status.since, HistoryStore.day(now) - (store.status.retention.rawValue - 1) * HistoryShard.span)
        // What was going on while this connection opened is stamped before it
        // and written after it. The live rows bring that too, if it counts.
        let begin = recovered ? owner.recovery?.since ?? owner.since : max(owner.coverage, owner.since - RemoteHistoryRecovery.overlap)
        let floor = max(begin, retained), limit = now + 300_000
        let other = remote.counterpart(slot)
        let loss = recovered ? nil : batch.gaps.lazy.filter { $0 >= floor && $0 <= limit }.min()
        for var row in batch.rows where row.at >= floor && row.at <= limit && row.at < (loss ?? Int.max) {
            guard row.thread.utf8.count <= 256, (row.parent?.utf8.count ?? 0) <= 256,
                  (1...256).contains(row.turn.utf8.count), let session = slot.session(row.thread, key: key) else { continue }
            let parent = row.parent.flatMap { slot.session($0, key: key) }
            guard row.parent == nil || parent != nil else { continue }
            let id = key.digest("segment", session, row.turn)
            func validTime(_ time: Int?, relativeTo at: Int) -> Bool {
                guard let time else { return true }
                return time >= 0 && time <= limit && abs(time - at) <= HistoryShard.span
            }
            func validCount(_ count: Int?) -> Bool { count.map { (0...1_000_000_000_000_000).contains($0) } ?? true }
            if recovered {
                owner.recovery?.sessions.insert(session)
                if repeats(row, id: id, owner: owner, key: key) { continue }
            }
            var observationFloor = floor
            switch row.fact {
            case .request(let request):
                // Only a cursor correction can refer to a response already
                // observed before this ticket attached, by the previous reader
                // or within what is covered. The new evidence itself still
                // passed the ticket floor above.
                if request.at < floor, let first = recovered ? owner.coverage : cursor?.floor(row.thread).map({ $0 + owner.offset }) {
                    observationFloor = max(min(first, owner.coverage), store.status.since, retained)
                }
                guard request.at >= observationFloor, request.at <= row.at, request.tokens.valid,
                      row.at - request.at <= HistoryShard.span, (1...512).contains(request.id.utf8.count),
                      validTime(request.start, relativeTo: request.at), validTime(request.end, relativeTo: request.at),
                      validCount(request.ttft), validCount(request.context), validCount(request.capacity),
                      validCount(request.costNanoCNY), recovered || !request.imported else { continue }
            case .state(let state) where recovered:
                if state == .gap { owner.recovery?.gaps[id, default: []].insert(row.at) }
            case .state(let state):
                if state.terminal {
                    // A handoff may deliver the start and end on different pipes.
                    owner.open[id] = nil
                    other?.open[id] = nil
                } else if state == .gap {
                    owner.open[id] = nil
                    if other?.open[id] != nil { continue }
                    remote.losses[slot] = row.at
                } else {
                    guard owner.open.count < 512 || owner.open[id] != nil else {
                        retireRemote { $0 === owner }
                        return
                    }
                    owner.open[id] = (session, row.at, row.thread)
                }
            case .tool(var tool):
                // Antigravity repeats the start at completion. Only an earlier
                // reader can supply a start from before this connection's floor.
                if owner.reader == .antigravity, tool.end == row.at, let start = tool.start, start < floor {
                    tool.start = nil
                    row.fact = .tool(tool)
                }
                guard (1...512).contains(tool.id.utf8.count), (tool.parent?.utf8.count ?? 0) <= 512,
                      validTime(tool.start, relativeTo: row.at), validTime(tool.end, relativeTo: row.at),
                      (tool.start ?? floor) >= floor, (tool.end ?? floor) >= floor, validCount(tool.costNanoCNY) else { continue }
            case .compact(let compact):
                guard compact.at >= floor, validTime(compact.at, relativeTo: row.at),
                      validCount(compact.before), validCount(compact.after) else { continue }
            case .context(let used, let capacity):
                guard validCount(used), validCount(capacity) else { continue }
            case .rollout: continue
            }
            var observation = row
            if owner.reader == .delegation { observation.origin = .delegated }
            append(observation, provider: provider, session: session, id: id, parent: parent, host: slot.host,
                   transport: owner.transport, key: key, floor: min(observationFloor, max(owner.coverage, retained)))
            if let gaps = owner.silent[id], !recovered, !row.fact.isGap {
                owner.silent[id] = nil
                fill(gaps, of: id, session: session, owner: owner)
            }
            if store.needsFlush { store.flush(now: now) }
        }
        if let loss { retireRemote(at: loss) { $0 === owner } }
        store.maintain(now: now)
    }

    /// A second read meets what the first one stored just before the loss. IDs
    /// join the same reply of the same turn. This finds the rest: a turn that
    /// the first read knew under another ID, and a copied conversation.
    private func repeats(_ row: HistoryObservation, id: String, owner: RemoteHistoryOwner, key: HistoryKey) -> Bool {
        // Antigravity counts the steps of each conversation from zero, and both reads name them alike.
        guard owner.reader != .antigravity, let recovery = owner.recovery else { return false }
        let domain: String, raw: String
        switch row.fact {
        case .request(let request):
            // Without a response ID the running count names a Codex reply. Another conversation can reach the same one.
            guard owner.reader == .claude || !request.id.hasPrefix("count-") else { return false }
            domain = "request"; raw = request.id
        case .tool(let tool): domain = "tool"; raw = tool.id
        default: return false
        }
        if recovery.stored == nil {
            let near = Set([recovery.since, recovery.loss, owner.since].map(HistoryStore.day)).sorted()
                .flatMap { store.snapshots(from: $0, until: $0 + 1) }
            recovery.stored = Dictionary(HistoryDay.joinedSegments(near).filter {
                $0.host == owner.slot.host && $0.provider == owner.reader.provider && $0.last >= recovery.since
            }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let first = recovery.requests[domain + raw] ?? id
        recovery.requests[domain + raw] = first
        guard first == id else { return true }
        guard row.at <= recovery.loss + 5_000 || row.at >= owner.since - 5_000 else { return false }
        return recovery.stored?.contains { other, segment in
            guard other != id else { return false }
            let known = key.digest(domain, other, raw)
            return segment.requests[known] != nil || segment.tools[known] != nil
        } == true
    }

    private func fill(_ gaps: [Int], of id: String, session: String, owner: RemoteHistoryOwner) {
        for (day, times) in Dictionary(grouping: gaps, by: HistoryStore.day) {
            store.edit(day) { day in
                if day.segments[id] == nil {
                    // The part that holds the mark is sealed.
                    day.segments[id] = HistorySegment(id: id, session: session, provider: owner.reader.provider, host: owner.slot.host,
                        start: times.min()!, last: times.max()!, partial: false, transport: owner.transport)
                }
                guard day.segments[id]?.session == session else { return }
                day.segments[id]?.filled.formUnion(times)
            }
        }
    }

    /// After a complete second read only the breaks in the logs themselves are
    /// left. A turn that nothing was found of since a loss stays open to it.
    fileprivate func finishRecovery(_ owner: RemoteHistoryOwner, complete: Bool) {
        guard let recovery = owner.recovery else { return }
        let now = clock().historyMS, slot = owner.slot
        owner.recovery = nil
        remote.failures[slot] = nil
        if !complete {
            owner.coverage = owner.since
            remote.resume.points[slot.position]?.since = owner.since
        }
        for s in HistoryDay.joinedSegments(store.snapshots(from: recovery.since, until: now + 1))
        where s.host == slot.host && s.provider == slot.reader.provider {
            // Two readers can record a delegated turn. Its own one knows all of
            // them, the other those that it has met.
            let own = (s.origin == .delegated) == (slot.reader == .delegation) || recovery.sessions.contains(s.session)
            guard complete else {
                // This part of the turn was taken for a continuation.
                if own || owner.open[s.id] != nil, s.start < owner.since, s.last >= owner.since {
                    store.edit(HistoryStore.day(owner.since)) { $0.segments[s.id]?.partial = true }
                }
                continue
            }
            let gaps = s.marks.filter {
                $0.state == .gap && !$0.evidenceEnd && $0.at >= recovery.loss && recovery.gaps[s.id]?.contains($0.at) != true
            }.map(\.at)
            guard !gaps.isEmpty else { continue }
            let known = s.marks.filter { $0.state != .gap }.max { $0.at < $1.at }
            let ended = known?.state.terminal == true
            let latest = max(known?.at ?? 0, s.requests.values.map(\.at).max() ?? 0,
                             s.tools.values.map { max($0.start ?? 0, $0.end ?? 0) }.max() ?? 0)
            let covered = own ? gaps.filter { ended || $0 < latest } : []
            if !covered.isEmpty { fill(covered, of: s.id, session: s.session, owner: owner) }
            let silent = gaps.filter { !ended && $0 >= latest }
            if !silent.isEmpty { owner.silent[s.id] = silent }
        }
        if complete {
            remote.losses[slot] = nil
            restoreQuota(remote.restored())
        }
        store.maintain(now: now)
    }
}

extension HistoryObservation.Fact {
    var isGap: Bool { if case .state(.gap) = self { return true } else { return false } }
}
