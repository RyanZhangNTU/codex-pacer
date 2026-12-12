import Foundation

/// Raw file facts. Hosts deliver events without batching or polling.
public struct ActivityFileEvent: Sendable {
    public let requiresDiscovery: Bool
    public let invalidated: Bool
    public init(requiresDiscovery: Bool = false, invalidated: Bool = false) {
        self.requiresDiscovery = requiresDiscovery; self.invalidated = invalidated
    }
}

public protocol ActivityFileWatch: AnyObject, Sendable { func stop() }
public protocol ActivityFileEvents: Sendable {
    func watch(_ url: URL, isDirectory: Bool,
               changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)?
}

/// Bounded file watches and one pending debounce. Stop and replacement discard
/// late events; update can reattach entries invalidated by rename or deletion.
public final class ActivityLogWatcher: @unchecked Sendable {
    private struct Watch { let identity: UUID; let source: any ActivityFileWatch }
    private let queue = DispatchQueue(label: "com.codexpacer.request-log-watch", qos: .utility)
    private let files: any PlatformFileSystem
    private let events: any ActivityFileEvents
    private var sources: [URL: Watch] = [:]
    private var pending: DispatchWorkItem?
    private var poll: DispatchWorkItem?
    private var pollRevision: UInt64 = 0
    typealias Schedule = (DispatchQueue, TimeInterval, DispatchWorkItem) -> Void
    static let dispatchAfter: Schedule = { queue, delay, item in
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }
    private let schedule: Schedule
    private var pendingSince: TimeInterval?
    private var pendingEvents: [URL: Bool] = [:]
    private var revision: UInt64 = 0
    private var interval: TimeInterval
    private let maximumDirectoryWatches: Int
    private let fileExtensions: Set<String>?
    private let changed: @Sendable (Bool) -> Void

    public convenience init(files: any PlatformFileSystem, events: any ActivityFileEvents,
                interval: TimeInterval = 5, maximumDirectoryWatches: Int = 4, fileExtensions: Set<String>? = ["jsonl", "zstd"],
                changed: @escaping @Sendable (Bool) -> Void) {
        self.init(files: files, events: events, interval: interval, maximumDirectoryWatches: maximumDirectoryWatches,
                  fileExtensions: fileExtensions, schedule: Self.dispatchAfter, changed: changed)
    }

    init(files: any PlatformFileSystem, events: any ActivityFileEvents, interval: TimeInterval,
         maximumDirectoryWatches: Int = 4, fileExtensions: Set<String>?, schedule: @escaping Schedule,
         changed: @escaping @Sendable (Bool) -> Void) {
        self.schedule = schedule
        self.files = files; self.events = events
        self.interval = min(5, max(0.1, interval))
        self.maximumDirectoryWatches = min(99, max(1, maximumDirectoryWatches)); self.changed = changed
        self.fileExtensions = fileExtensions.map { Set($0.map { $0.lowercased() }) }
    }
    public func update(_ urls: [URL], interval: TimeInterval, flushPending: Bool = false) {
        let energyCause = Energy.live?.currentCause
        queue.async { [self] in
            let energy = Energy.live?.span(.watches, energyCause, .init(rows: urls.count))
            defer { energy?() }
            let previous = self.interval
            self.interval = min(5, max(0.1, interval))
            var directoryURLs: [URL] = [], regularFiles: [URL] = []
            for url in urls {
                let wantsDirectory = directoryURLs.count < maximumDirectoryWatches
                let wantsFile = regularFiles.count < 32
                if !wantsDirectory && !wantsFile { break }
                let metadata = wantsDirectory || (wantsFile && fileExtensions == nil) ? files.metadata(url) : nil
                if wantsDirectory, metadata?.isDirectory == true { directoryURLs.append(url) }
                if wantsFile, fileExtensions?.contains(url.pathExtension.lowercased()) ?? (metadata?.isRegularFile == true) {
                    regularFiles.append(url)
                }
            }
            let directories = Set(directoryURLs)
            let desired = Set(regularFiles).union(directories)
            for url in Array(sources.keys) where !desired.contains(url) { sources.removeValue(forKey: url)?.source.stop() }
            pendingEvents = pendingEvents.filter { desired.contains($0.key) }
            if pendingEvents.isEmpty { cancelPending() }
            // Preserve the caller's order when a shared watcher budget is full.
            for url in urls where desired.contains(url) && sources[url] == nil {
                let identity = UUID()
                guard let source = events.watch(url, isDirectory: directories.contains(url), changed: { [weak self] event in
                    self?.queue.async { [weak self] in self?.receive(event, url: url, identity: identity) }
                }) else { continue }
                sources[url] = Watch(identity: identity, source: source)
            }
            if pending != nil, flushPending || previous != self.interval {
                let elapsed = ProcessInfo.processInfo.systemUptime - (pendingSince ?? ProcessInfo.processInfo.systemUptime)
                schedulePending(after: flushPending ? 0 : max(0, self.interval - elapsed))
            }
        }
    }
    private func receive(_ event: ActivityFileEvent, url: URL, identity: UUID) {
        guard sources[url]?.identity == identity else { return }
        if event.invalidated { sources.removeValue(forKey: url)?.source.stop() }
        pendingEvents[url] = (pendingEvents[url] ?? false) || event.requiresDiscovery
        guard pending == nil else { return }
        pendingSince = ProcessInfo.processInfo.systemUptime
        schedulePending(after: interval)
    }
    private func schedulePending(after delay: TimeInterval) {
        pending?.cancel(); revision &+= 1
        let token = revision
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.revision == token else { return }
            self.deliver()
        }
        pending = work; schedule(queue, delay, work)
    }

    /// A fallback poll and a batch of writes cover the same files. Whichever
    /// fires first consumes both, including events already queued for discovery.
    func poll(after delay: TimeInterval, requiresDiscovery: Bool = false) {
        queue.async { [self] in
            cancelPoll()
            let token = pollRevision
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.pollRevision == token else { return }
                self.deliver(requiresDiscovery: requiresDiscovery)
            }
            poll = work; schedule(queue, delay, work)
        }
    }
    private func deliver(requiresDiscovery: Bool = false) {
        let discover = requiresDiscovery || pendingEvents.values.contains(true)
        pendingEvents.removeAll()
        cancelPending()
        cancelPoll()
        changed(discover)
    }
    private func cancelPoll() {
        pollRevision &+= 1; poll?.cancel(); poll = nil
    }
    private func cancelPending() {
        revision &+= 1; pending?.cancel(); pending = nil; pendingSince = nil
    }
    public func stop() {
        queue.async { [self] in
            cancelPoll(); cancelPending(); pendingEvents.removeAll()
            for source in sources.values { source.source.stop() }; sources.removeAll()
        }
    }
    /// Queue synchronization and a numeric handle bound, with no path disclosure.
    public func activeWatchCount() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: sources.count) }
        }
    }
    deinit { poll?.cancel(); pending?.cancel(); for source in sources.values { source.source.stop() } }
}
