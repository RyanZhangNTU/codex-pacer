import Foundation

/// One input pipe. A fallback snapshot is a transaction, including when a
/// single rollout spans several frames. Uncommitted rows never reach a cursor.
struct RemoteCodexFeed {
    private var root: String?
    private var handshake = 0
    private var ticket: RemoteHistoryTicket?
    private var snapshot: String?
    private var nextPart = 0
    private var stagedBytes = 0
    private var staged = [RemoteCodexRange]()
    private var followed = Set<String>()
    private var anchors = [String: RemoteCodexAnchor]()

    private mutating func discardSnapshot() {
        snapshot = nil; nextPart = 0; stagedBytes = 0; staged.removeAll()
    }

    mutating func lost() {
        discardSnapshot()
        ticket?.reset()
        ticket = nil
    }

    mutating func receive(_ frame: [String: Any], bytes: Int, from connection: RemoteHistoryConnection,
                          reader: RemoteHistoryReader) async {
        let delegation = reader == .delegation
        let kind = frame["kind"] as? String
        if kind == (delegation ? "delegationHistory" : "history") {
            lost(); root = nil; followed.removeAll(); anchors.removeAll()
            guard let hello = RemoteHistoryHandshake(frame, now: connection.now) else { return }
            root = hello.root; handshake = hello.at
        }
        guard let root else { return }
        if delegation && kind == "delegationThreads" {
            guard let raw = frame["threads"] as? [String], raw.count <= 64 else { lost(); return }
            followed = Set(raw.compactMap(AgentProvider.codex.validatedSessionID))
            anchors = anchors.filter { followed.contains($0.key) }
        }
        if ticket?.isCurrent != true {
            discardSnapshot()
            ticket = await connection.attach(reader, root: root, version: 1)
            if delegation && kind != "delegationThreads" { ticket?.follow(followed) }
        }
        guard let ticket else { return }
        guard bytes <= 1 << 20 else { lost(); return }
        if delegation {
            if kind == "delegationThreads" { ticket.follow(followed) }
            guard kind == "delegationActivity", let thread = frame["thread"] as? String, followed.contains(thread) else { return }
            if frame["lostThread"] as? String == thread { lost(); anchors[thread] = nil; return }
            guard frame["generation"] != nil else { return }
            guard let row = RemoteCodexRange(frame, delegation: true) else { lost(); return }
            await commit([row], from: connection, reader: reader)
        } else if kind == "runtimeBatch" {
            guard let events = frame["events"] as? [[String: Any]], events.count <= 512 else { return }
            ticket.socket(events, handshake: handshake)
        } else if let rows = frame["sessions"] as? [[String: Any]] {
            guard rows.count <= 32, kind == nil || kind == "performance" || kind == "fallbackChunk" else { lost(); return }
            if let lostThread = rows.compactMap({ $0["lostThread"] as? String }).first {
                lost(); anchors[lostThread] = nil; return
            }
            // A file without a matching header may still update live activity.
            let verified = rows.filter { $0["generation"] != nil }
            let ranges = verified.compactMap { RemoteCodexRange($0, delegation: false, bytes: bytes) }
            guard ranges.count == verified.count else { lost(); return }
            if kind == "fallbackChunk" {
                guard let id = frame["snapshotId"] as? String, (1...64).contains(id.utf8.count),
                      let part = TaskContextLevel.count(frame["part"]), part < 1024,
                      let final = frame["final"] as? Bool else { lost(); return }
                if part == 0 && snapshot == nil { snapshot = id }
                guard id == snapshot, part == nextPart, stagedBytes + bytes <= 24 << 20 else { lost(); return }
                staged += ranges; nextPart += 1; stagedBytes += bytes
                guard final else { return }
                let pending = staged
                discardSnapshot()
                await commit(pending, from: connection, reader: reader)
            } else {
                guard snapshot == nil else { lost(); return }
                await commit(ranges, from: connection, reader: reader)
            }
        }
    }

    private mutating func commit(_ ranges: [RemoteCodexRange], from connection: RemoteHistoryConnection,
                                 reader: RemoteHistoryReader) async {
        for var range in ranges {
            guard let current = ticket, current.isCurrent else { return }
            let prior = anchors[range.thread]
            if range.records.isEmpty, !range.cut, prior?.generation == range.generation, prior?.offset == range.end { continue }
            if range.prelude == 0, !range.cut, prior?.generation == range.generation, prior?.offset == range.start {
                range.anchor = prior
            }
            if !current.accept(range, handshake: handshake) {
                // Cut the affected pipe at loss. Only a fresh baseline may
                // supply ownership again. A peer can still own this thread.
                lost()
                guard let root else { return }
                ticket = await connection.attach(reader, root: root, version: 1)
                if reader == .delegation { ticket?.follow(followed) }
                guard ticket?.accept(range, handshake: handshake, reseed: true) == true else { lost(); return }
            }
            if !range.cut, prior?.generation == range.generation, let prior, prior.offset >= range.end { continue }
            if anchors.count >= 96, prior == nil, let victim = anchors.keys.first { anchors[victim] = nil }
            anchors[range.thread] = RemoteCodexAnchor(range)
        }
    }

}

/// A ticket can be revoked while the helper keeps tailing (notably Clear).
/// Keep just ownership and turn context for a contiguous reattach, never
/// counters or a replayable accounting record.
struct RemoteCodexAnchor {
    let generation: String
    let offset: Int
    var meta, turn: [String: Any]?

    init(_ row: RemoteCodexRange) {
        generation = row.generation; offset = row.end
        meta = row.anchor?.meta; turn = row.anchor?.turn
        for record in row.records {
            guard let p = record["payload"] as? [String: Any] else { continue }
            if record["type"] as? String == "session_meta" {
                meta = (p["id"] as? String)?.lowercased() == row.thread ? record : nil
                turn = nil
            } else if record["type"] as? String == "turn_context" ||
                        record["type"] as? String == "event_msg" && p["type"] as? String == "task_started" {
                turn = record
            } else if ["turn_aborted", "task_complete"].contains(p["type"] as? String ?? "") { turn = nil }
        }
    }
}

struct RemoteCodexRange {
    let thread, generation: String
    let start, end, prelude: Int
    let cut: Bool
    /// Later parts of the same read follow.
    let more: Bool
    let bytes: Int
    let records: [[String: Any]]
    let positions: [Int]
    var anchor: RemoteCodexAnchor?

    init?(_ row: [String: Any], delegation: Bool, bytes: Int = 0) {
        guard let raw = row[delegation ? "thread" : "threadId"] as? String,
              let thread = AgentProvider.codex.validatedSessionID(raw),
              row["id"].map({ $0 as? String == thread }) ?? true,
              let file = row["generation"] as? String, RemoteHistoryHandshake.hex(file, count: 32),
              let start = TaskContextLevel.count(row["start"]), let end = TaskContextLevel.count(row["end"]),
              start <= end, end < 1 << 53, end - start <= 16 << 20,
              let records = row["records"] as? [[String: Any]], records.count <= (delegation ? 128 : 512),
              let seed = TaskContextLevel.count(row[delegation ? "prelude" : "preludeCount"]),
              seed <= min(2, records.count), seed == 0 || row["reset"] as? Bool == true else { return nil }
        var positions = [Int](), previous = start
        for (index, record) in records.enumerated() {
            if index < seed { positions.append(start); continue }
            guard let pos = TaskContextLevel.count(record["pos"]), pos > previous, pos <= end else { return nil }
            previous = pos; positions.append(pos)
        }
        self.thread = thread; generation = file; self.start = start; self.end = end
        self.records = records; prelude = seed; self.positions = positions
        cut = row["cut"] as? Bool == true; more = row["more"] as? Bool == true; self.bytes = bytes
    }
}

/// Shared only by the two reader slots for one host and Codex root. All
/// mutations run on the recorder FIFO, including ownership changes and Clear.
final class RemoteCodexCoordinator {
    private struct Rollout {
        var activity: SessionActivity
        var cursor = CodexHistoryCursor()
        var generation: String?
        var floor = Int.max
        var offset = 0
        var ordinary = false
        var delegated = false
        var attaching = true
        var socket: SessionActivity?
        init(_ thread: String) {
            activity = SessionActivity(id: thread, phaseAwareRate: true, sessionID: thread)
        }
    }
    private var threads = [String: Rollout]()
    private(set) var followed = Set<String>()
    // The ordinary tailer can get ahead of the runner by a flush. Retain
    // only that bounded overlap until the preferred reader commits or leaves.
    private var ahead = [(row: RemoteCodexRange, since: Int)]()

    func floor(_ thread: String) -> Int? { threads[thread]?.floor }

    func follows(_ thread: String, reader: RemoteHistoryReader) -> Bool {
        reader == .delegation ? followed.contains(thread) : threads[thread]?.ordinary == true
    }

    func follow(_ ids: Set<String>, now: Int) -> HistoryBatch {
        let removed = followed.subtracting(ids)
        followed = ids
        var batch = HistoryBatch()
        for thread in removed where threads[thread]?.ordinary != true { threads[thread] = nil }
        for (row, floor) in ahead where removed.contains(row.thread) {
            if !accept(row, reader: .codex, since: floor, now: now, reseed: false, into: &batch) {
                batch.gaps.append(now)
                break
            }
        }
        ahead.removeAll { removed.contains($0.row.thread) }
        return batch
    }

    func retire(_ reader: RemoteHistoryReader) {
        ahead.removeAll()
        if reader == .delegation {
            followed.removeAll()
            threads = threads.filter { $0.value.ordinary }
        } else {
            threads = threads.filter { followed.contains($0.key) }
            for id in threads.keys { threads[id]?.ordinary = false; threads[id]?.socket = nil }
        }
    }

    func accept(_ row: RemoteCodexRange, reader: RemoteHistoryReader, since: Int, now: Int,
                reseed: Bool, into batch: inout HistoryBatch) -> Bool {
        let thread = row.thread
        guard threads[thread] != nil || threads.count < 192 else { return false }
        var state = threads[thread] ?? Rollout(thread)
        if reader == .codex {
            state.ordinary = true
            if followed.contains(thread) {
                threads[thread] = state
                if !row.cut, row.generation == state.generation, row.end <= state.offset { return true }
                if ahead.contains(where: { $0.row.thread == thread && $0.row.generation == row.generation &&
                    $0.row.start <= row.start && $0.row.end >= row.end }) { return true }
                guard ahead.count < 32, ahead.reduce(row.bytes, { $0 + $1.row.bytes }) <= 2 << 20 else { return false }
                ahead.append((row, since))
                return true
            }
        } else {
            guard followed.contains(thread) else { return true }
            state.delegated = true
            ahead.removeAll { $0.row.thread == thread && $0.row.generation == row.generation && $0.row.end <= row.end }
        }
        if let generation = state.generation {
            if generation != row.generation || row.cut || row.start > state.offset {
                guard reseed else { return false }
                state = Rollout(thread)
                state.ordinary = reader == .codex; state.delegated = reader == .delegation
            } else if row.end <= state.offset { return true }
        }
        let first = state.generation == nil
        state.generation = row.generation
        state.floor = min(state.floor, since)
        if first, let anchor = row.anchor {
            for seed in [anchor.meta, anchor.turn].compactMap({ $0 }) {
                state.activity.consume(seed)
                state.cursor.live(seed, activity: state.activity, since: .max, into: &batch)
            }
            state.activity.markPartialRate()
        }
        for (index, record) in row.records.enumerated() {
            let seed = index < row.prelude
            guard seed ? first : row.positions[index] > state.offset,
                  let stamp = record["timestamp"] as? String,
                  let date = SessionActivity.parseDate(stamp), date.historyMS <= now + 5_000 else { continue }
            if let payload = record["payload"] as? [String: Any], let owner = payload["thread_id"] as? String,
               owner.lowercased() != thread { continue }
            state.activity.consume(record)
            if state.delegated {
                state.activity.inheritCodexOrigin(.init(embedded: true, ignored: state.activity.isIgnoredCodexSession, delegated: true))
            }
            // Reading an existing tail can establish ownership and a turn,
            // never usage, timing corrections or tool edges before attachment.
            state.cursor.live(record, activity: state.activity, since: seed ? .max : since, into: &batch)
            if seed && index + 1 == row.prelude { state.activity.markPartialRate() }
        }
        state.offset = row.end
        // A turn that began before this reader still runs when its log ends without an ending. The
        // log must have moved lately: a host also keeps the logs of turns that died.
        if state.attaching, !row.more, let seen = state.activity.lastObserved?.historyMS,
           now - seen <= Int(LocalActivityReader.quietLimit * 1000) {
            state.attaching = false
            if state.cursor.owns(state.activity) { batch.attach(state.activity, since: since) }
        }
        threads[thread] = state
        return true
    }

    func socket(_ events: [[String: Any]], since: Int, now: Int) -> HistoryBatch {
        var batch = HistoryBatch()
        for event in events {
            guard let raw = event["threadId"] as? String, let thread = AgentProvider.codex.validatedSessionID(raw),
                  !followed.contains(thread), threads[thread] != nil || threads.count < 192,
                  let method = event["method"] as? String,
                  ["metadata", "turn/started", "turn/attached", "turn/completed", "thread/status/changed"].contains(method),
                  let seconds = event["at"] as? Double, seconds.isFinite,
                  seconds >= Double(since) / 1000, seconds <= Double(now + 5_000) / 1000 else { continue }
            var state = threads[thread] ?? Rollout(thread)
            var live = state.socket ?? state.activity
            // Metadata may have arrived before the log established its turn.
            // A newer log anchor supersedes a stale socket turn. A confirmed
            // log ending must not be reopened by a later thread-level flag.
            if state.cursor.owns(state.activity),
               (live.turnID != state.activity.turnID &&
                (live.turnStartedAt ?? .distantPast) <= (state.activity.turnStartedAt ?? .distantPast)) ||
                (live.turnID == state.activity.turnID && [.completed, .interrupted].contains(state.activity.phase)) {
                live = state.activity
            }
            if let turn = event["turnId"] as? String, method != "turn/started" && method != "turn/attached",
               live.turnID != turn { continue }
            if method == "turn/started" || method == "turn/attached" {
                guard let turn = CodexProgressEvidence.identifier(event["turnId"]),
                      state.activity.turnID != turn || state.activity.phase == .unknown else { continue }
            }
            let previous = live.phase, previousTurn = live.turnID
            live.consumeLive(event)
            state.socket = live; state.ordinary = true; threads[thread] = state
            guard method != "metadata", live.turnID != nil, live.ownsHistorySegment,
                  previous != live.phase || previousTurn != live.turnID else { continue }
            batch.state(live, at: Date(timeIntervalSince1970: seconds), partial: state.activity.turnID != live.turnID)
        }
        return batch
    }
}
