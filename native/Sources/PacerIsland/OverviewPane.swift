import AppKit
import PacerCore
import SwiftUI

/// Something on Overview that needs the user, with the one action that fixes it.
struct OverviewAttention: Identifiable {
    let id: String
    let title: String
    let detail: String
    let action: String
    let perform: () -> Void
}

/// Reads what Overview shows and holds the task page opened from it.
struct OverviewPane: View {
    @ObservedObject var model: IslandModel
    @ObservedObject var updater: AppUpdater
    let attention: [OverviewAttention]
    /// The task page open on top.
    @Binding var task: HistoryTaskLink?
    let open: (SettingsPane) -> Void
    var openQuota: (AgentProvider) -> Void = { _ in }
    @StateObject var state = OverviewState()

    var body: some View {
        let tasks = model.taskPresentation
        ZStack {
            // It stays under an open task, so Back returns to the same place.
            OverviewScreen(model: model, updater: updater, state: state, tasks: tasks, attention: attention,
                           openTask: { task = $0 }, open: open, openQuota: openQuota)
                .opacity(task == nil ? 1 : 0).allowsHitTesting(task == nil).accessibilityHidden(task != nil)
            if let task {
                HistoryPane(model: model, state: HistoryPageState(pane: .tasks, task: task), back: { self.task = nil }).id(task)
            }
        }
        .background(HistoryWindowVisibility { state.setVisible($0) }.frame(width: 0, height: 0))
        .onAppear { connect() }
        .onChange(of: HistoryPane.Sources(model)) { connect() }
        .onChange(of: OverviewState.Following(model.activities, in: tasks), initial: true) { _, value in state.follow(value) }
        .onChange(of: task, initial: true) { _, value in state.setCovered(value != nil) }
        .onDisappear { state.leave() }
    }

    private func connect() { state.connect(HistoryPane.Sources.actions(model), hidden: model.hideProjects) }
}

/// The page to keep open while agents work. From the top: anything that needs
/// the user, what is left of each quota, the running tasks with what they do
/// now, the ones that ended last and today's numbers.
struct OverviewScreen: View {
    @ObservedObject var model: IslandModel
    @ObservedObject var updater: AppUpdater
    @ObservedObject var state: OverviewState
    let tasks: ActivityTaskPresentation
    let attention: [OverviewAttention]
    let openTask: (HistoryTaskLink) -> Void
    let open: (SettingsPane) -> Void
    let openQuota: (AgentProvider) -> Void

    var body: some View { MainPage(maxWidth: 900) { content } }

    @ViewBuilder var content: some View {
        let listing = Listing(tasks, state, hidesProjects: model.hideProjects)
        PageHeader(title: SettingsPane.overview.title, subtitle: model.now.formatted(.dateTime.month().day().weekday(.wide).locale(L10n.locale))) {
            Button { model.refreshQuota(); model.refreshTaskSources() } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.main).help(L10n.text("common.refresh")).accessibilityLabel(L10n.text("common.refresh"))
        }
        UpdateBanner(updater: updater, showWays: { open(.about) })
        if !attention.isEmpty { attentionCard }
        if let hint = CodexCompactionHint(model: model, pane: .overview) { MainCard { hint } }
        if model.enabledProviders.isEmpty {
            MainCard { CardRow(title: L10n.text("provider.none_enabled")) }
        } else {
            OverviewQuotaCard(model: model, today: state.quotaToday) { provider in
                if HistoryQuotaCard.covers(provider) { openQuota(provider) } else { open(SettingsPane(provider: provider)) }
            }
        }
        OverviewSection(title: L10n.text("main.overview.running"), count: listing.active) {
            if listing.cards.isEmpty {
                Text(L10n.text("activity.no_tasks")).font(.system(size: 12.5)).foregroundStyle(.secondary).padding(.horizontal, 4)
            } else {
                VStack(spacing: 12) { ForEach(listing.cards, id: \.task.id) { card($0) } }
            }
        }
        if !listing.endings.isEmpty {
            OverviewSection(title: L10n.text("overview.ended"), link: state.connected ? L10n.text("overview.all_tasks") : nil,
                            open: { open(.tasks) }) {
                OverviewEndingsCard(items: listing.endings, now: model.now, openTask: { openTask(HistoryTaskLink($0)) }, chat: chat)
            }
        }
        if let today = state.day.today, today.usage.tasks > 0 || today.usage.tokens.total > 0 {
            OverviewSection(title: historyLabel("today"), link: L10n.text("main.quota.trend"), open: { open(.stats) }) {
                OverviewTodayCard(today: today)
            }
        }
    }

    private func card(_ item: Listing.Card) -> some View {
        OverviewTaskCard(task: item.task, icon: item.icon, page: item.page, pending: item.pending,
                         time: OverviewTime(runs: state.reads, now: { [state] in state.now() }),
                         links: .init(task: item.page.map { page in { openTask(HistoryTaskLink(page.task, now: state.now())) } },
                                      chat: chat(item.task.id)))
            .equatable()
    }

    /// Opens the conversation; the task is looked up again, as it moves on.
    private func chat(_ id: String) -> (() -> Void)? {
        guard let activity = model.activities.first(where: { $0.id == id }), model.canOpen(activity) else { return nil }
        return { [model] in if let activity = model.activities.first(where: { $0.id == id }) { model.open(activity) } }
    }

    private var attentionCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(attention.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Rectangle().fill(MainPalette.attention.opacity(0.16)).frame(height: 1) }
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.circle").font(.system(size: 16, weight: .medium))
                        .foregroundStyle(MainPalette.attention).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).font(.system(size: 13, weight: .semibold))
                        Text(item.detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button(item.action, action: item.perform).buttonStyle(.main)
                }
                .padding(.vertical, 11)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 16)
        .background(MainPalette.attention.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(MainPalette.attention.opacity(0.25)))
    }

    // MARK: Tasks

    /// The island's rows with what History knows of them.
    @MainActor struct Listing {
        struct Card {
            let task: OverviewTask
            let icon: OverviewTaskIcon.Value
            let page: HistoryTaskPage?
            let pending: Bool
        }
        private(set) var cards: [Card] = []
        let endings: [OverviewEnding]
        /// Running and waiting tasks.
        var active: Int { cards.filter { $0.task.state != .unconfirmed }.count }

        init(_ presentation: ActivityTaskPresentation, _ state: OverviewState, hidesProjects: Bool) {
            let live = state.live
            let records = Dictionary(live.ids.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            for row in presentation.rows where !OverviewEnding.covers(row) {
                let activity = row.activity, id = records[activity.id]
                let members = presentation.groups.first { $0.primary.id == activity.id }?.members ?? []
                let children = Dictionary(members.compactMap { child in records[child.id].map { ($0, child) } }, uniquingKeysWith: { first, _ in first })
                let ids = Set(members.map(\.id) + [activity.id])
                let task = OverviewTask(row, requestedAt: presentation.requests.first { ids.contains($0.activity.id) }?.detectedAt,
                                        hidesProject: hidesProjects, page: id.flatMap { live.tasks.pages[$0] },
                                        detail: id.flatMap { live.details[$0] } ?? .init(), children: children)
                cards.append(Card(task: task, icon: .init(row), page: id.flatMap { live.tasks.pages[$0] }, pending: state.pending(activity)))
            }
            // Tasks with nothing known about them go last.
            cards = cards.filter { $0.task.state != .unconfirmed } + cards.filter { $0.task.state == .unconfirmed }
            endings = OverviewEnding.list(presentation.rows, history: state.day.today?.ended ?? [], ids: live.ids, titles: state.day.titles,
                                          names: state.day.names, hidesProject: hidesProjects)
        }
    }
}

/// A part of the page: a gray label above its cards, as on the other pages,
/// and a link to the page with more of it.
struct OverviewSection<Content: View>: View {
    let title: String
    var count: Int?
    var link: String?
    var open: () -> Void = {}
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                if let count, count > 0 { Text(String(count)).font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit() }
                Spacer(minLength: 8)
                if let link { Button(link, action: open).buttonStyle(.link).font(.system(size: 12)) }
            }
            .frame(minHeight: 20).padding(.horizontal, 4)
            content
        }
    }
}
