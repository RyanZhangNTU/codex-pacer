import Foundation
import PacerCore
import PacerMacSupport

/// Herdr 已在本机汇总远端终端的状态，不需要另建 SSH 连接或读取终端正文。
struct HerdrActivityState {
    private struct Entry {
        var activity: SessionActivity
        let terminal: String
        var status: HerdrAgent.Status
        var turn = 0
        var started: Date
    }
    private var entries: [String: Entry] = [:]
    private var connected = false

    var activities: [SessionActivity] { entries.values.map(\.activity).sorted { $0.id < $1.id } }

    func terminal(for activity: SessionActivity) -> String? {
        guard connected, activity.provider == .codex else { return nil }
        return entries.values.first {
            $0.activity.id == activity.id && $0.activity.sourceHostID == activity.sourceHostID
        }?.terminal
    }

    mutating func update(_ agents: [HerdrAgent], connected: Bool, at now: Date) {
        self.connected = connected
        guard connected else {
            for id in Array(entries.keys) { entries[id]?.activity.markSourceUnavailable() }
            return
        }
        // 本机会话已有 Pacer hooks，不能再按终端重复计数。
        let remote = agents.filter { $0.machine?.isEmpty == false && $0.app == "codex" }
        let present = Set(remote.map(\.id))
        entries = entries.filter { present.contains($0.key) }
        for agent in remote {
            guard var entry = entries[agent.id] ?? makeEntry(agent, at: now) else { continue }
            let wasActive = [.working, .blocked].contains(entry.status)
            if [.working, .blocked].contains(agent.status), !wasActive {
                entry.turn += 1
                entry.started = now
            }
            let turnID = "herdr-turn-\(entry.turn)"
            entry.activity.applyObservedTitle(agent.displayTitle, project: agent.space)
            switch agent.status {
            case .working, .blocked:
                entry.activity.applyObservedTurn(agent.status == .working ? .working(.working) : .waiting(.input),
                    id: turnID, started: entry.started, at: now, live: false)
            case .done:
                // 首次看到历史终端不创建完成卡，只有已观察到的活动轮次才能结束。
                if wasActive {
                    entry.activity.applyObservedTurn(.finished, id: turnID, started: entry.started, at: now, live: false)
                }
            case .idle, .unknown:
                entry.activity.markSourceUnavailable()
            }
            entry.status = agent.status
            entries[agent.id] = entry
        }
    }

    private func makeEntry(_ agent: HerdrAgent, at now: Date) -> Entry? {
        guard [.working, .blocked].contains(agent.status), let machine = agent.machine else { return nil }
        var activity = SessionActivity(id: "herdr:" + agent.id + ":terminal", project: agent.space,
            sourceHost: machine, sourceHostID: "herdr:" + machine)
        activity.setCodexOrigin(.init(embedded: true, ignored: false))
        return Entry(activity: activity, terminal: agent.terminal, status: agent.status, started: now)
    }
}
