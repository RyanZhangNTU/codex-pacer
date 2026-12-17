import SwiftUI
import PacerCore

struct HistoryScreen: View {
    @ObservedObject var state: HistoryPageState
    var model: IslandModel?
    var body: some View {
        ScrollViewReader { proxy in
            MainPage(maxWidth: 900) { content }
                .id(state.route.task ?? state.query.period.rawValue)
                .onChange(of: state.page?.summary?.start, initial: true) { _, _ in
                    if state.resetDetails { proxy.scrollTo("history-current", anchor: .center) }
                }
        }
        .sheet(isPresented: $state.confirmsClear) {
            HistoryClearConfirmation(state: state)
        }
    }

    @ViewBuilder var content: some View {
        if let error = state.failure {
            HStack {
                Text(historyLabel(error)).historyNote()
                Button(L10n.text("connections.retry")) { state.reload() }.buttonStyle(.main)
            }
        }
        if let task = state.page?.task {
            HistoryTaskView(state: state, page: task)
        } else if state.route.task != nil {
            HStack {
                HistoryArrow { state.back() }
                Text(historyLabel(state.page == nil ? "load" : "emptyTask")).historyNote()
            }
        } else {
            header
            if let data = state.page, let summary = data.summary {
                filters(data)
                if let period = data.period, !period.insights.isEmpty { highlights(period) }
                if summary.usage != nil || (state.query.project == nil && summary.quota.contains(where: { $0.total.observed != nil })) {
                    HistoryUsageCard(state: state, summary: summary)
                } else {
                    MainCard { CardRow(title: historyLabel("empty")) }
                }
                if let day = data.day {
                    if day.count > 0 { HistoryTasks(state: state, day: day) }
                } else if let period = data.period {
                    HistoryQuotaCard(state: state, summary: summary, model: model)
                    HistoryPeriodDetails(state: state, page: period)
                    HistorySpending(state: state, summary: summary, model: model)
                }
            } else if !state.hasStore {
                HistoryQuotaCard(state: state, summary: nil, model: model)
                HistorySpending(state: state, summary: nil, model: model)
            } else if state.failure == nil {
                ProgressView(historyLabel("load")).controlSize(.small).frame(maxWidth: .infinity)
            }
            if state.hasStore { records }
        }
    }

    private var header: some View {
        let summary = state.page?.summary
        return PageHeader(title: SettingsPane.history.title, subtitle: summary?.title) {
            if state.canGoBack { HistoryArrow { state.back() }.accessibilityLabel(historyLabel("back")) }
        } trailing: {
            HStack(spacing: 6) {
                MainSegmented(options: [(.day, historyLabel("day")), (.week, historyLabel("week")), (.month, historyLabel("month"))],
                              selection: state.binding(\.period), label: SettingsPane.history.title)
                HistoryArrow { if let back = summary?.back { state.jump(back) } }.disabled(summary == nil)
                HistoryArrow(next: true) { if let next = summary?.next { state.jump(next) } }.disabled(summary?.next == nil)
            }
        }
    }

    private func filters(_ data: HistoryDisplay) -> some View {
        var providers = data.providers
        if let active = state.query.provider, !providers.contains(active) { providers.append(active) }
        let selected = data.folders.first { $0.name == state.query.project && $0.host == state.query.host }
        let folder = Binding<HistoryFolder?>(get: { selected }, set: { choice in
            state.update { $0.project = choice?.name; $0.host = choice?.host }
        })
        return HStack(spacing: 6) {
            HistoryChip(provider: nil, selected: state.query.provider == nil) { state.update { $0.provider = nil } }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(providers, id: \.self) { p in
                        HistoryChip(provider: p, selected: p == state.query.provider) { state.update { $0.provider = p } }
                    }
                }
            }.frame(height: 26)
            if !state.query.hideProjectNames {
                OutlineMenu(title: historyLabel("project"), selection: folder,
                            options: [(nil, historyLabel("allProjects"))] + data.folders.map { ($0, $0.name) },
                            selectionLabel: state.query.project)
                    .frame(maxWidth: 190, alignment: .trailing)
            }
        }
    }

    private func highlights(_ page: HistoryPeriodPage) -> some View {
        HistoryCard {
            HistoryHeading("insights", page.summary.next == nil ? historyLabel(page.summary.period == .week ? "thisWeek" : "thisMonth") : page.summary.title)
            VStack(spacing: 0) {
                ForEach(page.insights.indices, id: \.self) { index in
                    let item = page.insights[index]
                    if index > 0 { Divider() }
                    HStack(spacing: 12) {
                        Image(systemName: symbol(item)).foregroundStyle(item.severity == .attention ? MainPalette.attention : .secondary)
                            .frame(width: 26, height: 26).background(MainPalette.fill, in: RoundedRectangle(cornerRadius: 7))
                        Text(item.text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }.frame(minHeight: 42)
                }
            }
        }
    }
    private func symbol(_ item: HistoryInsight) -> String {
        switch item.kind {
        case .exhausted, .allowance: "gauge.with.dots.needle.33percent"
        case .slower: "speedometer"
        case .rewrites: "arrow.clockwise"
        case .time: "clock"
        case .tokens: "chart.bar"
        }
    }

    var records: some View {
        HistoryRecordingCard(state: state, status: state.importStatus)
    }
}

private struct HistoryRecordingCard: View {
    @ObservedObject var state: HistoryPageState
    @ObservedObject var status: HistoryImportStatus
    var body: some View {
        MainCard(title: historyLabel("record"), footer: historyLabel("privacy")) {
            if let row = status.row {
                VStack(alignment: .leading, spacing: 5) {
                    CardRow(title: historyLabel("importTitle"), detail: row.detail) {
                        if let action = row.action {
                            Button(historyLabel(action)) { state.importAction() }.buttonStyle(.main)
                        }
                    }
                    if let fraction = row.fraction {
                        ProgressView(value: fraction).progressViewStyle(.linear).controlSize(.small)
                            .accessibilityLabel(historyLabel("importTitle")).accessibilityValue(row.detail)
                    }
                }
            }
            CardPicker(title: historyLabel("keep"), selection: Binding(get: { state.retention },
                set: { choice in Task { await state.setRetention(choice) } }),
                options: HistoryRetention.allCases.map { value in
                    (value, value == .year ? historyLabel("year") : value == .twoYears ? historyLabel("twoYears")
                        : historyLabel("days", HistoryFormat.count(value.rawValue)))
                })
            CardRow(title: historyLabel("exportTitle")) {
                Button(historyLabel("export")) { state.save() }.buttonStyle(.main).disabled(state.page?.summary == nil)
            }
            CardRow(title: historyLabel("remove")) {
                Button(historyLabel("clear")) { state.confirmsClear = true }.buttonStyle(.main).foregroundStyle(.red)
            }
        }.disabled(state.busy)
    }
}

struct HistoryClearConfirmation: View {
    @ObservedObject var state: HistoryPageState
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(historyLabel("confirm")).font(.headline)
            Text(historyLabel("consequence")).font(.body).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L10n.text("common.cancel")) { state.confirmsClear = false }.keyboardShortcut(.cancelAction)
                Button(historyLabel("remove"), role: .destructive) {
                    state.confirmsClear = false
                    Task { await state.clear() }
                }.buttonStyle(.borderedProminent).tint(.red)
            }
        }.padding(24).frame(width: 414).background(MainPalette.card)
    }
}

struct HistoryTasks: View {
    @ObservedObject var state: HistoryPageState
    let day: HistoryDayPage
    private typealias F = HistoryFormat
    var body: some View {
        HistoryCard {
            HistoryHeading("tasks", day.count == 1 ? historyLabel("singleTask") : historyLabel("tasksHint", F.count(day.count)))
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    cells(nil).foregroundStyle(.secondary).padding(.bottom, 6)
                    ForEach(day.tasks, id: \.id) { task in
                        Divider()
                        Button { state.openTask(task.id) } label: {
                            cells(task).frame(minHeight: 46).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.frame(minWidth: 656, alignment: .leading)
            }
            if day.count > 60 {
                HStack {
                    HistoryArrow { state.offset(day.offset - 60) }.disabled(day.offset == 0)
                    Text(historyLabel("offset", F.count(day.offset + 1), F.count(day.offset + day.tasks.count), F.count(day.count)))
                    HistoryArrow(next: true) { state.offset(day.offset + 60) }.disabled(day.offset + day.tasks.count >= day.count)
                }
            }
        }
    }

    private func cells(_ row: HistoryTaskRow?) -> some View {
        HStack(spacing: 3.5) {
            Text(row.map { F.time($0.start) + "–" + F.time($0.last) } ?? historyLabel("at")).frame(width: 76, alignment: .leading)
            HStack(spacing: 5) {
                if let row {
                    Circle().fill(row.provider.tint).frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.live.titles[row.id] ?? row.project ?? L10n.text("activity.hidden_name"))
                            .lineLimit(1)
                        HStack(spacing: 0) {
                            if let project = row.project, let title = state.live.titles[row.id], title != project {
                                Text(project)
                                Text(" · ")
                            }
                            if row.host != nil { Text(historyLabel("remote") + " · ") }
                            Text(row.usage.requests == 1 ? historyLabel("singleRequest") : historyLabel("requestCount", F.count(row.usage.requests)))
                                .layoutPriority(1)
                        }.foregroundStyle(.secondary)
                    }
                } else { Text(historyLabel("tasks")) }
            }.frame(width: 170, alignment: .leading)
            Text(row.map { ModelDisplay.name($0.model ?? "—", provider: $0.provider) } ?? historyLabel("model")).frame(width: 58, alignment: .leading)
            Text(row.map { F.duration($0.usage.runningMS) } ?? historyLabel("run")).frame(width: 67, alignment: .leading)
            Text(row.map { F.rate($0.rate.median) } ?? historyLabel("speed")).frame(width: 46, alignment: .leading)
                .help(historyLabel(row?.rate.basis.rawValue ?? "speed"))
            Text(row.map { F.tokens(Double($0.usage.tokens.total)) } ?? historyLabel("tokens")).frame(width: 42, alignment: .leading)
            Text(row.map { F.percent($0.usage.tokens.hitPercent) } ?? historyLabel("hitShort")).frame(width: 49, alignment: .leading)
            Text(row.map { F.amount($0.usage) } ?? historyLabel("quota")).frame(width: 54, alignment: .leading)
            Text(historyLabel(row?.result.rawValue ?? "result")).frame(width: 66, alignment: .leading)
                .foregroundStyle(row?.result == .completed ? Color.green : Color.secondary)
        }.historyTableRow()
    }
}

enum HistoryImportRow {
    case idle(Int64, Set<AgentProvider>)
    case running(Int64, Int64)
    case stopped(Int64)
    case done(HistoryImportResult)

    init?(_ estimate: HistoryImportEstimate) {
        if let result = estimate.completed { self = .done(result) }
        else if estimate.stopped { self = .stopped(estimate.bytes) }
        else if estimate.available { self = .idle(estimate.bytes, estimate.providers) }
        else { return nil }
    }
    var action: String? {
        switch self {
        case .idle: "importStart"
        case .running: "importStop"
        case .stopped: "importResume"
        case .done: nil
        }
    }
    var fraction: Double? {
        if case .running(let read, let total) = self { return total > 0 ? min(1, Double(read) / Double(total)) : 1 }
        return nil
    }
    static func providerNames(_ providers: Set<AgentProvider>, language: AppLanguage = L10n.language) -> String {
        let names = [AgentProvider.codex, .claude, .deepseek].filter(providers.contains)
            .map { $0 == .claude ? "Claude Code" : $0.displayName }
        switch names.count {
        case 3: return L10n.text("history.importThree", names[0], names[1], names[2], language: language)
        case 2: return L10n.text("history.importTwo", names[0], names[1], language: language)
        default: return names.first ?? ""
        }
    }
    var detail: String {
        func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        func day(_ n: Int) -> String { L10n.format(HistoryFormat.date(n), .dateTime.month(.abbreviated).day()) }
        switch self {
        case .idle(let n, let providers):
            return historyLabel("importIdle", Self.providerNames(providers), size(n))
        case .running(let read, let total): return historyLabel("importReading", size(read), size(total))
        case .stopped(let n): return historyLabel("importStopped", size(n))
        case .done(let result):
            let failures = result.skippedFiles.values.reduce(0, +)
            var label = historyLabel("importEmpty")
            if let first = result.first, let last = result.last {
                label = historyLabel("importDone", day(first), day(last))
            }
            if failures > 0 {
                label += historyLabel(failures == 1 ? "importMissOne" : "importMiss", HistoryFormat.count(failures))
            }
            return label
        }
    }
}
