#if os(Windows)
import Foundation
import WinSDK

/// The stdio protocol uses synchronous Windows pipes. Keep each direction
/// serial so a slow peer applies backpressure without occupying a Swift worker.
final class WindowsPipeExecutor: SerialExecutor {
    private final class Inbox: @unchecked Sendable {
        let condition = NSCondition()
        var pending: [@Sendable () -> Void] = []
        var closed = false

        func submit(_ work: @escaping @Sendable () -> Void) {
            condition.lock()
            pending.append(work)
            condition.signal()
            condition.unlock()
        }

        func run() {
            // Host APIs previously ran on libdispatch's MTA workers.
            let flags = DWORD(COINIT_MULTITHREADED.rawValue | COINIT_DISABLE_OLE1DDE.rawValue)
            let apartment = CoInitializeEx(nil, flags)
            defer { if apartment >= 0 { CoUninitialize() } }
            while true {
                condition.lock()
                while pending.isEmpty && !closed { condition.wait() }
                let batch = pending
                pending.removeAll(keepingCapacity: false)
                let finished = closed
                condition.unlock()
                for work in batch { work() }
                if finished { return }
            }
        }

        func close() {
            condition.lock()
            closed = true
            condition.signal()
            condition.unlock()
        }
    }

    private let inbox = Inbox()
    private let fallback: DispatchQueue?
    var hasThread: Bool { fallback == nil }

    init(name: String, start: (String, @escaping @Sendable () -> Void) -> Bool = WindowsThread.start) {
        let inbox = self.inbox
        if start(name, { inbox.run() }) {
            fallback = nil
        } else {
            // The engine handshake needs private pipe threads. Standalone
            // commands can still finish on this serial (overcommit) queue.
            fallback = DispatchQueue(label: name)
        }
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let ownedByQueue = UnownedJob(job)
        let run: @Sendable () -> Void = { [self] in
            ownedByQueue.runSynchronously(on: asUnownedSerialExecutor())
        }
        if let fallback { fallback.async(execute: run) }
        else { inbox.submit(run) }
    }

    deinit { inbox.close() }
}
#endif
