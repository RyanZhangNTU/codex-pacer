import Foundation

/// Launch classification only: raw client names never enter activity or frames.
/// Verified against openai/codex rust-v0.162.1:
/// login/src/auth/default_client.rs (first-party clients), tui/src/lib.rs and
/// exec/src/lib.rs (initialize.clientInfo.name). Desktop uses "Codex Desktop".
public struct CodexSessionOrigin: Equatable, Sendable {
    public let embedded: Bool
    public let ignored: Bool
    /// Started by Codex for Claude (`ClaudeCodexDelegation.originator`): shown
    /// only under the Claude task whose ledger names it.
    public let delegated: Bool
    public init(embedded: Bool, ignored: Bool, delegated: Bool = false) {
        self.embedded = embedded; self.ignored = ignored; self.delegated = delegated
    }
    public static let officialClients = ["Codex Desktop", "codex_cli_rs", "codex-tui", "codex_vscode",
                                         "codex_exec", "codex_atlas", "codex_chatgpt_desktop"]

    public static func classify(originator: String?, cwd: String?) -> Self? {
        guard let originator, !originator.isEmpty, originator.utf8.count <= 256 else { return nil }
        let embedded = !officialClients.contains(originator)
        let path = cwd ?? ""
        let windows = path.hasPrefix("\\\\") || path.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
        let normalized = windows ? path.replacingOccurrences(of: "\\", with: "/").lowercased() : path
        let parts = normalized.split(separator: "/")
        // Zotero Agent 0.14.0 uses these dedicated translation/catalog folders.
        // Its Codex ACP adapter ignores ephemeral, so these rollouts exist.
        let translation = parts.suffix(2).map(String.init) == ["zotero-chat", "translate"]
        let catalog = parts.last?.hasPrefix("zotero-chat-catalog.") == true
        return Self(embedded: embedded, ignored: embedded && (translation || catalog), delegated: originator == ClaudeCodexDelegation.originator)
    }

    static func sanitized(_ values: [String: Any]) -> Self? {
        if let originator = values["originator"] as? String { return classify(originator: originator, cwd: values["cwd"] as? String) }
        if let embedded = values["embedded"] as? Bool, let ignored = values["ignoredSession"] as? Bool {
            return Self(embedded: embedded, ignored: ignored, delegated: values["delegated"] as? Bool == true)
        }
        return classify(originator: values["originator"] as? String, cwd: values["cwd"] as? String)
    }

    /// Resolve descendants against their current parent, without changing the
    /// reader's baseline. Provider and host-qualified IDs prevent cross-talk.
    /// One thread can have several rollouts, such as before and after a revert
    /// (#259): the most recently observed one is the thread, once.
    public static func inheriting(_ values: [SessionActivity]) -> [SessionActivity] {
        var result = Dictionary(values.map { ($0.canonicalID, $0) }, uniquingKeysWith: { old, new in
            (new.lastObserved ?? .distantPast) >= (old.lastObserved ?? .distantPast) ? new : old
        })
        for _ in 0..<64 {
            var changed = false
            for (id, value) in result where value.provider == .codex {
                guard let parent = value.parentThreadID,
                      let origin = result[AgentProvider.codex.activityID(sessionID: parent, sourceHostID: value.sourceHostID)]?.codexOrigin,
                      origin != value.codexOrigin else { continue }
                result[id]?.inheritCodexOrigin(origin); changed = true
            }
            if !changed { break }
        }
        var seen = Set<String>()
        return values.compactMap { value in
            let id = value.canonicalID
            return seen.insert(id).inserted ? result[id] : nil
        }
    }

    /// Generated from the same client list as the native policy. Both SSH
    /// adapters use this definition; parity tests cover the path rules.
    static let python = """
    CODEX_OFFICIAL_CLIENTS = \(String(data: try! JSONSerialization.data(withJSONObject: officialClients), encoding: .utf8)!)
    def codex_origin(originator,cwd):
        if not isinstance(originator,str) or not originator or len(originator.encode('utf-8'))>256:return None
        embedded=originator not in CODEX_OFFICIAL_CLIENTS
        path=cwd if isinstance(cwd,str) else ''
        windows=path.startswith(chr(92)*2) or (len(path)>2 and ('A'<=path[0]<='Z' or 'a'<=path[0]<='z') and path[1]==':' and path[2] in ('/',chr(92)))
        path=path.replace(chr(92),'/').lower() if windows else path
        parts=[v for v in path.split('/') if v]
        ignored=embedded and (parts[-2:]==['zotero-chat','translate'] or bool(parts and parts[-1].startswith('zotero-chat-catalog.')))
        return {'embedded':embedded,'ignoredSession':ignored,'delegated':originator=='\(ClaudeCodexDelegation.originator)'}
    def rollout_thread(stem):
        # A reverted thread's rollout is <thread>_<rollout>; the thread comes first (CodexRolloutName).
        s=stem.lower();parts=s[-73:].split('_')
        if len(s)>=73 and len(parts)==2 and all(len(v)==36 and v.count('-')==4 for v in parts):return parts[0]
        return s[-36:]
    """
}

/// Bounded metadata-only lookup, also used before a runtime subscription. The
/// tail permits an official client to resume a previously embedded thread.
public struct CodexRolloutMetadata: Sendable {
    public let origin: CodexSessionOrigin
    public let url: URL
    public let observedAt: Date?
    public let parentThreadID: String?
    package init(origin: CodexSessionOrigin, url: URL, observedAt: Date?, parentThreadID: String?) {
        self.origin = origin; self.url = url; self.observedAt = observedAt; self.parentThreadID = parentThreadID
    }
    private static let dates = LogDateParser()
    private static let marker = Data(#""session_meta""#.utf8)
    /// `head` is the header a caller already read with the same bounded loop,
    /// so the reader does not read each candidate's first line twice.
    package static func read(_ url: URL, threadID: String? = nil, head known: Data? = nil) -> Self? {
        guard url.isFileURL, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        var head = known ?? Data()
        if known == nil {
            try? handle.seek(toOffset: 0)
            while head.count < 1024 * 1024, !head.contains(10) {
                guard let chunk = try? handle.read(upToCount: 32768), !chunk.isEmpty else { break }
                Energy.live?.hit(.fileRead, .codexLocal, .init(bytes: chunk.count))
                head.append(chunk)
            }
        }
        var rows: [Data] = head.split(separator: UInt8(10)).map { Data($0) }
        if size > UInt64(head.count), head.last != 10 { rows.removeLast() }
        if size > UInt64(head.count) {
            try? handle.seek(toOffset: size - min(size, 128 * 1024))
            let tail = (try? handle.read(upToCount: 128 * 1024)) ?? Data()
            Energy.live?.hit(.fileRead, .codexLocal, .init(bytes: tail.count))
            rows += tail.split(separator: UInt8(10)).dropFirst().map { Data($0) }
        }
        var found: Self?
        for row in rows {
            // Most tail rows are conversation records; skip them before parsing.
            guard row.count <= 1024 * 1024, row.range(of: Self.marker) != nil,
                  let document = try? JSONFieldView.document(row, maximumBytes: 1024 * 1024),
                  let root = try? document.fields(["type", "payload", "timestamp"]), root["type"]?.string(limit: 32) == "session_meta",
                  let fields = try? root["payload"]?.fields(["id", "originator", "cwd", "source", "parent_thread_id", "parentThreadId"]),
                  threadID == nil || fields["id"]?.string(limit: 36)?.lowercased() == threadID?.lowercased() else { continue }
            let at = root["timestamp"]?.string().flatMap(dates.parse)
            if let previous = found?.observedAt, let at, at < previous { continue }
            let source = try? fields["source"]?.fields(["subAgent", "subagent"])
            let sub = try? (source?["subAgent"] ?? source?["subagent"])?.fields(["thread_spawn", "threadSpawn"])
            let spawn = try? (sub?["thread_spawn"] ?? sub?["threadSpawn"])?.fields(["parent_thread_id", "parentThreadId"])
            let parent = (fields["parent_thread_id"] ?? fields["parentThreadId"] ?? spawn?["parent_thread_id"] ?? spawn?["parentThreadId"])?
                .string(limit: 36).flatMap(UUID.init(uuidString:))?.uuidString.lowercased()
            guard let origin = CodexSessionOrigin.classify(originator: fields["originator"]?.string(limit: 256), cwd: fields["cwd"]?.string(limit: 4096)) ??
                (parent == nil ? nil : CodexSessionOrigin(embedded: false, ignored: false)) else { continue }
            found = Self(origin: origin, url: url, observedAt: at, parentThreadID: parent)
        }
        return found
    }
}

/// One lookup object per collector; no global profile or account cache.
public final class CodexOriginLookup {
    private let home: URL
    private let now: () -> Date
    private var filesBySuffix: [Substring: [URL]] = [:]
    private var scannedAt = Date.distantPast
    private var cache: [URL: (inode: UInt64, size: UInt64, modified: Date, value: CodexRolloutMetadata?)] = [:]
    public convenience init(home: URL) { self.init(home: home, now: { Date() }) }
    init(home: URL, now: @escaping () -> Date) { self.home = home; self.now = now }
    public func lookup(_ threadID: String) -> CodexRolloutMetadata? {
        lookup(threadID, visited: [])
    }
    private func lookup(_ threadID: String, visited: Set<String>) -> CodexRolloutMetadata? {
        guard UUID(uuidString: threadID) != nil, !visited.contains(threadID), visited.count < 64 else { return nil }
        let now = now()
        if now.timeIntervalSince(scannedAt) >= 2 {
            let formatter = DateFormatter(); formatter.dateFormat = "yyyy/MM/dd"; formatter.locale = Locale(identifier: "en_US_POSIX")
            var candidates = SessionIndex.files(home: home, limit: 256)
            for day in [now, now.addingTimeInterval(-86400)] {
                let directory = home.appendingPathComponent("sessions/" + formatter.string(from: day))
                candidates += ((try? FileManager.default.contentsOfDirectory(at: directory,
                    includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []).filter { $0.pathExtension == "jsonl" }
            }
            // A lookup only compares stems ending in the same UUID. If the whole
            // set fits, only duplicate suffixes need dates. Resolve them now so a
            // later lookup (including a parent) sees the same two-second snapshot.
            var window = Set(candidates)
            if window.count > 512 {
                let newest = Self.newestFirst(Array(window)).prefix(512)
                filesBySuffix = Dictionary(grouping: newest, by: Self.suffix)
                window = Set(newest)
            } else {
                filesBySuffix = Dictionary(grouping: window, by: Self.suffix).mapValues { group in
                    group.count == 1 ? group : Self.newestFirst(group)
                }
            }
            scannedAt = now
            cache = cache.filter { window.contains($0.key) }
        }
        let id = threadID.lowercased()
        guard let file = filesBySuffix[id.suffix(36)]?.first(where: { $0.deletingPathExtension().lastPathComponent.lowercased().hasSuffix(id) }),
              let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value, let modified = attributes[.modificationDate] as? Date else { return nil }
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let value: CodexRolloutMetadata?
        if let old = cache[file], old.inode == inode, old.size == size, old.modified == modified { value = old.value }
        else { value = CodexRolloutMetadata.read(file, threadID: threadID); cache[file] = (inode, size, modified, value) }
        if let value, let parent = value.parentThreadID, let owner = lookup(parent, visited: visited.union([threadID])) {
            return CodexRolloutMetadata(origin: owner.origin, url: value.url,
                observedAt: owner.observedAt ?? value.observedAt, parentThreadID: parent)
        }
        return value
    }

    private static func suffix(_ file: URL) -> Substring {
        file.deletingPathExtension().lastPathComponent.lowercased().suffix(36)
    }

    private static func newestFirst(_ urls: [URL]) -> [URL] {
        let dated = urls.map { url in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        return dated.sorted { $0.1 == $1.1 ? $0.0.path < $1.0.path : $0.1 > $1.1 }.map(\.0)
    }
}
