import Foundation

/// The collapsed bar's layout and choices are saved together so migration and
/// edits can publish a complete configuration with one preference write.
public struct CompactBarConfiguration: Codable, Equatable, Sendable {
    public typealias Lane = CompactIslandLayout.Lane
    public typealias Warning = CompactIslandLayout.Warning
    /// The menu bar and taskbar share this choice. Island layouts ignore it.
    public enum Icons: String, Codable, Sendable { case single, separate }

    public enum Item: RawRepresentable, Codable, Hashable, Identifiable, Sendable {
        case standard(CompactIslandLayout.Component)
        case quota(UUID)

        public init?(rawValue: String) {
            if rawValue.hasPrefix("quota:"), let id = UUID(uuidString: String(rawValue.dropFirst(6))) {
                self = .quota(id)
            } else if let component = CompactIslandLayout.Component(rawValue: rawValue), !Self.legacyQuota.contains(component) {
                self = .standard(component)
            } else { return nil }
        }

        static let legacyQuota: Set<CompactIslandLayout.Component> = [.quota, .quotaGauge, .quotaLabel, .timeRemaining]
        public static let activity = Self.standard(.activity), status = Self.standard(.status), tps = Self.standard(.tps)
        public static let firstOutput = Self.standard(.firstOutput), warnings = Self.standard(.warnings), priceClock = Self.standard(.priceClock)

        public var rawValue: String {
            switch self {
            case .standard(let component): component.rawValue
            case .quota(let id): "quota:" + id.uuidString.lowercased()
            }
        }
        public var id: String { rawValue }
        public var standardComponent: CompactIslandLayout.Component? {
            if case .standard(let component) = self { return component }
            return nil
        }
        public var quotaID: UUID? {
            if case .quota(let id) = self { return id }
            return nil
        }
        public var label: String { standardComponent?.label ?? L10n.text("layout.quota_component") }
        public var shortLabel: String { standardComponent?.shortLabel ?? label }
        public var detail: String { standardComponent?.detail ?? L10n.text("layout.quota_component.detail") }
        public var symbol: String { standardComponent?.symbol ?? "circle.circle" }
        public var preferredLane: Lane { standardComponent?.preferredLane ?? .trailing }

        public init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            guard let item = Self(rawValue: try value.decode(String.self)) else {
                throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown collapsed bar item")
            }
            self = item
        }
        public func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            try value.encode(rawValue)
        }
    }

    public struct Quota: Codable, Equatable, Sendable {
        public struct Service: Codable, Equatable, Sendable {
            public var provider: AgentProvider
            public var period: QuotaDashboardPresentation.Period
            /// An old window ID awaiting the first quota read. Cleared once
            /// the old selection can be mapped to one of the two periods.
            public var migrationWindowID: String?

            public init(_ provider: AgentProvider, period: QuotaDashboardPresentation.Period = .weekly) {
                self.provider = provider; self.period = period
            }
        }
        public enum Show: String, Codable, CaseIterable, Sendable { case ringAndNumber, ringOnly, numberOnly }
        /// For one service, first is 5h and second is 7d. For two, these
        /// address the first and second service rows.
        public enum NumberFrom: String, Codable, CaseIterable, Sendable { case first, second, alternate }
        public var first: Service
        public var second: Service?
        public var show: Show
        public var number: CompactBarPresentation.Metric
        public var numberFrom: NumberFrom
        /// Preserves a full ring selected by the unreleased draft. Changing
        /// its service or track selection adopts the regular split drawing.
        public var singleRing: Bool?

        public init(first: Service, second: Service? = nil, show: Show = .ringOnly,
                    number: CompactBarPresentation.Metric = .remaining, numberFrom: NumberFrom = .second) {
            self.first = first; self.second = second; self.show = show; self.number = number; self.numberFrom = numberFrom
        }

        public var services: [Service] { [first] + (second.map { [$0] } ?? []) }

        /// Project the enabled services without changing the saved rows or number choices.
        package func displayed(enabled: Set<AgentProvider>) -> Self? {
            let active = services.filter { enabled.contains($0.provider) }
            guard let first = active.first else { return nil }
            var quota = self
            quota.first = first
            quota.second = active.dropFirst().first
            return quota
        }

        public mutating func selectPeriod(_ period: QuotaDashboardPresentation.Period, row: Int) {
            if row == 0 {
                first.period = period; first.migrationWindowID = nil
            } else if row == 1 {
                second?.period = period; second?.migrationWindowID = nil
            }
        }

        public mutating func selectNumberFrom(_ source: NumberFrom) {
            numberFrom = source
            if second == nil { first.migrationWindowID = nil }
        }

        mutating func resolveLegacyPeriod(provider: AgentProvider, snapshot: QuotaSnapshot) {
            func resolved(_ service: Service) -> Service {
                guard service.provider == provider, let id = service.migrationWindowID else { return service }
                let legacy = QuotaWindowSelection(saved: id, snapshot: snapshot)
                return Service(provider, period: legacy == .fiveHour ? .fiveHour : .weekly)
            }
            let wasPending = first.provider == provider && first.migrationWindowID != nil
            first = resolved(first)
            second = second.map(resolved)
            if second == nil, wasPending { numberFrom = first.period == .fiveHour ? .first : .second }
        }

        public func disabledServices(enabled: Set<AgentProvider>) -> [AgentProvider] {
            services.map(\.provider).filter { !enabled.contains($0) }
        }

        public mutating func trackTwo(_ track: Bool, enabled: Set<AgentProvider>, supported: Set<AgentProvider>) {
            guard track != (second != nil) else { return }
            if track {
                let alternatives = Self.orderedServices(supported).filter { $0 != first.provider }
                guard let provider = alternatives.first(where: enabled.contains) ?? alternatives.first else { return }
                second = .init(provider)
                numberFrom = .alternate
            } else {
                second = nil
                numberFrom = first.period == .fiveHour ? .first : .second
            }
            singleRing = nil
        }

        public mutating func selectService(_ provider: AgentProvider, row: Int) {
            guard HarnessRegistry.descriptor(for: provider)?.balance != nil else { return }
            if row == 0, first.provider != provider {
                if let other = second, other.provider == provider { second = first; first = other }
                else { first = .init(provider, period: first.period) }
            } else if row == 1, let other = second, other.provider != provider {
                if first.provider == provider { second = first; first = other }
                else { second = .init(provider, period: other.period) }
            } else { return }
            singleRing = nil
        }

        static func orderedServices(_ enabled: Set<AgentProvider>) -> [AgentProvider] {
            let services = HarnessRegistry.descriptors.filter { $0.balance != nil && enabled.contains($0.id) }
            return (services.filter(\.hasQuotaWindows) + services.filter(\.reportsAccountCredits)
                + services.filter { !$0.hasQuotaWindows && !$0.reportsAccountCredits }).map(\.id)
        }

        public static func periods(for provider: AgentProvider, snapshot: QuotaSnapshot?) -> [QuotaDashboardPresentation.Period] {
            guard HarnessRegistry.descriptor(for: provider)?.hasQuotaWindows == true else { return [] }
            let windows = QuotaDashboardPresentation.bucket(provider: provider, snapshot: snapshot)?.windows ?? []
            return QuotaDashboardPresentation.Period.allCases.filter { period in windows.contains { $0.durationMinutes == period.minutes } }
        }
    }

    public struct Shared: Codable, Equatable, Sendable {
        public var paceTick: Bool
        public var lowColor: Bool
        public init(paceTick: Bool = true, lowColor: Bool = true) { self.paceTick = paceTick; self.lowColor = lowColor }
    }

    public static let defaultsKey = "compactBarConfiguration"
    public static let byteLimit = 32_768
    public static let maximumQuotas = 64
    public var version: Int { 1 }
    public var leading: [Item] = []
    public var trailing: [Item] = []
    public var warnings = Warning.defaults
    public var quotas: [String: Quota] = [:]
    public var shared = Shared()
    public var options = CompactComponentOptions()
    public var singleTask = CompactBarPresentation.SingleTask.stage
    public var icons = Icons.single

    public init() {}

    public subscript(_ lane: Lane) -> [Item] {
        get { lane == .leading ? leading : trailing }
        set { if lane == .leading { leading = newValue } else { trailing = newValue } }
    }

    public var components: Set<Item> { Set(leading + trailing) }
    public var quotaItems: [Item] { (leading + trailing).filter { $0.quotaID != nil } }
    public var shownWarnings: Set<Warning> { components.contains(.warnings) ? warnings : [] }
    public func quota(_ item: Item) -> Quota? { quotas[item.rawValue] }

    public func editorItems(in lane: Lane, enabled: Set<AgentProvider>) -> [Item] {
        self[lane].filter { $0.standardComponent?.isAvailable(for: enabled) ?? true }
    }

    public func nextQuota(after item: Item?) -> Item? {
        let items = quotaItems
        if let item, let index = items.firstIndex(of: item) { return items[(index + 1) % items.count] }
        return items.first
    }

    public mutating func addQuota(enabled: Set<AgentProvider>) -> Item? {
        guard quotas.count < Self.maximumQuotas else { return nil }
        let used = Set(quotas.values.flatMap { $0.services.map(\.provider) })
        let candidates = Quota.orderedServices(enabled)
        guard let provider = candidates.first(where: { !used.contains($0) }) ?? candidates.first else { return nil }
        let item = Item.quota(UUID())
        quotas[item.rawValue] = Quota(first: .init(provider))
        move(item, to: .trailing)
        return item
    }

    public mutating func hide(_ item: Item) {
        removeFromLanes(item)
        quotas.removeValue(forKey: item.rawValue)
    }

    private mutating func removeFromLanes(_ item: Item) {
        for lane in Lane.allCases { self[lane].removeAll { $0 == item } }
    }

    public mutating func move(_ item: Item, to lane: Lane, before: Item? = nil) {
        guard item != before, item.quotaID == nil || quota(item) != nil else { return }
        removeFromLanes(item)
        let index = before.flatMap { self[lane].firstIndex(of: $0) } ?? self[lane].count
        self[lane].insert(item, at: index)
    }

    public mutating func shift(_ item: Item, by offset: Int, enabled: Set<AgentProvider>) {
        guard let lane = Lane.allCases.first(where: { self[$0].contains(item) }),
              let index = self[lane].firstIndex(of: item) else { return }
        let visible = editorItems(in: lane, enabled: enabled)
        guard let position = visible.firstIndex(of: item), let target = self[lane].firstIndex(of: visible[
            min(visible.count - 1, max(0, position + offset))]), target != index else { return }
        self[lane].remove(at: index); self[lane].insert(item, at: target)
    }

    public mutating func resolveLegacyPeriods(provider: AgentProvider, snapshot: QuotaSnapshot) {
        guard !snapshot.windows.isEmpty else { return }
        for item in quotaItems {
            quotas[item.rawValue]?.resolveLegacyPeriod(provider: provider, snapshot: snapshot)
        }
    }

    public mutating func setWarning(_ warning: Warning, on: Bool) {
        if on, !components.contains(.warnings) {
            warnings = [warning]
            move(.warnings, to: .trailing, before: trailing.first)
        } else if on { warnings.insert(warning) }
        else { warnings.remove(warning) }
    }

    public static func standard(enabled: Set<AgentProvider>) -> Self {
        var result = Self()
        result.leading = [.activity, .tps]
        result.trailing = [.warnings]
        let ordered = Quota.orderedServices(enabled)
        guard let first = ordered.first else { return result }
        // Window and credit services come before DeepSeek in the default order.
        if first == .deepseek {
            result.trailing.append(.priceClock)
            result.append(Quota(first: .init(.deepseek), show: .numberOnly), to: .trailing)
            return result
        }
        let second = ordered.dropFirst().first.map { Quota.Service($0) }
        result.append(Quota(first: .init(first), second: second, show: .ringAndNumber,
            numberFrom: second == nil ? .second : .alternate), to: .trailing)
        return result
    }

    /// The Windows taskbar shows icons only. The Mac menu bar can also show speed.
    public static func menuBarStandard(enabled: Set<AgentProvider>, includeTPS: Bool = false) -> Self {
        let island = standard(enabled: enabled)
        var layout = Self()
        layout.icons = .separate
        layout.trailing = [.activity]
        if let item = island.quotaItems.first {
            layout.trailing.append(item)
            layout.quotas[item.rawValue] = island.quota(item)
        }
        layout.trailing.append(.warnings)
        if includeTPS { layout.trailing.append(.tps) }
        return layout
    }

    /// Migrate the released preferences after resolving the actual enabled services.
    public static func migrate(layout: CompactIslandLayout, options: CompactBarPresentation.Options,
                               choices: CompactComponentOptions, enabled: Set<AgentProvider>,
                               context: CompactBarContext? = nil) -> Self {
        var result = Self()
        result.warnings = layout.warnings
        result.options = choices.commonChoices
        result.singleTask = options.singleTask
        result.shared = .init(paceTick: choices.paceTick, lowColor: choices.lowColor)

        let ordered = Quota.orderedServices(enabled)
        let automatic = legacyAutomatic(ordered: ordered, context: context)
        let specified = options.rings.allSatisfy { $0 == .automatic }
            ? automatic : options.rings.compactMap(\.provider).filter { HarnessRegistry.descriptor(for: $0)?.balance != nil }
        var seen = Set<AgentProvider>()
        let picked = specified.filter { seen.insert($0).inserted }.prefix(2)
        func source(_ provider: AgentProvider) -> CompactBarContext.Source? {
            context?.sources.first { $0.provider == provider }
        }
        func quota(_ providers: [AgentProvider], show: Quota.Show, singleRing: Bool = false) -> Quota? {
            let services = providers.prefix(2).map { provider in
                let raw = options.window(for: provider)
                let snapshot = source(provider)?.automaticSnapshot
                let period = QuotaWindowSelection(saved: raw, snapshot: snapshot)
                var service = Quota.Service(provider, period: period == .fiveHour ? .fiveHour : .weekly)
                if HarnessRegistry.descriptor(for: provider)?.hasQuotaWindows == true,
                   snapshot?.windows.isEmpty != false, !["", "auto", "5h", "7d"].contains(raw) {
                    service.migrationWindowID = raw
                }
                return service
            }
            guard let first = services.first else { return nil }
            let second = services.dropFirst().first
            var quota = Quota(first: first, second: second, show: show, number: options.metric,
                numberFrom: second != nil ? .alternate : first.period == .fiveHour ? .first : .second)
            if singleRing { quota.singleRing = true }
            return quota
        }
        let gaugeServices: [[AgentProvider]]
        switch choices.ringLayout {
        case .concentric: gaugeServices = [Array(picked)]
        case .sideBySide: gaugeServices = picked.map { [$0] }
        case .split:
            let split = picked.first { Quota.periods(for: $0, snapshot: source($0)?.automaticSnapshot).count == 2 }
                ?? picked.first { HarnessRegistry.descriptor(for: $0)?.hasQuotaWindows == true } ?? picked.first
            gaugeServices = split.map { [[$0]] } ?? []
        case .single: gaugeServices = picked.first.map { [[$0]] } ?? []
        }
        // The old gauge drew a price clock if every selected ring was absent.
        // A wallet only counted as a ring when its budget was configured.
        let hadRing = picked.contains { $0 != .deepseek || context?.wallet?.hasBudget == true }
        let replacesGaugeWithClock = !hadRing && enabled.contains(.deepseek) &&
            layout.components.contains(.quotaGauge) && !layout.components.contains(.priceClock)
        if replacesGaugeWithClock { result.options.clockShow = .always }
        let gauges = gaugeServices.compactMap { quota($0, show: .ringOnly, singleRing: choices.ringLayout == .single) }
        let numberServices = gauges.isEmpty
            ? (automatic.isEmpty ? Array(ordered.prefix(2)) : automatic)
            : gauges.flatMap { $0.services.map(\.provider) }
        let number = quota(numberServices, show: .numberOnly)

        for lane in Lane.allCases {
            let items = layout[lane]
            let merge = !replacesGaugeWithClock && gauges.count == 1 && items.firstIndex(of: .quotaGauge).flatMap { gauge in
                items.firstIndex(of: .quota).map { abs(gauge - $0) == 1 }
            } == true
            for component in items {
                switch component {
                case .quotaGauge:
                    if replacesGaugeWithClock {
                        result[lane].append(.priceClock)
                        continue
                    }
                    for var gauge in gauges {
                        if merge { gauge.show = .ringAndNumber }
                        result.append(gauge, to: lane)
                    }
                case .quota:
                    if !merge, let number { result.append(number, to: lane) }
                case .quotaLabel, .timeRemaining: break
                default: result[lane].append(.standard(component))
                }
            }
        }
        return result
    }

    static func legacyAutomatic(ordered: [AgentProvider], context: CompactBarContext?) -> [AgentProvider] {
        let candidates = ordered.filter { provider in
            guard let service = HarnessRegistry.descriptor(for: provider) else { return false }
            if service.hasQuotaWindows { return true }
            guard service.reportsAccountCredits else { return false }
            let credits = context?.credits?.first { $0.provider == provider }
            return credits == nil || credits?.hasReading == false || credits?.percent != nil
        }
        var resolved = Array(candidates.prefix(2))
        if resolved.count == 1, ordered.contains(.deepseek) { resolved.append(.deepseek) }
        return resolved
    }

    private mutating func append(_ quota: Quota, to lane: Lane) {
        // A deterministic ID keeps initial projections stable until the host saves.
        let id = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(quotas.count + 1)))
        let item = Item.quota(id)
        quotas[item.rawValue] = quota; self[lane].append(item)
    }

    private enum CodingKeys: String, CodingKey { case version, leading, trailing, warnings, quotas, shared, options, singleTask, icons }

    /// A newer build may have saved a service this build cannot decode.
    private struct SavedQuota: Decodable {
        let value: Quota?
        init(from decoder: Decoder) { value = try? Quota(from: decoder) }
    }

    struct Decoded: Decodable {
        let configuration: CompactBarConfiguration
        let skippedQuota: Bool

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let saved = try values.decode([String: SavedQuota].self, forKey: .quotas)
            guard saved.count <= maximumQuotas else {
                throw DecodingError.dataCorruptedError(forKey: .quotas, in: values, debugDescription: "Too many quota components")
            }
            let quotas = saved.compactMapValues(\.value)
            skippedQuota = quotas.count != saved.count
            configuration = try CompactBarConfiguration(values, saved: quotas)
        }
    }

    public init(from decoder: Decoder) throws {
        self = try Decoded(from: decoder).configuration
    }

    private init(_ values: KeyedDecodingContainer<CodingKeys>, saved: [String: Quota]) throws {
        guard try values.decode(Int.self, forKey: .version) == version else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: values, debugDescription: "Unsupported collapsed bar configuration")
        }
        var seen = Set<Item>()
        func lane(_ key: CodingKeys) throws -> [Item] {
            try values.decode([String].self, forKey: key).compactMap(Item.init(rawValue:)).filter { item in
                guard seen.insert(item).inserted else { return false }
                guard item.quotaID != nil else { return true }
                guard let quota = saved[item.rawValue],
                      quota.services.allSatisfy({ HarnessRegistry.descriptor(for: $0.provider)?.balance != nil }),
                      quota.second?.provider != quota.first.provider else { return false }
                return true
            }
        }
        leading = try lane(.leading)
        trailing = try lane(.trailing)
        let quotaIDs = Set((leading + trailing).filter { $0.quotaID != nil }.map(\.rawValue))
        quotas = saved.filter { quotaIDs.contains($0.key) }
        warnings = Set(try values.decode([String].self, forKey: .warnings).compactMap(Warning.init(rawValue:)))
        shared = try values.decodeIfPresent(Shared.self, forKey: .shared) ?? .init()
        options = (try values.decodeIfPresent(CompactComponentOptions.self, forKey: .options) ?? .init()).commonChoices
        singleTask = try values.decodeIfPresent(CompactBarPresentation.SingleTask.self, forKey: .singleTask) ?? .stage
        icons = (try? values.decode(Icons.self, forKey: .icons)) ?? .single
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(leading, forKey: .leading)
        try values.encode(trailing, forKey: .trailing)
        try values.encode(Warning.allCases.filter(warnings.contains).map(\.rawValue), forKey: .warnings)
        try values.encode(quotas, forKey: .quotas)
        try values.encode(shared, forKey: .shared)
        try options.encode(to: values.superEncoder(forKey: .options), includeLegacyQuota: false)
        try values.encode(singleTask, forKey: .singleTask)
        try values.encode(icons, forKey: .icons)
    }

    public static func decode(_ json: String) -> Self? {
        read(json)?.configuration
    }

    static func read(_ json: String) -> Decoded? {
        guard json.utf8.count <= byteLimit else { return nil }
        return try? JSONDecoder().decode(Decoded.self, from: Data(json.utf8))
    }

    public var json: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
