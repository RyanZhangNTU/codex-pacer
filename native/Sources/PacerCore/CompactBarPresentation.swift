import Foundation

/// Edits use CompactIslandLayout's migration, ordering and provider rules.
/// Platform views arrange the returned components and draw their live values.
public enum CompactBarPresentation {
    /// What the activity badge's core shows while one task runs.
    public enum SingleTask: String, Codable, CaseIterable, Sendable { case stage, count, percent }
    public enum Metric: String, Codable, CaseIterable, Sendable {
        case remaining, pace
        public var labelKey: String {
            switch self { case .remaining: "layout.quota_label"; case .pace: "quota.pace" }
        }
    }
    /// A gauge ring's module, stored by its ID. Any module that shows a
    /// balance can fill a ring; `automatic` lets the bar choose.
    public struct RingChoice: RawRepresentable, Hashable, Codable, Sendable {
        public let rawValue: String
        public init?(rawValue: String) {
            guard rawValue.isEmpty || rawValue == "none" ||
                  AgentProvider(rawValue: rawValue).flatMap(HarnessRegistry.descriptor(for:))?.balance != nil else { return nil }
            self.rawValue = rawValue
        }
        private init(stored: String) { rawValue = stored }
        public static let automatic = Self(stored: ""), none = Self(stored: "none")
        public init(provider: AgentProvider) {
            rawValue = HarnessRegistry.descriptor(for: provider)?.balance == nil ? "none" : provider.rawValue
        }
        public var provider: AgentProvider? { AgentProvider(rawValue: rawValue) }
        public static var allCases: [Self] { [.automatic, .none] + HarnessRegistry.ids(where: { $0.balance != nil }).map(Self.init(provider:)) }
    }
    /// Remaining quota at or below this many percent is low, as in the expanded panel.
    public static let lowQuota = 15.0
    public static func rateIsVisible(context: CompactBarContext, attached: Bool, strip: Bool, showsStatus: Bool, language: AppLanguage) -> Bool {
        !showsStatus || strip || !attached || language != .english || !context.attention
    }
    public struct Options: Codable, Equatable, Sendable {
        public var singleTask: SingleTask
        public var metric: Metric
        public var codexWindow: String
        public var moduleWindows: [String: String]?
        public var claudeWindow: String
        public var rings: [RingChoice]
        public init(singleTask: SingleTask = .stage, metric: Metric = .remaining, codexWindow: String = "auto",
                    claudeWindow: String = "auto", moduleWindows: [String: String]? = nil, rings: [RingChoice] = [.automatic, .automatic]) {
            self.moduleWindows = moduleWindows
            self.singleTask = singleTask; self.metric = metric; self.codexWindow = codexWindow; self.claudeWindow = claudeWindow; self.rings = rings
        }
        func window(for provider: AgentProvider) -> String {
            switch provider {
            case .codex: codexWindow
            case .claude: claudeWindow
            default: moduleWindows?[provider.rawValue] ?? "auto"
            }
        }
        public var valid: Bool {
            rings.count == 2 &&
                ((moduleWindows ?? [:]).values + [codexWindow, claudeWindow]).allSatisfy { $0.utf8.count <= 1024 && !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }
        }
        private enum CodingKeys: String, CodingKey { case singleTask, metric, codexWindow, claudeWindow, moduleWindows, rings }
        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            singleTask = try values.decode(SingleTask.self, forKey: .singleTask)
            metric = try values.decode(Metric.self, forKey: .metric)
            codexWindow = try values.decode(String.self, forKey: .codexWindow)
            claudeWindow = try values.decode(String.self, forKey: .claudeWindow)
            moduleWindows = try values.decodeIfPresent([String: String].self, forKey: .moduleWindows)
            // A ring saved by a version with another module draws nothing here
            // instead of invalidating the whole bar; a malformed value still does.
            rings = try values.decode([String].self, forKey: .rings).map { value in
                if value == "automatic" { return .automatic }
                if let choice = RingChoice(rawValue: value) { return choice }
                guard value.range(of: #"^[a-z][a-z0-9-]{0,47}\z"#, options: .regularExpression) != nil else {
                    throw DecodingError.dataCorruptedError(forKey: .rings, in: values, debugDescription: "Malformed ring")
                }
                return .none
            }
        }
    }
    public struct Action: Codable, Equatable, Sendable {
        public let kind: String
        public let component: String?
        public let lane: String?
        public let before: String?
        public let offset: Int?
        public let field: String?
        public let value: String?
        public init(kind: String, component: String? = nil, lane: String? = nil, before: String? = nil, offset: Int? = nil,
                    field: String? = nil, value: String? = nil) {
            self.field = field; self.value = value
            self.kind = kind; self.component = component; self.lane = lane; self.before = before; self.offset = offset
        }
    }
    public struct Request: Codable, Equatable, Sendable {
        public var layout: String?
        public var warnings: [String]?
        public var language: String
        public var providers: [AgentProvider]
        public var options: Options
        public var action: Action?
        public var context: CompactBarContext?
        public var attached: Bool
        public var strip: Bool
        /// `CompactComponentOptions` as JSON. Unknown or missing choices fall
        /// back one by one, so only oversized text rejects the request.
        public var componentOptions: String?
        /// A `CompactBarSize` raw value; an unknown one draws the standard size.
        public var size: String?
        /// The host opts in on its first projection, then saves the returned JSON.
        public var useQuotaComponents: Bool?
        public var configuration: String?
        public init(layout: String? = nil, warnings: [String]? = nil,
                    language: String = L10n.language.rawValue, providers: [AgentProvider], options: Options = .init(),
                    action: Action? = nil, context: CompactBarContext? = nil, attached: Bool = false, strip: Bool = false,
                    componentOptions: String? = nil, size: String? = nil, useQuotaComponents: Bool? = nil, configuration: String? = nil) {
            self.layout = layout; self.warnings = warnings; self.language = language; self.providers = providers; self.options = options
            self.action = action; self.context = context; self.attached = attached; self.strip = strip
            self.componentOptions = componentOptions; self.size = size
            self.useQuotaComponents = useQuotaComponents; self.configuration = configuration
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            useQuotaComponents = try values.decodeIfPresent(Bool.self, forKey: .useQuotaComponents)
            if useQuotaComponents == true && !values.contains(.options) { options = Options() }
            else { options = try values.decode(Options.self, forKey: .options) }
            layout = try values.decodeIfPresent(String.self, forKey: .layout)
            warnings = try values.decodeIfPresent([String].self, forKey: .warnings)
            language = try values.decode(String.self, forKey: .language)
            providers = try values.decode([AgentProvider].self, forKey: .providers)
            action = try values.decodeIfPresent(Action.self, forKey: .action)
            context = try values.decodeIfPresent(CompactBarContext.self, forKey: .context)
            attached = try values.decode(Bool.self, forKey: .attached)
            strip = try values.decode(Bool.self, forKey: .strip)
            componentOptions = try values.decodeIfPresent(String.self, forKey: .componentOptions)
            size = try values.decodeIfPresent(String.self, forKey: .size)
            configuration = try values.decodeIfPresent(String.self, forKey: .configuration)
        }
    }
    public struct Entry: Codable, Equatable, Sendable {
        public let provider: AgentProvider
        public let text: String, stripText: String
        /// What `stripText` counts, drawn under it in the strip: `%`, `¥`, `k`.
        public let stripUnit: String?
        public let dimmed: Bool
        /// The percent behind the text, when it has one.
        public let value: Double?
        /// Remaining quota at or below `lowQuota` with the low color chosen.
        public let low: Bool?
        /// The matching ring's reading. A nil entry ID highlights no ring.
        public let reading: CompactRingReading.ID?
        public init(provider: AgentProvider, text: String, stripText: String, stripUnit: String? = nil, dimmed: Bool,
                    value: Double? = nil, low: Bool? = nil, reading: CompactRingReading.ID? = nil) {
            self.provider = provider; self.text = text; self.stripText = stripText; self.stripUnit = stripUnit; self.dimmed = dimmed
            self.value = value; self.low = low; self.reading = reading
        }
    }
    public struct Ring: Codable, Equatable, Sendable {
        public let provider: AgentProvider
        public let remaining: Double?
        public let dimmed: Bool
        /// The share of the window's time still left, 0...1, where the pace
        /// tick sits; nil when the tick is hidden or the window is unknown.
        public let time: Double?
        public let low: Bool?
        /// Nothing left: the arc goes and the track turns red.
        public let exhausted: Bool?
        /// Legacy period tag. Geometry comes from the projected style.
        public let window: String?
        public let reading: CompactRingReading.ID?
        public init(provider: AgentProvider, remaining: Double?, dimmed: Bool, time: Double? = nil, low: Bool? = nil,
                    exhausted: Bool? = nil, window: String? = nil, reading: CompactRingReading.ID? = nil) {
            self.provider = provider; self.remaining = remaining; self.dimmed = dimmed; self.time = time; self.low = low
            self.exhausted = exhausted; self.window = window; self.reading = reading
        }
    }
    public struct Component: Codable, Equatable, Sendable {
        public let id: String, label: String, shortLabel: String, detail: String, symbol: String, hideLabel: String
        public let available: Bool, shown: Bool, visible: Bool, stripEligible: Bool
        public let text: String?, stripText: String?, unit: String?, stripUnit: String?
        public let help: String, accessibility: String
        public let entries: [Entry]
        /// "attention" or "failed" for status text that needs the matching color.
        public let tone: String?
        /// The widest the text draws, in points, before its end fades.
        public let maxWidth: Double?
        public let quota: QuotaDrawing?

        public init(id: String, label: String, shortLabel: String, detail: String, symbol: String, hideLabel: String,
                    available: Bool, shown: Bool, visible: Bool, stripEligible: Bool,
                    text: String?, stripText: String?, unit: String?, stripUnit: String?, help: String, accessibility: String,
                    entries: [Entry], tone: String? = nil, maxWidth: Double? = nil, quota: QuotaDrawing? = nil) {
            self.id = id; self.label = label; self.shortLabel = shortLabel; self.detail = detail; self.symbol = symbol; self.hideLabel = hideLabel
            self.available = available; self.shown = shown; self.visible = visible; self.stripEligible = stripEligible
            self.text = text; self.stripText = stripText; self.unit = unit; self.stripUnit = stripUnit; self.help = help; self.accessibility = accessibility
            self.entries = entries; self.tone = tone; self.maxWidth = maxWidth; self.quota = quota
        }

        public static func hidden(_ component: CompactIslandLayout.Component) -> Self {
            .init(id: component.rawValue, label: component.label, shortLabel: component.shortLabel,
                detail: component.detail, symbol: component.symbol,
                hideLabel: L10n.text("layout.hide_component", component.label),
                available: false, shown: false, visible: false, stripEligible: component.showsInStrip,
                text: nil, stripText: nil, unit: nil, stripUnit: nil,
                help: "", accessibility: "", entries: [])
        }
    }
    public struct Group: Codable, Equatable, Sendable { public let id: String, label: String; public let components: [String] }
    public struct Lanes: Codable, Equatable, Sendable { public let leading: [String], trailing: [String] }
    public struct Window: Codable, Equatable, Sendable {
        public let provider: AgentProvider
        public let label: String, selection: String
        public let weeklyOnly: Bool
    }
    public struct Output: Codable, Equatable, Sendable {
        public let version: Int
        public let layoutJSON: String
        public let warnings: [String]
        public let editorLeading: [String], editorTrailing: [String], leading: [String], trailing: [String]
        public let components: [Component], groups: [Group], windows: [Window]
        public let rings: [Ring]
        /// The geometry after resolving automatic slots and legacy split fallbacks.
        public let ringStyle: CompactComponentOptions.RingLayout?
        public let ringReadings: [CompactRingReading]?
        /// Whether distinct ring readings can dim in step with the rotating quota value.
        public let canDimQuotaRings: Bool?
        public let ringChoices: [String]
        public let gaugeClock: Bool, singleTaskCount: Bool
        /// Every component's choices after per-field fallback.
        public let componentOptions: CompactComponentOptions?
        /// Points for the requested bar size.
        public let metrics: CompactBarMetrics?
        /// The core shows the only task's reported percent instead of its stage.
        public let singleTaskPercent: Bool?
        /// Strip order and visibility, using the same component values and their strip text.
        public let stripLanes: Lanes?
        public var configurationJSON: String? = nil
        public var addedQuota: String? = nil
        public var quotaServices: [QuotaService]? = nil


        /// Invalid native input hides the bar's components until a valid projection arrives.
        public static let empty: Self = {
            let layout = CompactIslandLayout(warnings: [])
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let layoutJSON = (try? encoder.encode(layout)).map { String(decoding: $0, as: UTF8.self) }
                ?? #"{"leading":[],"trailing":[],"version":\#(layout.version),"warnings":[]}"#
            return Self(version: 1, layoutJSON: layoutJSON, warnings: [],
                editorLeading: [], editorTrailing: [], leading: [], trailing: [], components: [], groups: [], windows: [],
                rings: [], ringStyle: .single, ringReadings: [], canDimQuotaRings: false, ringChoices: ["none", "none"], gaugeClock: false, singleTaskCount: false,
                componentOptions: CompactComponentOptions(), metrics: .standard, singleTaskPercent: false, stripLanes: nil)
        }()

        public func item(_ id: String) -> Component? { components.first { $0.id == id } }

        public func component(_ component: CompactIslandLayout.Component) -> Component {
            components.first { $0.id == component.rawValue } ?? .hidden(component)
        }
    }

    public static func project(_ request: Request, layout suppliedLayout: CompactIslandLayout? = nil,
                               components suppliedComponents: CompactComponentOptions? = nil, configuration suppliedConfiguration: CompactBarConfiguration? = nil) -> Output? {
        let usesSavedConfiguration = suppliedConfiguration != nil || request.configuration != nil
        guard let language = AppLanguage(rawValue: request.language), request.providers.count <= HarnessRegistry.descriptors.count,
              Set(request.providers).count == request.providers.count,
              request.size.map({ $0.utf8.count <= 64 }) ?? true else { return nil }
        if !usesSavedConfiguration {
            guard request.options.valid,
                  request.warnings.map({ $0.count <= CompactIslandLayout.Warning.allCases.count && $0.allSatisfy { CompactIslandLayout.Warning(rawValue: $0) != nil } }) ?? true,
                  request.layout.map({ $0.utf8.count <= 8192 }) ?? true,
                  request.componentOptions.map({ $0.utf8.count <= CompactComponentOptions.byteLimit }) ?? true else { return nil }
        }
        let legacyChoices = request.configuration == nil && suppliedConfiguration == nil
            ? suppliedComponents ?? CompactComponentOptions.decode(request.componentOptions) : .init()
        let metrics = (request.size.flatMap(CompactBarSize.init(rawValue:)) ?? .standard).metrics
        let modules = HarnessRegistry.descriptors.filter { $0.balance != nil && request.providers.contains($0.id) }
        let providers = Set(modules.map(\.id))
        var layout = usesSavedConfiguration ? .standard : suppliedLayout ?? (request.layout.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(CompactIslandLayout.self, from: $0) }?.normalized ?? .standard)
        let context = request.context
        guard context.map({ $0.version == 1 && $0.sources.count <= HarnessRegistry.descriptors.count &&
            ($0.credits?.count ?? 0) <= HarnessRegistry.descriptors.count && $0.now.timeIntervalSince1970.isFinite && $0.warnings.count <= 16
            && ($0.firstOutputs?.count ?? 0) <= CompactFirstOutputHistory.limit }) ?? true
        else { return nil }
        var configuration = suppliedConfiguration
        var preservedJSON: String?
        var addedQuota: String?
        if configuration != nil || request.useQuotaComponents == true || request.configuration != nil {
            if configuration == nil {
                if let json = request.configuration {
                    guard let saved = CompactBarConfiguration.read(json) else { return nil }
                    configuration = saved.configuration
                    // Hosts save changed JSON. A read that skips a future service
                    // must leave its original bytes intact until an edit or migration.
                    if saved.skippedQuota, request.action == nil { preservedJSON = json }
                } else if request.layout != nil || request.componentOptions != nil || request.warnings != nil || request.options != Options() {
                    if let warnings = request.warnings { layout.warnings = Set(warnings.compactMap(CompactIslandLayout.Warning.init(rawValue:))) }
                    configuration = .migrate(layout: layout, options: request.options, choices: legacyChoices, enabled: providers, context: context)
                } else { configuration = .standard(enabled: providers) }
            }
            if var config = configuration {
                for source in context?.sources ?? [] {
                    if let snapshot = source.automaticSnapshot, !source.failed {
                        config.resolveLegacyPeriods(provider: source.provider, snapshot: snapshot)
                    }
                }
                if let action = request.action {
                    guard apply(action, to: &config, enabled: providers, addedQuota: &addedQuota) else { return nil }
                }
                if preservedJSON != nil, config != configuration { preservedJSON = nil }
                configuration = config
            }
        } else {
            if let warnings = request.warnings { layout.warnings = Set(warnings.compactMap(CompactIslandLayout.Warning.init(rawValue:))) }
            if let action = request.action {
                if action.kind == "restore" { layout = .standard }
                else if ["warning", "warningOff"].contains(action.kind), let raw = action.component, let warning = CompactIslandLayout.Warning(rawValue: raw) {
                    if action.kind == "warningOff" { layout.warnings.remove(warning) }
                    else if !layout.components.contains(.warnings) {
                        layout.warnings = [warning]; layout.move(.warnings, to: .trailing, before: layout.trailing.first)
                    } else { layout.warnings.insert(warning) }
                } else {
                    guard let raw = action.component, let component = CompactIslandLayout.Component(rawValue: raw) else { return nil }
                    switch action.kind {
                    case "hide": layout.hide(component)
                    case "show": layout.move(component, to: component.preferredLane)
                    case "move":
                        guard let value = action.lane, let lane = CompactIslandLayout.Lane(rawValue: value),
                              action.before == nil || action.before.flatMap(CompactIslandLayout.Component.init(rawValue:)) != nil else { return nil }
                        layout.move(component, to: lane, before: action.before.flatMap(CompactIslandLayout.Component.init(rawValue:)))
                    case "shift":
                        guard let offset = action.offset, (-10...10).contains(offset) else { return nil }
                        layout.shift(component, by: offset, providers: providers)
                    default: return nil
                    }
                }
            }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(layout), let canonical = String(data: bytes, encoding: .utf8) else { return nil }
        if let configuration {
            layout = .init(leading: configuration.leading.compactMap(\.standardComponent),
                trailing: configuration.trailing.compactMap(\.standardComponent), warnings: configuration.warnings)
        }
        let choices = configuration?.options ?? legacyChoices
        let singleTask = configuration?.singleTask ?? request.options.singleTask
        let ordered = configuration == nil ? modules.map(\.id) : []
        let date = context?.now ?? Date(timeIntervalSince1970: 0)
        func source(_ provider: AgentProvider) -> CompactBarContext.Source? { context?.sources.first { $0.provider == provider } }
        func selection(_ provider: AgentProvider) -> QuotaWindowSelection {
            .init(saved: request.options.window(for: provider), snapshot: source(provider)?.automaticSnapshot)
        }
        func selected(_ provider: AgentProvider) -> QuotaWindow? {
            QuotaDashboardPresentation.selectedWindow(provider: provider, snapshot: source(provider)?.automaticSnapshot,
                selection: request.options.window(for: provider))
        }
        let wallet = context?.wallet
        func windowed(_ provider: AgentProvider) -> Bool { HarnessRegistry.descriptor(for: provider)?.hasQuotaWindows == true }
        func credits(_ provider: AgentProvider) -> CompactBarContext.Credits? {
            HarnessRegistry.descriptor(for: provider)?.reportsAccountCredits == true
                ? context?.credits?.first { $0.provider == provider } ?? .init(provider: provider, credits: nil, stale: false, now: date) : nil
        }
        let automatic = request.options.rings.allSatisfy { $0 == .automatic }
        let ringChoices: [RingChoice]
        if configuration != nil { ringChoices = [.none, .none] }
        else if automatic {
            let values = CompactBarConfiguration.legacyAutomatic(ordered: ordered, context: context).map(RingChoice.init(provider:))
            ringChoices = values + Array(repeating: .none, count: 2 - values.count)
        } else { ringChoices = request.options.rings.map { $0 == .automatic ? .none : $0 } }
        let catalog = CompactRingCatalog(modules: configuration == nil ? modules : [], context: context, language: language)
        typealias Slot = (ring: Ring, window: QuotaWindow?)
        func ring(_ provider: AgentProvider, remaining: Double?, dimmed: Bool, time: Double?,
                  reading: CompactRingReading.ID?, tag: String? = nil) -> Ring {
            let exhausted = remaining.map { $0 < 0.5 } == true
            return .init(provider: provider, remaining: remaining, dimmed: dimmed,
                time: choices.paceTick && !dimmed && remaining != nil ? time : nil,
                low: !exhausted && choices.lowColor && remaining.map { $0 <= lowQuota } == true ? true : nil,
                exhausted: exhausted ? true : nil, window: tag, reading: reading)
        }
        func automaticRing(_ provider: AgentProvider, window: QuotaWindow?, tag: String? = nil) -> Slot {
            let remaining: Double?, dimmed: Bool
            if provider == .deepseek {
                remaining = wallet?.failed == true ? nil : wallet?.budgetPercent
                dimmed = wallet?.dimmed == true || wallet?.failed == true
            } else if let account = credits(provider) {
                remaining = account.dimmed ? nil : account.percent
                dimmed = account.dimmed
            } else {
                remaining = source(provider)?.failed == true ? nil : window?.remainingPercent
                dimmed = QuotaDashboardPresentation.isStale(snapshot: source(provider)?.automaticSnapshot, window: window, now: date)
            }
            let reading = window.flatMap { window in
                catalog.items.first { $0.choice.id.provider == provider && $0.window == window }?.choice.id
            } ?? (credits(provider)?.monthlyPercent == nil ? nil : .init(provider: provider, measure: "monthlyCredits"))
            return (ring(provider, remaining: remaining, dimmed: dimmed, time: window?.remainingTimePercent(at: date).map { $0 / 100 },
                         reading: reading, tag: tag), window)
        }
        var seen = Set<AgentProvider>()
        var slots: [Slot?] = ringChoices.map { choice in
            guard let provider = choice.provider, providers.contains(provider),
                  provider != .deepseek || wallet?.hasBudget == true, seen.insert(provider).inserted else { return nil }
            return automaticRing(provider, window: provider == .deepseek ? wallet?.budgetWindow : selected(provider))
        }
        let legacyBudget = seen.contains(.deepseek)
        var style = choices.ringLayout
        if style == .split {
            let provider = slots.compactMap { $0?.ring.provider }.first(where: windowed)
            if let provider, let bucket = QuotaDashboardPresentation.bucket(provider: provider, snapshot: source(provider)?.automaticSnapshot),
               let five = bucket.windows.first(where: { $0.durationMinutes == 300 }),
               let week = bucket.windows.first(where: { $0.durationMinutes == 10080 }) {
                slots = [automaticRing(provider, window: five, tag: "5h"), automaticRing(provider, window: week, tag: "7d")]
            } else if choices.firstReading == nil && choices.secondReading == nil {
                style = .concentric
            }
        }
        if style == .single { slots = [slots.compactMap { $0 }.first] }
        let selections = [choices.firstReading, choices.secondReading].prefix(slots.count)
        let customReadings = selections.contains { $0 != nil }
        for (index, selection) in selections.enumerated() {
            guard let id = selection else { continue }
            guard providers.contains(id.provider) else { slots[index] = nil; continue }
            let item = catalog.items.first { $0.choice.id == id }
            slots[index] = (ring(id.provider, remaining: item?.remaining, dimmed: item?.dimmed ?? true, time: item?.time,
                                 reading: id, tag: ["5h", "7d"].contains(id.measure) ? id.measure : nil), item?.window)
        }
        let resolved = slots.compactMap { $0 }
        let rings = resolved.map(\.ring)
        if rings.count < 2 { style = .single }
        let clock = configuration == nil && rings.isEmpty && providers.contains(.deepseek) && !layout.components.contains(.priceClock)
        let legacySplit = choices.ringLayout == .split && choices.firstReading == nil && choices.secondReading == nil
        let usesBudget = layout.components.contains(.quotaGauge) && wallet?.hasBudget == true &&
            (legacySplit ? legacyBudget : rings.contains { $0.provider == .deepseek })
        func percent(_ value: Double?) -> String { value.map { String(Int($0.rounded())) } ?? "—" }
        let metric = request.options.metric
        func matchingReading(_ provider: AgentProvider, window: QuotaWindow?) -> CompactRingReading.ID? {
            resolved.first { $0.ring.provider == provider && $0.window == window }?.ring.reading
        }
        func percentage(_ provider: AgentProvider, _ raw: Double?, dimmed: Bool, reading: CompactRingReading.ID?) -> Entry {
            let number = percent(raw)
            return .init(provider: provider, text: raw == nil ? number : number + "%", stripText: number, stripUnit: "%",
                dimmed: dimmed, value: raw, low: metric == .remaining && choices.lowColor && raw.map { $0 <= lowQuota } == true ? true : nil,
                reading: reading)
        }
        func providerEntry(_ provider: AgentProvider) -> Entry {
            if provider == .deepseek {
                let symbol = (wallet?.currency ?? .cny).symbol
                return .init(provider: provider, text: usesBudget ? wallet?.budget ?? symbol + "—" : wallet?.balance ?? symbol + "—",
                    stripText: (usesBudget ? wallet?.stripBudget : wallet?.stripBalance) ?? "—",
                    stripUnit: (usesBudget ? wallet?.stripBudgetUnit : wallet?.stripBalanceUnit) ?? symbol, dimmed: wallet?.dimmed == true,
                    value: usesBudget ? wallet?.budgetPercent : nil,
                    low: usesBudget && choices.lowColor && wallet?.budgetPercent.map { $0 <= lowQuota } == true ? true : nil,
                    reading: usesBudget ? matchingReading(provider, window: wallet?.budgetWindow) : nil)
            }
            if let account = credits(provider) {
                return .init(provider: provider, text: account.text, stripText: account.stripText, stripUnit: account.stripUnit,
                    dimmed: account.dimmed,
                    value: account.percent, low: choices.lowColor && account.low == true ? true : nil,
                    reading: matchingReading(provider, window: nil))
            }
            let snapshot = source(provider)?.automaticSnapshot, failed = source(provider)?.failed == true
            let raw = quotaValue(provider: provider, snapshot: snapshot, failed: failed, metric: metric,
                                 selection: request.options.window(for: provider), now: date)
            let window = selected(provider)
            return percentage(provider, raw, dimmed: failed || QuotaDashboardPresentation.isStale(snapshot: snapshot, window: window, now: date),
                reading: matchingReading(provider, window: window))
        }
        func quotaName(_ provider: AgentProvider) -> String {
            guard let groups = provider.quotaGroups, let id = source(provider)?.automaticSnapshot?.buckets.first?.id else { return provider.displayName }
            return provider.displayName + " · " + groups.name(id, language: language)
        }
        func readingName(_ ring: Ring) -> String {
            [ring.provider.displayName, ring.reading.map(catalog.label)].compactMap { $0 }.joined(separator: " ")
        }
        typealias NamedEntry = (name: String, entry: Entry)
        func slotEntry(_ slot: Slot) -> NamedEntry {
            let ring = slot.ring, dimmed = ring.dimmed || source(ring.provider)?.failed == true
            let raw: Double?
            if metric == .pace && (windowed(ring.provider) || slot.window != nil) {
                raw = dimmed ? nil : slot.window?.pacePercent(at: date)
            } else {
                raw = ring.remaining
            }
            return (readingName(ring), percentage(ring.provider, raw, dimmed: dimmed, reading: ring.reading))
        }
        let allQuota = customReadings ? resolved.map(slotEntry) : ordered.map { (name: quotaName($0), entry: providerEntry($0)) }
        var quota = allQuota
        if !customReadings {
            // Automatic keeps the per-service figures, including balances without a ring.
            let known = allQuota.filter { _, entry in
                if entry.provider == .deepseek { return wallet?.hasBalance == true || usesBudget }
                if windowed(entry.provider) { return entry.value != nil }
                return entry.text != "—"
            }
            quota = known.isEmpty ? Array(allQuota.prefix(1)) : known
        }
        if choices.quotaMultiple == .lowest,
           let lowest = quota.min(by: { ($0.entry.value ?? .infinity) < ($1.entry.value ?? .infinity) }) {
            quota = [lowest]
        }
        let entries = quota.map(\.entry)
        let quotaHelp = (customReadings ? quota : allQuota).map { L10n.text("provider.compact_quota", $0.name, $0.entry.text, language: language) }.joined(separator: " · ")
        let timedSlots = customReadings ? resolved.filter { windowed($0.ring.provider) || $0.window?.resetsAt != nil } : []
        let timeWindows: [(name: String, provider: AgentProvider, window: QuotaWindow?, reading: CompactRingReading.ID?)] = timedSlots.isEmpty
            ? ordered.filter(windowed).map { provider in
                let window = selected(provider)
                return (quotaName(provider), provider, window, matchingReading(provider, window: window))
            }
            : timedSlots.map { (readingName($0.ring), $0.ring.provider, $0.window, $0.ring.reading) }
        let times: [Entry] = timeWindows.map { _, provider, window, reading in
            if choices.timeStyle == .countdown {
                let seconds = window?.remainingSeconds(at: date)
                let text = seconds.map { $0 <= 0 ? L10n.text("dashboard.countdown_waiting", language: language) : CompactDuration.compact($0, language: language) } ?? "—"
                return .init(provider: provider, text: text, stripText: seconds.map { CompactDuration.short($0) } ?? "—", dimmed: false,
                    value: window?.remainingTimePercent(at: date), reading: reading)
            }
            let left = window?.elapsedTimePercent(at: date).map { 100 - $0 }, number = percent(left)
            return .init(provider: provider, text: number == "—" ? number : number + "%", stripText: number, dimmed: false, value: left, reading: reading)
        }
        let positions = request.strip && style == .sideBySide ? ["top", "bottom"] : style.slotLabels
        let gaugeHelp = zip(positions, rings).map { position, ring in
            let name = readingName(ring)
            let reading = ring.remaining.map { L10n.text("layout.ring_reading.remaining", name, Int(min(100, max(0, $0)).rounded()), language: language) }
                ?? L10n.text("layout.ring_reading.unknown", name, language: language)
            return L10n.text("layout.ring_reading." + position, reading, language: language)
        }.joined(separator: language == .english ? ". " : "。")
        let timeHelp = zip(timeWindows, times).map { window, entry in L10n.text("provider.compact_time", window.name, entry.text, language: language) }.joined(separator: " · ")
        let clockSummary = L10n.text("deepseek.clock_accessibility", L10n.text(wallet?.peakNow == true ? "deepseek.now.peak" : "deepseek.now.offpeak", language: language),
            DeepSeekDialPresentation.amount(wallet?.todayTotal ?? 0, currency: wallet?.currency ?? .cny), language: language)
        let showsStatus = layout.components.contains(.status)
        let stripRateVisible = context.map { rateIsVisible(context: $0, attached: request.attached, strip: true,
            showsStatus: showsStatus, language: language) } ?? false
        let kinds = CompactIslandLayout.Component.allCases.filter { configuration == nil || !CompactBarConfiguration.Item.legacyQuota.contains($0) }
        let componentValues = kinds.map { component -> Component in
            var text: String?, stripText: String?, unit: String?, stripUnit: String?
            var help = "", accessibility = "", visible = component.isAvailable(for: providers), values: [Entry] = []
            var tone: String?, maxWidth: Double?
            switch component {
            case .activity: help = context?.activitySummary(language: language) ?? L10n.text("activity.idle", language: language)
            case .status:
                help = context?.statusText(choices.statusShow, language: language) ?? L10n.text("activity.idle", language: language); text = help
                tone = context?.statusTone(choices.statusShow); maxWidth = (choices.statusWidth.points * metrics.scale).rounded()
            case .tps:
                let compact = request.attached || request.strip, average = choices.rateMeasure == .average
                let measured = max(1, context?.measuredTasks ?? 1)
                let shown = context?.rate.map { average ? $0 / Double(measured) : $0 }
                func format(_ rate: Double, compact: Bool) -> String {
                    if compact && rate >= 999_950 { return String(format: "%.1fM", rate / 1_000_000) }
                    if compact && rate >= 999.5 { return String(format: "%.1fk", rate / 1000) }
                    return String(format: "%03.0f", rate)
                }
                text = shown.map { format($0, compact: compact) } ?? "000"
                let figure = CompactStripFigure.rate(shown)
                unit = "t/s"; stripText = figure.number; stripUnit = figure.unit
                visible = context.map { rateIsVisible(context: $0, attached: request.attached, strip: request.strip,
                    showsStatus: showsStatus, language: language) } ?? false
                accessibility = (shown.map { String(format: "%.0f", $0) } ?? "0") + " t/s"
                if let shown {
                    help = average
                        ? L10n.text("performance.average_help", shown, measured, language: language)
                        : L10n.text(context?.rateFresh == true ? "performance.total_help" : "performance.partial_total_help", shown, language: language)
                } else {
                    help = L10n.text(context?.running == true ? "performance.awaiting_usage" : "activity.idle", language: language)
                }
            case .firstOutput:
                let median = choices.firstOutput == .median ? context?.firstOutputs.flatMap(CompactFirstOutputHistory.median) : nil
                let seconds = median ?? context?.firstOutput
                text = seconds.map { String(format: "%.2f", $0) } ?? "—"; unit = "s"
                stripText = seconds.map { String(format: $0 < 10 ? "%.1f" : "%.0f", $0) } ?? "—"; stripUnit = "s"
                help = L10n.text(median == nil ? "layout.latest_ttft_help" : "layout.median_ttft_help", language: language)
            case .warnings: visible = context?.warnings.isEmpty == false; help = CompactWarningPresentation.summary(context?.warnings ?? [])
            // One unit shared by every value sits under them; mixed units take turns with their values.
            case .quota: values = entries; stripUnit = Set(entries.map(\.stripUnit)).count == 1 ? entries.first?.stripUnit : nil; help = quotaHelp + "\n" + L10n.text("layout.metric_help", language: language)
            case .quotaGauge: visible = !rings.isEmpty || clock; help = clock ? "" : gaugeHelp + "\n" + L10n.text("layout.gauge_help", language: language)
            case .priceClock: visible = visible && (choices.clockShow == .always || wallet?.peakNow == true)
            case .quotaLabel: text = L10n.text(request.options.metric.labelKey, language: language); help = quotaHelp + "\n" + L10n.text("layout.metric_help", language: language)
            case .timeRemaining:
                values = times; stripUnit = choices.timeStyle == .countdown ? nil : "%"
                help = timeHelp + "\n" + L10n.text(choices.timeStyle == .countdown ? "layout.countdown_help" : "layout.time_remaining_help", language: language)
            }
            switch component {
            case .firstOutput: accessibility = L10n.text("performance.first_output", text.map { $0 == "—" ? $0 : $0 + " s" } ?? "—", language: language)
            case .quota: accessibility = quotaHelp
            case .quotaGauge: accessibility = clock ? clockSummary : gaugeHelp
            case .quotaLabel: accessibility = text ?? ""
            case .timeRemaining: accessibility = timeHelp
            case .tps: break
            case .priceClock: accessibility = clockSummary
            default: accessibility = help
            }
            return .init(id: component.rawValue, label: L10n.text("layout.component." + component.rawValue, language: language),
                shortLabel: L10n.text("layout.short." + component.rawValue, language: language), detail: L10n.text("layout.detail." + component.rawValue, language: language), symbol: component.symbol,
                hideLabel: L10n.text("layout.hide_component", L10n.text("layout.component." + component.rawValue, language: language), language: language),
                available: component.isAvailable(for: providers), shown: layout.components.contains(component), visible: visible, stripEligible: component.showsInStrip,
                text: text, stripText: stripText,
                unit: unit, stripUnit: stripUnit, help: help, accessibility: accessibility, entries: values,
                tone: tone, maxWidth: maxWidth)
        }
        if let configuration {
            let quotaValues = configuration.quotaItems.compactMap { item in
                configuration.quota(item).map { quotaComponent(item, quota: $0, shared: configuration.shared,
                    enabled: providers, context: context, language: language) }
            }
            let values = componentValues + quotaValues
            let byID = Dictionary(uniqueKeysWithValues: values.map { ($0.id, $0) })
            func lanes(strip: Bool) -> Lanes {
                func visible(_ lane: CompactIslandLayout.Lane) -> [String] {
                    configuration[lane].map(\.rawValue).filter { id in
                        guard let component = byID[id] else { return false }
                        if !strip { return component.visible }
                        return component.stripEligible && (id == "tps" ? stripRateVisible : component.visible)
                    }
                }
                return .init(leading: visible(.leading), trailing: visible(.trailing))
            }
            let visible = lanes(strip: request.strip), strip = lanes(strip: true)
            var value = Output(version: 1, layoutJSON: canonical,
                warnings: CompactIslandLayout.Warning.allCases.filter(configuration.warnings.contains).map(\.rawValue),
                editorLeading: configuration.editorItems(in: .leading, enabled: providers).map(\.rawValue),
                editorTrailing: configuration.editorItems(in: .trailing, enabled: providers).map(\.rawValue),
                leading: visible.leading, trailing: visible.trailing, components: values,
                groups: groups(language: language, quotaComponents: true), windows: [],
                rings: [], ringStyle: nil, ringReadings: nil, canDimQuotaRings: nil, ringChoices: [], gaugeClock: false,
                singleTaskCount: singleTask == .count, componentOptions: nil, metrics: metrics,
                singleTaskPercent: singleTask == .percent, stripLanes: strip)
            value.configurationJSON = preservedJSON ?? configuration.json; value.addedQuota = addedQuota
            value.quotaServices = HarnessRegistry.descriptors.filter { $0.balance != nil }.map { descriptor in
                let id = descriptor.id
                return .init(provider: id, name: id.displayName, enabled: providers.contains(id), windowed: descriptor.hasQuotaWindows,
                    periods: CompactBarConfiguration.Quota.periods(for: id, snapshot: source(id)?.automaticSnapshot))
            }
            return value
        }
        func runtime(_ lane: CompactIslandLayout.Lane, strip: Bool) -> [String] {
            layout[lane].filter { component in
                guard let value = componentValues.first(where: { $0.id == component.rawValue }) else { return false }
                if !strip { return value.visible }
                return value.stripEligible && (component == .tps ? stripRateVisible : value.visible)
            }.map(\.rawValue)
        }
        let stripLanes = Lanes(leading: runtime(.leading, strip: true), trailing: runtime(.trailing, strip: true))
        let windows: [Window] = ordered.filter(windowed).map { provider in
            let snapshot = source(provider)?.automaticSnapshot
            let own = snapshot.flatMap { $0.buckets.first { $0.id == provider.rawValue } ?? $0.buckets.first }
            let weeklyOnly = own?.windows.contains(where: { $0.durationMinutes == 10080 }) == true && own?.windows.contains(where: { $0.durationMinutes == 300 }) == false
            return .init(provider: provider, label: L10n.text("provider.window_selection", provider.displayName, language: language),
                selection: weeklyOnly ? "7d" : selection(provider).rawValue, weeklyOnly: weeklyOnly)
        }
        return .init(version: 1, layoutJSON: canonical, warnings: CompactIslandLayout.Warning.allCases.filter(layout.warnings.contains).map(\.rawValue),
            editorLeading: layout.visibleComponents(in: .leading, providers: providers).map(\.rawValue), editorTrailing: layout.visibleComponents(in: .trailing, providers: providers).map(\.rawValue),
            leading: request.strip ? stripLanes.leading : runtime(.leading, strip: false),
            trailing: request.strip ? stripLanes.trailing : runtime(.trailing, strip: false), components: componentValues,
            groups: groups(language: language, quotaComponents: false),
            windows: windows, rings: rings, ringStyle: style, ringReadings: catalog.items.map(\.choice),
            canDimQuotaRings: layout.components.isSuperset(of: [.quota, .quotaGauge]) && choices.quotaMultiple == .alternate &&
                style != .split && Set(entries.compactMap(\.reading)).count >= 2,
            ringChoices: ringChoices.map(\.rawValue), gaugeClock: clock, singleTaskCount: request.options.singleTask == .count,
            componentOptions: choices, metrics: metrics,
            singleTaskPercent: request.options.singleTask == .percent, stripLanes: stripLanes)
    }
    public struct QuotaService: Codable, Equatable, Sendable {
        public let provider: AgentProvider
        public let name: String
        public let enabled: Bool
        public let windowed: Bool
        public let periods: [QuotaDashboardPresentation.Period]
    }

    private static func groups(language: AppLanguage, quotaComponents: Bool) -> [Group] {
        CompactIslandLayout.Group.allCases.map { group in
            .init(id: group.rawValue, label: L10n.text("layout.group." + group.rawValue, language: language),
                components: quotaComponents && group == .quota ? ["quotaComponent", "priceClock"] : group.components.map(\.rawValue))
        }
    }

    /// Native editors can apply the same action as a host projection without
    /// serializing the layout or recomputing every component.
    public static func applying(_ action: Action, to layout: CompactBarConfiguration,
                                enabled: Set<AgentProvider>) -> CompactBarConfiguration? {
        var edited = layout
        var addedQuota: String?
        guard apply(action, to: &edited, enabled: enabled, addedQuota: &addedQuota) else { return nil }
        return edited
    }

    private static func apply(_ action: Action, to config: inout CompactBarConfiguration,
                              enabled: Set<AgentProvider>, addedQuota: inout String?) -> Bool {
        switch action.kind {
        case "restore": config = .standard(enabled: enabled)
        case "addQuota": addedQuota = config.addQuota(enabled: enabled)?.rawValue
        case "quota":
            typealias Quota = CompactBarConfiguration.Quota
            guard let item = action.component.flatMap(CompactBarConfiguration.Item.init(rawValue:)), item.quotaID != nil,
                  var quota = config.quota(item), let value = action.value else { return false }
            if let row = action.offset, !quota.services.indices.contains(row) { return false }
            switch action.field {
            case "track":
                guard value == "one" || value == "two" else { return false }
                quota.trackTwo(value == "two", enabled: enabled, supported: Set(HarnessRegistry.ids { $0.balance != nil }))
            case "service", "period":
                guard let row = action.offset else { return false }
                if action.field == "service" {
                    guard let provider = AgentProvider(rawValue: value), HarnessRegistry.descriptor(for: provider)?.balance != nil else { return false }
                    quota.selectService(provider, row: row)
                } else {
                    guard let period = QuotaDashboardPresentation.Period(rawValue: value) else { return false }
                    quota.selectPeriod(period, row: row)
                }
            case "show":
                guard let show = Quota.Show(rawValue: value) else { return false }
                quota.show = show
            case "number":
                guard let metric = Metric(rawValue: value) else { return false }
                quota.number = metric
            case "numberFrom":
                guard let source = Quota.NumberFrom(rawValue: value) else { return false }
                quota.selectNumberFrom(source)
            default: return false
            }
            config.quotas[item.rawValue] = quota
        case "shared":
            guard let raw = action.value, let value = Bool(raw) else { return false }
            switch action.field {
            case "paceTick": config.shared.paceTick = value
            case "lowColor": config.shared.lowColor = value
            default: return false
            }
        case "option":
            guard let key = action.field,
                  ["multiRing", "multiCore", "endMark", "statusShow", "statusWidth", "rateMeasure",
                   "firstOutput", "clockShow", "warningStyle", "warningLimit"].contains(key),
                  let literal = action.value, let value = try? JSONSerialization.jsonObject(with: Data(literal.utf8), options: .fragmentsAllowed),
                  var options = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(config.options)) as? [String: Any]
            else { return false }
            options[key] = value
            // Options decode field by field, so a value Core cannot read would silently
            // become the default; reject it like any other invalid edit instead.
            guard let bytes = try? JSONSerialization.data(withJSONObject: options),
                  let edited = try? JSONDecoder().decode(CompactComponentOptions.self, from: bytes),
                  let decoded = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(edited)) as? [String: Any],
                  let kept = decoded[key],
                  let keptBytes = try? JSONSerialization.data(withJSONObject: [key: kept], options: .sortedKeys),
                  let wantedBytes = try? JSONSerialization.data(withJSONObject: [key: value], options: .sortedKeys),
                  keptBytes == wantedBytes else { return false }
            config.options = edited
        case "singleTask":
            guard let value = action.value.flatMap(SingleTask.init(rawValue:)) else { return false }
            config.singleTask = value
        case "icons":
            guard let value = action.value.flatMap(CompactBarConfiguration.Icons.init(rawValue:)) else { return false }
            config.icons = value
        case "warning", "warningOff":
            guard let raw = action.component, let warning = CompactIslandLayout.Warning(rawValue: raw) else { return false }
            config.setWarning(warning, on: action.kind == "warning")
        default:
            guard let raw = action.component, let item = CompactBarConfiguration.Item(rawValue: raw) else { return false }
            switch action.kind {
            case "hide": config.hide(item)
            case "show":
                guard item.standardComponent != nil else { return false }
                config.move(item, to: item.preferredLane)
            case "move":
                guard let lane = action.lane.flatMap(CompactIslandLayout.Lane.init(rawValue:)),
                      action.before == nil || action.before.flatMap(CompactBarConfiguration.Item.init(rawValue:)) != nil else { return false }
                config.move(item, to: lane, before: action.before.flatMap(CompactBarConfiguration.Item.init(rawValue:)))
            case "shift":
                guard let offset = action.offset, (-10...10).contains(offset) else { return false }
                config.shift(item, by: offset, enabled: enabled)
            default: return false
            }
        }
        return true
    }

    public static func quotaValue(provider: AgentProvider, snapshot: QuotaSnapshot?, failed: Bool,
                                  metric: Metric, selection: String?, now: Date) -> Double? {
        let window = QuotaDashboardPresentation.selectedWindow(provider: provider, snapshot: snapshot, selection: selection)
        switch metric {
        case .pace:
            guard !failed, snapshot?.isStale(at: now) == false else { return nil }
            return window?.pacePercent(at: now)
        case .remaining: return window?.remainingPercent
        }
    }
    public static func timeRemainingNumber(provider: AgentProvider, snapshot: QuotaSnapshot?, selection: String?, now: Date) -> String? {
        QuotaDashboardPresentation.selectedWindow(provider: provider, snapshot: snapshot, selection: selection)?
            .elapsedTimePercent(at: now).map { String(Int((100 - $0).rounded())) }
    }
    public static func project(_ bytes: Data) -> Data? {
        guard bytes.count <= 262144, let request = try? JSONDecoder().decode(Request.self, from: bytes), let value = project(request),
              let output = try? JSONEncoder().encode(value), output.count <= 131072 else { return nil }
        return output
    }
}
