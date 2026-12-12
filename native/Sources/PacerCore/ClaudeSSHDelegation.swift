import Foundation

extension ClaudeCodexDelegation {
    /// Both parts belong to the same helper connection. Hosts discard the pair
    /// together when the route changes, including a replacement with the same ID.
    public struct RemoteSnapshot: Equatable, Sendable {
        public let target: RemoteActivityTarget
        public let runs: [Run]
        public let activities: [SessionActivity]
        public init(target: RemoteActivityTarget, runs: [Run], activities: [SessionActivity]) {
            self.target = target; self.runs = runs; self.activities = activities
        }
    }

    public struct Ledger: Sendable {
        // Flatten in publication order once. Reassembling the same rollouts
        // on unrelated callbacks also invalidates the Codex merge unnecessarily.
        public var remote: [RemoteSnapshot] = [] {
            didSet {
                remoteRuns = remote.flatMap(\.runs)
                if remote.count != oldValue.count || !zip(remote, oldValue).allSatisfy({ $0.activities.sharesRows(with: $1.activities) }) {
                    remoteActivities = remote.flatMap(\.activities)
                }
            }
        }
        package private(set) var remoteActivities: [SessionActivity] = []
        private var remoteRuns: [Run] = []
        private var local: (home: URL, at: Date, runs: [Run])?
        public init() {}
        public func stopTarget(for link: CodexDelegationLink, monitored: [RemoteActivityTarget]) -> RemoteActivityTarget? {
            guard link.status == .running, let target = link.sshTarget, monitored.contains(target),
                  let snapshot = remote.first(where: { $0.target == target }),
                  snapshot.runs.contains(where: { $0.reference == link.reference && $0.status == .running })
            else { return nil }
            return target
        }

        public mutating func invalidateLocal() { local = nil }
        public mutating func runs(home: URL, at date: Date, runnerExited: (Int) -> Bool) -> [Run] {
            if local?.home != home || abs(date.timeIntervalSince(local?.at ?? .distantPast)) >= 1 {
                local = (home, date, ClaudeCodexDelegation.runs(home: home, runnerExited: runnerExited))
            }
            return (local?.runs ?? []) + remoteRuns
        }
    }
}

/// Per-connection decoder. The peer supplies identifiers and Claude's label
/// within a run; the connection supplies the host identity. No remote path
/// becomes a local URL.
struct ClaudeSSHDelegationState {
    typealias Run = ClaudeCodexDelegation.Run
    typealias Reference = ClaudeCodexDelegation.RunReference
    private var ledger: [Reference: Run] = [:]
    private var followed: Set<String> = []
    private var readings: [String: SessionActivity] = [:]

    func snapshot(_ target: RemoteActivityTarget) -> ClaudeCodexDelegation.RemoteSnapshot? {
        guard !ledger.isEmpty else { return nil }
        let runs = ledger.values.sorted { left, right in
            if left.created != right.created { return left.created < right.created }
            return basename(left.reference) < basename(right.reference)
        }
        return .init(target: target, runs: runs, activities: readings.values.sorted { $0.id < $1.id })
    }
    private func basename(_ ref: Reference) -> String {
        if case let .ssh(_, session, run) = ref { return session + "/" + run }
        return ""
    }

    mutating func consume(_ frame: [String: Any], target: RemoteActivityTarget) {
        switch frame["kind"] as? String {
        case "delegationLedger":
            guard let removed = frame["removed"] as? [[String]], removed.count <= 32,
                  let rows = frame["runs"] as? [[String: Any]], rows.count <= 32 else { return }
            for pair in removed where pair.count == 2 {
                ledger.removeValue(forKey: .ssh(sourceID: target.id, session: pair[0], run: pair[1]))
            }
            for row in rows {
                guard let bytes = try? JSONSerialization.data(withJSONObject: row),
                      let dto = try? JSONDecoder().decode(WireRun.self, from: bytes), let run = dto.run(target: target),
                      ledger[run.reference] != nil || ledger.count < 256 else { continue }
                ledger[run.reference] = run
            }
        case "delegationThreads":
            guard let ids = frame["threads"] as? [String], ids.count <= 64 else { return }
            followed = Set(ids.compactMap(AgentProvider.codex.validatedSessionID))
            readings = readings.filter { followed.contains($0.key) }
        case "delegationActivity":
            guard let raw = frame["thread"] as? String, let tid = AgentProvider.codex.validatedSessionID(raw), followed.contains(tid),
                  let records = frame["records"] as? [[String: Any]], !records.isEmpty, records.count <= 128 else { return }
            let id = AgentProvider.codex.activityID(sessionID: tid, sourceHostID: target.id)
            let value = frame["reset"] as? Bool == true ? nil : readings[tid]
            var activity = value ?? SessionActivity(id: id, sourceHost: target.name, sourceHostID: target.id, phaseAwareRate: true, sessionID: tid)
            let prelude = frame["prelude"] as? Int ?? 0, partial = frame["partial"] as? Bool == true
            for (index, record) in records.enumerated() {
                if partial && prelude == index { activity.markPartialRate() }
                activity.consume(record)
            }
            if partial && prelude == records.count { activity.markPartialRate() }
            activity.setCodexOrigin(.init(embedded: true, ignored: activity.isIgnoredCodexSession, delegated: true))
            readings[tid] = activity
        default: break
        }
    }

    private struct WireRun: Decodable {
        let session, run, mode, status: String
        let thread: String?, childThreads: [String]
        let created: Double, ended: Double?
        let write, worktree: Bool
        let fast: Bool?, reason, label: String?, commands, changedFiles: Int?
        struct Usage: Decodable { let input_tokens, output_tokens: Int; let cached_input_tokens: Int? }
        let usage: Usage?

        func run(target: RemoteActivityTarget) -> Run? {
            guard let sessionID = AgentProvider.claude.validatedSessionID(session), session.utf8.count <= 128,
                  let mode = ClaudeCodexDelegation.Mode(rawValue: mode), let status = ClaudeCodexDelegation.Status(rawValue: status),
                  run.utf8.count == 64, run.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  childThreads.count <= 32, created > 0, created <= 253402300799,
                  ended.map({ $0 > 0 && $0 <= 253402300799 }) ?? true else { return nil }
            var result = Run(session: sessionID, thread: thread.flatMap(AgentProvider.codex.validatedSessionID),
                childThreads: childThreads.compactMap(AgentProvider.codex.validatedSessionID), mode: mode, label: ClaudeCodexDelegation.label(label), write: write,
                worktree: worktree, status: status, created: Date(timeIntervalSince1970: created),
                ended: ended.map(Date.init(timeIntervalSince1970:)), reference: .ssh(sourceID: target.id, session: session, run: run))
            result.sshTarget = target
            result.fast = fast; result.commands = commands.flatMap { $0 >= 0 ? $0 : nil }
            result.changedFiles = changedFiles.flatMap { $0 >= 0 ? $0 : nil }
            result.reason = reason.flatMap { ["login","quota","model","timeout","stopped","other"].contains($0) ? $0 : nil }
            if let usage, min(usage.input_tokens, usage.output_tokens, usage.cached_input_tokens ?? 0) >= 0 {
                result.usage = .init(input: usage.input_tokens, cached: usage.cached_input_tokens ?? 0, output: usage.output_tokens)
            }
            return result
        }
    }
}
