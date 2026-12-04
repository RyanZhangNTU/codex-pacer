import Foundation
import PacerCore

@MainActor
package final class MacCodexHookFileWatch {
    private struct Watch {
        let identity: String
        let token: UUID
        let source: any ActivityFileWatch
    }

    private let home: URL
    private var inputs: [URL]
    private let changed: (Set<URL>) -> Void
    private let files = MacFileSystem()
    private let events = MacActivityFileEvents(includingAttributes: true)
    private var watches: [URL: Watch] = [:]
    private var stamps: [URL: PlatformFileMetadata] = [:]
    private var pending: Task<Void, Never>?

    package init(home: URL, inputs: [URL], changed: @escaping (Set<URL>) -> Void) {
        self.home = home
        self.inputs = inputs
        self.changed = changed
        _ = refresh()
    }

    package func replaceInputs(_ inputs: [URL]) {
        guard self.inputs != inputs else { return }
        let retained = Set(self.inputs).intersection(inputs)
        self.inputs = inputs
        stamps = stamps.filter { retained.contains($0.key) }
        let paths = refresh().intersection(retained)
        if !paths.isEmpty { changed(paths) }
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
            // Watch directories that can replace an entire branch of the hook
            // layout. Outside the hook and policy trees, the nearest parent
            // catches atomic replacement of the selected executable.
            var parent = input.deletingLastPathComponent()
            let boundary: URL?
            if parent.path == "/etc/codex" {
                boundary = URL(fileURLWithPath: "/etc", isDirectory: true)
            } else if home.path == "/" || input.path.hasPrefix(home.path + "/") {
                boundary = home
            } else {
                boundary = nil
            }
            while !parent.path.isEmpty {
                if !needed.contains(parent),
                   let metadata = files.metadata(parent, followingSymbolicLinks: true), metadata.isDirectory {
                    watch(parent, metadata: metadata)
                    needed.insert(parent)
                }
                if boundary?.path == parent.path || (boundary == nil && needed.contains(parent)) { break }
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
