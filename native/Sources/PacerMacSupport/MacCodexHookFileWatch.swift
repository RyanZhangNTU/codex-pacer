import Foundation
import PacerCore

@MainActor
package final class MacCodexHookFileWatch {
    private struct Watch {
        let identity: String
        let token: UUID
        let source: any ActivityFileWatch
    }

    private let inputs: [URL]
    private let changed: (Set<URL>) -> Void
    private let files = MacFileSystem()
    private let events = MacActivityFileEvents(includingAttributes: true)
    private var watches: [URL: Watch] = [:]
    private var stamps: [URL: PlatformFileMetadata] = [:]
    private var pending: Task<Void, Never>?

    package init(inputs: [URL], changed: @escaping (Set<URL>) -> Void) {
        self.inputs = inputs
        self.changed = changed
        _ = refresh()
    }

    private func watch(_ url: URL, metadata: PlatformFileMetadata) {
        guard watches[url]?.identity != metadata.identity else { return }
        watches.removeValue(forKey: url)?.source.stop()
        let token = UUID()
        guard let source = events.watch(url, isDirectory: metadata.isDirectory, changed: { [weak self] event in
            Task { @MainActor in self?.receive(event, at: url, token: token) }
        }) else { return }
        watches[url] = Watch(identity: metadata.identity, token: token, source: source)
    }

    private func receive(_ event: ActivityFileEvent, at url: URL, token: UUID) {
        guard watches[url]?.token == token else { return }
        if event.invalidated { watches.removeValue(forKey: url)?.source.stop() }
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            let paths = self.refresh()
            if !paths.isEmpty { self.changed(paths) }
        }
    }

    private func refresh() -> Set<URL> {
        var needed: Set<URL> = []
        var changed: Set<URL> = []
        for input in inputs {
            // A parent catches atomic replacement and the creation of missing files.
            // If the immediate parent is missing, follow the nearest existing one.
            var parent = input.deletingLastPathComponent()
            while !parent.path.isEmpty {
                if let metadata = files.metadata(parent, followingSymbolicLinks: true), metadata.isDirectory {
                    watch(parent, metadata: metadata)
                    needed.insert(parent)
                    break
                }
                let ancestor = parent.deletingLastPathComponent()
                guard ancestor != parent else { break }
                parent = ancestor
            }
            let before = files.metadata(input)
            if let before, before.isRegularFile {
                watch(input, metadata: before)
                needed.insert(input)
            }
            let after = files.metadata(input)
            if stamps[input] != after || stamps[input]?.changeTicks != after?.changeTicks {
                changed.insert(input)
            }
            stamps[input] = after
        }
        for path in Array(watches.keys) where !needed.contains(path) {
            watches.removeValue(forKey: path)?.source.stop()
        }
        return changed
    }
}
