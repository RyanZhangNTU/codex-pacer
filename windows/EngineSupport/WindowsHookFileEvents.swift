import Foundation
import PacerCore

enum WindowsHookFileEvents {
    private struct Batch {
        let signal = AsyncStream<(URL, ActivityFileEvent)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watches: [any ActivityFileWatch]

        init(inputs: [URL]) {
            let paths = Set(inputs.map { file in
                var path = file
                // ReadDirectoryChangesW can follow a missing filename once its parent exists.
                while !FileManager.default.fileExists(atPath: path.deletingLastPathComponent().path) {
                    let parent = path.deletingLastPathComponent()
                    if parent == path { break }
                    path = parent
                }
                return path
            })
            let events = signal.continuation
            watches = paths.compactMap { path in
                WindowsActivityLogWatcher().watch(path, isDirectory: false) { event in events.yield((path, event)) }
            }
        }
        func stop() { signal.continuation.finish(); watches.forEach { $0.stop() } }
    }

    static func changes(home: URL, policy: [URL] = []) -> AsyncStream<CodexHookTrigger> {
        let trust = CodexHookTrustWatch.trustFile(home: home)
        let inputs = CodexHookTrustWatch.inputs(home: home, launcher: WindowsCodexHookLauncher.launcher(home: home)) + policy
        let files = WindowsFileSystem()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { output in
            let initial = inputs.map { files.metadata($0) }
            let first = Batch(inputs: inputs)
            let task = Task.detached(priority: .utility) {
                var batch = first, stamps = initial
                defer { batch.stop(); output.finish() }
                while !Task.isCancelled {
                    var iterator = batch.signal.stream.makeAsyncIterator()
                    guard let (path, event) = await iterator.next() else { return }
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                    // Arm the replacement before inspecting files, including after atomic renames.
                    let next = Batch(inputs: inputs)
                    batch.stop(); batch = next
                    let current = inputs.map { files.metadata($0) }
                    var changed = Set(inputs.indices.filter { stamps[$0] != current[$0] }.map { inputs[$0] })
                    stamps = current
                    // An overflow or a new parent can require re-arming even when every input is unchanged.
                    // A write to a specific input also counts on coarse-timestamp filesystems.
                    if !event.requiresDiscovery && inputs.contains(path) { changed.insert(path) }
                    if !changed.isEmpty { output.yield(changed == [trust] ? .trustFileChanged : .filesChanged) }
                }
            }
            output.onTermination = { _ in task.cancel() }
        }
    }
}
