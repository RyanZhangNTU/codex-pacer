import Foundation

extension CompactBarPresentation {
    /// Drawing for one quota instance. The order lists the reading named by
    /// each alternating number, including a balance with no ring to highlight.
    public struct QuotaDrawing: Codable, Equatable, Sendable {
        public let rings: [Ring]
        public let ringStyle: CompactComponentOptions.RingLayout?
        public let dimOrder: [CompactRingReading.ID]?
    }

    static func quotaComponent(_ item: CompactBarConfiguration.Item, quota: CompactBarConfiguration.Quota,
                               shared: CompactBarConfiguration.Shared, enabled: Set<AgentProvider>,
                               context: CompactBarContext?, language: AppLanguage) -> Component {
        typealias Period = QuotaDashboardPresentation.Period
        typealias Quota = CompactBarConfiguration.Quota
        typealias Reading = (ring: Ring?, entry: Entry, name: String, id: CompactRingReading.ID)
        let now = context?.now ?? Date(timeIntervalSince1970: 0)
        let wallet = context?.wallet
        let displayed = quota.displayed(enabled: enabled)
        let label = L10n.text("layout.quota_component", language: language)

        func ring(_ id: CompactRingReading.ID, remaining: Double?, time: Double? = nil, dimmed: Bool) -> Ring {
            let exhausted = remaining.map { $0 < 0.5 } == true
            return .init(provider: id.provider, remaining: remaining, dimmed: dimmed,
                time: shared.paceTick && !dimmed && remaining != nil ? time : nil,
                low: !exhausted && shared.lowColor && remaining.map { $0 <= lowQuota } == true ? true : nil,
                exhausted: exhausted ? true : nil, window: Period(rawValue: id.measure)?.rawValue, reading: id)
        }

        func windowReading(_ provider: AgentProvider, period: Period, snapshot: QuotaSnapshot?, failed: Bool) -> Reading {
            let id = CompactRingReading.ID(provider: provider, measure: period.rawValue)
            let window = QuotaDashboardPresentation.window(provider: provider, snapshot: snapshot, period: period)
            let remaining = window?.remainingPercent
            let dimmed = failed || window == nil || QuotaDashboardPresentation.isStale(snapshot: snapshot, window: window, now: now)
            let time = window?.remainingTimePercent(at: now).map { $0 / 100 }
            let value = quota.number == .pace ? (dimmed ? nil : window?.pacePercent(at: now)) : remaining
            let number = value.map { String(Int($0.rounded())) } ?? "—"
            let entry = Entry(provider: provider, text: value == nil ? number : number + "%",
                stripText: number, stripUnit: "%", dimmed: dimmed, value: value,
                low: shared.lowColor && quota.number == .remaining && remaining.map { $0 <= lowQuota } == true ? true : nil, reading: id)
            var names = [provider.displayName]
            if let groups = provider.quotaGroups, let bucket = QuotaDashboardPresentation.bucket(provider: provider, snapshot: snapshot) {
                names.append(groups.name(bucket.id, language: language))
            }
            names.append(period.accessibilityLabel(language: language))
            let name = names.joined(separator: " · ")
            return (ring(id, remaining: failed ? nil : remaining, time: time, dimmed: dimmed), entry, name, id)
        }

        func balanceReading(_ provider: AgentProvider) -> Reading {
            let id = CompactRingReading.ID(provider: provider, measure: "balance")
            if provider == .deepseek {
                let symbol = (wallet?.currency ?? .cny).symbol
                let budgetRing = wallet?.budgetWindow.map { window in
                    let dimmed = wallet?.dimmed == true || wallet?.failed == true
                    return ring(id, remaining: wallet?.failed == true ? nil : window.remainingPercent,
                        time: window.remainingTimePercent(at: now).map { $0 / 100 }, dimmed: dimmed)
                }
                return (budgetRing, .init(provider: provider, text: wallet?.balance ?? symbol + "—",
                    stripText: wallet?.stripBalance ?? "—", stripUnit: wallet?.stripBalanceUnit ?? symbol,
                    dimmed: wallet?.dimmed == true || wallet?.hasBalance != true, reading: id), provider.displayName, id)
            }
            let account = context?.credits?.first { $0.provider == provider }
            let percent = account?.percent
            let dimmed = account?.dimmed != false
            return (ring(id, remaining: percent, dimmed: dimmed), .init(provider: provider, text: account?.text ?? "—",
                stripText: account?.stripText ?? "—", stripUnit: account?.stripUnit, dimmed: dimmed, value: percent,
                low: shared.lowColor && account?.low == true ? true : nil, reading: id), provider.displayName, id)
        }

        func serviceReadings(_ service: Quota.Service, split: Bool) -> [Reading] {
            let provider = service.provider
            guard HarnessRegistry.descriptor(for: provider)?.hasQuotaWindows == true else { return [balanceReading(provider)] }
            let source = context?.sources.first { $0.provider == provider }
            let snapshot = source?.automaticSnapshot
            let failed = source?.failed == true
            let periods = Quota.periods(for: provider, snapshot: snapshot)
            if split, periods.count == 2 {
                return periods.map { windowReading(provider, period: $0, snapshot: snapshot, failed: failed) }
            }
            let period = periods.contains(service.period) ? service.period : periods.first ?? service.period
            return [windowReading(provider, period: period, snapshot: snapshot, failed: failed)]
        }

        let readings = displayed?.services.flatMap { serviceReadings($0, split: displayed?.second == nil) } ?? []
        let rings: [Ring]
        if quota.show == .numberOnly { rings = [] }
        else if quota.singleRing == true {
            rings = (readings.first { $0.id.measure == displayed?.first.period.rawValue } ?? readings.first)?.ring.map { [$0] } ?? []
        } else { rings = readings.compactMap(\.ring) }
        let style: CompactComponentOptions.RingLayout? = switch rings.count {
        case 0: nil
        case 1: .single
        default: displayed?.second == nil ? .split : .concentric
        }

        let shownNumbers: [Reading]
        if quota.show == .ringOnly { shownNumbers = [] }
        else if readings.count < 2 { shownNumbers = readings }
        else {
            switch quota.numberFrom {
            case .first: shownNumbers = [readings[0]]
            case .second: shownNumbers = [readings[1]]
            case .alternate:
                // While data loads, keep a usable reading on the bar.
                let known = readings.filter { !$0.entry.text.hasSuffix("—") }
                shownNumbers = known.isEmpty ? [readings[0]] : known
            }
        }
        let entries = shownNumbers.map(\.entry)
        let dimOrder = !rings.isEmpty && shownNumbers.count > 1 ? shownNumbers.map(\.id) : nil
        let ringHelp = zip(style?.slotLabels ?? [], rings).map { position, value in
            let name = readings.first { $0.id == value.reading }?.name ?? value.provider.displayName
            let reading = value.remaining.map { L10n.text("layout.ring_reading.remaining", name, Int($0.rounded()), language: language) }
                ?? L10n.text("layout.ring_reading.unknown", name, language: language)
            return L10n.text("layout.ring_reading." + position, reading, language: language)
        }
        let textHelp = shownNumbers.map { L10n.text("provider.compact_quota", $0.name, $0.entry.text, language: language) }
        let help = (ringHelp + textHelp).joined(separator: " · ")
        return .init(id: item.rawValue, label: label, shortLabel: label,
            detail: L10n.text("layout.quota_component.detail", language: language), symbol: item.symbol,
            hideLabel: L10n.text("layout.hide_component", label, language: language),
            available: displayed != nil, shown: true, visible: !rings.isEmpty || !entries.isEmpty, stripEligible: true,
            text: nil, stripText: nil, unit: nil, stripUnit: Set(entries.map(\.stripUnit)).count == 1 ? entries.first?.stripUnit : nil,
            help: help, accessibility: help, entries: entries,
            quota: QuotaDrawing(rings: rings, ringStyle: style, dimOrder: dimOrder))
    }
}

private extension QuotaDashboardPresentation.Period {
    func accessibilityLabel(language: AppLanguage) -> String {
        self == .fiveHour ? L10n.text("quota.hours", 5, language: language) : L10n.text("quota.days", 7, language: language)
    }
}
