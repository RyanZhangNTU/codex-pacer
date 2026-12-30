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

/// The page to keep open while agents work: what today has used, a row per
/// running task with what it does now, what is left of each quota and the tasks
/// that ended last. Each part opens the page with more.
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
        PageHeader(title: SettingsPane.overview.title) {
            Button { model.refreshQuota(); model.refreshTaskSources() } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.main).help(L10n.text("common.refresh")).accessibilityLabel(L10n.text("common.refresh"))
        }
        UpdateBanner(updater: updater, showWays: { open(.about) })
        if !attention.isEmpty { attentionCard }
        if let hint = CodexCompactionHint(model: model, pane: .overview) { MainCard { hint } }
        if model.enabledProviders.isEmpty { MainCard { CardRow(title: L10n.text("provider.none_enabled")) } }
        WidthReader { width in
            if state.connected {
                MainSection(title: historyLabel("today"), open: { open(.stats) }, help: L10n.text("main.quota.trend")) {
                    OverviewTodayCard(usage: state.day.today?.usage, quotas: state.day.today?.quota ?? [:]) { open(.stats) }
                }
            }
            let quota = TaskColumn.quota(for: Set(listing.cards.map(\.task.provider) + listing.endings.map(\.provider)))
            running(listing, TaskColumn.running(width, quota: quota))
            if !model.enabledProviders.isEmpty {
                MainSection(title: SettingsPane.quota.title, open: { open(.quota) }) {
                    OverviewQuotaCard(model: model) { provider in
                        if HistoryQuotaCard.covers(provider) { openQuota(provider) } else { open(SettingsPane(provider: provider)) }
                    }
                }
            }
            if !listing.endings.isEmpty {
                let columns = TaskColumn.endings(width, quota: quota)
                MainSection(title: L10n.text("overview.ended"), open: state.connected ? { open(.tasks) } : nil, help: L10n.text("overview.all_tasks")) {
                    TaskColumnNames(columns: columns)
                } content: {
                    OverviewEndingsCard(items: listing.endings, columns: columns, now: model.now,
                                        openTask: { openTask(HistoryTaskLink($0)) }, chat: chat)
                }
            }
        }
    }

    private func running(_ listing: Listing, _ columns: [TaskColumn]) -> some View {
        MainSection(title: L10n.text("main.overview.running"), note: listing.active > 0 ? HistoryFormat.count(listing.active) : nil) {
            if listing.active > 0 { TaskColumnNames(columns: columns) }
        } content: {
            if listing.cards.isEmpty {
                Text(L10n.text("activity.no_tasks")).font(.system(size: 12.5)).foregroundStyle(.secondary).padding(.horizontal, 4)
            } else {
                VStack(spacing: 0) {
                    ForEach(listing.cards, id: \.task.id) { item in
                        if item.task.id != listing.cards.first?.task.id { RowDivider() }
                        row(item, columns)
                    }
                }.mainCardSurface(radius: 14)
            }
        }
    }

    private func row(_ item: Listing.Card, _ columns: [TaskColumn]) -> some View {
        OverviewTaskRow(task: item.task, icon: item.icon, icons: item.icons, columns: columns,
                        time: OverviewTime(runs: state.reads, now: { [state] in state.now() }),
                        links: .init(task: item.page.map(opens), chat: chat(item.task.id), runs: item.runs.mapValues(opens)))
            .equatable()
    }

    private func opens(_ page: HistoryTaskPage) -> () -> Void { { openTask(HistoryTaskLink(page.task, now: state.now())) } }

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
            /// Of its Codex runs, by the island's id.
            let icons: [String: OverviewTaskIcon.Value]
            let runs: [String: HistoryTaskPage]
        }
        private(set) var cards: [Card] = []
        let endings: [OverviewEnding]
        /// Running and waiting tasks.
        var active: Int { cards.filter { $0.task.state != .unconfirmed }.count }

        init(_ presentation: ActivityTaskPresentation, _ state: OverviewState, hidesProjects: Bool) {
            let live = state.live
            // A thread on a host has an id for every host it may be on, of which only one has records.
            func shown<T>(_ values: [String: T]) -> [String: T] {
                Dictionary(values.compactMap { id, value in live.ids[id].map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
            }
            let pages = shown(live.tasks.pages), runs = shown(live.tasks.runs), details = shown(live.details)
            for row in presentation.rows where !OverviewEnding.covers(row) {
                let activity = row.activity, group = presentation.groups.first { $0.primary.id == activity.id }, page = pages[activity.id]
                let members = Dictionary((group?.members ?? [activity]).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let icons = Dictionary(row.delegations.map { ($0.activity.id, OverviewTaskIcon.Value($0)) }, uniquingKeysWith: { first, _ in first })
                var detail = details[activity.id] ?? .init()
                for run in icons.keys { detail.commands.merge(details[run]?.commands ?? [:]) { first, _ in first } }
                let task = OverviewTask(row, requestedAt: presentation.requests.first { members[$0.activity.id] != nil }?.detectedAt,
                                        hidesProject: hidesProjects, page: page, detail: detail,
                                        children: page?.agents.isEmpty == false ? live.ids.compactMapValues { members[$0] } : [:],
                                        pages: pages, runs: runs, ended: group?.endedRuns ?? [])
                cards.append(Card(task: task, icon: .init(row), page: page, icons: icons, runs: pages.filter { icons[$0.key] != nil }))
            }
            // Tasks with nothing known about them go last.
            cards = cards.filter { $0.task.state != .unconfirmed } + cards.filter { $0.task.state == .unconfirmed }
            endings = OverviewEnding.list(presentation.rows, history: state.day.today?.ended ?? [], ids: live.ids, titles: state.day.titles,
                                          names: state.day.names, hidesProject: hidesProjects)
        }
    }
}
