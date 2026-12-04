import Darwin
import Foundation
import PacerCore

public struct MacActivityFileEvents: ActivityFileEvents {
    private let includingAttributes: Bool
    public init(includingAttributes: Bool = false) { self.includingAttributes = includingAttributes }
    public func watch(_ url: URL, isDirectory: Bool,
                      changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? {
        MacActivityFileWatch(url, isDirectory: isDirectory, includingAttributes: includingAttributes, changed: changed)
    }
}

private final class MacActivityFileWatch: ActivityFileWatch, @unchecked Sendable {
    private let source: DispatchSourceFileSystemObject
    init?(_ url: URL, isDirectory: Bool, includingAttributes: Bool, changed: @escaping @Sendable (ActivityFileEvent) -> Void) {
        let fd = Darwin.open(url.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var events: DispatchSource.FileSystemEvent = [.write, .rename, .delete]
        if includingAttributes { events.insert(.attrib) }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events,
            queue: DispatchQueue(label: "pacer.file-events", qos: .utility))
        self.source = source
        source.setCancelHandler { Darwin.close(fd) }
        source.setEventHandler { [weak source] in
            guard let source else { return }
            let invalidated = !source.data.intersection([.rename, .delete]).isEmpty
            changed(ActivityFileEvent(requiresDiscovery: isDirectory || invalidated, invalidated: invalidated))
        }
        source.resume()
    }
    func stop() { source.cancel() }
    deinit { source.cancel() }
}

extension ActivityLogWatcher {
    public convenience init(interval: TimeInterval = 5, maximumDirectoryWatches: Int = 4,
                            changed: @escaping @Sendable (Bool) -> Void) {
        self.init(files: MacFileSystem(), events: MacActivityFileEvents(), interval: interval,
            maximumDirectoryWatches: maximumDirectoryWatches, changed: changed)
    }
}
