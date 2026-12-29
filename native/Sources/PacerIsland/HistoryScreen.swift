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
            // the exact viewport.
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
        let overview = state.page?.overview
        PageHeader(title: SettingsPane.stats.title, subtitle: overview?.title) {
            HStack(spacing: 6) {
                MainSegmented(options: [(.week, historyLabel("week")), (.month, historyLabel("month")),
                                        (.year, historyLabel("yearPeriod"))],
                              selection: state.binding(\.period), label: SettingsPane.stats.title)
                HistoryArrow { if let back = overview?.back { state.jump(back) } }.disabled(overview == nil)
                HistoryArrow(next: true) { if let next = overview?.next { state.jump(next) } }.disabled(overview?.next == nil)
            }
        }
        failure
        if let data = state.page, let overview {
            HStack(spacing: 8) {
                chips(data.providers, selection: state.binding(\.provider)).layoutPriority(1)
                Spacer(minLength: 0)
                if !state.query.hideProjectNames {
                    projects(data.folders, name: state.query.project, host: state.query.host) { choice in
                        state.update { $0.project = choice?.name; $0.host = choice?.host }
                    }
                }
                MainSegmented(options: [(.date, historyLabel("date")), (.hour, historyLabel("hour"))],
                              selection: state.binding(\.axis), label: SettingsPane.stats.title).fixedSize()
            }
            HistoryStatsView(state: state, overview: overview)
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
            let start = HistoryFormat.date(from), end = HistoryFormat.date(to)
            let calendar = Calendar.current
            if calendar.startOfDay(for: start) != start || calendar.startOfDay(for: end) != end {
                let same = calendar.isDate(start, inSameDayAs: end)
                return historyLabel("range", HistoryFormat.day(from) + " " + HistoryFormat.time(from),
                                    (same ? "" : HistoryFormat.day(to) + " ") + HistoryFormat.time(to))
            }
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

    /// What the listed tasks add up to.
    private var total: String {
        guard let list = state.list, list.count > 0 else { return " " }
        return [L10n.text(list.count == 1 ? "activity.task_count_singular" : "activity.task_count", list.count),
                list.usage.apiDollars.map { historyLabel("value") + " " + HistoryFormat.dollars($0) }].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private var tasks: some View {
        PageHeader(title: SettingsPane.tasks.title, subtitle: total) {
            HStack(spacing: 8) {
                OutlineMenu(title: historyLabel("timeRange"), selection: state.taskBinding(\.range), options: ranges)
                Button(historyLabel("export")) { state.save() }.buttonStyle(.main)
                    .disabled(state.busy || state.interval == nil)
            }
        }
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                chips(state.providers, selection: state.taskBinding(\.provider)).layoutPriority(1)
                Spacer(minLength: 0)
                TextField(historyLabel("searchTasks"), text: state.taskBinding(\.text))
                    .textFieldStyle(.roundedBorder).frame(minWidth: 90, maxWidth: 190)
                filters
                OutlineMenu(title: historyLabel("sortTitle"), selection: state.taskBinding(\.sort), options: sorts,
                            icon: "arrow.up.arrow.down")
            }
            let tags = tags
            if !tags.isEmpty {
                FlowRow(spacing: 6, lineSpacing: 6) {
                    ForEach(tags, id: \.key) { tag in HistoryFilterTag(title: tag.title) { state.filter(tag.clear) } }
                }
            }
            HistoryImportHint(status: state.importStatus, open: openRecording)
        }
        failure
        if let list = state.list, !list.rows.isEmpty {
            HistoryTaskTables(state: state, list: list)
        } else if state.list != nil {
            let tags = tags
            HistoryNothing(filtered: !tags.isEmpty || !state.taskQuery.text.isEmpty) {
                state.filter { query in
                    for tag in tags { tag.clear(&query) }
                    query.text = ""
                }
            }
        } else if state.hasStore && state.failure == nil {
            ProgressView(historyLabel("load")).controlSize(.small).frame(maxWidth: .infinity)
        }
    }

    /// The filters besides the service, in one menu. Those in use stand below as tags.
    private var filters: some View {
        OutlineMenuButton(title: historyLabel("filter"), current: historyLabel("filter"), icon: "line.3.horizontal.decrease") {
            choice("source", state.taskBinding(\.source), state.choices.sources)
            if !state.taskQuery.hideProjectNames {
                choice("project", Binding(get: { folder }, set: { pick($0) }),
                       [(nil, historyLabel("allProjects"))] + state.folders.map { ($0, state.choices.project($0.name, host: $0.host)) })
            }
            choice("model", state.taskBinding(\.model), modelChoices)
            choice("result", state.taskBinding(\.result),
                   [(nil, historyLabel("all"))] + HistoryResult.allCases.map { ($0, historyLabel($0.rawValue)) })
        }
    }
    private func choice<Value: Hashable>(_ key: String, _ selection: Binding<Value>, _ options: [(Value, String)]) -> some View {
        Menu(historyLabel(key)) {
            Picker(historyLabel(key), selection: selection) {
                ForEach(options.indices, id: \.self) { Text(options[$0].1).tag(options[$0].0) }
            }.pickerStyle(.inline).labelsHidden()
        }
    }
    private var folder: HistoryFolder? { state.folders.first { $0.name == state.taskQuery.project && $0.host == state.taskQuery.host } }
    private func pick(_ folder: HistoryFolder?) { state.filter { $0.project = folder?.name; $0.host = folder?.host } }

    private var tags: [(key: String, title: String, clear: (inout HistoryTaskQuery) -> Void)] {
        let query = state.taskQuery
        var tags: [(key: String, title: String, clear: (inout HistoryTaskQuery) -> Void)] = []
        if let source = state.choices.source(query.source) { tags.append(("source", source, { $0.source = nil })) }
        if !query.hideProjectNames, let name = query.project {
            tags.append(("project", state.choices.project(name, host: query.host), { $0.project = nil; $0.host = nil }))
        }
        if let model = query.model {
            let mode = query.speedMode.map { $0.name ?? L10n.text("delegation.detail.standard") }
            tags.append(("model", [modelChoices.first { $0.0 == model }?.1 ?? model, mode].compactMap { $0 }.joined(separator: " · "), { $0.model = nil }))
        }
        if let result = query.result { tags.append(("result", historyLabel(result.rawValue), { $0.result = nil })) }
        if let slot = query.slot { tags.append(("slot", Self.slotLabel(slot), { $0.slot = nil })) }
        return tags
    }

    /// The services, once there are two to choose from. A menu takes the
    /// buttons' place where they have no room.
    @ViewBuilder private func chips(_ values: [AgentProvider], selection: Binding<AgentProvider?>) -> some View {
        let active = selection.wrappedValue
        let providers = values + (active.map { values.contains($0) ? [] : [$0] } ?? [])
        if providers.count > 1 || active != nil {
            ViewThatFits(in: .horizontal) {
                HistoryServiceChoice(providers: providers, selection: selection)
                HistoryServiceChoice(providers: providers, selection: selection, menu: true)
            }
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
            VStack(alignment: .leading, spacing: 2) {
                CardPicker(title: historyLabel("keep"), selection: Binding(get: { state.retention },
                    set: { choice in Task { await state.setRetention(choice) } }),
                    options: HistoryRetention.allCases.map { value in
                        (value, value == .year ? historyLabel("year") : value == .twoYears ? historyLabel("twoYears")
                            : historyLabel("days", HistoryFormat.count(value.rawValue)))
                    })
                if let issue = state.recording?.issue {
                    Text(historyLabel(issue)).historyNote().fixedSize(horizontal: false, vertical: true)
                }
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

enum HistoryImportRow {
    case idle(Int64, Set<AgentProvider>)
    case running(Int64, Int64)
    case stopped(Int64, failures: Int = 0)
    case done(HistoryImportResult)

    init?(_ estimate: HistoryImportEstimate) {
        if let result = estimate.completed { self = .done(result) }
        else if estimate.stopped { self = .stopped(estimate.bytes, failures: estimate.interrupted?.skippedFiles.values.reduce(0, +) ?? 0) }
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
        var names = providers.sorted(by: HarnessRegistry.orderedBefore).map { $0 == .claude ? "Claude Code" : $0.displayName }
        while names.count > 3 {
            names.replaceSubrange(0..<2, with: [L10n.text("history.importMore", names[0], names[1], language: language)])
        }
        switch names.count {
        case 3: return L10n.text("history.importThree", names[0], names[1], names[2], language: language)
        case 2: return L10n.text("history.importTwo", names[0], names[1], language: language)
        default: return names.first ?? ""
        }
    }
    var detail: String {
        func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        func day(_ n: Int) -> String { L10n.format(HistoryFormat.date(n), .dateTime.month(.abbreviated).day()) }
        func skipped(_ failures: Int) -> String {
            failures > 0 ? historyLabel(failures == 1 ? "importMissOne" : "importMiss", HistoryFormat.count(failures)) : ""
        }
        switch self {
        case .idle(let n, let providers):
            return historyLabel("importIdle", Self.providerNames(providers), size(n))
        case .running(let read, let total): return historyLabel("importReading", size(read), size(total))
        case .stopped(let n, let failures): return historyLabel("importStopped", size(n)) + skipped(failures)
        case .done(let result):
            let failures = result.skippedFiles.values.reduce(0, +)
            var label = historyLabel("importEmpty")
            if let first = result.first, let last = result.last {
                label = historyLabel("importDone", day(first), day(last))
            }
            return label + skipped(failures)
        }
    }
}
