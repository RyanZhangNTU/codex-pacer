import AppKit
import SwiftUI
import PacerCore
import PacerMacSupport

@MainActor
final class HerdrMonitor: ObservableObject {
    @Published private(set) var agents: [HerdrAgent] = []
    @Published private(set) var connected = false
    @Published private(set) var discovered = false
    private(set) var connectionRevision = 0
    var onUpdate: (([HerdrAgent], Bool) -> Void)?
    private var polling: Task<Void, Never>?
    private var generation = 0
    private let read: @Sendable (String) throws -> [HerdrAgent]
    private let wait: @MainActor () async throws -> Void

    init(read: @escaping @Sendable (String) throws -> [HerdrAgent] = {
        try HerdrAppClient.read(socketPath: $0)
    }, wait: @escaping @MainActor () async throws -> Void = {
        try await Task.sleep(for: .seconds(2))
    }) {
        self.read = read
        self.wait = wait
    }

    private actor ReadChannel {
        static let shared = ReadChannel()

        func read(path: String, using read: @Sendable (String) throws -> [HerdrAgent]) -> Result<[HerdrAgent], Error> {
            Result {
                try Task.checkCancellation()
                return try read(path)
            }
        }
    }

    func start() {
        guard polling == nil else { return }
        generation += 1
        let ticket = generation
        let path = HerdrAppClient.socketPath()
        discovered = discovered || FileManager.default.fileExists(atPath: path)
            || NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.herdr.app") != nil
        let read = self.read
        let wait = self.wait
        polling = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                let result = await ReadChannel.shared.read(path: path, using: read)
                guard !Task.isCancelled, self?.generation == ticket else { return }
                self?.receive(result, path: path)
                do { try await wait() } catch { return }
            }
        }
    }

    private func receive(_ result: Result<[HerdrAgent], Error>, path: String) {
        let previousAgents = agents
        let wasConnected = connected
        switch result {
        case .success(let agents):
            if self.agents != agents { self.agents = agents }
            connected = true
            discovered = true
        case .failure:
            connected = false
            if FileManager.default.fileExists(atPath: path) { discovered = true }
        }
        if connected != wasConnected { connectionRevision += 1 }
        if agents != previousAgents || connected != wasConnected { onUpdate?(agents, connected) }
    }

    func canOpen(_ agent: HerdrAgent) -> Bool {
        connected && agents.contains { $0.id == agent.id && $0.terminal == agent.terminal && $0.app == agent.app }
    }

    deinit {
        polling?.cancel()
    }

    func stop() {
        generation += 1
        polling?.cancel()
        polling = nil
        if connected { connectionRevision += 1 }
        connected = false
        onUpdate?(agents, false)
    }
}

struct HerdrSection: View {
    @ObservedObject var model: IslandModel
    @ObservedObject var monitor: HerdrMonitor

    var body: some View {
        if monitor.discovered {
            Hairline().padding(.horizontal, IslandMetrics.rowInset).padding(.vertical, 10)
            VStack(alignment: .leading, spacing: 6) {
                IslandSectionHeader(title: "Herdr", detail: monitor.connected ? "\(monitor.agents.count)" : L10n.text("herdr.disconnected")) {
                    EmptyView()
                }
                if !monitor.connected {
                    Text(L10n.text("herdr.offline"))
                        .font(.system(size: 11)).foregroundStyle(PacerPalette.attention)
                        .fixedSize(horizontal: false, vertical: true)
                } else if monitor.agents.isEmpty {
                    Text(L10n.text("herdr.empty")).font(.system(size: 12)).foregroundStyle(PacerPalette.secondary)
                }
                if let error = model.herdrNavigationError {
                    Text(error).font(.system(size: 11)).foregroundStyle(PacerPalette.attention)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(monitor.agents) { agent in
                    Button { model.openHerdrAgent(agent) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Circle().fill(tint(agent.status)).frame(width: 6, height: 6)
                                Text(agent.app ?? "Agent").font(.system(size: 12, weight: .semibold))
                                Text(agent.displayTitle).font(.system(size: 12)).lineLimit(1)
                                Spacer(minLength: 4)
                                Text(monitor.connected ? L10n.text("herdr.status.\(agent.status.rawValue)") : L10n.text("herdr.stale"))
                                    .font(.system(size: 11)).foregroundStyle(monitor.connected ? tint(agent.status) : PacerPalette.secondary)
                                if model.openingHerdrAgentIDs.contains(agent.id) {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.up.right.square").font(.system(size: 10)).foregroundStyle(PacerPalette.secondary)
                                }
                            }
                            Text("\(agent.machine ?? L10n.text("herdr.local")) · \(agent.space) · \(agent.tab) · \(agent.terminal)")
                                .font(.system(size: 10)).foregroundStyle(PacerPalette.secondary).lineLimit(1)
                        }
                        .opacity(monitor.connected ? 1 : 0.5)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!monitor.canOpen(agent) || model.openingHerdrAgentIDs.contains(agent.id))
                    .help(L10n.text("herdr.open_help") + "\n" + L10n.text("herdr.status_help"))
                }
            }
            .padding(.horizontal, IslandMetrics.rowInset)
        }
    }

    private func tint(_ status: HerdrAgent.Status) -> Color {
        guard monitor.connected else { return PacerPalette.secondary }
        switch status {
        case .working: return .blue
        case .blocked: return PacerPalette.attention
        case .done: return .green
        case .idle, .unknown: return PacerPalette.secondary
        }
    }
}
