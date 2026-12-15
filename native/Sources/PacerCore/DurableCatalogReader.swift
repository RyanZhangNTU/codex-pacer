import Foundation

/// A single reader uses a socket at a time. The hosts choose the transport
/// and verify the account and executor before publishing what it reads.
package protocol DurableCatalogSocket: Sendable {
    func send(_ bytes: Data) async throws
    func receive() async throws -> Data
    func close()
}

package final class DurableCatalogReader {
    package struct Result {
        package let catalog: DurableActivityCatalog
        package let entries: [DurableActivityCatalog.Entry]
    }

    /// A connection stays open until its account, executor or socket changes.
    /// Renewing it starts a CLI for a token, so the hosts do so at most hourly.
    package static let connectionLifetime: TimeInterval = 3600
    /// Pause between completed background scans.
    private static let fullScanInterval: TimeInterval = 120
    private static let maximumRecentThreads = 64

    private let socket: any DurableCatalogSocket
    private let scope: String
    private let environmentID: String
    private var nextID = 0
    private var sweepCursor: String?
    private var nextSweepAt = Date.distantPast
    private var recent: [String: DurableActivityCatalog.Entry] = [:]

    package init(socket: any DurableCatalogSocket, scope: String, environmentID: String) {
        self.socket = socket; self.scope = scope; self.environmentID = environmentID
    }

    package func close() { socket.close() }

    package func initialize() async throws {
        _ = try await request("initialize", params: [
            "clientInfo": ["name": "codex-pacer", "title": "Codex Pacer", "version": "1"],
            "capabilities": ["experimentalApi": true]
        ])
        try await socket.send(Data(#"{"method":"initialized","params":{}}"#.utf8))
    }

    /// Read the head on every poll. Continue an older inventory across
    /// polls using the other page slots, even if intervening pages have no
    /// threads for this executor.
    package func read(retaining previous: DurableActivityCatalog?, activeTurns: Set<String> = [],
                      now: () -> Date = { Date() }) async throws -> Result {
        let tracked = previous.flatMap { $0.scope == scope ? $0.activeThreadIDs.union(activeTurns) : nil } ?? []
        let started = now(), sweeping = started >= nextSweepAt
        var observed: [String: DurableActivityCatalog.Entry] = [:]
        var cursor: String?
        var visited: Set<String> = [], listed: Set<String> = []
        for index in 0..<4 {
            var params: [String: Any] = [
                "limit": 50, "archived": false, "useStateDbOnly": true, "sortKey": "updated_at", "sortDirection": "desc"
            ]
            if let cursor { params["cursor"] = cursor }
            let page = try DurableActivityCatalog.page(await request("thread/list", params: params),
                environmentID: environmentID, retaining: tracked, now: started)
            for entry in page.entries where !listed.contains(entry.id) { observed[entry.id] = entry }
            listed.formUnion(page.listedIDs)
            let next = index == 0 && sweeping ? sweepCursor ?? page.nextCursor : page.nextCursor
            guard let next, visited.insert(next).inserted else {
                cursor = nil
                break
            }
            cursor = next
            if !sweeping, let oldest = page.oldestUpdate,
               oldest < started.addingTimeInterval(-DurableActivityCatalog.recentWindow) { break }
        }
        for id in tracked.subtracting(listed).sorted() {
            do {
                let reply = try await request("thread/read", params: ["threadId": id, "includeTurns": false])
                observed[id] = try DurableActivityCatalog.thread(reply, id: id, environmentID: environmentID)
            } catch RequestFailure.threadMissing {
                // Deleted or no longer accessible to the bound account.
            }
        }
        if sweeping {
            sweepCursor = cursor
            if cursor == nil { nextSweepAt = started.addingTimeInterval(Self.fullScanInterval) }
        }

        let cutoff = started.addingTimeInterval(-DurableActivityCatalog.recentWindow)
        recent = recent.filter {
            !listed.contains($0.key) && !tracked.contains($0.key) && !$0.value.active && ($0.value.updatedAt ?? .distantPast) >= cutoff
        }
        recent.merge(observed) { _, newest in newest }
        let ranked = recent.values.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        let pinned = ranked.filter { tracked.contains($0.id) }
        let entries = pinned + ranked.lazy.filter { !tracked.contains($0.id) }.prefix(max(0, Self.maximumRecentThreads - pinned.count))
        recent = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let active = Set(entries.lazy.filter(\.active).map(\.id))
        return Result(catalog: .init(scope: scope, threadIDs: entries.map(\.id), activeThreadIDs: active,
                                     pollStartedAt: started), entries: entries)
    }

    package func latestTurn(_ thread: DurableActivityCatalog.Entry) async throws -> DurableTurnHistory? {
        let result = try await request("thread/turns/list", params: [
            "threadId": thread.id, "limit": 1, "sortDirection": "desc", "itemsView": "notLoaded"
        ])
        return try DurableTurnHistory.latest(result, thread: thread)
    }

    package func latestReport(_ turn: DurableTurnHistory, thread: String) async throws -> DurableTurnHistory.Report? {
        var cursor: String?
        for _ in 0..<2 {
            var params: [String: Any] = ["threadId": thread, "turnId": turn.turnID, "limit": 32, "sortDirection": "desc"]
            if let cursor { params["cursor"] = cursor }
            let page = try turn.receiptPage(await request("thread/items/list", params: params))
            if let report = page.report { return report }
            guard let next = page.next, next != cursor else { break }
            cursor = next
        }
        return nil
    }

    private enum RequestFailure: Error { case threadMissing }

    private func request(_ method: String, params: [String: Any]) async throws -> JSONFieldView {
        nextID += 1
        let id = nextID, socket = socket
        let bytes = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            socket.close()
        }
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await socket.send(bytes)
            for _ in 0..<256 {
                let fields = try JSONFieldView.document(await socket.receive()).fields(["id", "result", "error"])
                guard fields["id"]?.integer() == id else { continue }
                if let result = fields["result"] { return result }
                if method == "thread/read", let error = fields["error"], error.isObject,
                   let message = try error.fields(["message"])["message"]?.string(limit: 512)?.lowercased(),
                   message.contains("not found") || message.contains("does not exist") {
                    throw RequestFailure.threadMissing
                }
                throw CodexClientError.invalidResponse
            }
            throw CodexClientError.invalidResponse
        } onCancel: {
            socket.close()
        }
    }
}

/// Only recent turns or a turn already seen in flight can add activity.
/// Rotate the candidates so a busy executor cannot starve the later rows.
package struct DurableHistoryPoll {
    private struct Poll {
        let checkedAt: Date
        let updatedAt: Date?
        var activeTurn: String?
        var settled = false
    }

    private var polls: [String: Poll] = [:]
    private var since = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))

    package init() {}

    /// A turn seen in flight is still being followed.
    package var activeThreadIDs: Set<String> { Set(polls.compactMap { $0.value.activeTurn != nil ? $0.key : nil }) }
    package var followsActiveTurn: Bool { polls.values.contains { $0.activeTurn != nil } }

    package mutating func reset(startingNow: Bool) {
        polls.removeAll()
        if startingNow { since = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970)) }
    }

    package mutating func read(_ result: DurableCatalogReader.Result, using connection: DurableCatalogReader,
                               receipts readReceipts: (Date) -> [String: DurableProgressReceipt],
                               at now: Date) async throws -> [DurableTurnHistory] {
        polls = polls.filter { result.catalog.threadIDs.contains($0.key) }
        let candidates = result.entries.filter { entry in
            let previous = polls[entry.id]
            if entry.active || previous?.activeTurn != nil { return true }
            if previous?.settled == true && previous?.updatedAt == entry.updatedAt { return false }
            return entry.updatedAt.map { $0 >= since } ?? false
        }.sorted {
            (polls[$0.id]?.checkedAt ?? .distantPast) < (polls[$1.id]?.checkedAt ?? .distantPast)
        }
        // Reserve history reads for turns already in flight while still
        // making progress through newly discovered sessions.
        let active = activeThreadIDs
        let followed = Array(candidates.lazy.filter { active.contains($0.id) }.prefix(2))
        let followedIDs = Set(followed.map(\.id))
        let selected = followed + candidates.lazy.filter { !followedIDs.contains($0.id) }.prefix(4 - followed.count)
        let receipts = selected.isEmpty ? [:] : readReceipts(now)
        var history: [DurableTurnHistory] = []
        for entry in selected {
            try Task.checkCancellation()
            if Date().timeIntervalSince(now) >= 6 { break }
            let previous = polls[entry.id]
            var poll = Poll(checkedAt: now, updatedAt: entry.updatedAt, activeTurn: previous?.activeTurn)
            polls[entry.id] = poll
            do {
                guard var turn = try await connection.latestTurn(entry) else { continue }
                let active = turn.status == .inProgress
                poll.settled = !active
                poll.activeTurn = active ? turn.turnID : nil
                if active || (turn.completedAt ?? turn.startedAt).map({ $0 >= since }) == true || previous?.activeTurn == turn.turnID {
                    if let receipt = receipts[entry.id + ":" + turn.turnID.lowercased()] {
                        turn.useLocalReceipt(receipt)
                    }
                    if turn.report == nil || !active,
                       let persisted = try? await connection.latestReport(turn, thread: entry.id),
                       turn.report == nil || (persisted.at ?? .distantPast) >= (turn.report?.at ?? .distantPast) {
                        turn.report = persisted
                    }
                    history.append(turn)
                }
                polls[entry.id] = poll
            } catch {
                // A failed history page cannot revoke a valid catalog or IPC.
                break
            }
        }
        return history
    }
}
