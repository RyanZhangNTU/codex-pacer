// TEMPORARY. The only activation point is PacerMain, before constructing the model.
import Combine
import Darwin
import PacerCore
import SwiftUI

final class EnergyRecorder: EnergySink, @unchecked Sendable {
    private struct Stamp {
        let time = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        var events = task_events_info()
        init() {
            var count = mach_msg_type_number_t(MemoryLayout<task_events_info>.size / MemoryLayout<integer_t>.size)
            _ = withUnsafeMutablePointer(to: &events) { p in
                p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, UInt32(TASK_EVENTS_INFO), $0, &count)
                }
            }
        }
        func since(_ start: Self) -> [UInt64] {
            [cpu &- start.cpu, UInt64(UInt32(bitPattern: events.syscalls_unix &- start.events.syscalls_unix)),
             UInt64(UInt32(bitPattern: events.syscalls_mach &- start.events.syscalls_mach)),
             UInt64(UInt32(bitPattern: events.csw &- start.events.csw))]
        }
    }

    // Exact process endpoints for the app's own intervals, including the launch and exit tails.
    private static func process() -> [UInt64] {
        var v = rusage_info_v6(), tb = mach_timebase_info_data_t()
        let status = withUnsafeMutablePointer(to: &v) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        guard status == 0, mach_timebase_info(&tb) == KERN_SUCCESS else { return [] }
        return [(v.ri_user_time + v.ri_system_time) * UInt64(tb.numer) / UInt64(tb.denom),
                v.ri_energy_nj, v.ri_interrupt_wkups, v.ri_pkg_idle_wkups, v.ri_phys_footprint]
    }

    private struct Key: Hashable {
        let cause: Energy.Cause
        let stage: Energy.Stage
        let deferred: Bool
    }
    private final class Scope {
        let key: Key
        var children = [UInt64](repeating: 0, count: 4)
        init(_ key: Key) { self.key = key }
    }
    private struct Totals {
        var count = 0
        var input = Energy.Input()
        var main: UInt64 = 0, worker: UInt64 = 0, unix: UInt64 = 0, mach: UInt64 = 0, switches: UInt64 = 0
        mutating func add(_ value: Energy.Input) {
            count += 1
            input.rows += value.rows
            input.requests += value.requests
            input.performance += value.performance
            input.retained += value.retained
            input.bytes += value.bytes
        }
        func row(_ key: Key) -> [UInt64] {
            [UInt64(key.cause.rawValue), UInt64(key.stage.rawValue), key.deferred ? 1 : 0, UInt64(count),
             main, worker, unix, mach, switches, UInt64(input.rows), UInt64(input.requests),
             UInt64(input.performance), UInt64(input.retained), UInt64(input.bytes)]
        }
    }

    private let file: FileHandle
    private let lock = NSLock()
    private var stacks: [mach_port_t: [Scope]] = [:]
    private var totals: [Key: Totals] = [:]
    // Sparse 250 ms occupancy masks, aligned to the external probe's uptime clock.
    private struct Bin {
        var causes: UInt64 = 0, stages: UInt64 = 0, clockReads: UInt64 = 0
    }
    private var bins: [UInt64: Bin] = [:]
    private var pendingUI: Energy.Cause?
    private var start = Stamp()
    private var baseline = process()

    init?(path: String) {
        // Refuse existing files (including symlinks), pipes and accidental overwrites.
        guard path.hasPrefix("/") else { return nil }
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func mark(_ key: Key, from: UInt64, to: UInt64) {
        for bin in (from / 250_000_000)...(to / 250_000_000) {
            bins[bin, default: Bin()].causes |= 1 << key.cause.rawValue
            bins[bin, default: Bin()].stages |= 1 << key.stage.rawValue
        }
    }

    var currentCause: Energy.Cause? {
        lock.withLock { stacks[pthread_mach_thread_np(pthread_self())]?.last?.key.cause }
    }

    func record(_ stage: Energy.Stage, _ cause: Energy.Cause?, _ input: Energy.Input, timed: Bool) -> (() -> Void)? {
        let main = pthread_main_np() != 0, thread = pthread_mach_thread_np(pthread_self())
        lock.lock()
        let parent = stacks[thread]?.last?.key
        let ui = main && Self.uiStages.contains(stage)
        let inferred = ui && pendingUI != nil
        let key = Key(cause: cause ?? parent?.cause ?? (ui ? pendingUI ?? .ui : .other),
                      stage: stage, deferred: cause == nil && (parent?.deferred ?? inferred))
        if main && (stage == .modelInvalidation || stage == .shellInvalidation) {
            pendingUI = pendingUI == nil || pendingUI == key.cause ? key.cause : .mixed
        }
        guard timed else {
            totals[key, default: Totals()].add(input)
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            mark(key, from: now, to: now)
            lock.unlock()
            return nil
        }
        let scope = Scope(key)
        stacks[thread, default: []].append(scope)
        lock.unlock()
        let before = Stamp()
        return { [self] in
            let after = Stamp(), delta = after.since(before)
            lock.lock()
            defer { lock.unlock() }
            stacks[thread]?.removeLast()
            let outer = stacks[thread]?.last
            if outer == nil { stacks[thread] = nil }
            for i in delta.indices { outer?.children[i] += delta[i] }
            // Charge the exclusive part once. Event counts are task-wide and can
            // include concurrent workers, unlike the thread CPU clock.
            var value = totals[key] ?? Totals()
            value.add(input)
            let cpu = delta[0] - min(delta[0], scope.children[0])
            if main { value.main += cpu } else { value.worker += cpu }
            value.unix += delta[1] - min(delta[1], scope.children[1])
            value.mach += delta[2] - min(delta[2], scope.children[2])
            value.switches += delta[3] - min(delta[3], scope.children[3])
            totals[key] = value
            mark(key, from: before.time, to: after.time)
            // CLOCK_THREAD_CPUTIME_ID itself can add a Unix call per read.
            bins[before.time / 250_000_000, default: Bin()].clockReads += 1
            bins[after.time / 250_000_000, default: Bin()].clockReads += 1
        }
    }

    private static let uiStages: Set<Energy.Stage> = [.body, .geometry, .layout, .frame, .hosting, .layoutMeasure,
        .compact, .taskPresentation, .taskCacheHit, .taskOptions, .overview, .groups]
    func endTurn() { lock.withLock { pendingUI = nil } }

    private struct Sample: Encodable {
        let version: Int
        let start, end: UInt64
        let exit: Int
        let delta, before, after: [UInt64]
        let state: [Int]
        let stats, bins: [[UInt64]]
    }

    @MainActor func flush(state: [Int], exit: Bool) {
        let sample = lock.withLock {
            let stop = Stamp(), current = Self.process()
            let value = Sample(version: 1, start: start.time, end: stop.time, exit: exit ? 1 : 0,
                delta: stop.since(start), before: baseline, after: current, state: state,
                stats: totals.map { $1.row($0) }, bins: bins.map { [$0, $1.causes, $1.stages, $1.clockReads] })
            totals.removeAll(keepingCapacity: true)
            bins.removeAll(keepingCapacity: true)
            start = stop
            baseline = current
            return value
        }
        if var data = try? JSONEncoder().encode(sample) {
            data.append(10)
            try? file.write(contentsOf: data)
        }
        if exit { try? file.close() }
    }
}

@MainActor final class EnergySession {
    private let recorder: EnergyRecorder
    private var observations = Set<AnyCancellable>()
    private var timer: Timer?
    private var observer: CFRunLoopObserver?
    private weak var model: IslandModel?

    init?() {
        guard let path = getenv("PACER_ENERGY_COUNTERS"),
              let recorder = EnergyRecorder(path: String(cString: path)) else { return nil }
        self.recorder = recorder
        Energy.live = recorder
    }
    func attach(_ model: IslandModel) {
        self.model = model
        model.objectWillChange.sink { [recorder] in recorder.hit(.modelInvalidation) }.store(in: &observations)
        // Deferred SwiftUI work in the same run-loop turn is a correlation only.
        // Keep a distinct flag in the output and never pick a winner among multiple causes.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue,
            true, CFIndex.max) { [recorder] _, _ in recorder.endTurn() }
        self.observer = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush(exit: false) }
        }
        timer.fireDate = Date(timeIntervalSinceNow: 60)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func flush(exit: Bool) {
        guard let model else { return }
        if exit {
            timer?.invalidate()
            if let observer { CFRunLoopObserverInvalidate(observer) }
        }
        let blocks = model.visibilityBlockers
        let flags = [model.expanded, model.visiblyExpanded, blocks.contains(.occluded), model.sleeping,
                     blocks.contains(.displaySleep), blocks.contains(.screenLock), blocks.contains(.inactiveSession)]
        let modules: [AgentProvider] = [.codex, .claude, .deepseek, .antigravity, .workbuddy]
        let state = (flags + modules.map(model.isModuleEnabled)).map { $0 ? 1 : 0 }
        recorder.flush(state: state + [model.activities.count, model.activities.filter { $0.phase == .running }.count,
                                      model.activities.filter { $0.phase == .waitingForInput }.count], exit: exit)
    }
}

final class EnergyHostingView: NSHostingView<IslandView> {
    var observation: AnyCancellable?
    override func layout() {
        let done = Energy.live?.span(.hosting)
        defer { done?() }
        super.layout()
    }
}
