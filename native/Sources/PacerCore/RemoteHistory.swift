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
            recorder.remote.providers = providers
        }
    }

    package func update(providers: Set<AgentProvider>, resetting: Set<AgentProvider> = []) {
        recorder.queue.async { [recorder, id] in
            guard recorder.remote.factory == id else { return }
            recorder.remote.providers = providers
            recorder.retireRemote { !providers.contains($0.reader.provider) || resetting.contains($0.reader.provider) }
        }
    }

    package func stop() {
        recorder.queue.async { [recorder, id] in
            if recorder.remote.factory == id { recorder.stopRemoteHistory() }
        }
    }

    var recordsCodex: Bool { records(.codex) }
    var recordsClaude: Bool { records(.claude) }

    private func records(_ provider: AgentProvider) -> Bool {
        recorder.queue.sync {
            recorder.remote.factory == id && recorder.remote.providers.contains(provider) && recorder.store.key != nil
        }
    }

    func connect(_ target: RemoteActivityTarget, id connection: UUID) -> RemoteHistoryConnection {
        recorder.queue.async { [recorder, id] in
            guard recorder.remote.factory == id, let key = recorder.store.key else { return }
            let host = RemoteHistoryHost(target, key: key, peers: recorder.remote.connections.values)
            recorder.remote.connections[connection] = host
        }
        return RemoteHistoryConnection(recorder: recorder, id: connection)
    }
}

enum RemoteHistoryReader: Sendable {
    case codex, delegation, claude
    var provider: AgentProvider { self == .claude ? .claude : .codex }
}

struct RemoteHistoryHandshake: Sendable {
    let root: String
    let at: Int

    init?(_ frame: [String: Any], now: Int) {
        guard TaskContextLevel.count(frame["version"]) == 1,
              let root = frame["root"] as? String, Self.hex(root, count: 64),
              let at = TaskContextLevel.count(frame["at"]), abs(at - now) <= 5_000 else { return nil }
        self.root = root
        self.at = at
    }

    static func hex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct RemoteHistoryConnection: Sendable {
    fileprivate let recorder: HistoryRecorder
    let id: UUID
    var now: Int { recorder.clock().historyMS }

    /// Claude can launch on the initial configured alias before discovery
    /// finishes. Pin the first resolved route or the first recording identity.
    func resolved(_ target: RemoteActivityTarget) {
        guard target.historyRoute != nil else { return }
        recorder.queue.async {
            let state = recorder.remote
            guard state.connections[id]?.pinned == false, let key = recorder.store.key else { return }
            let host = RemoteHistoryHost(target, key: key, peers: state.connections.values)
            state.connections[id] = host
        }
    }

    /// Call at the capability/baseline boundary, including after a reset.
    /// A new root on this pipe supersedes the previous root for this reader.
    func attach(_ reader: RemoteHistoryReader, root: String, version: Int, earliest: Int = 0) async -> RemoteHistoryTicket? {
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
                let owner = RemoteHistoryOwner(connection: id, slot: slot, transport: host.transport,
                                               since: max(since, recorder.store.status.since))
                if reader.provider == .codex {
                    owner.codex = state.counterpart(slot)?.codex ?? RemoteCodexCoordinator()
                }
                state.connections[id]?.pinned = true
                state.owners[slot] = owner
                state.remember(host)
                state.revision &+= 1
                next.resume(returning: RemoteHistoryTicket(recorder: recorder, owner: owner))
            }
        }
    }

    func close() {
        recorder.queue.async {
            recorder.remote.connections[id] = nil
            recorder.retireRemote { $0.connection == id }
        }
    }
}

struct RemoteHistoryTicket: Sendable {
    fileprivate let recorder: HistoryRecorder
    fileprivate let owner: RemoteHistoryOwner
    var since: Int { owner.since }
    var host: String { owner.slot.host }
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
    func accept(_ range: RemoteCodexRange, handshake: Int, reseed: Bool = false) -> Bool {
        recorder.queue.sync {
            guard isCurrent, let codex = owner.codex else { return false }
            var batch = HistoryBatch()
            guard codex.accept(range, reader: owner.reader, since: max(handshake, since), now: recorder.clock().historyMS,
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

    func socket(_ events: [[String: Any]], handshake: Int) {
        recorder.queue.sync {
            guard isCurrent, let codex = owner.codex else { return }
            submit(codex.socket(events, since: max(handshake, since), now: recorder.clock().historyMS), from: codex)
        }
    }

    func reset() {
        recorder.queue.async { recorder.retireRemote { $0 === owner } }
    }

    /// Reserved for an independent, provider-specific account check on this
    /// exact root. Never call with a helper field or a parent service's scope.
    func verifyAccount(_ identity: String?, capturedAt: Date) {
        recorder.queue.async {
            guard recorder.remote.owners[owner.slot] === owner, let key = recorder.store.key else { return }
            let at = capturedAt.historyMS, provider = owner.reader.provider
            guard at >= owner.checkedAt else { return }
            owner.proof = nil
            guard at >= since, at <= recorder.clock().historyMS + 5000 else { return }
            owner.checkedAt = at
            guard let identity, !identity.isEmpty else { return }
            let match = key.digest("history-proof", provider.rawValue, identity)
            guard recorder.matchingScope(provider, at: at, match: match) != nil else { return }
            owner.proof = (at, match)
        }
    }
}

private struct RemoteHistoryHost {
    let digest: String
    let transport: HistoryTransport
    let name: String
    let aliases: Set<String>
    var pinned: Bool
    var retired = Set<RemoteHistoryReader>()

    init(_ target: RemoteActivityTarget, key: HistoryKey, peers: Dictionary<UUID, Self>.Values) {
        let wsl = target.id.hasPrefix(ConnectionSource.wslPrefix)
        transport = wsl ? .wsl : .ssh
        pinned = wsl || target.historyRoute != nil
        aliases = wsl ? [] : Set(target.sameMachineIDs.map { key.digest("history-alias", $0) })
        if wsl {
            digest = key.digest("history-host", "wsl", String(target.id.dropFirst(ConnectionSource.wslPrefix.count)))
        } else if let route = target.historyRoute {
            digest = key.digest("history-host", "ssh", "route:" + route)
        } else {
            // A configured alias can borrow a selected target's identity only
            // while discovery explicitly groups it with that live target.
            let alias = key.digest("history-alias", target.id)
            let matches = Set(peers.filter { $0.aliases.contains(alias) }.map(\.digest))
            digest = matches.count == 1 ? matches.first! : key.digest("history-host", "ssh", "configured:" + target.id)
        }
        name = Self.safe(target.name) ?? Self.safe(target.alias) ?? (wsl ? "WSL" : "SSH")
    }

    private static func safe(_ raw: String) -> String? {
        guard (1...64).contains(raw.utf8.count), raw == raw.trimmingCharacters(in: .whitespaces),
              raw.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || " _-".unicodeScalars.contains($0) })
        else { return nil }
        return raw
    }
}

private struct RemoteHistorySlot: Hashable {
    let host, root: String
    let reader: RemoteHistoryReader

    func session(_ raw: String, key: HistoryKey) -> String? {
        let thread = reader.provider == .codex ? UUID(uuidString: raw)?.uuidString.lowercased() : ClaudeActivityRecord.identifier(raw)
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
    let since: Int
    var reader: RemoteHistoryReader { slot.reader }
    private let lock = NSLock()
    private var valid = true
    var isCurrent: Bool { lock.withLock { valid } }
    func revoke() { proof = nil; lock.withLock { valid = false } }
    var checkedAt = 0
    var proof: (at: Int, match: String)?
    var codex: RemoteCodexCoordinator?
    var open: [String: (session: String, at: Int, thread: String)] = [:]

    init(connection: UUID, slot: RemoteHistorySlot, transport: HistoryTransport, since: Int) {
        self.connection = connection; self.slot = slot; self.transport = transport; self.since = since
    }
}

final class RemoteHistoryState {
    fileprivate var factory: UUID?
    fileprivate var providers = Set<AgentProvider>()
    fileprivate var connections: [UUID: RemoteHistoryHost] = [:]
    fileprivate var owners: [RemoteHistorySlot: RemoteHistoryOwner] = [:]
    fileprivate var names: [String: String] = [:]
    var coverageLoss: [AgentProvider: Int] = [:]
    var revision: UInt64 = 0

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

    func forgetProof(_ provider: AgentProvider) {
        for owner in owners.values where owner.reader.provider == provider { owner.proof = nil }
    }

    func clear() {
        for owner in owners.values { owner.revoke() }
        owners.removeAll(); names.removeAll(); coverageLoss.removeAll()
        revision &+= 1
    }
}

extension HistoryRecorder {
    package func remoteDisplayNames() async -> [String: String] {
        await withCheckedContinuation { next in queue.async { next.resume(returning: self.remote.names) } }
    }

    fileprivate func stopRemoteHistory() {
        remote.factory = nil
        remote.connections.removeAll()
        retireRemote { _ in true }
    }

    fileprivate func follow(_ threads: Set<String>, owner: RemoteHistoryOwner) {
        guard let codex = owner.codex, owner.reader == .delegation, threads != codex.followed else { return }
        let batch = codex.follow(threads, now: clock().historyMS)
        if let other = remote.counterpart(owner.slot), !batch.rows.isEmpty || !batch.gaps.isEmpty {
            recordRemote(batch, owner: other, cursor: codex)
        }
        endRemoteTurns(owner, keeping: threads)
    }

    fileprivate func retireRemote(at loss: Int? = nil, where matches: (RemoteHistoryOwner) -> Bool) {
        for (slot, owner) in remote.owners where matches(owner) {
            remote.owners[slot] = nil
            owner.revoke()
            remote.revision &+= 1
            remote.coverageLoss[slot.reader.provider] = loss ?? clock().historyMS
            if owner.reader == .delegation { follow([], owner: owner) }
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
            remote.coverageLoss[provider] = loss ?? now
            let at = max(loss ?? now, turn.at)
            store.edit(HistoryStore.day(at)) { day in
                if day.segments[id] == nil {
                    day.segments[id] = HistorySegment(id: id, session: turn.session, provider: provider, host: slot.host,
                        start: at, last: at, partial: true, transport: owner.transport)
                }
                guard day.segments[id]?.host == slot.host, day.segments[id]?.provider == provider else { return }
                day.segments[id]?.marks.append(.init(at: at, state: .gap))
                if let last = day.segments[id]?.last, last < at { day.segments[id]?.last = at }
                day.segments[id]?.partial = true
            }
            if store.needsFlush { store.flush(now: now) }
        }
        store.maintain(now: now)
    }

    fileprivate func recordRemote(_ batch: HistoryBatch, owner: RemoteHistoryOwner, cursor: RemoteCodexCoordinator? = nil) {
        guard let key = store.key else { return }
        let now = clock().historyMS, slot = owner.slot, provider = owner.reader.provider
        let retained = HistoryStore.day(now) - (store.status.retention.rawValue - 1) * HistoryShard.span
        let floor = max(owner.since, store.status.since, retained), limit = now + 300_000
        let other = remote.counterpart(slot)
        let loss = batch.gaps.lazy.filter { $0 >= floor && $0 <= limit }.min()
        for row in batch.rows where row.at >= floor && row.at <= limit && row.at < (loss ?? Int.max) {
            guard row.thread.utf8.count <= 256, (row.parent?.utf8.count ?? 0) <= 256,
                  (1...256).contains(row.turn.utf8.count), let session = slot.session(row.thread, key: key) else { continue }
            let parent = row.parent.flatMap { slot.session($0, key: key) }
            guard row.parent == nil || parent != nil else { continue }
            let id = key.digest("segment", session, row.turn)
            var scope: String?
            func validTime(_ time: Int?, relativeTo at: Int) -> Bool {
                guard let time else { return true }
                return time >= 0 && time <= limit && abs(time - at) <= HistoryShard.span
            }
            func validCount(_ count: Int?) -> Bool { count.map { (0...1_000_000_000_000_000).contains($0) } ?? true }
            var observationFloor = floor
            switch row.fact {
            case .request(let request):
                // Only a cursor correction can refer to a response already
                // observed by the previous reader before this ticket attached.
                // The new evidence itself still passed the ticket floor above.
                if request.at < floor, let first = cursor?.floor(row.thread) {
                    observationFloor = max(first, store.status.since, retained)
                }
                guard request.at >= observationFloor, request.at <= row.at, request.tokens.valid,
                      row.at - request.at <= HistoryShard.span, (1...512).contains(request.id.utf8.count),
                      validTime(request.start, relativeTo: request.at), validTime(request.end, relativeTo: request.at),
                      validCount(request.ttft), validCount(request.context), validCount(request.capacity),
                      validCount(request.costNanoCNY), !request.imported else { continue }
                if let proof = owner.proof, request.at >= proof.at, request.at <= proof.at + 600_000 {
                    scope = matchingScope(provider, at: request.at, match: proof.match)
                }
            case .state(let state):
                if state.terminal {
                    // A handoff may deliver the start and end on different pipes.
                    owner.open[id] = nil
                    other?.open[id] = nil
                } else if state == .gap {
                    owner.open[id] = nil
                    if other?.open[id] != nil { continue }
                    remote.coverageLoss[provider] = row.at
                } else {
                    guard owner.open.count < 512 || owner.open[id] != nil else {
                        retireRemote { $0 === owner }
                        return
                    }
                    owner.open[id] = (session, row.at, row.thread)
                }
            case .tool(let tool):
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
                   transport: owner.transport, scope: scope, key: key, floor: observationFloor)
            if store.needsFlush { store.flush(now: now) }
        }
        if let loss { retireRemote(at: loss) { $0 === owner } }
        store.maintain(now: now)
    }
}
