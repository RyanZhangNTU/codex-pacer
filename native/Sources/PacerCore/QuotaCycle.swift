import Foundation
import CryptoKit

public struct QuotaPoint: Codable, Equatable, Sendable, Identifiable {
    public let timestamp: Date
    public let remaining: Double
    public var id: Date { timestamp }
}

public struct QuotaCycle: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let bucketName: String?
    public let startedAt: Date
    public let resetsAt: Date
    public var points: [QuotaPoint]

    public func displayPoints(limit: Int = 240) -> [QuotaPoint] {
        guard points.count > limit, limit > 1 else { return points }
        // Preserve endpoints; the persisted readings themselves are not interpolated.
        return (0..<limit).map { points[Int(Double($0) * Double(points.count - 1) / Double(limit - 1))] }
    }
}

/// Only the current seven-day cycle for each bucket is retained.
public struct QuotaCycleHistory: Codable, Equatable, Sendable {
    public static let sampleInterval: TimeInterval = 5 * 60
    public static let maximumPoints = 2018
    public private(set) var cycles: [QuotaCycle] = []
    public private(set) var accountScope: String?
    public private(set) var lastCapturedAt: Date?
    public private(set) var knownRingWindows: [CompactRingWindow]?
    private static let retention: TimeInterval = 7 * 86400

    /// Derived from one history value, outside its Codable and equality state.
    /// Decoded histories may still contain empty cycles or unsorted points.
    package struct PruningSchedule: Sendable {
        fileprivate let reset: Date?
        fileprivate let point: Date?
        fileprivate let hasEmptyCycle: Bool

        package func isDue(at now: Date) -> Bool {
            if hasEmptyCycle || reset.map({ $0 <= now }) == true { return true }
            // Use prune's subtraction and strict boundary even at fractional dates.
            return point.map { $0 < now.addingTimeInterval(-QuotaCycleHistory.retention) } ?? false
        }
    }
    package var pruningSchedule: PruningSchedule {
        PruningSchedule(reset: cycles.lazy.map(\.resetsAt).min(),
            point: cycles.lazy.flatMap(\.points).map(\.timestamp).min(),
            hasEmptyCycle: cycles.contains { $0.points.isEmpty })
    }

    public init() {}
    public mutating func prune(at now: Date) {
        let oldest = now.addingTimeInterval(-Self.retention)
        for index in cycles.indices { cycles[index].points.removeAll { $0.timestamp < oldest } }
        cycles.removeAll { $0.resetsAt <= now || $0.points.isEmpty }
    }

    /// Keep the first actual reading and the latest reading in each five-minute
    /// interval. This also bounds fine-grained caches written by older versions.
    public mutating func compact() {
        for index in cycles.indices {
            let cycle = cycles[index]
            var points: [QuotaPoint] = []
            for point in cycle.points.sorted(by: { $0.timestamp < $1.timestamp }) {
                Self.append(point, to: &points, origin: cycle.startedAt)
            }
            cycles[index].points = points
        }
    }

    private static func append(_ point: QuotaPoint, to points: inout [QuotaPoint], origin: Date) {
        if let last = points.last, last.timestamp == point.timestamp {
            points[points.count - 1] = point
        } else if points.count > 1, let last = points.last,
                  floor(last.timestamp.timeIntervalSince(origin) / sampleInterval) ==
                  floor(point.timestamp.timeIntervalSince(origin) / sampleInterval) {
            points[points.count - 1] = point
        } else { points.append(point) }
        if points.count > maximumPoints {
            points = [points[0]] + Array(points.suffix(maximumPoints - 1))
        }
    }

    public mutating func record(_ snapshot: QuotaSnapshot, preservingMissingSeries: Bool = false) {
        guard let scope = snapshot.accountScope else { return }
        if scope != accountScope { cycles.removeAll(); knownRingWindows = nil; lastCapturedAt = nil; accountScope = scope }
        guard snapshot.capturedAt >= (lastCapturedAt ?? .distantPast) else { return }
        let reported = CompactRingWindow.reported(snapshot).map(\.0)
        let previous = (knownRingWindows ?? []).filter { old in
            !reported.contains { $0.bucket == old.bucket && $0.measure == old.measure }
        }
        knownRingWindows = reported + previous
        lastCapturedAt = snapshot.capturedAt
        prune(at: snapshot.capturedAt)
        let oldest = snapshot.capturedAt.addingTimeInterval(-Self.retention)
        let weekly = snapshot.buckets.flatMap { bucket in
            bucket.windows.filter { $0.durationMinutes == 10080 }.map { (bucket, $0) }
        }
        let ids = Set(weekly.map { $0.1.id })
        cycles.removeAll { (!preservingMissingSeries && !ids.contains($0.id)) || $0.resetsAt <= oldest }
        for (bucket, window) in weekly {
            guard let reset = window.resetsAt, reset > snapshot.capturedAt,
                  let remaining = window.remainingPercent else { continue }
            let start = reset.addingTimeInterval(-Self.retention)
            let existing = cycles.firstIndex { $0.id == window.id }
            // Deadline changes identify a new window, including an early manual reset.
            // Small server timestamp corrections do not repeatedly erase a curve.
            let earlyReset = existing.map { index in
                reset > cycles[index].resetsAt && remaining >= (cycles[index].points.last?.remaining ?? remaining) + 5
            } ?? false
            if let index = existing, !earlyReset, abs(cycles[index].resetsAt.timeIntervalSince(reset)) <= 60 {
                let earliest = max(cycles[index].startedAt, oldest)
                cycles[index].points.removeAll { $0.timestamp < earliest }
                let point = QuotaPoint(timestamp: snapshot.capturedAt, remaining: remaining)
                let origin = cycles[index].startedAt
                Self.append(point, to: &cycles[index].points, origin: origin)
            } else {
                if let existing { cycles.remove(at: existing) }
                cycles.append(QuotaCycle(id: window.id, bucketName: bucket.name, startedAt: start,
                    resetsAt: reset, points: [QuotaPoint(timestamp: snapshot.capturedAt, remaining: remaining)]))
            }
        }
    }

    public func currentCycle(for window: QuotaWindow?, at now: Date) -> QuotaCycle? {
        guard let window, window.durationMinutes == 10080, let reset = window.resetsAt else { return nil }
        return cycles.first { $0.id == window.id && abs($0.resetsAt.timeIntervalSince(reset)) <= 60 &&
            now.timeIntervalSince($0.startedAt) <= Self.retention && !$0.points.isEmpty }
    }
}

public actor QuotaHistoryStore {
    private let cache: QuotaCycleCache
    private struct Pending {
        let home: URL
        let snapshot: QuotaSnapshot
        let history: QuotaCycleHistory
        var requiresAccount = false
    }
    private var pending: Pending?
    private var lastWritten: Pending?
    private var lastWriteAt: Date?
    private var scheduledFlush: Task<Void, Never>?
    public static let saveInterval: TimeInterval = 30 * 60
    public init(directory: URL, files: (any PlatformFileSystem)? = nil) { cache = QuotaCycleCache(directory: directory, files: files) }
    deinit { scheduledFlush?.cancel() }
    public func restore(home: URL, accountScope: String, now: Date = Date()) -> (QuotaSnapshot, QuotaCycleHistory)? {
        cache.load(home: home, accountScope: accountScope, now: now)
    }
    /// The newest saved reading for a source that cannot name its account
    /// right now, such as a local app that is not running.
    public func restoreLatest(home: URL, now: Date = Date()) -> (QuotaSnapshot, QuotaCycleHistory)? {
        if pending?.home.standardizedFileURL == home.standardizedFileURL, pending?.requiresAccount == true { return nil }
        return cache.loadLatest(home: home, now: now)
    }
    /// Commit the latest curve on sign-out. Only an identified account may restore it afterwards.
    func requireAccountForRestore(home: URL, now: Date) -> Bool {
        if pending?.home.standardizedFileURL == home.standardizedFileURL {
            pending?.requiresAccount = true
            return flush(at: now)
        }
        do {
            try cache.requireAccountForRestore(home: home)
            if lastWritten?.home.standardizedFileURL == home.standardizedFileURL { lastWritten = nil }
            return true
        } catch { return false }
    }
    public func save(home: URL, snapshot: QuotaSnapshot, history: QuotaCycleHistory,
                     now: Date = Date()) -> Bool {
        guard snapshot.accountScope != nil else { return true }
        let next = Pending(home: home, snapshot: snapshot, history: history)
        if let pending, !sameContext(pending, next), !flush(at: now) { return false }
        if let pending, sameContext(pending, next), snapshot.capturedAt < pending.snapshot.capturedAt { return true }
        pending = next
        if (lastWritten.map({ !sameContext($0, next) }) ?? true) ||
           now.timeIntervalSince(lastWriteAt ?? .distantPast) >= Self.saveInterval {
            return flush(at: now)
        }
        if scheduledFlush == nil {
            let delay = max(0, Self.saveInterval - now.timeIntervalSince(lastWriteAt ?? .distantPast))
            scheduledFlush = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                catch { return }
                guard !Task.isCancelled else { return }
                _ = await self?.flush()
            }
        }
        return true
    }
    @discardableResult
    public func flush(at now: Date = Date()) -> Bool {
        scheduledFlush?.cancel(); scheduledFlush = nil
        guard let value = pending else { return true }
        do {
            try cache.save(home: value.home, snapshot: value.snapshot, history: value.history, requiresAccount: value.requiresAccount)
            lastWritten = value.requiresAccount ? nil : value; lastWriteAt = now; pending = nil
            return true
        } catch { return false }
    }
    private func sameContext(_ a: Pending, _ b: Pending) -> Bool {
        a.home.standardizedFileURL == b.home.standardizedFileURL &&
        a.snapshot.accountScope == b.snapshot.accountScope &&
        a.history.cycles.map { $0.id } == b.history.cycles.map { $0.id } &&
        a.history.cycles.map { $0.startedAt } == b.history.cycles.map { $0.startedAt }
    }
}

/// One private file per Codex home. It contains quota readings, not session history.
public struct QuotaCycleCache: Sendable {
    private enum CacheError: Error { case oversized, unavailable }
    private let directory: URL
    private let files: (any PlatformFileSystem)?
    private struct Envelope: Codable {
        let version: Int
        let snapshot: QuotaSnapshot
        let history: QuotaCycleHistory
        var requiresAccount: Bool?
    }
    public init(directory: URL, files: (any PlatformFileSystem)? = nil) { self.directory = directory; self.files = files }

    public func load(home: URL, accountScope: String, now: Date = Date()) -> (QuotaSnapshot, QuotaCycleHistory)? {
        load(home: home, now: now) { $0.snapshot.accountScope == accountScope }
    }
    /// The saved reading whatever its account, as long as it names one.
    public func loadLatest(home: URL, now: Date = Date()) -> (QuotaSnapshot, QuotaCycleHistory)? {
        load(home: home, now: now) { $0.snapshot.accountScope != nil && $0.requiresAccount != true }
    }
    private func load(home: URL, now: Date, accepts: (Envelope) -> Bool) -> (QuotaSnapshot, QuotaCycleHistory)? {
        let file = location(home)
        guard let data = read(file), let value = try? JSONDecoder().decode(Envelope.self, from: data),
              files == nil || recognized(value),
              value.version == 1, accepts(value),
              value.history.accountScope == value.snapshot.accountScope,
              now.timeIntervalSince(value.snapshot.capturedAt) >= -60,
              now.timeIntervalSince(value.snapshot.capturedAt) <= 7 * 86400 else { return nil }
        var history = value.history
        history.prune(at: now)
        history.compact()
        return (value.snapshot, history)
    }

    fileprivate func requireAccountForRestore(home: URL) throws {
        let file = location(home)
        guard exists(file) else { return }
        var envelope = try existingEnvelope(file)
        guard envelope.requiresAccount != true else { return }
        envelope.requiresAccount = true
        try write(envelope, to: file)
    }

    public func save(home: URL, snapshot: QuotaSnapshot, history: QuotaCycleHistory, requiresAccount: Bool = false) throws {
        guard snapshot.accountScope != nil else { return }
        let file = location(home)
        if files != nil, exists(file) { _ = try existingEnvelope(file) }
        try write(Envelope(version: 1, snapshot: snapshot, history: history, requiresAccount: requiresAccount ? true : nil), to: file)
    }
    private func exists(_ file: URL) -> Bool {
        files?.metadata(file) != nil || FileManager.default.fileExists(atPath: file.path)
    }
    private func existingEnvelope(_ file: URL) throws -> Envelope {
        guard let data = read(file), let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              recognized(envelope) else { throw CacheError.unavailable }
        return envelope
    }
    private func write(_ envelope: Envelope, to file: URL) throws {
        let data = try JSONEncoder().encode(envelope)
        guard data.count <= 3 * 1024 * 1024 else { throw CacheError.oversized }
        if let files {
            guard files.replace(file, with: data) else { throw CacheError.unavailable }
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    private func read(_ file: URL) -> Data? {
        if let files {
            guard let info = files.metadata(file), info.isRegularFile, info.size <= 3 * 1024 * 1024,
                  let data = try? files.read(file, offset: 0, maximumBytes: 3 * 1024 * 1024 + 1),
                  data.count == info.size else { return nil }
            return data
        }
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 3 * 1024 * 1024 else { return nil }
        return try? Data(contentsOf: file)
    }
    // Host-provided IO preserves damaged/future files rather than replacing them.
    // Account mismatches and expired readings are valid files, not corruption.
    private func recognized(_ value: Envelope) -> Bool {
        func date(_ value: Date) -> Bool { value.timeIntervalSince1970.isFinite && abs(value.timeIntervalSince1970) <= 1e10 }
        return value.version == 1 && date(value.snapshot.capturedAt) &&
            value.snapshot.accountScope == value.history.accountScope &&
            value.history.lastCapturedAt.map(date) != false &&
            value.snapshot.resetCredits.map { summary in
                summary.availableCount >= 0 && (summary.credits ?? []).allSatisfy { date($0.grantedAt) && $0.expiresAt.map(date) != false }
            } != false &&
            value.snapshot.buckets.flatMap(\.windows).allSatisfy { $0.resetsAt.map(date) != false } &&
            value.history.cycles.allSatisfy { cycle in
                date(cycle.startedAt) && date(cycle.resetsAt) && cycle.resetsAt > cycle.startedAt &&
                    cycle.points.allSatisfy { date($0.timestamp) && $0.remaining.isFinite && (0...100).contains($0.remaining) }
            }
    }
    private func location(_ home: URL) -> URL {
        let hash = SHA256.hash(data: Data(home.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("cycle-\(hash).json")
    }
}
