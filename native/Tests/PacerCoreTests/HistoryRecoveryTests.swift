import XCTest
@testable import PacerCore

/// What an SSH or WSL host did while nobody listened is read from its logs
/// again. It joins what was recorded before and after it.
final class HistoryRecoveryTests: XCTestCase {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let zero = HistoryRecoveryTests.start.historyMS
    private let files = HistoryMemoryFiles(), clock = HookTestClock()
    private var recorders: [HistoryRecorder] = []

    /// Offsets are seconds. A second recorder on the same files is a restart.
    private func open(_ providers: Set<AgentProvider> = [.claude]) -> (recorder: HistoryRecorder, factory: RemoteHistoryFactory) {
        let recorder = HistoryRecorder(storage: files, clock: { [clock] in Self.start.addingTimeInterval(clock.now) })
        recorders.append(recorder)
        return (recorder, RemoteHistoryFactory(recorder: recorder, providers: providers))
    }
    /// A closing connection takes its time on the recorder's queue.
    private func advance(_ seconds: Double) {
        for recorder in recorders { recorder.queue.sync {} }
        clock.advance(seconds)
    }
    private func target(_ alias: String = "a", route: String? = nil) -> RemoteActivityTarget {
        var target = RemoteActivityTarget(id: "remote-ssh-discovered:" + alias, name: alias, alias: alias, home: "~/.claude")
        target.historyRoute = route
        return target
    }
    private func at(_ seconds: Double) -> Int { zero + Int(seconds * 1000) }
    private func date(_ seconds: Double) -> Date { Self.start.addingTimeInterval(seconds) }
    private func row(_ seconds: Double, _ fact: HistoryObservation.Fact, turn: String = "turn", thread: String = "session") -> HistoryObservation {
        .init(thread: thread, turn: turn, parent: nil, project: "sample", model: "claude-haiku-5-5", started: at(seconds),
              continuation: false, at: at(seconds), fact: fact)
    }
    private func reply(_ seconds: Double, _ id: String, turn: String = "turn", thread: String = "session", imported: Bool = false) -> HistoryObservation {
        var request = HistoryRequest(id: id, at: at(seconds), tokens: .init(input: 10, read: 0, write: 0, output: 5))
        request.imported = imported
        return row(seconds, .request(request), turn: turn, thread: thread)
    }
    private func state(_ seconds: Double, _ state: HistoryState, turn: String = "turn") -> HistoryObservation { row(seconds, .state(state), turn: turn) }
    private func segments(_ recorder: HistoryRecorder) async -> [HistorySegment] {
        HistoryDay.joinedSegments(await recorder.records(in: .init(start: date(-86_400 * 40), end: date(86_400 * 40))))
    }
    private func times(_ segment: HistorySegment?) -> [Double] { (segment?.requests.values.map { Double($0.at - zero) / 1000 } ?? []).sorted() }
    private func marks(_ segment: HistorySegment?) -> [HistoryState] { segment?.marks.map(\.state) ?? [] }
    private func quota(_ seconds: Double, _ used: Double) -> QuotaSnapshot {
        let window = QuotaWindow(id: "seven_day", usedPercent: used, durationMinutes: 10080, resetsAt: date(400_000))
        return .init(buckets: [.init(id: "claude", name: "Claude", plan: nil, windows: [window], credits: nil)],
                     capturedAt: date(seconds), accountScope: "account", resetCredits: nil)
    }

    /// Overview knows a task by its host and thread, History by where it was recorded.
    func testATaskOnAHostIsFoundByItsThread() async throws {
        let (recorder, factory) = open([.claude, .codex])
        let thread = "019a0000-0000-7000-8000-000000000001"
        let one = factory.connect(target(), id: UUID()), claude = try await one.ticket(.claude)
        claude.submit(.init(rows: [state(1, .running)]))
        let two = factory.connect(target("b"), id: UUID())
        _ = try await two.ticket(.codex)
        _ = try await two.ticket(.delegation)
        let recorded = await segments(recorder)
        let session = try XCTUnwrap(recorded.first?.session)
        let candidates = [HistoryLiveCandidate(provider: .claude, thread: "session", id: "shown", remote: true),
                          HistoryLiveCandidate(provider: .codex, thread: thread, id: "codex", remote: true)]
        let ids = await recorder.remoteTaskIDs(candidates)
        XCTAssertEqual(ids[session], "shown")
        // Its transcript stays on the host, so its title is the one the island showed.
        let host = "remote-ssh-discovered:fixture", titles = HistoryHostTitles()
        var shown = SessionActivity(id: AgentProvider.claude.activityID(sessionID: "session", sourceHostID: host), sourceHost: "fixture",
                                    sourceHostID: host, provider: .claude, sessionID: "session")
        let lookup = HistoryDetailLookup(recorder: recorder, homes: [:], files: NoFiles(), hostTitles: titles)
        titles.note([shown])
        let unnamed = await lookup.titles(for: recorded, hideProjectNames: false)
        XCTAssertEqual(unnamed, [:])
        shown.applyObservedTitle("Fix the parser", project: nil)
        titles.note([shown])
        titles.note([])
        let named = await lookup.titles(for: recorded, hideProjectNames: false), hidden = await lookup.titles(for: recorded, hideProjectNames: true)
        XCTAssertEqual(named, [session: "Fix the parser"])
        XCTAssertEqual(hidden, [:])
        let detail = await lookup.detail(for: recorded, hideProjectNames: false)
        XCTAssertEqual(detail.title, "Fix the parser")
        // Both of a host's Codex readers record a thread under one id.
        XCTAssertEqual(ids.values.sorted(), ["codex", "shown"])
        // What was recorded of the task stays known while its host is away.
        one.close(); two.close()
        let away = await recorder.remoteTaskIDs(candidates)
        XCTAssertEqual(away, ids)
        await recorder.flush()
        let restarted = await open([.claude, .codex]).recorder.remoteTaskIDs(candidates)
        XCTAssertEqual(restarted, ids)
    }

    func testAntigravityCommandEndsAfterALongDisconnect() async throws {
        let (recorder, factory) = open([.antigravity])
        let first = factory.connect(target(), id: UUID()), before = try await first.ticket(.antigravity)
        let thread = UUID().uuidString.lowercased()
        func tool(_ id: String, end: Double? = nil) -> HistoryObservation {
            row(end ?? 5, .tool(.init(id: id, name: "run_command", start: at(5), end: end.map(at))), thread: thread)
        }
        before.submit(.init(rows: [tool("known")]))
        advance(10)
        first.close(last: date(10))
        advance(600)
        let after = try await factory.connect(target(), id: UUID()).ticket(.antigravity)
        after.recovered(complete: true)
        advance(20)
        after.submit(.init(rows: [tool("known", end: 620), tool("unknown", end: 625)]))
        let recorded = await segments(recorder)
        let tools = try XCTUnwrap(recorded.first).tools.values.sorted { ($0.end ?? 0) < ($1.end ?? 0) }
        XCTAssertEqual(tools.map(\.end), [at(620), at(625)])
        XCTAssertEqual(tools.map(\.start), [at(5), nil])
    }

    func testSecondReadFillsTheGapCountsEachReplyOnceAndRestoresTheQuotaReading() async throws {
        let (recorder, factory) = open()
        let mac = recorder.bind(.claude, home: URL(fileURLWithPath: "/fixture"))
        let first = factory.connect(target(), id: UUID()), before = try await first.ticket(.claude)
        XCTAssertNil(before.resume, "Nothing was recorded of this machine yet")
        before.submit(.init(rows: [state(1, .running), reply(10, "one")]))
        advance(20)
        mac.quota(quota(5, 10)); mac.quota(quota(15, 11))
        advance(10)
        // The pipe went silent at 20. That is noticed at 30.
        first.close(last: date(20))
        mac.quota(quota(35, 12))
        let lost = await recorder.records(in: .init(start: Self.start, duration: 100))
        XCTAssertEqual(marks(HistoryDay.joinedSegments(lost).first), [.running, .gap])
        XCTAssertEqual(lost.flatMap(\.quota).map(\.gap), [true, false, true])
        advance(30)
        let after = try await factory.connect(target(), id: UUID()).ticket(.claude)
        XCTAssertEqual(after.since, at(60))
        XCTAssertEqual(after.resume, at(0), "The overlap ends where the record begins")
        after.submit(.init(rows: [state(60, .running), reply(65, "four")]))
        // The live tail brings a reply that was written while it opened.
        after.submit(.init(rows: [reply(59, "three")]))
        after.recover(.init(rows: [state(1, .running), reply(10, "one"), reply(25, "two"), reply(59, "three")]))
        let pending = await segments(recorder)
        XCTAssertTrue(try XCTUnwrap(pending.first).incomplete)
        after.recovered(complete: true)
        let days = await recorder.records(in: .init(start: Self.start, duration: 100)), rows = HistoryDay.joinedSegments(days)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(times(rows.first), [10, 25, 59, 65])
        XCTAssertEqual(marks(rows.first), [.running, .running])
        XCTAssertFalse(try XCTUnwrap(rows.first).incomplete)
        XCTAssertEqual(days.flatMap(\.quota).map(\.gap), [true, false, false], "Only the first reading has none before it")
        // Later rows of the closed recovery are no evidence.
        after.recover(.init(rows: [reply(26, "late")]))
        let closed = await segments(recorder)
        XCTAssertEqual(closed.first?.requests.count, 4)
    }

    func testTheRiseOfANightAsleepIsThisMacsOnceTheHostWasReadAgain() async throws {
        var (recorder, factory) = open()
        let home = URL(fileURLWithPath: "/fixture")
        var mac = recorder.bind(.claude, home: home)
        let before = try await factory.connect(target(), id: UUID()).ticket(.claude)
        func submit(_ rows: [HistoryObservation]) { before.submit(.init(rows: rows)) }
        submit([state(0, .running)]); mac.quota(quota(0, 10))
        // Each reply is a point.
        for n in 1...10 {
            advance(600)
            submit([reply(Double(n) * 600 - 30, "evening\(n)")]); mac.quota(quota(Double(n) * 600, 10 + Double(n)))
        }
        // The lid closes, as the app sees it.
        factory.stop(); recorder.invalidate(.claude, .sleep)
        advance(28_800)
        mac = recorder.bind(.claude, home: home)
        factory = RemoteHistoryFactory(recorder: recorder, providers: [.claude])
        mac.quota(quota(34_800, 25))
        func night() async throws -> HistoryQuotaBar {
            let analysis = try await recorder.analytics(.init(.week, anchor: date(34_800)), now: date(34_900))
            return try XCTUnwrap(analysis.weekly(.claude)).bar(at(6000) + 1..<at(34_800) + 1)
        }
        let unknown = try await night()
        XCTAssertNil(unknown.observed)
        let after = try await factory.connect(target(), id: UUID()).ticket(.claude)
        after.recover(.init(rows: [7200, 10_800, 14_400, 28_800].map { reply($0, "night\($0)") } + [state(28_801, .completed)]))
        after.recovered(complete: true)
        let known = try await night()
        XCTAssertEqual(try XCTUnwrap(known.observed), 5, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(known.local), 4, accuracy: 1e-6)
        XCTAssertFalse(known.partial)
    }

    func testOnlyMissedUsageLeavesAQuotaReadingInDoubt() async throws {
        let (recorder, _) = open(), home = URL(fileURLWithPath: "/fixture")
        var mac = recorder.bind(.claude, home: home), used = 0.0
        func read(_ account: String = "account") async -> Bool? {
            advance(3600); used += 1
            var reading = quota(clock.now, used)
            reading = .init(buckets: reading.buckets, capturedAt: reading.capturedAt, accountScope: account, resetCredits: nil)
            mac.quota(reading)
            return recorder.queue.sync { recorder.store.snapshots(from: zero, until: at(clock.now) + 1) }
                .flatMap(\.quota).last?.gap
        }
        var found: [Bool?] = []
        func note(_ values: Bool?...) { found += values }
        note(await read(), await read())
        // Asleep in between, or signed out for a while.
        advance(1); recorder.invalidate(.claude, .sleep); mac = recorder.bind(.claude, home: home)
        note(await read())
        mac.quota(nil)
        note(await read())
        advance(1); mac.submit(.init(gaps: [at(clock.now)]))
        note(await read(), await read())
        note(await read("other"), await read("other"), await read(), await read())
        // The module was off, or its folder changed.
        advance(1); recorder.invalidate(.claude); mac = recorder.bind(.claude, home: home)
        note(await read(), await read())
        XCTAssertEqual(found, [true, false, false, false, true, false, true, false, true, false, true, false])
    }

    func testARestartGoesOnFromTheLastSaveAndACrashReadsTheOverlapAgain() async throws {
        advance(1000)
        var (recorder, factory) = open()
        var ticket = try await factory.connect(target(), id: UUID()).ticket(.claude)
        advance(1000)
        ticket.submit(.init(rows: [state(1500, .running), reply(1990, "saved")]))
        await recorder.flush()
        ticket.submit(.init(rows: [reply(2000, "unsaved")]))
        // A crash: neither the reply nor the loss was written.
        advance(8000)
        (recorder, factory) = open()
        ticket = try await factory.connect(target(), id: UUID()).ticket(.claude)
        XCTAssertEqual(ticket.resume, at(1700))
        ticket.recover(.init(rows: [reply(1990, "saved"), reply(2000, "unsaved"), reply(5000, "missed"), state(5001, .completed)]))
        ticket.recovered(complete: true)
        let rows = await segments(recorder)
        XCTAssertEqual(times(rows.first), [1990, 2000, 5000])
        XCTAssertEqual(marks(rows.first), [.running, .completed])
        // A normal quit writes the loss.
        advance(1000)
        factory.stop()
        await recorder.flush()
        advance(500)
        (recorder, factory) = open()
        ticket = try await factory.connect(target(), id: UUID()).ticket(.claude)
        XCTAssertEqual(ticket.resume, at(10_700))
    }

    func testClearASwitchedOffModuleAndAMachineSwitchedOnAgainStartAfresh() async throws {
        let (recorder, factory) = open()
        func resume(_ alias: String = "a", _ reader: RemoteHistoryReader = .claude) async throws -> Int? {
            let connection = factory.connect(target(alias), id: UUID())
            defer { connection.close() }
            return try await connection.ticket(reader).resume
        }
        func again() async throws { advance(60); _ = try await (resume(), resume("b")); advance(600) }
        try await again()
        let known = try await resume()
        XCTAssertEqual(known, at(60))
        try await recorder.clear()
        let cleared = try await resume()
        XCTAssertNil(cleared)
        try await again()
        factory.update(providers: []); factory.update(providers: [.claude])
        let module = try await resume()
        XCTAssertNil(module, "What a switched off module did is not read later")
        try await again()
        factory.forget(target().id)
        let machine = try await resume(), other = try await resume("b")
        XCTAssertNil(machine); XCTAssertNotNil(other)
        // Switching a machine off closes its reader after the switch.
        factory.forget(nil)
        let all = try await resume("b")
        XCTAssertNil(all)
        // The same for a WSL distribution.
        func distribution() async throws -> Int? {
            let connection = factory.connect(.init(id: ConnectionSource.wslPrefix + "Sample", name: "Sample", alias: "Sample", home: "~/.claude"), id: UUID())
            defer { connection.close() }
            return try await connection.ticket(.claude).resume
        }
        _ = try await distribution(); advance(60)
        let kept = try await distribution(); advance(60)
        XCTAssertNotNil(kept)
        factory.forget(ConnectionSource.wslPrefix + "Sample")
        let started = try await distribution()
        XCTAssertNil(started)
        advance(31 * 86_400)
        let old = try await resume()
        XCTAssertNil(old, "The transcripts of a month are not read again")
    }

    func testAnUnfinishedRecoveryStartsOverAndGivesUpInTheEnd() async throws {
        let (recorder, factory) = open()
        var connection = factory.connect(target(), id: UUID()), ticket = try await connection.ticket(.claude)
        ticket.submit(.init(rows: [state(1, .running), reply(2, "one")]))
        advance(1000)
        connection.close()
        for attempt in 1...10 {
            advance(10)
            connection = factory.connect(target(), id: UUID()); ticket = try await connection.ticket(.claude)
            XCTAssertEqual(ticket.resume, at(700), "Attempt \(attempt) goes back to the first loss")
            ticket.submit(.init(rows: [state(1000 + Double(attempt) * 10, .running)]))
            if attempt == 3 { ticket.recover(.init(rows: [reply(1005, "two")])) }
            advance(5)
            await recorder.flush()
            connection.close()
        }
        advance(10)
        ticket = try await factory.connect(target(), id: UUID()).ticket(.claude)
        XCTAssertNil(ticket.resume)
        var rows = await segments(recorder), turn = try XCTUnwrap(rows.first)
        XCTAssertEqual(times(turn), [2, 1005], "What was read before a drop stays")
        XCTAssertTrue(turn.incomplete)
        // A host that cannot read everything leaves the gap as well.
        advance(1000)
        ticket.reset()
        advance(100)
        ticket = try await factory.connect(target(), id: UUID()).ticket(.claude)
        XCTAssertNotNil(ticket.resume)
        ticket.recover(.init(rows: [reply(2200, "three"), state(2205, .completed)]))
        ticket.recovered(complete: false)
        rows = await segments(recorder); turn = try XCTUnwrap(rows.first)
        XCTAssertEqual(turn.requests.count, 3)
        XCTAssertTrue(turn.incomplete)
        ticket.reset()
        advance(10)
        let since = ticket.since
        ticket = try await factory.connect(target(), id: UUID()).ticket(.claude)
        XCTAssertEqual(ticket.resume, since, "The record goes on from the connection that could not reach back")
    }

    func testASleepingMacThatWakesForMomentsGoesOnTrying() async throws {
        let (recorder, factory) = open()
        var connection = factory.connect(target(), id: UUID()), ticket = try await connection.ticket(.claude)
        ticket.submit(.init(rows: [state(1, .running)]))
        advance(1000)
        connection.close()
        for wake in 1...30 {
            advance(900)
            connection = factory.connect(target(), id: UUID()); ticket = try await connection.ticket(.claude)
            XCTAssertEqual(ticket.resume, at(700), "Wake \(wake)")
            let last = date(clock.now + 5)
            advance(900)
            connection.close(last: last)
        }
        ticket = try await factory.connect(target(), id: UUID()).ticket(.claude)
        ticket.recover(.init(rows: [reply(20_000, "night"), state(20_001, .completed)]))
        ticket.recovered(complete: true)
        let rows = await segments(recorder)
        XCTAssertEqual(times(rows.first), [20_000])
        XCTAssertFalse(try XCTUnwrap(rows.first).incomplete)
    }

    func testOnlyWhatTheSecondReadExplainsIsFilledAcrossDaysAndSealedParts() async throws {
        // 08:00 UTC, so that 16 hours later is midnight.
        let midnight = 16 * 3600.0
        var (recorder, factory) = open()
        advance(midnight - 100)
        let first = factory.connect(target(), id: UUID()), before = try await first.ticket(.claude)
        before.submit(.init(rows: ["long", "quiet", "broken", "over"].map { state(midnight - 90, .running, turn: $0) }))
        advance(50)
        first.close()
        await recorder.flush()
        // A later part of the day seals the one that holds the marks.
        let day = HistoryStore.day(zero), part = try XCTUnwrap(files.files.keys.first { $0.hasSuffix("-\(day)-0.json") })
        files.files[part.replacingOccurrences(of: "-0.json", with: "-1.json")] = try HistoryShard.encode(.init(), base: day)
        advance(8 * 3600)
        (recorder, factory) = open()
        let after = try await factory.connect(target(), id: UUID()).ticket(.claude), attach = midnight - 50 + 8 * 3600
        after.submit(.init(rows: [state(attach, .running, turn: "long")]))
        after.recover(.init(rows: [reply(midnight + 3600, "night", turn: "long", imported: true), state(midnight - 90, .running, turn: "quiet"),
            state(midnight + 5, .gap, turn: "broken"), reply(midnight + 9, "end", turn: "broken"), state(midnight + 10, .completed, turn: "broken"),
            state(midnight - 60, .completed, turn: "over")]))
        after.recovered(complete: true)
        func turns(_ recorder: HistoryRecorder) async throws -> [String: HistorySegment] {
            let key = try XCTUnwrap(recorder.queue.sync { recorder.store.key }), rows = await segments(recorder)
            let session = try XCTUnwrap(rows.first?.session)
            return Dictionary(uniqueKeysWithValues: try ["long", "quiet", "broken", "over"].map { name in
                (name, try XCTUnwrap(rows.first { $0.id == key.digest("segment", session, name) }))
            })
        }
        var found = try await turns(recorder)
        XCTAssertEqual(marks(found["long"]), [.running, .running])
        XCTAssertFalse(try XCTUnwrap(found["long"]).incomplete)
        XCTAssertEqual(marks(found["over"]), [.running, .completed], "It ended before the drop. The ending came late.")
        XCTAssertFalse(try XCTUnwrap(found["over"]).incomplete)
        XCTAssertEqual(marks(found["broken"]), [.running, .gap, .completed], "Skipped bytes stay a gap")
        XCTAssertEqual(marks(found["quiet"]), [.running, .gap], "Nothing says how it went on")
        // Until the turn shows something again.
        after.submit(.init(rows: [reply(attach + 5, "awake", turn: "quiet"), reply(attach + 6, "live", turn: "long")]))
        found = try await turns(recorder)
        XCTAssertEqual(found["long"]?.requests.values.sorted { $0.at < $1.at }.map(\.imported), [true, false], "How a reply was timed goes with it")
        XCTAssertEqual(marks(found["quiet"]), [.running])
        XCTAssertFalse(try XCTUnwrap(found["quiet"]).incomplete)
        await recorder.flush()
        let reopened = try await turns(open().recorder)
        XCTAssertEqual(reopened, found, "All of it was written")
    }

    func testARepeatedReplyOfAnotherTurnOrACopiedConversationCountsOnce() async throws {
        let (recorder, factory) = open()
        let first = factory.connect(target(), id: UUID()), before = try await first.ticket(.claude)
        before.submit(.init(rows: [state(1, .running, turn: "hook"), reply(10, "one", turn: "hook"),
                                   row(11, .tool(.init(id: "call", start: at(11), end: at(12))), turn: "hook")]))
        advance(20)
        first.close()
        advance(20)
        let after = try await factory.connect(target(), id: UUID()).ticket(.claude)
        after.recover(.init(rows: [state(1, .running, turn: "transcript"), reply(10, "one", turn: "transcript"),
            row(11, .tool(.init(id: "call", start: at(11), end: at(12))), turn: "transcript"), reply(25, "two", turn: "transcript"),
            reply(25, "two", turn: "transcript", thread: "copy"), reply(30, "three", turn: "transcript", thread: "copy")]))
        after.recovered(complete: true)
        let rows = await segments(recorder)
        XCTAssertEqual(rows.flatMap { times($0) }.sorted(), [10, 25, 30])
        XCTAssertEqual(rows.reduce(0) { $0 + $1.tools.count }, 1)
    }

    /// The first records of a new machine can arrive before its SSH route.
    func testAMachineKeepsItsNameWhenItsRouteArrivesLate() async throws {
        let (_, factory) = open()
        let early = factory.connect(target(), id: UUID()), first = try await early.ticket(.claude)
        early.resolved(target(route: "server"))
        advance(10)
        early.close()
        let routed = try await factory.connect(target(route: "server"), id: UUID()).ticket(.claude)
        XCTAssertEqual(routed.host, first.host)
        XCTAssertNotNil(routed.resume)
        let other = try await factory.connect(target("b", route: "server"), id: UUID()).ticket(.claude)
        XCTAssertEqual(other.host, first.host, "Another name of the same machine")
        // A name that reached a known machine under a new one adopts it.
        let known = try await factory.connect(target("c", route: "known"), id: UUID()).ticket(.claude)
        let late = factory.connect(target("d"), id: UUID()), provisional = try await late.ticket(.claude)
        XCTAssertNotEqual(provisional.host, known.host)
        known.submit(.init(rows: [state(10, .running)]))
        late.resolved(target("d", route: "known"))
        let next = try await factory.connect(target("d"), id: UUID()).ticket(.claude)
        XCTAssertEqual(next.host, known.host)
    }
}

/// This Mac has no transcript of a task on a host.
private struct NoFiles: HistoryOriginalFiles {
    func metadata(_ url: URL, followingSymbolicLinks: Bool) -> PlatformFileMetadata? { nil }
    func read(_ url: URL, offset: UInt64, maximumBytes: Int) throws -> Data { throw CocoaError(.fileReadNoSuchFile) }
    func replace(_ url: URL, with data: Data) -> Bool { false }
    func entries(in directory: URL) throws -> [URL] { [] }
    func original(_ file: URL, under home: URL, identity: String, offset: UInt64, limit: Int) throws -> Data { throw CocoaError(.fileReadNoSuchFile) }
}
