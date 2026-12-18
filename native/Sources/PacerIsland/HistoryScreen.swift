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
    private let spacing: CGFloat = 6

    // Size each column once from the localized values on this page. The
    // title can wrap, and the whole table can scroll in a narrow window.
    private func values(_ row: HistoryTaskRow?) -> [String] {
        guard let row else {
            return ["at", "model", "run", "speed", "tokens", "hitShort", "quota", "result"].map { historyLabel($0) }
        }
        return [F.time(row.start) + "–" + F.time(row.last), ModelDisplay.name(row.model ?? "—", provider: row.provider),
                F.duration(row.usage.runningMS), F.rate(row.rate.median), F.tokens(Double(row.usage.tokens.total)),
                F.percent(row.usage.tokens.hitPercent), F.amount(row.usage), historyLabel(row.result.rawValue)]
    }
    private func widths(_ rows: [[String]]) -> [CGFloat] {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        return rows[0].indices.map { i in
            let maximum = rows.map { ($0[i] as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            return ceil(maximum) + 2
        }
    }

    var body: some View {
        HistoryCard {
            HistoryHeading("tasks", day.count == 1 ? historyLabel("singleTask") : historyLabel("tasksHint", F.count(day.count)))
            let header = values(nil)
            let rows = day.tasks.map { values($0) }
            let widths = widths([header] + rows)
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    cells(nil, header, widths).foregroundStyle(.secondary).padding(.bottom, 6)
                    ForEach(day.tasks.indices, id: \.self) { i in
                        let task = day.tasks[i]
                        Divider()
                        Button { state.openTask(task.id) } label: {
                            cells(task, rows[i], widths).padding(.vertical, 5).frame(minHeight: 46).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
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

    private func cells(_ row: HistoryTaskRow?, _ values: [String], _ widths: [CGFloat]) -> some View {
        HStack(spacing: spacing) {
            Text(values[0]).frame(width: widths[0], alignment: .leading)
            HStack(spacing: 5) {
                if let row {
                    Circle().fill(row.provider.tint).frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.live.titles[row.id] ?? row.project ?? L10n.text("activity.hidden_name"))
                        let count = row.usage.requests == 1 ? historyLabel("singleRequest") : historyLabel("requestCount", F.count(row.usage.requests))
                        let project = state.live.titles[row.id].flatMap { $0 == row.project ? nil : row.project }
                        Text([project, row.host == nil ? nil : historyLabel("remote"), count].compactMap { $0 }.joined(separator: " · "))
                            .foregroundStyle(.secondary)
                    }
                } else { Text(historyLabel("tasks")) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .containerRelativeFrame(.horizontal) { width, _ in
                max(104, width - widths.reduce(0,+) - CGFloat(widths.count) * spacing)
            }
            ForEach(1..<values.count, id: \.self) { i in
                let cell = Text(values[i]).frame(width: widths[i], alignment: .leading)
                if i == 3 {
                    cell.help(historyLabel(row?.rate.basis.rawValue ?? "speed"))
                } else if i == values.count - 1 {
                    cell.foregroundStyle(row?.result == .completed ? Color.green : Color.secondary)
                } else { cell }
            }
        }.font(.system(size: 12)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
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
