import Foundation

/// Incremental, bounded reads of `sessions/<workspace>/<session>/session.v4.jsonl.zstd`.
/// Cursors stop at frame boundaries, so a frame still being written is read
/// whole on a later pass. Discovery looks back eight days.
struct DeepSeekSessionReader {
    struct Line: Sendable {
        let session: String
        let record: DeepSeekLogRecord
        let attaching: Bool
    }
    struct Result: Sendable {
        var levels: [String: TaskContextLevel] = [:]
        var gaps = Set<String>()
        var lines: [Line] = []
        var watchURLs: [URL] = []
        var available = false
        var caughtUp = true
        /// A new session directory has no log yet; look again shortly.
        var awaitingLog = false
    }
    private struct Cursor {
        let url: URL
        var offset: UInt64 = 0
        var session: String?
        var isParent = false
        var cacheStamp: PlatformFileMetadata?
        var level: TaskContextLevel?
        var baselineEnd: UInt64
        var modified: Date
    }
    static let logName = "session.v4.jsonl.zstd"
    static let window: TimeInterval = 8 * 86_400
    static let maximumFiles = 256
    private var cursors: [String: Cursor] = [:]
    private var startedAt: Date?
    private var workspaceWatches: [URL] = []
    private(set) var scans = 0
    var perPassBytes = 32 << 20
    private let files: any PlatformFileSystem
    init(files: any PlatformFileSystem) { self.files = files }

    mutating func reset() { cursors.removeAll(); startedAt = nil; workspaceWatches.removeAll(); scans = 0 }

    /// Lock files of known sessions, for checking whether Harness still has them open.
    func lockURLs(sessions: Set<String>) -> [String: URL] {
        Dictionary(cursors.values.compactMap { cursor in
            cursor.session.flatMap { sessions.contains($0) ? ($0, cursor.url.deletingLastPathComponent().appendingPathComponent("session.lock")) : nil }
        }, uniquingKeysWith: { first, _ in first })
    }

    mutating func read(home: URL, discover: Bool, retaining active: Set<String> = [], now: Date = Date()) -> Result {
        var result = Result()
        let root = home.appendingPathComponent("sessions", isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else { return result }
        result.available = true
        let initial = startedAt == nil
        if initial { startedAt = now }
        let retained = Set(cursors.compactMap { path, cursor in
            cursor.session.map(active.contains) == true ? path : nil
        })
        var discovered: [String: Found] = [:]
        if discover || initial {
            scans += 1
            let found = Self.discover(root: root, now: now, retaining: retained, files: files)
            discovered = found.files
            workspaceWatches = found.watches
            result.awaitingLog = found.awaitingLog
            for (path, file) in discovered where cursors[path] == nil {
                // A log that existed before Pacer started replays as history.
                let created = file.stamp.created ?? .distantPast
                cursors[path] = Cursor(url: file.url, baselineEnd: initial || created < startedAt! ? file.stamp.size : 0,
                                       modified: file.stamp.modified)
            }
            cursors = cursors.filter { discovered[$0.key] != nil }
        }
        var budget = perPassBytes
        let order = cursors.keys.sorted {
            let left = retained.contains($0), right = retained.contains($1)
            return left == right ? cursors[$0]!.modified > cursors[$1]!.modified : left
        }
        for path in order {
            guard budget > 0 else { result.caughtUp = false; break }
            guard var cursor = cursors[path] else { continue }
            let stamp = discovered[path]?.stamp ?? files.metadata(cursor.url, followingSymbolicLinks: true)
            let (lines, read, more) = Self.readFrames(&cursor, metadata: stamp, budget: budget, files: files, gaps: &result.gaps)
            if cursor.isParent, let session = cursor.session {
                let cache = home.appendingPathComponent("storages/session_projcache/sessions/session-" + session + ".json")
                let stamp = files.metadata(cache)
                if cursor.cacheStamp != stamp {
                    cursor.cacheStamp = stamp
                    cursor.level = nil
                    if let stamp, stamp.isRegularFile, stamp.size > 0, stamp.size <= 1 << 20,
                       let bytes = try? files.read(cache, offset: 0, maximumBytes: Int(stamp.size)), bytes.count == stamp.size {
                        cursor.level = DeepSeekSessionLog.contextLevel(bytes, at: stamp.modified)
                    }
                }
                result.levels[session] = cursor.level
            }
            budget -= read
            result.lines += lines; result.caughtUp = result.caughtUp && !more
            cursors[path] = cursor
        }
        result.watchURLs = [root] + workspaceWatches + order.prefix(28).compactMap { cursors[$0]?.url }
        return result
    }

    private static func readFrames(_ cursor: inout Cursor, metadata: PlatformFileMetadata?, budget: Int,
                                   files: any PlatformFileSystem, gaps: inout Set<String>) -> (lines: [Line], read: Int, more: Bool) {
        guard let metadata, metadata.isRegularFile else { return ([], 0, false) }
        let size = metadata.size
        cursor.modified = metadata.modified
        if size < cursor.offset {
            if let session = cursor.session { gaps.insert(session) }
            cursor.offset = 0; cursor.session = nil; cursor.baselineEnd = size }
        guard size > cursor.offset else { return ([], 0, false) }
        let start = cursor.offset
        // One append is one frame. A frame larger than this pass's allowance
        // is read again whole, up to a bound beyond which the log is left.
        let remaining = size - start
        var count = Int(min(remaining, UInt64(max(budget, 1 << 20)))), data = Data(), output = ZstdFrameDecoder.Output()
        for attempt in 0..<2 {
            guard let read = try? files.read(cursor.url, offset: start, maximumBytes: count), !read.isEmpty, read.count <= count else { return ([], 0, false) }
            data = read
            do { output = try ZstdFrameDecoder.decode(data, maxLineBytes: DeepSeekSessionLog.maximumLineBytes) }
            catch {
                if let session = cursor.session { gaps.insert(session) }
                cursor.offset = size; return ([], data.count, false)
            } // Not a Harness log; do not reread it each pass.
            guard output.consumed == 0, UInt64(data.count) < remaining else { break }
            if attempt == 1 {
                if let session = cursor.session { gaps.insert(session) }
                cursor.offset = size; return ([], data.count, false)
            }
            count = Int(min(remaining, 64 << 20))
        }
        var lines: [Line] = []
        for batch in output.batches {
            // A catch-up pass can contain both captured history and frames
            // appended since startup. A torn baseline frame stays historical.
            let attaching = start + UInt64(batch.compressedOffset) < cursor.baselineEnd
            for raw in output.lines[batch.lines] {
                let truncated = raw.count >= DeepSeekSessionLog.maximumLineBytes
                guard let record = DeepSeekSessionLog.parse(raw, truncated: truncated, light: attaching) else { continue }
                if case .header(let header) = record.event {
                    if cursor.session != header.session { cursor.cacheStamp = nil; cursor.level = nil }
                    cursor.session = header.session; cursor.isParent = header.parent == nil
                }
                guard let session = cursor.session else { continue }
                lines.append(Line(session: session, record: record, attaching: attaching))
            }
        }
        if output.skippedFrames > 0 || output.truncatedLines > 0, let session = cursor.session,
           start + UInt64(output.consumed) > cursor.baselineEnd { gaps.insert(session) }
        cursor.offset += UInt64(output.consumed)
        // A torn tail at the end of the file waits for its writer; bytes left
        // unread by this pass's allowance are more work.
        return (lines, data.count, output.more || start + UInt64(data.count) < size)
    }

    private struct Found { let url: URL; let stamp: PlatformFileMetadata }
    private static func discover(root: URL, now: Date, retaining: Set<String>, files: any PlatformFileSystem)
        -> (files: [String: Found], watches: [URL], awaitingLog: Bool) {
        var found: [Found] = [], awaiting = false
        var workspaceStamps: [(url: URL, modified: Date)] = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey]
        let workspaces = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? []
        for workspace in workspaces where (try? workspace.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let entries = (try? FileManager.default.contentsOfDirectory(at: workspace, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles])) ?? []
            var newest = Date.distantPast
            for directory in entries {
                guard let values = try? directory.resourceValues(forKeys: Set(keys)), values.isDirectory == true else { continue }
                let log = directory.appendingPathComponent(logName)
                guard let stamp = files.metadata(log, followingSymbolicLinks: true) else {
                    if let changed = values.contentModificationDate, now.timeIntervalSince(changed) < 10 { awaiting = true }
                    continue
                }
                guard stamp.isRegularFile, stamp.size > 0,
                      retaining.contains(log.path) || now.timeIntervalSince(stamp.modified) <= window else { continue }
                newest = max(newest, stamp.modified)
                found.append(Found(url: log, stamp: stamp))
            }
            workspaceStamps.append((workspace, newest))
        }
        let recent = found.sorted { $0.stamp.modified > $1.stamp.modified }
        let tracked = recent.filter { retaining.contains($0.url.path) }
        let kept = tracked + recent.lazy.filter { !retaining.contains($0.url.path) }.prefix(max(0, maximumFiles - tracked.count))
        let watches = workspaceStamps.sorted { $0.modified > $1.modified }.prefix(3).map(\.url)
        return (Dictionary(kept.map { ($0.url.path, $0) }, uniquingKeysWith: { first, _ in first }), watches, awaiting)
    }
}
