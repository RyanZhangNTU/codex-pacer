import XCTest
@testable import PacerCore

/// Accessed only on the recorder queue, or synchronously after its flush barrier.
final class HistoryMemoryFiles: HistoryStorage, @unchecked Sendable {
    var files: [String: Data] = [:]
    var failWrites = false
    var failRemovals = false
    var shardReads = 0
    var onShardWrite: (@Sendable () -> Void)?
    func prepare() throws {}
    func names() throws -> Set<String> { Set(files.keys) }
    func read(_ name: String) throws -> Data {
        if name.hasSuffix(".json") && name != "manifest.json" { shardReads += 1 }
        guard let data = files[name] else { throw CocoaError(.fileNoSuchFile) }
        return data
    }
    func replace(_ name: String, with bytes: Data) throws {
        if failWrites { throw CocoaError(.fileWriteUnknown) }
        if name.hasSuffix(".json"), name != "manifest.json" { onShardWrite?() }
        files[name] = bytes
    }
    func remove(_ name: String) throws {
        if failRemovals { throw CocoaError(.fileWriteNoPermission) }
        files[name] = nil
    }
}

final class HistoryStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let home = URL(fileURLWithPath: "/SENTINEL-path")
    private var interval: DateInterval { DateInterval(start: now, duration: 3600) }
    private func batch(_ offset: Int = 0) -> HistoryBatch {
        let at = now.historyMS + offset
        let r = HistoryRequest(id: "SENTINEL-response", at: at, tokens: .init(input: 90, read: 10, write: 5, output: 25))
        let facts: [HistoryObservation.Fact] = [.state(.running), .request(r),
            .tool(.init(id: "SENTINEL-call", name: "Read", start: at)), .tool(.init(id: "SENTINEL-call", end: at + 1000)),
            .compact(.init(at: at, trigger: .automatic, before: 145000, after: 21000)), .state(.waitingForUser), .state(.completed)]
        return .init(rows: facts.enumerated().map { index, fact in
            .init(thread: "SENTINEL-thread", turn: "SENTINEL-turn", parent: nil, project: "=formula", model: "gpt-6.3-astra",
                  started: at, continuation: false, at: at + index * 1000, fact: fact)
        })
    }

    func testReplayNoBackfillSourceRevocationShutdownAndCSV() async throws {
        let files = HistoryMemoryFiles()
        let recorder = HistoryRecorder(storage: files, clock: { [now] in now })
        let stale = recorder.bind(.codex, home: home)
        let source = recorder.bind(.codex, home: home)
        stale.submit(batch(100)); source.submit(batch(-100_000))
        source.submit(batch()); source.submit(batch())
        let completed = await ApplicationLifecycleCoordinator.cleanup([:], activity: [{ await recorder.flush() }])
        XCTAssertTrue(completed)
        let reopened = HistoryRecorder(storage: files, clock: { [now] in now })
        let status = await reopened.status()
        XCTAssertEqual(status.retention, .year); XCTAssertFalse(status.unsaved)
        let days = await reopened.records(in: interval)
        let s = try XCTUnwrap(days.first?.segments.values.first)
        XCTAssertEqual(s.requests.count, 1); XCTAssertEqual(s.tools.count, 1)
        XCTAssertEqual(s.marks.map(\.state), [.running, .waitingForUser, .completed])
        XCTAssertEqual(s.compactions.count, 1)
        var csv = Data()
        try HistoryCSV.export(days, in: interval) { _, bytes in csv.append(bytes) }
        XCTAssertTrue(String(decoding: csv, as: UTF8.self).contains("'=formula"))
        for file in Array(files.files.values) + [csv] {
            XCTAssertNil(file.range(of: Data("SENTINEL".utf8)))
        }
    }

    func testClearOrderedAfterInFlightWriteAndOldTimestampRejected() async throws {
        let files = HistoryMemoryFiles(), gate = DispatchSemaphore(value: 0)
        let entered = expectation(description: "writing")
        files.onShardWrite = { entered.fulfill(); _ = gate.wait(timeout: .now() + 2) }
        let clock = HookTestClock()
        let recorder = HistoryRecorder(storage: files, clock: { [now] in now.addingTimeInterval(clock.now) })
        let source = recorder.bind(.claude, home: home)
        source.submit(batch())
        let flush = Task { await recorder.flush() }
        await fulfillment(of: [entered], timeout: 2)
        clock.advance(20)
        let clear = Task { try await recorder.clear() }
        gate.signal(); await flush.value; try await clear.value
        files.onShardWrite = nil
        source.submit(batch())
        let days = await recorder.records(in: interval)
        XCTAssertTrue(days.isEmpty)
        XCTAssertEqual(Set(files.files.keys), ["manifest.json", "key-v1.bin"])
    }

    func testAccountIsolationFlatRunsCrossingsAndRedemption() async throws {
        let files = HistoryMemoryFiles(), r = HistoryRecorder(storage: files, clock: { [now] in now })
        let source = r.bind(.codex, home: home)
        func sample(_ scope: String, _ seconds: Double, _ used: Double, redeemed: Bool = false) -> QuotaSnapshot {
            let window = QuotaWindow(id: "codex/primary", usedPercent: used, durationMinutes: 10080, resetsAt: now.addingTimeInterval(30_000))
            let credit = QuotaResetCredit(id: "SENTINEL-credit", status: redeemed ? "redeemed" : "available", expiresAt: nil, grantedAt: now)
            return QuotaSnapshot(buckets: [.init(id: "codex", name: "SENTINEL-name", plan: "SENTINEL-plan", windows: [window], credits: nil)],
                capturedAt: now.addingTimeInterval(seconds), accountScope: scope, resetCredits: .init(availableCount: 1, credits: [credit]))
        }
        source.quota(sample("SENTINEL-a", 0, 40))
        for i in 1...3 { source.quota(sample("SENTINEL-a", Double(i) / 10, 40)) }
        source.quota(sample("SENTINEL-a", 1, 41)); source.quota(sample("SENTINEL-a", 2, 42))
        source.quota(sample("SENTINEL-a", 3, 0, redeemed: true))
        let before = await r.records(in: interval).flatMap(\.quota)
        XCTAssertEqual(before.map(\.used), [40,40,41,42,0])
        XCTAssertTrue(before.last?.redeemed == true)
        source.quota(sample("SENTINEL-b", 4, 7)); await r.flush()
        let after = await r.records(in: interval).flatMap(\.quota)
        XCTAssertEqual(after.map(\.used), [7]); XCTAssertNotEqual(after.first?.scope, before.first?.scope)
        XCTAssertTrue(files.files.values.allSatisfy { $0.range(of: Data("SENTINEL".utf8)) == nil })
        source.quota(nil)
        let none = await r.records(in: interval).flatMap(\.quota)
        XCTAssertTrue(none.isEmpty)
    }

    /// Both of Antigravity's quotas count for the whole service, each in its own series.
    func testAntigravityReadingsKeepTheirQuota() async throws {
        let files = HistoryMemoryFiles(), r = HistoryRecorder(storage: files, clock: { [now] in now })
        func window(_ id: String, _ minutes: Int, _ used: Double) -> QuotaWindow {
            .init(id: "antigravity:" + id, usedPercent: used, durationMinutes: minutes, resetsAt: now.addingTimeInterval(Double(minutes) * 60))
        }
        r.bind(.antigravity, home: home).quota(.init(buckets: [
            .init(id: "gemini", name: "Gemini", plan: nil, windows: [window("gemini-5h", 300, 40), window("gemini-weekly", 10080, 7.5)], credits: nil),
            .init(id: "3p", name: "Claude", plan: nil, windows: [window("3p-weekly", 10080, 20)], credits: nil),
        ], capturedAt: now, accountScope: "SENTINEL", resetCredits: nil))
        await r.flush()
        let read = await r.records(in: interval).flatMap(\.quota)
        XCTAssertEqual(read.map(\.group), ["gemini", "gemini", "3p"])
        XCTAssertEqual(read.map(\.used), [40, 7.5, 20])
        XCTAssertTrue(read.allSatisfy(\.serviceWide))
        XCTAssertEqual(Set(read.map(\.meter)), [.init(.antigravity, group: "gemini"), .init(.antigravity, group: "3p")])

        // Versions of Pacer that don't know quotas or credits still read days without them.
        func version(_ day: HistoryDay) throws -> Int {
            let data = try HistoryShard.encode(day, base: HistoryStore.day(now.historyMS))
            XCTAssertEqual(try HistoryShard.decode(data, base: HistoryStore.day(now.historyMS)).quota, day.quota)
            return try JSONDecoder().decode(HistoryShard.Header.self, from: data).version
        }
        XCTAssertEqual(try version(.init(quota: read)), 4)
        let plain = read.map { q in var q = q; q.group = nil; return q }
        XCTAssertLessThan(try version(.init(quota: plain)), 4)
    }

    func testExportNamesCreditsAndQuotas() throws {
        let at = now.historyMS
        var segment = HistorySegment(id: "s", session: "s", provider: .workbuddy, start: at, last: at + 1000, partial: false)
        for (id, credits) in [("a", 1_250_000), ("b", 500_000), ("c", nil)] as [(String, Int?)] {
            segment.requests[id] = .init(id: id, at: at, tokens: .init(input: 1, read: 0, write: 0, output: 1), partial: false)
            segment.requests[id]?.creditMicros = credits
        }
        let quota = HistoryQuota(provider: .antigravity, scope: "a", window: "w", minutes: 10080, reset: at + 1000, at: at, used: 5, group: "3p")
        var tables: [HistoryCSV.Table: String] = [:]
        try HistoryCSV.export([.init(segments: ["s": segment], quota: [quota])], in: interval) {
            tables[$0, default: ""] += String(decoding: $1, as: UTF8.self)
        }
        func column(_ table: HistoryCSV.Table, _ name: String) throws -> [String] {
            let lines = try XCTUnwrap(tables[table]).components(separatedBy: "\r\n").dropLast().map { $0.components(separatedBy: ",") }
            let place = try XCTUnwrap(lines.first?.firstIndex(of: name))
            XCTAssertTrue(lines.allSatisfy { $0.count == lines[0].count })
            return lines.dropFirst().map { $0[place].trimmingCharacters(in: ["\""]) }
        }
        XCTAssertEqual(try column(.tasks, "credit_micros"), ["1750000"])
        XCTAssertEqual(Set(try column(.requests, "credit_micros")), ["1250000", "500000", ""])
        XCTAssertEqual(try column(.quota, "group"), ["3p"])

        let midnight = HistoryStore.day(at) + HistoryShard.span
        segment.last = midnight
        segment.requests["b"]?.at = midnight
        for (start, credit) in [(midnight - HistoryShard.span, "1250000"), (midnight, "500000")] {
            tables = [:]
            try HistoryCSV.export([.init(segments: ["s": segment])], in: .init(start: start.historyDate, duration: 86400)) {
                tables[$0, default: ""] += String(decoding: $1, as: UTF8.self)
            }
            XCTAssertEqual(try column(.tasks, "credit_micros"), [credit])
            XCTAssertEqual(try column(.requests, "credit_micros").filter { !$0.isEmpty }, [credit])
        }
    }

    func testUnboundSamplesAndRawWindowKinds() async throws {
        let files = HistoryMemoryFiles()
        let recorder = HistoryRecorder(storage: files, clock: { [now] in now })
        let source = recorder.bind(.claude, home: home)
        let usage = Data(#"{"five_hour":{"utilization":12},"seven_day":{"utilization":40},"seven_day_opus":{"utilization":51}}"#.utf8)
        source.quota(try ClaudeQuotaDecoder.decodeUsage(usage, capturedAt: now))
        let unbound = await recorder.records(in: interval).flatMap(\.quota)
        XCTAssertTrue(unbound.isEmpty)
        source.quota(try ClaudeQuotaDecoder.decodeUsage(usage, capturedAt: now, accountScope: "SENTINEL-account"))
        let bound = await recorder.records(in: interval).flatMap(\.quota)
        XCTAssertEqual(bound.map(\.minutes), [300, 10080, 10080])
        XCTAssertEqual(bound.map(\.serviceWide), [true, true, false])
        XCTAssertEqual(Set(bound.map(\.window)).count, 3)
        recorder.invalidate(.claude)
        source.submit(batch()); source.quota(try ClaudeQuotaDecoder.decodeUsage(usage, capturedAt: now, accountScope: "SENTINEL-account"))
        let revoked = await recorder.records(in: interval)
        XCTAssertTrue(revoked.flatMap(\.quota).isEmpty)
        XCTAssertTrue(revoked.flatMap { $0.segments.values }.isEmpty)
    }

    func testTimeThatNoReaderFollowedIsKnownAsLostButSleepIsNot() async throws {
        let files = HistoryMemoryFiles(), clock = HookTestClock(), zero = now
        func open() -> HistoryRecorder { HistoryRecorder(storage: files, clock: { zero.addingTimeInterval(clock.now) }) }
        func lost(_ recorder: HistoryRecorder, _ provider: AgentProvider = .claude) async -> [[Int]] {
            await recorder.lostTimes(now: zero.addingTimeInterval(clock.now))[provider, default: []]
                .map { [($0.lowerBound - zero.historyMS) / 1000, ($0.upperBound - zero.historyMS) / 1000] }
        }
        var recorder = open()
        _ = await recorder.status()
        clock.advance(100); _ = recorder.bind(.claude, home: home)
        clock.advance(100); recorder.invalidate(.claude, .sleep)
        clock.advance(30_000); _ = recorder.bind(.claude, home: home)
        var found = await lost(recorder)
        XCTAssertEqual(found, [[0, 100]], "The service was first followed after 100 seconds")
        // The module is off for a while, also while Pacer starts again.
        clock.advance(100); recorder.invalidate(.claude)
        clock.advance(100); found = await lost(recorder)
        XCTAssertEqual(found, [[0, 100], [30_300, 30_400]])
        await recorder.flush()
        clock.advance(100); recorder = open()
        clock.advance(100); _ = recorder.bind(.claude, home: home)
        // Another folder is followed from here on.
        clock.advance(100); recorder.invalidate(.claude); _ = recorder.bind(.claude, home: home.appendingPathComponent("other"))
        clock.advance(100); recorder.invalidate(.claude, .quit); await recorder.flush()
        clock.advance(100); recorder = open(); _ = recorder.bind(.claude, home: home.appendingPathComponent("other"))
        found = await lost(recorder)
        XCTAssertEqual(found, [[0, 100], [30_300, 30_600], [30_800, 30_900]])
        let other = await lost(recorder, .codex)
        XCTAssertEqual(other, [])
        try await recorder.clear()
        clock.advance(100); found = await lost(recorder)
        XCTAssertEqual(found, [])
    }

    func testRecoveryRetentionAndNewerEnvelope() throws {
        let files = HistoryMemoryFiles()
        let store = HistoryStore(files), base = HistoryStore.day(now.historyMS)
        store.open(now: base)
        store.edit(base) { $0.gaps[.codex] = [base] }; store.flush(now: base)
        let path = try XCTUnwrap(files.files.keys.first { $0.contains("-0.json") })
        files.files["manifest.json"] = nil
        let rebuilt = HistoryStore(files); rebuilt.open(now: base)
        let bytes = files.files.removeValue(forKey: path)
        XCTAssertTrue(rebuilt.snapshots(from: base, until: base + 1).isEmpty)
        XCTAssertFalse(rebuilt.status.unsaved)
        files.files[path] = bytes
        XCTAssertEqual(rebuilt.snapshots(from: base, until: base + 1).count, 1)
        files.files[path] = Data("broken".utf8)
        XCTAssertTrue(rebuilt.snapshots(from: base, until: base + 1).isEmpty)
        XCTAssertEqual(rebuilt.status.damaged, 1)
        rebuilt.edit(base) { $0.gaps[.claude] = [base] }; rebuilt.flush(now: base)
        XCTAssertEqual(files.files[path], Data("broken".utf8))
        try rebuilt.setRetention(.month, now: base + 30 * HistoryShard.span)
        XCTAssertFalse(files.files.keys.contains(path))
        XCTAssertNil(rebuilt.status.issue)
        let future = Data(#"{"version":42}"#.utf8)
        files.files[path] = future
        let next = HistoryStore(files); next.open(now: base)
        next.edit(base) { $0.gaps[.codex] = [base] }; next.flush(now: base)
        XCTAssertTrue(next.status.newer); XCTAssertEqual(files.files[path], future)
        try next.clear(now: base)
        XCTAssertFalse(next.status.newer)
        files.files["manifest.json"] = future
        let blocked = HistoryStore(files); blocked.open(now: base)
        XCTAssertTrue(blocked.status.newer); XCTAssertThrowsError(try blocked.clear(now: base))
        XCTAssertEqual(files.files["manifest.json"], future)
    }

    func testWriteRetryPreservesPreviousBytesAndMidnightJoinsToolOnce() throws {
        let files = HistoryMemoryFiles(), store = HistoryStore(files)
        let base = HistoryStore.day(now.historyMS), next = base + HistoryShard.span
        store.open(now: base)
        let key = try XCTUnwrap(store.key)
        let id = key.digest("segment", "s"), session = key.digest("session", "a"), tool = key.digest("tool", "c")
        var s = HistorySegment(id: id, session: session, provider: .claude, start: next - 2000, last: next - 1000, partial: false)
        s.tools[tool] = .init(id: tool, name: "Bash", start: next - 1000, mode: .foreground)
        store.edit(base) { $0.segments[id] = s }; store.flush(now: base)
        let committed = files.files
        files.failWrites = true
        store.edit(base) { $0.gaps[.claude] = [base] }; store.flush(now: base)
        XCTAssertTrue(store.status.unsaved); XCTAssertEqual(files.files, committed)
        files.failWrites = false
        s.start = next; s.last = next + 1000
        s.tools[tool] = .init(id: tool, end: next + 1000)
        store.edit(next) { $0.segments[id] = s }; store.flush(now: next)
        XCTAssertFalse(store.status.unsaved)
        store.positions = { _ in .init(local: ["claude": .init(home: "test", at: next)]) }
        files.failWrites = true
        store.flush(now: next)
        XCTAssertTrue(store.status.unsaved)
        files.failWrites = false
        store.flush(now: next)
        XCTAssertFalse(store.status.unsaved)
        let reader = HistoryStore(files); reader.open(now: next)
        let days = reader.snapshots(from: base, until: next + 2000)
        XCTAssertEqual(days.first?.gaps[.claude], [base])
        let rows = HistoryDay.joinedSegments(days)
        XCTAssertEqual(rows.count, 1)
        let combined = try XCTUnwrap(rows.first?.tools[tool])
        XCTAssertEqual(combined.start, next - 1000); XCTAssertEqual(combined.end, next + 1000)
        XCTAssertEqual(combined.name, "Bash")
    }

    func testSpeedMergesIndependentlyOfCountersAndRoundTripsThroughShardAndCSV() throws {
        let base = HistoryStore.day(now.historyMS)
        let key = HistoryKey(secret: Data(repeating: 42, count: 32))
        let id = key.digest("segment", "turn"), request = key.digest("request", "one")
        var segment = HistorySegment(id: id, session: key.digest("session", "demo"), provider: .codex,
                                     start: base, last: base + 10, partial: false)
        var r = HistoryRequest(id: request, at: base, tokens: .init(output: 4), speed: .fast)
        let usage = HistoryRequest(id: request, at: base + 1, tokens: .init(input: 2, read: 1, write: 0, output: 4))
        r.merge(usage)
        XCTAssertEqual(r.speed, .fast)
        var other = usage
        other.merge(.init(id: request, at: base, tokens: .init(output: 4), speed: .standard))
        XCTAssertEqual(other.speed, .standard)
        for (speed, label, version) in [(HistorySpeed.fast, "fast", 3), (.standard, "standard", 3), (.ultrafast, "ultrafast", 5)] {
            r.speed = speed
            segment.requests[request] = r
            let data = try HistoryShard.encode(.init(segments: [id: segment]), base: base)
            XCTAssertEqual(try JSONDecoder().decode(HistoryShard.Header.self, from: data).version, version)
            let day = try HistoryShard.decode(data, base: base)
            XCTAssertEqual(day.segments[id], segment)
            var csv = ""
            try HistoryCSV.export([day], in: .init(start: base.historyDate, duration: 60)) { table, part in
                if table == .requests { csv += String(decoding: part, as: UTF8.self) }
            }
            let lines = csv.components(separatedBy: "\r\n").map { $0.components(separatedBy: ",") }
            let column = try XCTUnwrap(lines.first?.firstIndex(of: "speed"))
            XCTAssertEqual(lines[1][column], "\"\(label)\"")
        }
    }

    func testRemoteRecoveryEncodesAtTheSameScaleAsLiveRequests() throws {
        let base = HistoryStore.day(now.historyMS), key = HistoryKey(secret: Data(repeating: 42, count: 32))
        let id = key.digest("segment")
        var segment = HistorySegment(id: id, session: key.digest("session"), provider: .claude, host: key.digest("host"),
                                     start: base, last: base + 12_000, partial: false, transport: .ssh)
        for i in 0..<12_000 {
            let request = key.digest("request", String(i))
            segment.requests[request] = .init(id: request, at: base + i, tokens: .init(output: 1))
        }
        func fastestEncoding(_ segment: HistorySegment) throws -> (Data, Duration) {
            let samples = try (0..<3).map { _ in
                let start = ContinuousClock.now
                let data = try HistoryShard.encode(.init(segments: [id: segment]), base: base)
                return (data, start.duration(to: .now))
            }
            return try XCTUnwrap(samples.min { $0.1 < $1.1 })
        }
        let (_, live) = try fastestEncoding(segment)
        for request in segment.requests.keys { segment.requests[request]?.imported = true }
        let (bytes, recovered) = try fastestEncoding(segment)
        XCTAssertEqual(try HistoryShard.decode(bytes, base: base).segments[id], segment)
        XCTAssertLessThan(recovered, live * 5)
    }

    func testColdStatsWalkDecodesEachAdjacentShardOnce() async throws {
        let files = HistoryMemoryFiles(), store = HistoryStore(files), span = HistoryShard.span
        let last = HistoryStore.day(now.historyMS), first = last - 364 * span
        store.open(now: first)
        let key = try XCTUnwrap(store.key)
        for base in stride(from: first, through: last, by: span) {
            store.edit(base) { part in
                for provider in [AgentProvider.claude, .codex] {
                    let scope = key.digest("quota", provider.rawValue, home.standardizedFileURL.path, "demo")
                    part.quota.append(.init(provider: provider, scope: scope, window: key.digest("week"), minutes: 10080,
                                            reset: base + 7 * span, at: base, used: 10))
                }
            }
        }
        store.flush(now: last)
        let clock = (last + 4 * 3_600_000).historyDate
        let reader = HistoryRecorder(storage: files, clock: { clock })
        for provider in [AgentProvider.claude, .codex] {
            reader.bind(provider, home: home).quota(.init(buckets: [], capturedAt: clock, accountScope: "demo", resetCredits: nil))
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let context = HistoryRollupCache.Context(await reader.currentEpoch(), calendar: calendar, pricing: try .current())
        _ = try await reader.prices(now: clock, calendar: calendar, context: context)
        reader.releaseHistoryCache()
        let before = files.shardReads
        _ = try await reader.overview(.init(.week, anchor: clock), now: clock, calendar: calendar)
        // The current day is already open for writing. The day a week ago is read
        // once more, up to this time of day, with the shards beside it.
        XCTAssertEqual(files.shardReads - before, 364 + 4)
    }

    func testLegacyRequestFlagsAndCreditRoundTrip() throws {
        let base = HistoryStore.day(now.historyMS)
        let key = HistoryKey(secret: Data(repeating: 42, count: 32))
        let id = key.digest("segment", "1"), request = key.digest("request", "2")
        var segment = HistorySegment(id: id, session: key.digest("session", "3"), provider: .workbuddy,
                                     start: base, last: base, partial: false)
        segment.requests[request] = .init(id: request, at: base, tokens: .init(), partial: true)
        var data = try HistoryShard.encode(.init(segments: [id: segment]), base: base)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy["version"] = 1
        var row = try XCTUnwrap(Data(base64Encoded: legacy["segments"] as! String))
        row[0] = 14; row.removeLast(2)
        legacy["segments"] = row.base64EncodedString()
        data = try JSONSerialization.data(withJSONObject: legacy)
        XCTAssertEqual(try HistoryShard.decode(data, base: base).segments[id], segment)
        segment.requests[request]?.creditMicros = 1_250_000
        data = try HistoryShard.encode(.init(segments: [id: segment]), base: base)
        XCTAssertEqual(try HistoryShard.decode(data, base: base).segments[id], segment)
    }

    func testSkipsRoundTripAndOlderGapsStayStops() throws {
        let base = HistoryStore.day(now.historyMS)
        let day = HistoryDay(gaps: [.codex: [base + 1000, base + 2000], .claude: [base + 3000]],
                             skips: [.codex: [base + 2000, base + 9000]])
        let decoded = try HistoryShard.decode(HistoryShard.encode(day, base: base), base: base)
        // Only a recorded gap can be a skip.
        XCTAssertEqual(decoded.skips, [.codex: [base + 2000]])
        XCTAssertEqual(decoded.breaks, [.codex: [base + 1000], .claude: [base + 3000]])
        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: HistoryShard.encode(day, base: base)) as? [String: Any])
        older.removeValue(forKey: "skips")
        let legacy = try HistoryShard.decode(JSONSerialization.data(withJSONObject: older), base: base)
        XCTAssertEqual(legacy.breaks, legacy.gaps)
        // The word that a break was read later can lie in another part of its day.
        var later = HistoryDay()
        later.filled = [.codex: [base + 1000, base + 4000]]
        XCTAssertEqual(try HistoryShard.decode(HistoryShard.encode(later, base: base), base: base), later)
        XCTAssertEqual(HistoryDay.filled([decoded, later]), later.filled)
        XCTAssertEqual(HistoryDay.joinedImports([decoded, later]).filled, later.filled)
    }

    func testAWindowOf31DaysReadAtTheEndOfADayReadsBack() throws {
        let base = 1_800_000_000_000 / HistoryShard.span * HistoryShard.span, key = HistoryKey(secret: Data(repeating: 7, count: 32))
        var day = HistoryDay()
        for (n, at) in [base, base + HistoryShard.span - 1].enumerated() {
            day.quota.append(.init(provider: .codex, scope: key.digest("scope"), window: key.digest("window"), minutes: 44_640,
                                   reset: at + 31 * HistoryShard.span, at: at, used: Double(n)))
        }
        XCTAssertEqual(try HistoryShard.decode(HistoryShard.encode(day, base: base), base: base), day)
    }
    func testMissingInstallationKeyStartsFreshAndStillAllowsClear() throws {
        let files = HistoryMemoryFiles(), base = HistoryStore.day(now.historyMS)
        let a = HistoryStore(files)
        a.open(now: base)
        try a.setRetention(.quarter, now: base)
        a.edit(base) { $0.gaps[.codex] = [base] }; a.flush(now: base)
        let oldKey = files.files.removeValue(forKey: "key-v1.bin")
        let b = HistoryStore(files)
        b.open(now: base + 100)
        XCTAssertFalse(b.status.unsaved); XCTAssertEqual(b.status.since, base + 100)
        XCTAssertEqual(b.status.retention, .quarter)
        XCTAssertNotNil(b.key); XCTAssertNotEqual(files.files["key-v1.bin"], oldKey)
        XCTAssertTrue(b.snapshots(from: base, until: base + 200).isEmpty)
        b.edit(base) { $0.gaps[.codex] = [base + 150] }; b.flush(now: base + 200)
        let c = HistoryStore(files); c.open(now: base + 300)
        XCTAssertEqual(c.snapshots(from: base, until: base + 200).first?.gaps[.codex], [base + 150])
        try c.clear(now: base + 400)
        XCTAssertEqual(Set(files.files.keys), ["manifest.json", "key-v1.bin"])
    }

    func testLazyAnalyticsRejectsObsoleteSnapshots() async throws {
        let files = HistoryMemoryFiles()
        let recorder = HistoryRecorder(storage: files, clock: { [now] in now })
        let source = recorder.bind(.codex, home: home)
        source.submit(batch())
        let q = HistoryQuery(.day, anchor: now)
        let analytics = try await recorder.analytics(q, now: now.addingTimeInterval(12))
        XCTAssertEqual(analytics.dayPage().summary.usage?.tokens.total, 130)
        let snapshot = try await recorder.snapshot(in: interval, calendar: .current, pricingRevision: "a")
        try await recorder.clear()
        do {
            try await recorder.checkEpoch(snapshot.epoch)
            XCTFail("Accepted a snapshot from before Clear")
        } catch is CancellationError {}
        let empty = try await recorder.analytics(q, now: now.addingTimeInterval(12))
        XCTAssertTrue(empty.dayPage().tasks.isEmpty)
    }

    func testReadCacheInvalidatesOnlyEditedDayAndSeparatesQueryContexts() throws {
        let files = HistoryMemoryFiles(), base = HistoryStore.day(now.historyMS), span = HistoryShard.span
        let writer = HistoryStore(files); writer.open(now: base)
        for i in 0..<3 {
            writer.edit(base + i * span) { $0.gaps[.codex] = [base + i * span] }
        }
        writer.flush(now: base + 2 * span)
        let store = HistoryStore(files); store.open(now: base + 2 * span)
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(secondsFromGMT: 0)!
        func read(_ revision: String = "a", _ scopes: [AgentProvider: String] = [:]) -> [HistoryDay] {
            store.records(from: base, until: base + 3 * span, context: .init(calendar: cal, pricingRevision: revision, scopes: scopes))
        }
        XCTAssertEqual(files.shardReads, 0)
        XCTAssertEqual(read().count, 3); XCTAssertEqual(read().count, 3); XCTAssertEqual(files.shardReads, 3)
        store.edit(base + span) { $0.gaps[.claude] = [base + span] }
        XCTAssertEqual(read()[1].gaps[.claude], [base + span])
        XCTAssertEqual(files.shardReads, 4)
        cal.timeZone = TimeZone(secondsFromGMT: 3600)!
        _ = read(); XCTAssertEqual(files.shardReads, 6)
        _ = read("b"); XCTAssertEqual(files.shardReads, 8)
        _ = read("b", [.codex: "other"]); XCTAssertEqual(files.shardReads, 10)
        try store.clear(now: base + 3 * span)
        XCTAssertTrue(read().isEmpty)
    }

    func testUsageWithoutAnAccountCountsTowardTheCurrentOneUnlessItIsAnUnlinkedCodexImport() {
        let store = HistoryStore(HistoryMemoryFiles()), base = HistoryStore.day(now.historyMS)
        store.open(now: base)
        store.edit(base) { day in
            for (provider, host, imported) in [(AgentProvider.claude, String?.none, true), (.claude, "h", false), (.claude, nil, false),
                                               (.codex, nil, true), (.codex, "h", false), (.codex, nil, false)] {
                let id = [provider.rawValue, host ?? "mac", imported ? "imported" : "live"].joined(separator: " ")
                var segment = HistorySegment(id: id, session: id, provider: provider, host: host, start: base, last: base, partial: false)
                for scope in [String?.none, "current", "former"] {
                    var request = HistoryRequest(id: scope ?? "none", at: base, tokens: .init(output: 1), scope: scope)
                    request.imported = imported
                    segment.requests[request.id] = request
                }
                day.segments[id] = segment
            }
        }
        let read = store.records(days: [base], context: .init(calendar: .current, pricingRevision: "a", scopes: [.claude: "current", .codex: "current"]))
        let segments = HistoryDay.joinedSegments(read)
        XCTAssertEqual(segments.count, 6)
        for segment in segments {
            let expected = segment.id == "codex mac imported" ? nil : "current"
            XCTAssertEqual(segment.requests["none"]?.scope, expected, segment.id)
            XCTAssertEqual(segment.requests["current"]?.scope, "current", segment.id)
            XCTAssertEqual(segment.requests["former"]?.scope, String?.none, segment.id)
        }
        // Without a verified account nothing has one, and the stored record keeps what it had.
        let signedOut = store.records(days: [base], context: .init(calendar: .current, pricingRevision: "a", scopes: [:]))
        XCTAssertTrue(signedOut.flatMap { $0.segments.values }.allSatisfy { $0.requests.values.allSatisfy { $0.scope == nil } })
        XCTAssertEqual(Set(store.snapshots(from: base, until: base + 1).flatMap { $0.segments.values }.flatMap { $0.requests.values.map(\.scope) }),
                       [nil, "current", "former"])
    }

    func testSyntheticYearFitsFortyDecimalMegabytes() async throws {
        // 52 weeks of usage spread over 365 UTC days, four quota series and
        // first/last readings in every quarter-hour. Include the manifest and key.
        let files = HistoryMemoryFiles(), store = HistoryStore(files)
        let first = HistoryStore.day(now.historyMS)
        store.open(now: first)
        let key = try XCTUnwrap(store.key)
        func scope(_ provider: AgentProvider) -> String {
            key.digest("quota", provider.rawValue, home.standardizedFileURL.path, "demo")
        }
        let claudeScope = scope(.claude), codexScope = scope(.codex)
        var bytes = files.files.values.reduce(0) { $0 + $1.count }, requests = 0
        func id(_ value: Int) -> String {
            var a = UInt64(value).bigEndian, b = UInt64(value &* 1_000_003).bigEndian
            return String((Data(bytes: &a, count: 8) + Data(bytes: &b, count: 8)).base64EncodedString().prefix(22))
        }
        for d in 0..<365 {
            let base = first + d * HistoryShard.span
            let offset = d * 100000
            var day = HistoryDay()
            let count = 427 + (d < 145 ? 1 : 0)
            for i in 0..<count {
                let at = base + i * 180_000, segment = id(offset + 10_000 + i / 20), rid = id(offset + 20_000 + i), tool = id(offset + 30_000 + i)
                let model = i.isMultiple(of: 2) ? "claude-opus-5-5" : "claude-haiku-5-5"
                if day.segments[segment] == nil {
                    day.segments[segment] = HistorySegment(id: segment, session: id(offset + 40_000 + i), provider: .claude,
                        project: "sample-project", model: model, start: at, last: at + 3_500_000, partial: false,
                        marks: [.init(at: at, state: .running), .init(at: at + 3_500_000, state: .completed)])
                }
                let tokens = HistoryTokens(input: 1543, read: 102456, write: 4560, write5m: 0, write1h: 4560, output: 1450)
                day.segments[segment]?.requests[rid] = HistoryRequest(id: rid, at: at + 21000, model: model, tokens: tokens,
                    speed: .standard, start: at, end: at + 20999, ttft: 2010, timing: .reported, firstOutput: .reported,
                    context: 110009, capacity: 200000, scope: claudeScope)
                day.segments[segment]?.tools[tool] = .init(id: tool, name: "Read", start: at + 22000, end: at + 26000, mode: .foreground)
                requests += 1
            }
            for w in 0..<4 {
                for q in 0..<96 {
                    for t in [0, 840_000] {
                        let at = base + q * 900_000 + t
                        let reset = w == 1 ? (at / 18_000_000 + 1) * 18_000_000 : base + (7 - d % 7) * HistoryShard.span
                        let used = w == 1 ? Double(at / 900_000 % 20) : Double(d % 7 * 13 + q / 8)
                        day.quota.append(.init(provider: w == 0 ? .codex : .claude, scope: w == 0 ? codexScope : claudeScope,
                            window: id(100 + w), minutes: w == 1 ? 300 : 10080, reset: reset, at: at, used: used, serviceWide: w != 3))
                    }
                }
            }
            let encoded = try HistoryShard.encode(day, base: base)
            if d == 0 { XCTAssertEqual(try HistoryShard.decode(encoded, base: base), day) }
            files.files["\(store.generation)-\(base)-0.json"] = encoded
            bytes += encoded.count
        }
        print("History synthetic year bytes \(bytes)")
        XCTAssertEqual(requests, 156000); XCTAssertLessThanOrEqual(bytes, 40_000_000)
        let clock = (first + 365 * HistoryShard.span - 1).historyDate
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        for period in [HistoryPeriod.week, .month, .day] {
            let reader = HistoryRecorder(storage: files, clock: { clock })
            for p in [AgentProvider.codex, .claude] {
                reader.bind(p, home: home).quota(.init(buckets: [], capturedAt: clock, accountScope: "demo", resetCredits: nil))
            }
            _ = await reader.status()
            for pass in ["cold", "warm"] {
                let start = DispatchTime.now().uptimeNanoseconds
                let data = try await reader.analytics(.init(period, anchor: clock), now: clock, calendar: cal)
                if period == .day {
                    let day = data.dayPage()
                    XCTAssertEqual(day.summary.quota.count, 3)
                    let id = try XCTUnwrap(day.tasks.first?.id)
                    let taskStart = DispatchTime.now().uptimeNanoseconds
                    print("open time day \(pass) \(Double(taskStart - start) / 1e6) ms")
                    XCTAssertNotNil(data.taskPage(id))
                    print("open time task after Day \(pass) \(Double(DispatchTime.now().uptimeNanoseconds - taskStart) / 1e6) ms")
                    continue
                } else {
                    XCTAssertNotNil(data.periodPage().summary.usage)
                }
                print("open time \(period) \(pass) \(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) ms")
            }
        }
    }
}

extension HistoryStoreTests {
    func testV2DelegationUpgradesWithoutInventingTaskEvidenceOrChangingPrice() throws {
        let key = HistoryKey(secret: Data(repeating: 42, count: 32))
        let base = HistoryStore.day(now.historyMS)
        let id = key.digest("segment", "t"), request = key.digest("request", "r")
        let session = key.digest("session", "s")
        let r = HistoryRequest(id: request, at: now.historyMS, model: "gpt-6.3-astra",
            tokens: .init(input: 80, read: 10, write: 0, output: 40),
            start: now.historyMS - 2000, end: now.historyMS, timing: .observed,
            context: 130, capacity: 400000, scope: key.digest("quota", "scope"), origin: .delegated)
        var s = HistorySegment(id: id, session: session, provider: .codex, start: now.historyMS - 5000,
            last: now.historyMS, partial: false, requests: [request: r], origin: .delegated)
        let v3 = try HistoryShard.encode(.init(segments: [id: s]), base: base)
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: v3) as? [String: Any])
        XCTAssertEqual(wire["version"] as? Int, 3)
        let row = try XCTUnwrap(Data(base64Encoded: wire["segments"] as! String))
        for index in [row.count - 1, row.count - 2] {
            var bad = row
            bad[index] = 8
            wire["segments"] = bad.base64EncodedString()
            XCTAssertThrowsError(try HistoryShard.decode(JSONSerialization.data(withJSONObject: wire), base: base))
        }
        wire["segments"] = row.base64EncodedString()
        wire["version"] = 2
        XCTAssertThrowsError(try HistoryShard.decode(JSONSerialization.data(withJSONObject: wire), base: base))
        var old = row.dropLast(2)
        old[0] = 14
        wire["segments"] = old.base64EncodedString()
        let legacy = try HistoryShard.decode(JSONSerialization.data(withJSONObject: wire), base: base)
        wire["version"] = 1
        XCTAssertThrowsError(try HistoryShard.decode(JSONSerialization.data(withJSONObject: wire), base: base))
        let upgraded = try HistoryShard.encode(legacy, base: base)
        let restored = try HistoryShard.decode(upgraded, base: base)
        s.partial = true
        XCTAssertEqual(restored.segments[id], s)
        let pricing = try HistoryPricing.bundled()
        XCTAssertEqual(pricing.weight(r, provider: .codex).incomplete, 0)
        let a = HistoryAnalytics(days: [legacy, restored], query: .init(.day, anchor: now),
                                 now: now.addingTimeInterval(1), pricing: pricing)
        let task = try XCTUnwrap(a.taskPage(session))
        XCTAssertEqual(task.task.origin, .delegated); XCTAssertEqual(task.task.transport, .local)
        XCTAssertEqual(task.task.result, .unconfirmed); XCTAssertTrue(task.task.usage.partial)
        XCTAssertTrue(task.messages.isEmpty); XCTAssertTrue(task.tools.isEmpty)
        XCTAssertEqual(task.task.usage.runningMS, 0); XCTAssertEqual(task.split.total, 0)
        XCTAssertEqual(task.task.usage.tokens.total, 130); XCTAssertEqual(task.count, 1)
        XCTAssertEqual(task.requests.first?.rate, 20); XCTAssertEqual(task.requests.first?.context, 130)
        XCTAssertEqual(task.requests.first?.partial, false)
        s.transport = .ssh; s.host = key.digest("host", "fixture")
        let bytes = try HistoryShard.encode(.init(segments: [id: s]), base: base)
        XCTAssertEqual(try HistoryShard.decode(bytes, base: base).segments[id], s)
    }
}

extension HistoryRecorder {
    /// What a store has within a day of `epoch`, in seconds after it and
    /// without the ids that depend on where it was recorded.
    func story(from epoch: Date) async -> [String] {
        func second(_ at: Int?) -> Int { at.map { ($0 - epoch.historyMS) / 1000 } ?? -1 }
        let days = await records(in: .init(start: epoch.addingTimeInterval(-86_400), end: epoch.addingTimeInterval(86_400)))
        return HistoryDay.joinedSegments(days).sorted { ($0.start, $0.last) < ($1.start, $1.last) }.map { segment in
            let marks = segment.marks.map { "\($0.state)@\(second($0.at))" }.joined(separator: " ")
            let requests = segment.requests.values.sorted { $0.at < $1.at }.map { request in
                "\(request.model ?? "-") \(second(request.start))-\(second(request.at)) " +
                    "\(request.tokens.input ?? -1)/\(request.tokens.read ?? -1)/\(request.tokens.output ?? -1)" +
                    (request.ttft.map { " ttft \($0)" } ?? "") + (request.creditMicros.map { " credits \($0)" } ?? "")
            }
            let tools = segment.tools.values.sorted { ($0.start ?? 0) < ($1.start ?? 0) }.map { "\($0.name ?? "-") \(second($0.start))-\(second($0.end))" }
            return ([segment.project ?? "-", segment.continuation ? "goes on" : "new", segment.partial ? "partial" : "whole", marks] + requests + tools)
                .joined(separator: " | ")
        }
    }
}

extension RemoteHistoryConnection {
    func ticket(_ reader: RemoteHistoryReader = .codex, root: String = "SENTINEL-root") async throws -> RemoteHistoryTicket {
        let ticket = await attach(reader, root: root, version: 1)
        return try XCTUnwrap(ticket)
    }
}

extension HistoryStoreTests {
    private var thread: String { "019a0000-0000-7000-8000-000000000001" }
    private func target(_ alias: String, route: String? = nil) -> RemoteActivityTarget {
        var target = RemoteActivityTarget(id: "remote-ssh-discovered:" + alias, name: "SENTINEL user@address",
                                          alias: alias, home: "/SENTINEL-home")
        target.historyRoute = route
        return target
    }
    private func row(_ offset: Int, _ fact: HistoryObservation.Fact, child: Bool = false) -> HistoryObservation {
        .init(thread: child ? "019a0000-0000-7000-8000-000000000002" : thread, turn: "turn",
              parent: child ? thread : nil, project: "fixture", model: "gpt-6.3-astra",
              started: now.historyMS, continuation: false, at: now.historyMS + offset, fact: fact)
    }
    private func usage(_ offset: Int, _ id: String, at: Int? = nil, timingOnly: Bool = false) -> HistoryObservation {
        let tokens = timingOnly ? HistoryTokens(output: 2) : .init(input: 10, read: 0, write: 0, output: 2)
        return row(offset, .request(.init(id: id, at: now.historyMS + (at ?? offset), tokens: tokens,
            start: now.historyMS + offset - 1, end: now.historyMS + offset, timing: .reported, scope: "untrusted")))
    }
    private func quota(_ provider: AgentProvider = .codex, _ account: String, _ seconds: Double) -> QuotaSnapshot {
        let window = QuotaWindow(id: "codex/primary", usedPercent: 10, durationMinutes: 10080,
                                 resetsAt: now.addingTimeInterval(30_000))
        return .init(buckets: [.init(id: provider.rawValue, name: "fixture", plan: nil, windows: [window], credits: nil)],
                     capturedAt: now.addingTimeInterval(seconds), accountScope: account, resetCredits: nil)
    }

    func testRemoteSessionsSeparateMachinesRootsAndProvidersButShareReadersAndParents() async throws {
        let files = HistoryMemoryFiles(), recorder = HistoryRecorder(storage: files, clock: { [now] in now })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex, .claude])
        var a = target("SENTINEL-a", route: "SENTINEL-route")
        a.sameMachineIDs = [target("SENTINEL-alias").id]
        let first = factory.connect(a, id: UUID())
        let direct = try await first.ticket()
        let alias = factory.connect(target("SENTINEL-alias"), id: UUID())
        let runner = try await alias.ticket(.delegation)
        let second = try await factory.connect(target("SENTINEL-b"), id: UUID()).ticket()
        let claude = try await alias.ticket(.claude)
        XCTAssertEqual(direct.host, runner.host)
        XCTAssertEqual(claude.host, runner.host)
        XCTAssertNotEqual(direct.host, second.host)
        XCTAssertEqual(recorder.queue.sync { recorder.store.live }, [:])
        let local = recorder.bind(.codex, home: home)
        let batch = HistoryBatch(rows: [row(0, .state(.running)), usage(10, "r"), row(20, .state(.completed)),
                                        row(1, .state(.running), child: true), row(15, .state(.completed), child: true)])
        local.submit(batch); direct.submit(batch); second.submit(batch); claude.submit(batch)
        runner.submit(batch)
        let changed = try await first.ticket(root: "SENTINEL-replaced")
        XCTAssertFalse(direct.isCurrent)
        XCTAssertTrue(runner.isCurrent)
        direct.submit(.init(rows: [usage(30, "stale")]))
        changed.submit(batch)
        await recorder.flush()
        let key = try XCTUnwrap(recorder.queue.sync { recorder.store.key })
        let names = await recorder.remoteDisplayNames()
        XCTAssertEqual(names[second.host], "SENTINEL-b")
        let read = HistoryRecorder(storage: files, clock: { [now] in now })
        let days = await read.records(in: interval)
        let segments = HistoryDay.joinedSegments(days)
        XCTAssertEqual(segments.count, 10)
        XCTAssertEqual(Set(segments.map(\.session)).count, 10)
        let roots = segments.filter { $0.parent == nil }
        XCTAssertEqual(roots.count, 5)
        XCTAssertEqual(roots.first { $0.host == nil }?.session, key.session(.codex, home: home, thread: thread))
        XCTAssertEqual(roots.filter { $0.host == direct.host && $0.provider == .codex }.count, 2)
        for root in roots {
            XCTAssertEqual(root.requests.count, 1)
            XCTAssertEqual(root.transport, root.host == nil ? .local : .ssh)
            let child = try XCTUnwrap(segments.first { $0.parent == root.session })
            XCTAssertEqual(child.origin, root.origin)
            XCTAssertEqual(child.host, root.host)
        }
        XCTAssertEqual(roots.filter { $0.origin == .delegated }.count, 1)
        let reopened = await read.remoteDisplayNames()
        XCTAssertTrue(reopened.isEmpty)
        XCTAssertTrue(files.files.values.allSatisfy { $0.range(of: Data("SENTINEL".utf8)) == nil })
    }

    func testRemoteLabelBoundsRepointAndProfileIdentity() async throws {
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [now] in now })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex])
        let original = try await factory.connect(target("one", route: "a"), id: UUID()).ticket()
        let repointed = try await factory.connect(target("one", route: "b"), id: UUID()).ticket()
        let fallback = try await factory.connect(target("one"), id: UUID()).ticket()
        XCTAssertNotEqual(original.host, repointed.host)
        // Without a known route the alias stands for the machine it reached last.
        XCTAssertEqual(fallback.host, repointed.host)
        let wsl = RemoteActivityTarget(id: "wsl:one", name: "/unsafe", alias: "192.0.2.1", home: "")
        let profile = try await factory.connect(wsl, id: UUID()).ticket()
        XCTAssertNotEqual(profile.host, fallback.host)
        profile.submit(.init(rows: [usage(1, "w")]))
        let days = await recorder.records(in: interval)
        XCTAssertEqual(days.first?.segments.values.first?.transport, .wsl)
        let names = await recorder.remoteDisplayNames()
        XCTAssertEqual(names[profile.host], "WSL")
        for i in 0..<70 {
            let c = factory.connect(.init(id: "fixture-\(i)", name: String(repeating: "x", count: 80),
                                          alias: "unsafe\n", home: ""), id: UUID())
            _ = try await c.ticket()
            c.close()
        }
        let bounded = await recorder.remoteDisplayNames()
        XCTAssertEqual(bounded.count, 64)
        XCTAssertTrue(bounded.values.allSatisfy { ["one", "SSH", "WSL"].contains($0) })
    }

    func testWSLHistoryUsesTheDistributionAcrossReconnectsAndKeepsSSHNamesPrivate() async throws {
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [now] in now })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex])
        let alias = "wsl-codex-" + String(repeating: "a", count: 32)
        for (name, expected) in [("WSL · /unsafe", "WSL"), ("WSL · Ubuntu", "Ubuntu"), ("WSL · Ubuntu-22.04", "Ubuntu-22.04")] {
            let target = RemoteActivityTarget(id: "wsl:one", name: name, alias: alias, home: "")
            let profile = try await factory.connect(target, id: UUID()).ticket()
            if expected == "WSL" { profile.submit(.init(rows: [usage(1, "w")])) }
            let days = await recorder.records(in: interval)
            let host = try XCTUnwrap(days.first?.segments.values.first?.host)
            let names = await recorder.remoteDisplayNames()
            XCTAssertEqual(names[host], expected)
            XCTAssertEqual(HistoryMachineNames(names).name(host, transport: .wsl), expected)
        }
        XCTAssertEqual(HistoryMachineNames(["old": alias]).name("old", transport: .wsl), "WSL")
        let ssh = RemoteActivityTarget(id: "ssh:one", name: "host.example.com", alias: "192.0.2.1", home: "")
        let ticket = try await factory.connect(ssh, id: UUID()).ticket()
        let names = await recorder.remoteDisplayNames()
        XCTAssertEqual(names[ticket.host], "SSH")
        XCTAssertEqual(HistoryMachineNames(["ssh": "Ubuntu-22.04"]).name("ssh", transport: .ssh), "SSH")
    }

    func testRemoteReconnectClearAndResetRevokeQueuedCallbacks() async throws {
        let clock = HookTestClock()
        let recorder = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [now] in now.addingTimeInterval(clock.now) })
        let factory = RemoteHistoryFactory(recorder: recorder, providers: [.codex])
        let first = factory.connect(target("a"), id: UUID())
        let old = await first.attach(.codex, root: "root", version: 0)
        XCTAssertNil(old)
        let ticket = try await first.ticket()
        ticket.submit(.init(rows: [row(0, .state(.running)), usage(100, "accepted")]))
        await recorder.flush()
        clock.advance(1)
        let reconnect = factory.connect(target("a"), id: UUID())
        let replacement = try await reconnect.ticket()
        XCTAssertFalse(ticket.isCurrent)
        XCTAssertEqual(replacement.since, now.historyMS + 1000)
        ticket.submit(.init(rows: [usage(2000, "obsolete")]))
        first.close()
        // The first connection covers what the second finds stamped before it.
        replacement.submit(.init(rows: [usage(-1, "uncovered"), usage(999, "early"), usage(1100, "prior", at: 999),
            row(1000, .state(.running)), usage(1200, "current"), usage(301001, "ahead"), usage(1500, "future", at: 301001)]))
        let before = await recorder.records(in: interval)
        let segment = try XCTUnwrap(HistoryDay.joinedSegments(before).first)
        XCTAssertEqual(segment.requests.values.map(\.at).sorted(), [100, 999, 999, 1200].map { now.historyMS + $0 })
        XCTAssertEqual(segment.marks.map(\.state), [.running, .gap, .running])
        XCTAssertTrue(segment.incomplete)
        XCTAssertTrue(before.allSatisfy { $0.gaps.isEmpty })
        replacement.submit(.init(gaps: [now.historyMS + 1300]))
        await recorder.flush()
        XCTAssertFalse(replacement.isCurrent)
        let attached = try await reconnect.ticket()
        clock.advance(2)
        try await recorder.clear()
        XCTAssertFalse(attached.isCurrent)
        attached.submit(.init(rows: [usage(4000, "cleared")]))
        let fresh = try await reconnect.ticket()
        fresh.submit(.init(rows: [usage(2999, "pre-clear"), usage(3100, "fresh")]))
        factory.update(providers: [])
        fresh.submit(.init(rows: [usage(3200, "disabled")]))
        let disabled = await reconnect.attach(.codex, root: "root", version: 1)
        XCTAssertNil(disabled)
        let after = await recorder.records(in: interval)
        XCTAssertEqual(HistoryDay.joinedSegments(after).flatMap { $0.requests.values }.map(\.at), [now.historyMS + 3100])
        XCTAssertTrue(recorder.queue.sync { recorder.store.live.isEmpty })
    }

    func testRemoteReaderHandoffDoesNotLoseATurnOrBridgeQuotaCoverage() async throws {
        let clock = HookTestClock()
        let r = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [now] in now.addingTimeInterval(clock.now) })
        let local = r.bind(.codex, home: home)
        local.quota(quota(.codex, "a", 0))
        let factory = RemoteHistoryFactory(recorder: r, providers: [.codex, .claude])
        let a = factory.connect(target("a"), id: UUID()), b = factory.connect(target("a"), id: UUID())
        let direct = try await a.ticket(), runner = try await b.ticket(.delegation)
        let begin = HistoryBatch(rows: [row(0, .state(.running)), usage(100, "same")])
        direct.submit(begin); runner.submit(begin)
        clock.advance(1)
        a.close()
        runner.submit(.init(rows: [row(2000, .state(.completed))]))
        local.quota(quota(.codex, "a", 2))
        b.close()
        let days = await r.records(in: interval)
        let turn = try XCTUnwrap(HistoryDay.joinedSegments(days).first)
        XCTAssertEqual(turn.requests.count, 1)
        XCTAssertEqual(turn.marks.map(\.state), [.running, .completed])
        XCTAssertEqual(days.flatMap { $0.gaps[.codex] ?? [] }, [now.historyMS])
        XCTAssertEqual(days.flatMap(\.quota).map(\.gap), [true, true])
    }

    func testRemoteRetentionCannotResurrectPrunedDayOrPersistInvalidNestedTimes() async throws {
        let clock = HookTestClock()
        let r = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [now] in now.addingTimeInterval(clock.now) })
        let factory = RemoteHistoryFactory(recorder: r, providers: [.codex])
        let ticket = try await factory.connect(target("a"), id: UUID()).ticket()
        ticket.submit(.init(rows: [usage(1, "one"), row(2, .tool(.init(id: "bad", start: Int.min))),
            row(3, .compact(.init(at: Int.max, trigger: .automatic)))]))
        let first = await r.records(in: interval)
        let s = try XCTUnwrap(HistoryDay.joinedSegments(first).first)
        XCTAssertTrue(s.tools.isEmpty && s.compactions.isEmpty)
        clock.advance(31 * 86400)
        try await r.setRetention(.month)
        ticket.submit(.init(rows: [usage(10, "expired"), usage(31 * HistoryShard.span, "recent")]))
        let old = await r.records(in: interval)
        XCTAssertTrue(old.isEmpty)
        let recent = await r.records(in: DateInterval(start: now.addingTimeInterval(clock.now), duration: 60))
        XCTAssertEqual(HistoryDay.joinedSegments(recent).first?.requests.count, 1)
    }

    /// The user's own SSH tasks use the quota this Mac shows, so they count
    /// like local ones, whatever account the host's records name.
    func testRemoteUsageCountsTowardTheAccountVerifiedOnThisMac() async throws {
        let clock = HookTestClock()
        let r = HistoryRecorder(storage: HistoryMemoryFiles(), clock: { [now] in now.addingTimeInterval(clock.now) })
        let source = r.bind(.codex, home: home)
        let factory = RemoteHistoryFactory(recorder: r, providers: [.codex])
        let host = try await factory.connect(target("a"), id: UUID()).ticket()
        func accounts() async throws -> (host: [Int: String], mac: String?, quota: [HistoryQuota]) {
            let days = await r.records(in: interval), segments = HistoryDay.joinedSegments(days)
            let remote = try XCTUnwrap(segments.first { $0.host != nil })
            return (Dictionary(uniqueKeysWithValues: remote.requests.values.map { ($0.at - now.historyMS, $0.scope ?? "none") }),
                    segments.first { $0.host == nil }?.requests.values.first?.scope, days.flatMap(\.quota))
        }
        host.submit(.init(rows: [usage(1000, "before-any-reading")]))
        let unknown = try await accounts()
        XCTAssertEqual(unknown.host, [1000: "none"])
        source.quota(quota(.codex, "a", 2))
        host.submit(.init(rows: [usage(3000, "first"), row(3100, .rollout(window: "codex/primary", minutes: 10080,
            reset: now.historyMS + 30_000_000, used: 20))]))
        source.submit(.init(rows: [usage(3000, "local")]))
        let first = try await accounts(), a = try XCTUnwrap(first.mac)
        XCTAssertEqual(first.host, [1000: a, 3000: a])
        XCTAssertEqual(first.quota.map(\.used), [10], "A host's own limits are not this Mac's reading")
        // No reading for over ten minutes leaves the account unverified.
        clock.advance(620)
        host.submit(.init(rows: [usage(615_000, "outage")]))
        source.quota(quota(.codex, "b", 616))
        host.submit(.init(rows: [usage(617_000, "second"), usage(618_000, "first", timingOnly: true)]))
        let switched = try await accounts()
        let b = try XCTUnwrap(switched.host[617_000])
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(switched.quota.map(\.scope), [b])
        XCTAssertEqual(switched.host, [1000: b, 3000: "none", 615_000: b, 617_000: b], "Usage of another account never counts")
        source.quota(quota(.codex, "a", 619))
        let back = try await accounts()
        XCTAssertEqual(back.host, [1000: a, 3000: a, 615_000: a, 617_000: "none"])
    }
}
