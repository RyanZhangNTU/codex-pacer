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

    func testRecoveryRetentionAndNewerEnvelope() throws {
        let files = HistoryMemoryFiles()
        let store = HistoryStore(files), base = HistoryStore.day(now.historyMS)
        store.open(now: base)
        store.edit(base) { $0.gaps[.codex] = [base] }; store.flush(now: base)
        let path = try XCTUnwrap(files.files.keys.first { $0.contains("-0.json") })
        files.files["manifest.json"] = nil
        let rebuilt = HistoryStore(files); rebuilt.open(now: base)
        XCTAssertEqual(rebuilt.snapshots(from: base, until: base + 1).count, 1)
        files.files[path] = Data("broken".utf8)
        XCTAssertTrue(rebuilt.snapshots(from: base, until: base + 1).isEmpty)
        XCTAssertEqual(rebuilt.status.damaged, 1)
        rebuilt.edit(base) { $0.gaps[.claude] = [base] }; rebuilt.flush(now: base)
        XCTAssertEqual(files.files[path], Data("broken".utf8))
        try rebuilt.setRetention(.month, now: base + 30 * HistoryShard.span)
        XCTAssertFalse(files.files.keys.contains(path))
        let future = Data(#"{"version":42}"#.utf8)
        files.files[path] = future
        let next = HistoryStore(files); next.open(now: base)
        next.edit(base) { $0.gaps[.codex] = [base] }; next.flush(now: base)
        XCTAssertTrue(next.status.newer); XCTAssertEqual(files.files[path], future)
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
        let reader = HistoryStore(files); reader.open(now: next)
        let days = reader.snapshots(from: base, until: next + 2000)
        XCTAssertEqual(days.first?.gaps[.claude], [base])
        let rows = HistoryDay.joinedSegments(days)
        XCTAssertEqual(rows.count, 1)
        let combined = try XCTUnwrap(rows.first?.tools[tool])
        XCTAssertEqual(combined.start, next - 1000); XCTAssertEqual(combined.end, next + 1000)
        XCTAssertEqual(combined.name, "Bash")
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
        segment.creditMicros = 1_250_000
        data = try HistoryShard.encode(.init(segments: [id: segment]), base: base)
        XCTAssertEqual(try HistoryShard.decode(data, base: base).segments[id], segment)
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
        func read(_ revision: String = "a", _ scopes: Set<String> = []) -> [HistoryDay] {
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
        _ = read("b", ["other"]); XCTAssertEqual(files.shardReads, 10)
        try store.clear(now: base + 3 * span)
        XCTAssertTrue(read().isEmpty)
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
        XCTAssertEqual(task.requests.first?.throughput, 20); XCTAssertEqual(task.requests.first?.context, 130)
        XCTAssertEqual(task.requests.first?.partial, false)
        s.transport = .ssh; s.host = key.digest("host", "fixture")
        let bytes = try HistoryShard.encode(.init(segments: [id: s]), base: base)
        XCTAssertEqual(try HistoryShard.decode(bytes, base: base).segments[id], s)
    }
}
