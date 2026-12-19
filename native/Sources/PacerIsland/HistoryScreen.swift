import SwiftUI
import PacerCore

struct HistoryScreen: View {
    @ObservedObject var state: HistoryPageState
    var model: IslandModel?
    var openRecording: () -> Void = {}

    var body: some View {
        screen.background(HistoryWindowVisibility { state.setLiveVisible($0) }.frame(width: 0, height: 0))
    }

    @ViewBuilder private var screen: some View {
        if state.pane == .general {
            failure
            records.sheet(isPresented: $state.confirmsClear) { HistoryClearConfirmation(state: state) }
        } else if state.pane == .tasks {
            // Keep the scroll view mounted underneath the detail so Back restores
            // the exact viewport, including horizontally scrolled columns.
            ZStack {
                // Another page of the list opens at its top; Back keeps the place.
                MainPage(maxWidth: 900, resetScroll: state.list?.offset) { tasks }
                    .opacity(state.route.task == nil ? 1 : 0)
                    .allowsHitTesting(state.route.task == nil)
                    .accessibilityHidden(state.route.task != nil)
                if state.route.task != nil {
                    MainPage(maxWidth: 900) { detail }
                }
            }
        } else {
            MainPage(maxWidth: 900) { content }
        }
    }

    @ViewBuilder private var failure: some View {
        if let error = state.failure {
            HStack {
                Text(historyLabel(error)).historyNote()
                Button(L10n.text("connections.retry")) { state.reload() }.buttonStyle(.main)
            }
        }
    }

    @ViewBuilder var content: some View {
        switch state.pane {
        case .tasks:
            if state.route.task == nil { tasks } else { detail }
        case .quota:
            HistoryQuotaCard(state: state, readings: state.page?.quota ?? [], model: model)
            failure
        case .general:
            records
        default:
            stats
        }
    }

    @ViewBuilder private var detail: some View {
        failure
        if let task = state.page?.task {
            HistoryTaskView(state: state, page: task, model: model)
        } else {
            HStack {
                HistoryArrow { state.back() }
                Text(historyLabel(state.page == nil ? "load" : "emptyTask")).historyNote()
            }
        }
    }

    @ViewBuilder private var stats: some View {
        let summary = state.page?.summary
        PageHeader(title: SettingsPane.stats.title, subtitle: summary?.title) {
            HStack(spacing: 6) {
                MainSegmented(options: [(.week, historyLabel("week")), (.month, historyLabel("month"))],
                              selection: state.binding(\.period), label: SettingsPane.stats.title)
                HistoryArrow { if let back = summary?.back { state.jump(back) } }.disabled(summary == nil)
                HistoryArrow(next: true) { if let next = summary?.next { state.jump(next) } }.disabled(summary?.next == nil)
            }
        }
        failure
        if let data = state.page, let period = data.period, let summary {
            HStack(spacing: 6) {
                chips(data.providers, selection: state.binding(\.provider))
                if !state.query.hideProjectNames {
                    projects(data.folders, name: state.query.project, host: state.query.host) { choice in
                        state.update { $0.project = choice?.name; $0.host = choice?.host }
                    }
                }
            }
            if !period.insights.isEmpty { highlights(period) }
            if summary.usage != nil || (state.query.project == nil && summary.quota.contains(where: { $0.total.observed != nil })) {
                HistoryUsageCard(state: state, summary: summary)
            } else {
                MainCard { CardRow(title: historyLabel("empty")) }
            }
            HistoryPeriodDetails(state: state, page: period)
            ForEach(summary.spending, id: \.provider) { spend in
                HistorySpendCard(spend: spend, summary: summary, openDay: state.openDay)
            }
        } else if state.hasStore && state.failure == nil {
            ProgressView(historyLabel("load")).controlSize(.small).frame(maxWidth: .infinity)
        }
    }

    private var ranges: [(HistoryTaskRange, String)] {
        var choices: [(HistoryTaskRange, String)] = [
            (.sevenDays, historyLabel("recentDays", "7")), (.thirtyDays, historyLabel("recentDays", "30")),
            (.all, historyLabel("all"))
        ]
        switch state.taskQuery.range {
        case .day, .span: choices.insert((state.taskQuery.range, Self.label(state.taskQuery.range)), at: 0)
        default: break
        }
        return choices
    }
    static func label(_ range: HistoryTaskRange) -> String {
        switch range {
        case .sevenDays: return historyLabel("recentDays", "7")
        case .thirtyDays: return historyLabel("recentDays", "30")
        case .all: return historyLabel("all")
        case .day(let day): return L10n.date(HistoryFormat.date(day), time: .omitted)
        case .span(let from, let to):
            return historyLabel("range", L10n.date(HistoryFormat.date(from), time: .omitted),
                                L10n.date(HistoryFormat.date(to - 1), time: .omitted))
        }
    }
    private var sorts: [(HistoryTaskSort, String)] {
        HistoryTaskSort.allCases.map { ($0, historyLabel("sort." + $0.rawValue)) }
    }
    private var modelChoices: [(String?, String)] {
        var models = state.models.filter { state.taskQuery.provider == nil || $0.provider == state.taskQuery.provider }
        if let model = state.taskQuery.model, !models.contains(where: { $0.model == model }),
           let provider = state.taskQuery.provider ?? state.models.first(where: { $0.model == model })?.provider {
            models.append(HistoryModelChoice(provider: provider, model: model))
        }
        // One entry per model name; display names can repeat across services.
        var seen = Set<String>()
        return [(nil, historyLabel("allModels"))] + models.compactMap { choice in
            seen.insert(choice.model).inserted ? (choice.model, ModelDisplay.name(choice.model, provider: choice.provider)) : nil
        }
    }
    /// A Stats heat map cell, as "Tue 08:00–09:00".
    static func slotLabel(_ slot: Int) -> String {
        var calendar = Calendar.current
        calendar.firstWeekday = 2
        let monday = calendar.dateInterval(of: .weekOfYear, for: Date())?.start ?? Date()
        let day = calendar.date(byAdding: .day, value: slot / 24, to: monday) ?? monday
        let start = calendar.date(bySettingHour: slot % 24, minute: 0, second: 0, of: day) ?? day
        let end = calendar.date(byAdding: .hour, value: 1, to: start) ?? start
        func ms(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded()) }
        return L10n.format(start, .dateTime.weekday(.abbreviated)) + " "
            + HistoryFormat.time(ms(start)) + "–" + HistoryFormat.time(ms(end))
    }

    @ViewBuilder private var tasks: some View {
        let query = state.taskQuery
        let source = state.choices.source(query.source)
        PageHeader(title: SettingsPane.tasks.title, subtitle: historyLabel("tasksSubtitle")) {
            HStack(spacing: 8) {
                OutlineMenu(title: historyLabel("timeRange"), selection: state.taskBinding(\.range), options: ranges)
                Button(historyLabel("export")) { state.save() }.buttonStyle(.main)
                    .disabled(state.busy || state.interval == nil)
            }
        }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                chips(state.providers, selection: state.taskBinding(\.provider))
                TextField(historyLabel("searchTasks"), text: state.taskBinding(\.text))
                    .textFieldStyle(.roundedBorder).frame(width: 198)
            }
            HStack(spacing: 8) {
                OutlineMenu(title: historyLabel("source"), selection: state.taskBinding(\.source),
                            options: state.choices.sources, selectionLabel: source ?? historyLabel("source"), flexible: true)
                    .truncationMode(.middle).frame(maxWidth: 190, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                if !query.hideProjectNames {
                    projects(state.folders, name: query.project, host: query.host) { choice in
                        state.filter { $0.project = choice?.name; $0.host = choice?.host }
                    }
                }
                OutlineMenu(title: historyLabel("model"), selection: state.taskBinding(\.model), options: modelChoices,
                            flexible: true)
                    .truncationMode(.middle).frame(maxWidth: 170, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                OutlineMenu(title: historyLabel("result"), selection: state.taskBinding(\.result),
                            options: [(nil, historyLabel("all"))] + HistoryResult.allCases.map { ($0, historyLabel($0.rawValue)) },
                            selectionLabel: historyLabel(query.result?.rawValue ?? "result"))
                if let slot = query.slot {
                    HistoryFilterTag(title: Self.slotLabel(slot)) { state.filter { $0.slot = nil } }
                }
                Spacer(minLength: 0)
                OutlineMenu(title: historyLabel("sortTitle"), selection: state.taskBinding(\.sort), options: sorts,
                            icon: "arrow.up.arrow.down")
            }
            HistoryImportHint(status: state.importStatus, open: openRecording)
        }
        failure
        if let list = state.list, !list.rows.isEmpty {
            // One set of column widths keeps every card's columns aligned.
            let flat = query.sort != .newest
            let running = list.offset == 0 ? list.running : []
            let widths = zip(HistoryTasks.widths(for: list.rows, flat: flat), HistoryTasks.widths(for: running)).map { max($0, $1) }
            if !running.isEmpty {
                // Running tasks stay on top whatever the sort, and refresh as they work.
                HistoryTasks(state: state, title: historyLabel("runningNow"), tasks: running, widths: widths, sort: .newest)
            }
            LazyVStack(alignment: .leading, spacing: 18) {
                if flat {
                    HistoryTasks(state: state, title: historyLabel("sort." + query.sort.rawValue),
                                 subtitle: historyLabel("rangeTotal", Self.label(query.range), HistoryFormat.count(list.count)),
                                 tasks: list.rows, widths: widths, sort: query.sort)
                } else {
                    let groups = Dictionary(grouping: list.rows, by: \.day)
                    ForEach(groups.keys.sorted(by: >), id: \.self) { day in
                        HistoryTasks(state: state, title: HistoryTasks.heading(day, reference: state.referenceDate),
                                     tasks: groups[day] ?? [], widths: widths, sort: query.sort)
                    }
                }
                if list.pages > 1 { pager(list) }
            }
            .id(list.offset)
        } else if state.list != nil {
            MainCard { CardRow(title: historyLabel("empty")) }
        } else if state.hasStore && state.failure == nil {
            ProgressView(historyLabel("load")).controlSize(.small).frame(maxWidth: .infinity)
        }
    }

    private func pager(_ list: HistoryTaskIndex) -> some View {
        let page = list.offset / HistoryTaskIndex.pageSize + 1
        return HStack(spacing: 8) {
            Spacer(minLength: 0)
            HistoryArrow { state.page(list.offset - HistoryTaskIndex.pageSize) }.disabled(page == 1)
            Text(historyLabel("page", HistoryFormat.count(page), HistoryFormat.count(list.pages)))
                .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
            HistoryArrow(next: true) { state.page(list.offset + HistoryTaskIndex.pageSize) }.disabled(page == list.pages)
        }
    }

    private func chips(_ values: [AgentProvider], selection: Binding<AgentProvider?>) -> some View {
        var providers = values
        if let active = selection.wrappedValue, !providers.contains(active) { providers.append(active) }
        return HStack(spacing: 6) {
            HistoryChip(provider: nil, selected: selection.wrappedValue == nil) { selection.wrappedValue = nil }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(providers, id: \.self) { p in
                        HistoryChip(provider: p, selected: p == selection.wrappedValue) { selection.wrappedValue = p }
                    }
                }
            }.frame(height: 26)
        }
    }

    private func projects(_ folders: [HistoryFolder], name: String?, host: String?,
                          pick: @escaping (HistoryFolder?) -> Void) -> some View {
        let selected = folders.first { $0.name == name && $0.host == host }
        return OutlineMenu(title: historyLabel("project"), selection: Binding(get: { selected }, set: pick),
                           options: [(nil, historyLabel("allProjects"))] + folders.map {
                               ($0, state.choices.project($0.name, host: $0.host))
                           }, selectionLabel: name.map { state.choices.project($0, host: host) }, flexible: true)
            .truncationMode(.middle).frame(maxWidth: 190, alignment: .leading).fixedSize(horizontal: true, vertical: false)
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

private struct HistoryImportHint: View {
    @ObservedObject var status: HistoryImportStatus
    let open: () -> Void
    var body: some View {
        if case .idle(let bytes, _) = status.row {
            HStack {
                Text(historyLabel("importHint", ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))
                    .historyNote()
                Button(L10n.text("common.open_settings"), action: open).buttonStyle(.link)
            }
        }
    }
}

struct HistoryRecordingCard: View {
    static let anchor = "history-recording"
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
    let title: String
    var subtitle: String? = nil
    let tasks: [HistoryTaskRow]
    let widths: [CGFloat]
    let sort: HistoryTaskSort
    private var flat: Bool { sort != .newest }
    static func heading(_ day: Int, reference: Date?) -> String {
        let date = HistoryFormat.date(day)
        let calendar = Calendar.current
        // Past single-day ranges end at midnight, not at the reference clock.
        let reference = reference ?? Date()
        if calendar.isDate(date, inSameDayAs: reference) { return L10n.text("deepseek.group.today") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: reference),
           calendar.isDate(date, inSameDayAs: yesterday) { return historyLabel("yesterday") }
        return L10n.format(date, .dateTime.year().month().day().weekday())
    }
    private typealias F = HistoryFormat
    private let spacing: CGFloat = 6
    /// The column a sort orders by; its header reads in the primary color.
    private var sortedColumn: Int? {
        switch sort {
        case .newest: nil
        case .duration: 2
        case .slowest: 3
        case .tokens: 4
        case .value: 6
        }
    }

    // Size each column once from the localized values of every loaded row.
    // Titles take one line, and the whole table can scroll in a narrow window.
    static func widths(for rows: [HistoryTaskRow], flat: Bool = false) -> [CGFloat] {
        widths([values(nil, flat: flat)] + rows.map { values($0, flat: flat) })
    }
    private static func values(_ row: HistoryTaskRow?, flat: Bool) -> [String] {
        guard let row else {
            return [flat ? "started" : "at", "model", "run", "speed", "tokens", "hitShort", "quota", "result"].map { historyLabel($0) }
        }
        // A task listed once starts on its first day.
        let time = flat ? F.day(row.start) + " " + F.time(row.start) : F.time(row.start) + "–" + F.time(row.last)
        return [time, ModelDisplay.name(row.model ?? "—", provider: row.provider),
                F.duration(row.usage.runningMS), F.rate(row.rate.median), F.tokens(Double(row.usage.tokens.total)),
                F.percent(row.usage.tokens.hitPercent), F.amount(row.usage), historyLabel(row.result.rawValue)]
    }
    private static func widths(_ rows: [[String]]) -> [CGFloat] {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        return rows[0].indices.map { i in
            let maximum = rows.map { ($0[i] as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            return ceil(maximum) + 2
        }
    }

    var body: some View {
        HistoryCard {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.system(size: 13.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
                if let subtitle { Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary) }
            }
            ScrollView(.horizontal) { table }
        }
    }

    var table: some View {
        let rows = tasks.map { Self.values($0, flat: flat) }
        return VStack(alignment: .leading, spacing: 0) {
            cells(nil, Self.values(nil, flat: flat), widths).foregroundStyle(.secondary).padding(.bottom, 6)
            ForEach(tasks.indices, id: \.self) { i in
                let task = tasks[i]
                Divider()
                Button { state.openTask(task) } label: {
                    cells(task, rows[i], widths).padding(.vertical, 5).frame(minHeight: 46).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(accessibilityLabel(task, values: rows[i]))
            }
        }
    }

    private func title(_ row: HistoryTaskRow) -> String {
        if let title = state.listTitles[row.id] { return title }
        return row.project ?? L10n.text("activity.hidden_name")
    }

    private func project(_ row: HistoryTaskRow) -> String? {
        guard let title = state.listTitles[row.id], let name = row.project, title != name else { return nil }
        return name
    }

    private func count(_ row: HistoryTaskRow) -> String {
        row.usage.requests == 1 ? historyLabel("singleRequest") : historyLabel("requestCount", F.count(row.usage.requests))
    }

    private func accessibilityLabel(_ row: HistoryTaskRow, values: [String]) -> String {
        let details = [title(row), F.source(row, names: state.choices.names), project(row), count(row)].compactMap { $0 }
        return (values.prefix(1) + details + values.dropFirst()).joined(separator: ", ")
    }

    private func cells(_ row: HistoryTaskRow?, _ values: [String], _ widths: [CGFloat]) -> some View {
        HStack(spacing: spacing) {
            Text(values[0]).frame(width: widths[0], alignment: .leading)
            HStack(spacing: 5) {
                if let row {
                    Circle().fill(row.provider.tint).frame(width: 7, height: 7)
                        .overlay { if row.result == .running { HistoryLivePulse(color: row.provider.tint).frame(width: 15, height: 15) } }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title(row)).lineLimit(1)
                        HStack(spacing: 0) {
                            let tag = F.source(row, names: state.choices.names)
                            if let tag {
                                Text(tag).layoutPriority(row.isLocal ? 1 : 0)
                                Text(" · ")
                            }
                            if let name = project(row) { Text(name); Text(" · ") }
                            Text(count(row)).fixedSize()
                        }.lineLimit(1).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                } else { Text(historyLabel("tasks")) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .containerRelativeFrame(.horizontal) { width, _ in
                max(148, width - widths.reduce(0,+) - CGFloat(widths.count) * spacing)
            }
            ForEach(1..<values.count, id: \.self) { i in
                let cell = Text(values[i]).frame(width: widths[i], alignment: .leading)
                if row == nil, i == sortedColumn {
                    cell.foregroundStyle(.primary)
                } else if i == 3 {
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
