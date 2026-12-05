import Foundation
import XCTest
@testable import PacerCore

final class CompactRingReadingTests: XCTestCase {
    private typealias ID = CompactRingReading.ID
    private typealias P = CompactBarPresentation
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func window(_ minutes: Int, left: Double?, time: Double = 0.5, id: String? = nil) -> QuotaWindow {
        .init(id: id ?? "window-\(minutes)", usedPercent: left.map { 100 - $0 }, durationMinutes: minutes,
              resetsAt: now.addingTimeInterval(Double(minutes * 60) * time))
    }
    private func bucket(_ id: String, _ windows: [QuotaWindow], name: String? = nil) -> QuotaBucket {
        .init(id: id, name: name, plan: nil, windows: windows, credits: nil)
    }
    private func source(_ provider: AgentProvider, _ windows: [QuotaWindow], age: Double = 0, failed: Bool = false) -> CompactBarContext.Source {
        .init(provider: provider, snapshot: .init(buckets: [bucket(provider.rawValue, windows)],
              capturedAt: now.addingTimeInterval(-age), resetCredits: nil), failed: failed)
    }
    private var codex: CompactBarContext.Source {
        source(.codex, [window(300, left: 62), window(10080, left: 91, time: 0.25)])
    }
    private var claude: CompactBarContext.Source {
        source(.claude, [window(300, left: 15), window(10080, left: 80, time: 0.75)])
    }
    private func project(_ style: CompactComponentOptions.RingLayout, _ first: ID?, _ second: ID?,
                         sources: [CompactBarContext.Source], language: AppLanguage = .english,
                         tick: Bool = true, low: Bool = true) throws -> P.Output {
        var options = CompactComponentOptions()
        options.ringLayout = style; options.firstReading = first; options.secondReading = second
        options.paceTick = tick; options.lowColor = low
        return try XCTUnwrap(P.project(.init(language: language.rawValue, providers: sources.map(\.provider),
            context: .init(activities: [], requests: [], completions: [], sources: sources, now: now), componentOptions: options.json)))
    }

    func testStylesUseResolvedSlotsForQuotaAndTimeAndPreserveAutomaticFigures() throws {
        for style in CompactComponentOptions.RingLayout.allCases {
            let single = style == .single
            let automatic = try project(style, nil, nil, sources: [codex, claude])
            XCTAssertEqual(automatic.ringStyle, style)
            XCTAssertEqual(automatic.rings.map(\.remaining), single ? [91] : style == .split ? [62, 91] : [91, 80])
            XCTAssertEqual(automatic.component(.quota).entries.map(\.text), ["91%", "80%"])
            XCTAssertEqual(automatic.component(.quota).accessibility, "Codex: 91% · Claude: 80%")
            XCTAssertEqual(automatic.component(.timeRemaining).entries.map(\.text), ["25%", "75%"])
            let automaticIDs: [ID?] = [ID(provider: .codex, measure: "7d"),
                single || style == .split ? nil : ID(provider: .claude, measure: "7d")]
            XCTAssertEqual(automatic.component(.quota).entries.map(\.reading), automaticIDs)
            XCTAssertEqual(automatic.component(.timeRemaining).entries.map(\.reading), automaticIDs)
            for service in [AgentProvider.codex, .claude] {
                let first = ID(provider: .codex, measure: "5h"), second = ID(provider: service, measure: "7d")
                let output = try project(style, first, second, sources: [codex, claude])
                XCTAssertEqual(output.rings.map(\.reading), single ? [first] : [first, second])
                XCTAssertEqual(output.component(.quota).entries.map(\.reading), output.rings.map(\.reading))
                XCTAssertEqual(output.component(.timeRemaining).entries.map(\.reading), output.rings.map(\.reading))
                XCTAssertEqual(output.rings.map(\.remaining), single ? [62] : [62, service == .codex ? 91 : 80])
                XCTAssertEqual(output.rings.map(\.time), single ? [0.5] : [0.5, service == .codex ? 0.25 : 0.75])
                XCTAssertEqual(output.component(.quota).entries.map(\.value), output.rings.map(\.remaining))
                XCTAssertEqual(output.component(.quota).entries.map(\.provider), single ? [.codex] : [.codex, service])
                XCTAssertEqual(output.component(.timeRemaining).entries.map(\.text), single ? ["50%"] : ["50%", service == .codex ? "25%" : "75%"])
                XCTAssertEqual(output.canDimQuotaRings, !single && style != .split)
            }
            let half = try project(style, .init(provider: .claude, measure: "5h"), nil, sources: [codex, claude])
            XCTAssertEqual(half.rings.map(\.remaining), single ? [15] : style == .split ? [15, 91] : [15, 80])
            XCTAssertEqual(half.rings.first?.low, true)
            XCTAssertEqual(half.component(.quota).entries.map(\.value), half.rings.map(\.remaining))
            XCTAssertEqual(half.component(.quota).entries.map(\.reading), half.rings.map(\.reading))
            XCTAssertEqual(half.component(.quota).entries.first?.low, true)
        }
    }

    func testAutomaticRotationDimsOnlyWhenTwoEntriesMatchDifferentRings() throws {
        let other = source(.antigravity, [window(10080, left: 40)])
        for hasClaudeWindow in [true, false] {
            let sources = [codex, hasClaudeWindow ? claude : source(.claude, []), other]
            let output = try XCTUnwrap(P.project(.init(providers: sources.map(\.provider),
                options: .init(rings: [.init(provider: .claude), .init(provider: .codex)]),
                context: .init(activities: [], requests: [], completions: [], sources: sources, now: now))))
            let codexID = ID(provider: .codex, measure: "7d"), claudeID = ID(provider: .claude, measure: "7d")
            XCTAssertEqual(output.rings.map(\.reading), [hasClaudeWindow ? claudeID : nil, codexID])
            XCTAssertEqual(output.component(.quota).entries.map(\.reading), hasClaudeWindow ? [codexID, claudeID, nil] : [codexID, nil])
            XCTAssertEqual(output.component(.timeRemaining).entries.map(\.reading), [codexID, hasClaudeWindow ? claudeID : nil, nil])
            XCTAssertEqual(output.canDimQuotaRings, hasClaudeWindow)
        }
    }

    func testOutputRoundTripsWithReadingIDsAndWithLegacyEntriesThatOmitThem() throws {
        let output = try project(.single, nil, nil, sources: [codex, claude])
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let data = try encoder.encode(output)
        XCTAssertEqual(try decoder.decode(P.Output.self, from: data), output)
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var components = try XCTUnwrap(wire["components"] as? [[String: Any]])
        for index in components.indices {
            let entries = try XCTUnwrap(components[index]["entries"] as? [[String: Any]])
            guard !entries.isEmpty else { continue }
            XCTAssertEqual(entries.first?["reading"] as? [String: String], ["provider": "codex", "measure": "7d"])
            XCTAssertNil(entries.last?["reading"], "The extra Claude entry omits the key entirely")
            components[index]["entries"] = entries.map { $0.filter { $0.key != "reading" } }
        }
        wire["components"] = components
        let legacy = try decoder.decode(P.Output.self, from: JSONSerialization.data(withJSONObject: wire))
        XCTAssertTrue(legacy.components.flatMap(\.entries).compactMap(\.reading).isEmpty)
        XCTAssertEqual(legacy.rings, output.rings)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: encoder.encode(legacy)) as? NSDictionary, wire as NSDictionary)
    }

    func testMissingUnknownStaleAndFailedUseTheirOwnTracksInEveryStyle() throws {
        let first = ID(provider: .codex, measure: "5h"), second = ID(provider: .claude, measure: "7d")
        for style in CompactComponentOptions.RingLayout.allCases {
            for missing in [true, false] {
                let windows = missing ? [] : [window(300, left: nil)]
                let output = try project(style, first, second, sources: [source(.codex, windows), claude])
                let ring = try XCTUnwrap(output.rings.first)
                XCTAssertEqual(ring.reading, first); XCTAssertNil(ring.remaining); XCTAssertNil(ring.exhausted); XCTAssertNil(ring.time)
                XCTAssertEqual(output.component(.quota).entries.first?.text, "—")
                XCTAssertTrue(output.component(.quotaGauge).accessibility.contains("Codex 5 hours, remaining quota unknown"))
                if style != .single { XCTAssertEqual(output.rings.last?.remaining, 80); XCTAssertEqual(output.ringStyle, style) }
            }
            for failed in [true, false] {
                let input = source(.codex, [window(300, left: 0)], age: failed ? 0 : 601, failed: failed)
                let output = try project(style, first, second, sources: [input, claude])
                let ring = try XCTUnwrap(output.rings.first)
                XCTAssertTrue(ring.dimmed); XCTAssertNil(ring.time)
                XCTAssertEqual(ring.remaining, failed ? nil : 0); XCTAssertEqual(ring.exhausted, failed ? nil : true)
                let entry = try XCTUnwrap(output.component(.quota).entries.first)
                XCTAssertTrue(entry.dimmed); XCTAssertEqual(entry.value, ring.remaining); XCTAssertEqual(entry.low, failed ? nil : true)
                if style != .single { XCTAssertEqual(output.rings.last?.dimmed, false); XCTAssertEqual(output.rings.last?.time, 0.75) }
            }
            let full = try project(style, first, second, sources: [source(.codex, [window(300, left: 100)]), claude])
            XCTAssertEqual(full.rings.first?.remaining, 100); XCTAssertNil(full.rings.first?.low)
            let off = try project(style, first, second, sources: [source(.codex, [window(300, left: 15)]), claude], tick: false, low: false)
            XCTAssertTrue(off.rings.compactMap(\.time).isEmpty); XCTAssertNil(off.rings.first?.low)
        }
    }

    func testCatalogKeepsModelsAndGroupsSeparateAndOnlyListsEnabledServices() throws {
        let modelID = ID(provider: .claude, measure: "7d", bucket: "claude/model/abc")
        let global = bucket("claude", [window(300, left: 22)])
        let model = bucket("claude/model/abc", [window(10080, left: 74)], name: "Sonnet")
        let snapshot = QuotaSnapshot(buckets: [model, global], capturedAt: now, resetCredits: nil)
        let groups = QuotaSnapshot(buckets: [bucket("gemini", [window(300, left: 61)]), bucket("3p", [window(300, left: 39)])],
                                   capturedAt: now, resetCredits: nil)
        let sources: [CompactBarContext.Source] = [.init(provider: .claude, snapshot: snapshot, failed: false),
            .init(provider: .antigravity, snapshot: groups, failed: false, selectedBucketID: "gemini")]
        let output = try project(.concentric, modelID, .init(provider: .antigravity, measure: "5h", bucket: "3p"), sources: sources)
        XCTAssertEqual(output.rings.map(\.remaining), [74, 39])
        let readings = try XCTUnwrap(output.ringReadings)
        XCTAssertEqual(Set(readings.map(\.id.provider)), [.claude, .antigravity])
        XCTAssertEqual(readings.filter { $0.id.provider == .antigravity }.count, 4)
        XCTAssertEqual(readings.first { $0.id == modelID }?.label, "Sonnet · 7 days")
        let missing = try project(.single, .init(provider: .claude, measure: "7d"), nil, sources: sources)
        XCTAssertNil(missing.rings.first?.remaining, "A model-specific week never fills the global week")
        XCTAssertEqual(output.component(.quota).entries.map(\.value), [74, 39])
        XCTAssertEqual(output.component(.quota).entries.map(\.reading), output.rings.map(\.reading))
        XCTAssertTrue(output.component(.quota).accessibility.contains("Claude Sonnet · 7 days: 74%"))
        let automatic = try project(.concentric, nil, nil, sources: sources)
        XCTAssertEqual(automatic.component(.quota).entries.last?.value, 61, "Automatic still follows the selected group")
    }

    func testReportedQuotaRingsFollowThePlanAndNameItsMonthlyWindows() throws {
        let kimi = try KimiQuota.decode(Data(#"{"code":0,"data":{"kind":"ok","quota":{"usages":{"limit5h":{"usedRatio":0.1},"monthCode":{"usedRatio":0.25},"monthTotal":{"usedRatio":0.5}}}}}"#.utf8), at: now)
        let sources: [CompactBarContext.Source] = [
            .init(provider: .kimiCode, snapshot: kimi, failed: false),
            .init(provider: .zcode, snapshot: DemoScenario.zcodeQuota(at: now), failed: false),
            .init(provider: .miniMax, snapshot: DemoScenario.miniMaxQuota(at: now), failed: false),
            .init(provider: .grokBuild, snapshot: nil, failed: false)
        ]
        let coding = ID(provider: .kimiCode, measure: "window:kimi-code/monthCode")
        let tools = ID(provider: .zcode, measure: "window:zcode/monthlyTools")
        for language in AppLanguage.allCases {
            let output = try project(.concentric, coding, tools, sources: sources, language: language)
            let readings = try XCTUnwrap(output.ringReadings)
            let kimiReadings = readings.filter { $0.id.provider == .kimiCode }
            XCTAssertEqual(kimiReadings.map(\.id.measure), ["5h", "window:kimi-code/monthTotal", coding.measure])
            XCTAssertEqual(kimiReadings.map(\.label), ["settings.window_five_hour", "kimi-code.quota.monthTotal", "kimi-code.quota.monthCode"]
                .map { L10n.text($0, language: language) })
            XCTAssertEqual(readings.filter { $0.id.provider == .zcode }.map(\.id.measure), ["5h", "7d", tools.measure])
            XCTAssertEqual(readings.first { $0.id == tools }?.label, L10n.text("zcode.quota.monthlyTools", language: language))
            XCTAssertEqual(readings.filter { $0.id.provider == .miniMax }.map(\.id.measure), ["5h", "7d"])
            XCTAssertFalse(readings.contains { $0.id.provider == .grokBuild })
            XCTAssertEqual(output.rings.map(\.reading), [coding, tools])
            XCTAssertEqual(output.rings.map(\.remaining), [75, 53])
            XCTAssertEqual(output.component(.quota).entries.map(\.value), [75, 53])
        }
    }

    func testNewHarnessDiscoversItsWindowsAndOnlyRemembersTheCurrentAccountsMeasures() throws {
        let provider = AgentProvider(registeredID: "future")
        let module = HarnessDescriptor(id: provider, name: "Future", symbol: "circle", balance: .quotaWindows)
        var snapshot = QuotaSnapshot(buckets: [bucket("pool", [window(45, left: 53, id: "short")], name: "Pool")],
                                     capturedAt: now, accountScope: "fixture-a", resetCredits: nil)
        var history = QuotaCycleHistory()
        history.record(snapshot)
        func catalog() -> CompactRingCatalog {
            let context = CompactBarContext(activities: [], requests: [], completions: [],
                sources: [.init(provider: provider, snapshot: snapshot, failed: false, history: history)], now: now)
            return .init(modules: [module], context: context, language: .english)
        }
        let custom = ID(provider: provider, measure: "window:short", bucket: "pool")
        XCTAssertEqual(catalog().items.map(\.choice.id.measure), ["5h", "7d", "window:short"])
        XCTAssertEqual(catalog().items.last?.remaining, 53)
        snapshot = .init(buckets: [], capturedAt: now, accountScope: "fixture-a", resetCredits: nil)
        history.record(snapshot)
        XCTAssertEqual(catalog().items.last?.choice.id, custom); XCTAssertNil(catalog().items.last?.remaining)
        snapshot.accountScope = "fixture-b"
        XCTAssertFalse(catalog().items.contains { $0.choice.id == custom })
        history.record(snapshot)
        XCTAssertFalse(catalog().items.contains { $0.choice.id == custom })
    }

    func testAnotherWindowWithTheSamePeriodKeepsItsIdentityWhenTheFirstDisappears() throws {
        let extra = ID(provider: .codex, measure: "window:burst")
        let first = window(300, left: 91, id: "standard"), burst = window(300, left: 34, id: "burst")
        var history = QuotaCycleHistory()
        for windows in [[first, burst], [burst]] {
            let snapshot = QuotaSnapshot(buckets: [bucket("codex", windows)], capturedAt: now, accountScope: "fixture", resetCredits: nil)
            history.record(snapshot)
            let result = try project(.single, extra, nil, sources: [.init(provider: .codex, snapshot: snapshot, failed: false, history: history)])
            XCTAssertEqual(result.rings.first?.remaining, 34)
            XCTAssertTrue(result.ringReadings?.first { $0.id == extra }?.label.contains("burst") == true)
        }
    }

    func testLegacySlotsAndPeriodPreferencesKeepTheirOrderValuesAndSplitFallback() throws {
        let services: [AgentProvider] = [.codex, .claude]
        let slots: [P.RingChoice] = [.automatic, .none, .init(provider: .codex), .init(provider: .claude)]
        for dual in [true, false] {
            let sources = [dual ? codex : source(.codex, [window(10080, left: 91)]), claude]
            let context = CompactBarContext(activities: [], requests: [], completions: [], sources: sources, now: now)
            for outer in slots { for inner in slots {
                let pair = [outer, inner]
                var providers = pair == [.automatic, .automatic] ? services : pair.compactMap(\.provider)
                if providers.first == providers.last { providers = Array(providers.prefix(1)) }
                for fiveCodex in [false, true] { for fiveClaude in [false, true] {
                    let legacy = P.Options(codexWindow: fiveCodex ? "5h" : "7d", claudeWindow: fiveClaude ? "5h" : "auto", rings: pair)
                    for style in [CompactComponentOptions.RingLayout.concentric, .sideBySide, .split] {
                        let request = P.Request(language: "en", providers: services, options: legacy, context: context,
                                                componentOptions: #"{"ringLayout":"\#(style.rawValue)"}"#)
                        let result = try XCTUnwrap(P.project(request))
                        let paired = style == .split && (providers.first == .claude || (providers.first == .codex && dual))
                        let expectedStyle: CompactComponentOptions.RingLayout = paired ? .split : providers.count < 2 ? .single :
                            style == .sideBySide ? .sideBySide : .concentric
                        XCTAssertEqual(result.ringStyle, expectedStyle)
                        if paired, let first = providers.first {
                            XCTAssertEqual(result.rings.map(\.provider), [first, first])
                            XCTAssertEqual(result.rings.map(\.remaining), first == .codex ? [62, 91] : [15, 80])
                        } else {
                            XCTAssertEqual(result.rings.map(\.provider), providers)
                            XCTAssertEqual(result.rings.map(\.remaining), providers.map { $0 == .codex ? (fiveCodex && dual ? 62 : 91) : (fiveClaude ? 15 : 80) })
                        }
                    }
                } }
            } }
        }
    }

    func testMonthlyPlanShareAndBothBudgetPeriodsAreIndependentOfTheBarFigure() throws {
        let account = HarnessAccountCredits(state: .ready, remaining: 900, total: 1000, reserved: 0, plan: nil,
            cycle: .init(total: 200, remaining: 40, used: 160, reset: nil), expiration: nil)
        var ledger = DeepSeekSpendLedger()
        ledger.record(id: "purchase", at: now.addingTimeInterval(-1), cost: 4, task: nil)
        let wallet = DeepSeekWallet(balance: .init(total: 86, capturedAt: now, source: .web), connected: true, ledger: ledger,
                                   now: now, budgets: .init(daily: 10, weekly: 50))
        for failed in [false, true] {
            let context = CompactBarContext(activities: [], requests: [], completions: [], sources: [],
                wallet: .init(wallet, preferred: .week, failed: failed), credits: [.init(provider: .workbuddy, credits: account, stale: failed, now: now)], now: now)
            let modules: [AgentProvider] = [.workbuddy, .workbuddyAI, .deepseek]
            var options = CompactComponentOptions()
            options.firstReading = .init(provider: .workbuddy, measure: "monthlyCredits")
            options.secondReading = .init(provider: .deepseek, measure: "dailyBudget")
            let result = try XCTUnwrap(P.project(.init(providers: modules, context: context), components: options))
            XCTAssertEqual(result.ringReadings?.map(\.id.measure), ["dailyBudget", "weeklyBudget", "monthlyCredits", "monthlyCredits"])
            XCTAssertEqual(result.rings.map(\.remaining), failed ? [nil, nil] : [20, 60])
            XCTAssertEqual(result.component(.quota).entries.map(\.value), result.rings.map(\.remaining))
            XCTAssertEqual(result.component(.quota).entries.map(\.reading), result.rings.map(\.reading))
            XCTAssertEqual(result.component(.timeRemaining).entries.map(\.reading), [options.secondReading])
            XCTAssertEqual(result.component(.quota).entries.map(\.dimmed), [failed, failed])
            XCTAssertEqual(result.rings.last?.time, failed ? nil : wallet.daily?.window.remainingTimePercent(at: now).map { $0 / 100 })
            XCTAssertTrue(result.rings.compactMap(\.exhausted).isEmpty)
            options.secondReading = .init(provider: .deepseek, measure: "weeklyBudget")
            let weekly = try XCTUnwrap(P.project(.init(providers: modules, context: context), components: options))
            XCTAssertEqual(weekly.rings.last?.remaining, failed ? nil : 92)
            XCTAssertEqual(weekly.rings.last?.time, failed ? nil : wallet.weekly?.window.remainingTimePercent(at: now).map { $0 / 100 })
        }
        let noBudget = try XCTUnwrap(P.project(.init(providers: [.deepseek])))
        XCTAssertEqual(noBudget.ringReadings, [])
    }
}
