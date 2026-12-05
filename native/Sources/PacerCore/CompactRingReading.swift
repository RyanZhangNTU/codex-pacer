import Foundation

/// A menu choice identifies the measure, so the bar can follow it across resets.
public struct CompactRingReading: Codable, Equatable, Identifiable, Sendable {
    public struct ID: Codable, Hashable, Sendable {
        public let provider: AgentProvider
        public let measure: String
        public let bucket: String?

        public init(provider: AgentProvider, measure: String, bucket: String? = nil) {
            self.provider = provider
            self.measure = measure
            self.bucket = bucket
        }
    }

    public let id: ID
    public let label: String

    public static func label(for missing: ID, language: AppLanguage = L10n.language) -> String {
        CompactRingCatalog.label(.init(provider: missing.provider, measure: missing.measure), language: language)
    }
}

/// Remember menu names for this account without retaining old percentages.
public struct CompactRingWindow: Codable, Equatable, Sendable {
    public let bucket: String
    public let name: String?
    public let measure: String
    public let minutes: Int?

    static func reported(_ snapshot: QuotaSnapshot?) -> [(CompactRingWindow, QuotaWindow)] {
        (snapshot?.buckets ?? []).flatMap { bucket in
            var seen = Set<String>()
            return bucket.windows.map { window in
                let period = window.durationMinutes == 300 ? "5h" : window.durationMinutes == 10080 ? "7d" : nil
                let measure = period.flatMap { seen.insert($0).inserted ? $0 : nil } ?? "window:" + window.id
                return (Self(bucket: bucket.id, name: bucket.name, measure: measure, minutes: window.durationMinutes), window)
            }
        }
    }
}

struct CompactRingCatalog {
    struct Item {
        let choice: CompactRingReading
        let window: QuotaWindow?
        let remaining: Double?
        let time: Double?
        let dimmed: Bool
    }

    let items: [Item]
    let language: AppLanguage

    init(modules: [HarnessDescriptor], context: CompactBarContext?, language: AppLanguage) {
        self.language = language
        let now = context?.now ?? Date(timeIntervalSince1970: 0)
        var items: [Item] = []
        for module in modules {
            let provider = module.id
            let source = context?.sources.first { $0.provider == provider }
            func append(_ measure: String, bucket: String? = nil, name: String? = nil, minutes: Int? = nil,
                        window: QuotaWindow? = nil, remaining: Double?, dimmed: Bool) {
                let id = CompactRingReading.ID(provider: provider, measure: measure, bucket: bucket)
                let label = Self.label(id, name: name, minutes: minutes, module: module, language: language)
                items.append(Item(choice: .init(id: id, label: label), window: window, remaining: remaining,
                    time: window?.remainingTimePercent(at: now).map { $0 / 100 }, dimmed: dimmed))
            }
            switch module.balance {
            case .quotaWindows:
                let live = CompactRingWindow.reported(source?.snapshot)
                let groups = provider.usesReportedQuotaWindows ? [] : (module.quotaGroups?.ids ?? [provider.rawValue])
                let standard = groups.flatMap { bucket in
                    ["5h", "7d"].map { CompactRingWindow(bucket: bucket, name: nil, measure: $0, minutes: nil) }
                }
                var seen = Set<CompactRingReading.ID>()
                for definition in standard + live.map(\.0) + (source?.knownWindows ?? []) {
                    let bucket = definition.bucket == provider.rawValue ? nil : definition.bucket
                    let id = CompactRingReading.ID(provider: provider, measure: definition.measure, bucket: bucket)
                    guard seen.insert(id).inserted else { continue }
                    let match = live.first { $0.0.bucket == definition.bucket && $0.0.measure == definition.measure }
                    // An extra window can become the only one with its period on a later read.
                    let window: QuotaWindow?
                    if definition.measure.hasPrefix("window:") {
                        let windowID = definition.measure.dropFirst("window:".count)
                        window = source?.snapshot?.buckets.first { $0.id == definition.bucket }?.windows.first { $0.id == windowID }
                    } else { window = match?.1 }
                    let failed = source?.failed == true
                    append(id.measure, bucket: bucket, name: match?.0.name ?? definition.name, minutes: definition.minutes,
                           window: window, remaining: failed ? nil : window?.remainingPercent,
                           dimmed: failed || window == nil || QuotaDashboardPresentation.isStale(snapshot: source?.snapshot, window: window, now: now))
                }
            case .accountCredits:
                let credits = context?.credits?.first { $0.provider == provider }
                append("monthlyCredits", remaining: credits?.dimmed == false ? credits?.monthlyPercent : nil,
                       dimmed: credits?.dimmed != false)
            case .wallet:
                guard provider == .deepseek else { continue }
                let wallet = context?.wallet
                for window in wallet?.budgetWindows ?? wallet?.budgetWindow.map({ [$0] }) ?? [] {
                    let measure = window.id == "deepseek-day" ? "dailyBudget" : "weeklyBudget"
                    append(measure, window: window, remaining: wallet?.failed == true ? nil : window.remainingPercent,
                           dimmed: wallet?.dimmed == true || wallet?.failed == true)
                }
            case nil: break
            }
        }
        self.items = items
    }

    func label(_ id: CompactRingReading.ID) -> String {
        items.first { $0.choice.id == id }?.choice.label ?? CompactRingReading.label(for: id, language: language)
    }

    static func label(_ id: CompactRingReading.ID, name: String? = nil, minutes: Int? = nil,
                      module: HarnessDescriptor? = nil, language: AppLanguage) -> String {
        let module = module ?? HarnessRegistry.descriptor(for: id.provider)
        var period: String
        switch id.measure {
        case "5h": period = L10n.text("settings.window_five_hour", language: language)
        case "7d": period = L10n.text("settings.window_weekly", language: language)
        case "monthlyCredits": period = L10n.text("layout.reading.monthly_credits", language: language)
        case "dailyBudget": period = L10n.text("deepseek.budget.daily", language: language)
        case "weeklyBudget": period = L10n.text("deepseek.budget.weekly", language: language)
        default:
            let windowID = id.measure.hasPrefix("window:") ? String(id.measure.dropFirst("window:".count)) : nil
            if let windowID, let name = QuotaWindow.namedLabel(for: windowID, language: language) {
                period = name
            } else if let minutes, minutes > 0 {
                if minutes.isMultiple(of: 1440) { period = L10n.text("quota.days", minutes / 1440, language: language) }
                else if minutes.isMultiple(of: 60) { period = L10n.text("quota.hours", minutes / 60, language: language) }
                else { period = L10n.text("quota.minutes", minutes, language: language) }
                // Extra limits can have identical durations within the same pool.
                if let windowID { period += " · " + windowID }
            } else {
                period = windowID ?? L10n.text("quota.generic_window", language: language)
            }
        }
        let group = id.bucket.map { bucket in
            if let groups = module?.quotaGroups, groups.ids.contains(bucket) { return groups.name(bucket, language: language) }
            let prefix = (module?.name ?? id.provider.displayName) + " "
            if let name, name.hasPrefix(prefix) { return String(name.dropFirst(prefix.count)) }
            return name ?? bucket
        }
        return [group, period].compactMap { $0 }.joined(separator: " · ")
    }
}
