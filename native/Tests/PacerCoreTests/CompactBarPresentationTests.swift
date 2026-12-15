import Foundation
import XCTest
@testable import PacerCore

final class CompactBarPresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func quota(captured: Date? = nil) throws -> QuotaSnapshot {
        let wire: [String: Any] = ["rateLimitsByLimitId": [
            "codex": ["primary": ["usedPercent": 20, "windowDurationMins": 300, "resetsAt": now.addingTimeInterval(9000).timeIntervalSince1970],
                      "secondary": ["usedPercent": 70, "windowDurationMins": 10080, "resetsAt": now.addingTimeInterval(151200).timeIntervalSince1970]],
            "other": ["secondary": ["usedPercent": 1, "windowDurationMins": 10080, "resetsAt": now.addingTimeInterval(151200).timeIntervalSince1970]]
        ]]
        return try .decode(JSONSerialization.data(withJSONObject: wire), capturedAt: captured ?? now)
    }
    private func context(snapshot: QuotaSnapshot? = nil, failed: Bool = false) -> CompactBarContext {
        .init(activities: [], requests: [], completions: [], sources: [.init(provider: .codex, snapshot: snapshot, failed: failed)], now: now)
    }
    private func component(_ id: String, in value: CompactBarPresentation.Output) throws -> CompactBarPresentation.Component {
        try XCTUnwrap(value.components.first { $0.id == id })
    }
    func testTypedLayoutUsesTheSameVisibilityAndRingRulesWithoutSerializedInputs() throws {
        let snapshot = try quota()
        let layout = CompactIslandLayout(leading: [.quotaGauge, .quota], trailing: [.timeRemaining])
        let input = context(snapshot: snapshot)
        let typed = CompactBarPresentation.Request(providers: [.codex], context: input)
        let serialized = CompactBarPresentation.Request(layout: String(decoding: try JSONEncoder().encode(layout), as: UTF8.self),
            providers: [.codex], context: input)
        XCTAssertEqual(CompactBarPresentation.project(typed, layout: layout), CompactBarPresentation.project(serialized))
    }
    func testMigrationAndKeyboardCommandsKeepUnavailableComponentsInTheirSavedLane() throws {
        let legacy = #"{"version":6,"leading":["quotaGauge","firstOutput","tps"],"trailing":["sshWarning"]}"#
        var request = CompactBarPresentation.Request(layout: legacy, language: "en", providers: [])
        let initial = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertEqual(initial.editorLeading, ["firstOutput", "tps"])
        XCTAssertEqual(initial.warnings, ["ssh", "lowBalance", "spendSpike", "budget", "lowCredits", "resetExpiry"])
        request.action = .init(kind: "shift", component: "tps", offset: -1)
        let moved = try XCTUnwrap(CompactBarPresentation.project(request))
        let saved = try JSONDecoder().decode(CompactIslandLayout.self, from: Data(moved.layoutJSON.utf8))
        XCTAssertEqual(saved.leading, [.quotaGauge, .tps, .firstOutput])
        request.layout = moved.layoutJSON; request.providers = [.codex]; request.action = nil
        XCTAssertEqual(CompactBarPresentation.project(request)?.editorLeading, ["quotaGauge", "tps", "firstOutput"])
        request.action = .init(kind: "move", component: "tps", lane: "trailing", before: "warnings")
        XCTAssertEqual(CompactBarPresentation.project(request)?.editorTrailing, ["tps", "warnings"])
    }
    func testWarningSwitchRestoresTheMissingSlotWithOnlyTheChosenKind() throws {
        let hidden = CompactIslandLayout(leading: [.activity], trailing: [.quota])
        var request = CompactBarPresentation.Request(layout: String(decoding: try JSONEncoder().encode(hidden), as: UTF8.self),
            warnings: ["fiveHour", "ssh"], language: "en", providers: [.codex])
        request.action = .init(kind: "warning", component: "quotaDelay")
        let shown = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertEqual(shown.editorTrailing, ["warnings", "quota"]); XCTAssertEqual(shown.warnings, ["quotaDelay"])
        request.layout = shown.layoutJSON; request.warnings = shown.warnings; request.action = .init(kind: "warningOff", component: "quotaDelay")
        let off = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertTrue(off.warnings.isEmpty); XCTAssertEqual(off.editorTrailing, ["warnings", "quota"])
        request.action = .init(kind: "restore")
        XCTAssertEqual(CompactBarPresentation.project(request)?.warnings, CompactIslandLayout.Warning.allCases.map(\.rawValue))
    }
    func testSelectedWindowAndMetricUseTheProvidersOwnBucketAndRetainFailedReadings() throws {
        let snapshot = try quota()
        var request = CompactBarPresentation.Request(language: "en", providers: [.codex], context: context(snapshot: snapshot))
        var value = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertEqual(try component("quota", in: value).entries.first?.text, "30%")
        XCTAssertEqual(value.rings.first?.remaining, 30)
        request.options.metric = .pace
        value = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertEqual(try component("quota", in: value).entries.first?.text, "120%")
        XCTAssertEqual(try component("timeRemaining", in: value).entries.first?.text, "25%")
        XCTAssertTrue(try component("quotaGauge", in: value).accessibility.contains("30%"), "Ring help always describes remaining quota")
        let legacy = try XCTUnwrap(snapshot.windows.first { $0.durationMinutes == 300 }).id
        request.options.codexWindow = legacy
        value = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertEqual(value.windows.first?.selection, "5h"); XCTAssertEqual(try component("quota", in: value).entries.first?.text, "160%")
        request.context = context(snapshot: snapshot, failed: true)
        value = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertEqual(try component("quota", in: value).entries.first?.text, "—")
        XCTAssertNil(value.rings.first?.remaining, "The collapsed ring hides the value after a failed refresh")
        XCTAssertFalse(try XCTUnwrap(value.rings.first).dimmed)
        request.options.metric = .remaining
        XCTAssertEqual(try component("quota", in: XCTUnwrap(CompactBarPresentation.project(request))).entries.first?.text, "80%")
        request.options.metric = .pace; request.context = context(snapshot: try quota(captured: now.addingTimeInterval(-601)))
        XCTAssertEqual(try component("quota", in: XCTUnwrap(CompactBarPresentation.project(request))).entries.first?.text, "—")
        request.context = context(failed: true)
        XCTAssertNil(CompactBarPresentation.project(request)?.rings.first?.remaining, "A failure without a cached reading has no ring value")
    }
    func testAccessibilityAndHelpFollowTheDrawnPositionsInBothLanguages() throws {
        let input = context(snapshot: try quota())
        var choices = CompactComponentOptions()
        choices.firstReading = .init(provider: .codex, measure: "5h")
        choices.secondReading = .init(provider: .codex, measure: "7d")
        for (style, en, zh) in [
            (CompactComponentOptions.RingLayout.concentric, "Outer ring, Codex 5 hours, 80% left. Inner ring, Codex 7 days, 30% left",
             "外环，Codex 5 小时，剩余 80%。内环，Codex 7 天，剩余 30%"),
            (.sideBySide, "Left ring, Codex 5 hours, 80% left. Right ring, Codex 7 days, 30% left",
             "左环，Codex 5 小时，剩余 80%。右环，Codex 7 天，剩余 30%"),
            (.split, "First arc, Codex 5 hours, 80% left. Second arc, Codex 7 days, 30% left",
             "第一段弧，Codex 5 小时，剩余 80%。第二段弧，Codex 7 天，剩余 30%"),
            (.single, "Ring, Codex 5 hours, 80% left", "圆环，Codex 5 小时，剩余 80%")
        ] {
            choices.ringLayout = style
            for (language, expected) in [("en", en), ("zh-Hans", zh)] {
                let output = try XCTUnwrap(CompactBarPresentation.project(.init(language: language, providers: [.codex],
                    context: input, componentOptions: choices.json)))
                let gauge = output.component(.quotaGauge)
                XCTAssertEqual(gauge.accessibility, expected)
                XCTAssertTrue(gauge.help.hasPrefix(expected)); XCTAssertFalse(gauge.help.contains("Claude"))
            }
        }
    }

    func testCustomQuotaModesUseTheSlotMetricAndDescribeOnlyShownEntries() throws {
        let input = context(snapshot: try quota())
        var choices = CompactComponentOptions()
        choices.firstReading = .init(provider: .codex, measure: "5h")
        choices.secondReading = .init(provider: .codex, measure: "7d")
        choices.paceTick = false
        choices.timeStyle = .countdown
        for style in CompactComponentOptions.RingLayout.allCases {
            choices.ringLayout = style
            for mode in CompactComponentOptions.QuotaMultiple.allCases {
                choices.quotaMultiple = mode
                for metric in CompactBarPresentation.Metric.allCases {
                    let first = metric == .remaining ? "80" : "160", second = metric == .remaining ? "30" : "120"
                    let numbers = style == .single ? [first] : mode == .lowest ? [second] : [first, second]
                    let names = style == .single ? ["5 hours"] : mode == .lowest ? ["7 days"] : ["5 hours", "7 days"]
                    let help = zip(names, numbers).map { "Codex \($0): \($1)%" }.joined(separator: " · ")
                    let request = CompactBarPresentation.Request(language: "en", providers: [.codex, .claude],
                        options: .init(metric: metric), context: input, strip: true, componentOptions: choices.json)
                    let output = try XCTUnwrap(CompactBarPresentation.project(request))
                    let quota = output.component(.quota)
                    XCTAssertEqual(quota.entries.map(\.text), numbers.map { $0 + "%" })
                    XCTAssertEqual(quota.entries.map(\.reading), mode == .lowest ? [output.rings.last?.reading] : output.rings.map(\.reading))
                    XCTAssertEqual(quota.entries.map(\.stripText), numbers)
                    XCTAssertEqual(quota.stripUnit, "%")
                    XCTAssertEqual(quota.accessibility, help)
                    XCTAssertTrue(quota.help.hasPrefix(help))
                    XCTAssertEqual(output.canDimQuotaRings, [.concentric, .sideBySide].contains(style) && mode == .alternate)
                    let time = output.component(.timeRemaining)
                    XCTAssertEqual(time.entries.map(\.reading), output.rings.map(\.reading))
                    XCTAssertEqual(time.entries.map(\.text), style == .single ? ["2h30m"] : ["2h30m", "1d18h"])
                    XCTAssertTrue(time.accessibility.contains("Codex 5 hours"))
                }
            }
        }
    }

    func testHiddenGaugeTracksItsReadingsAndIdenticalSlotsNeverDim() throws {
        let request = CompactBarPresentation.Request(language: "en", providers: [.codex, .workbuddy], context: context(snapshot: try quota()))
        var choices = CompactComponentOptions()
        choices.firstReading = .init(provider: .codex, measure: "5h")
        choices.secondReading = choices.firstReading
        let visible = try XCTUnwrap(CompactBarPresentation.project(request, components: choices))
        XCTAssertEqual(visible.component(.quota).entries.map(\.value), [80, 80])
        XCTAssertEqual(visible.canDimQuotaRings, false)
        choices.secondReading = .init(provider: .workbuddy, measure: "monthlyCredits")
        let hidden = try XCTUnwrap(CompactBarPresentation.project(request, layout: .init(trailing: [.quota]), components: choices))
        XCTAssertEqual(hidden.component(.quota).entries.map(\.value), [80, nil])
        XCTAssertEqual(hidden.component(.timeRemaining).entries.map(\.text), ["50%"])
        XCTAssertEqual(hidden.canDimQuotaRings, false)
        choices.firstReading = choices.secondReading
        choices.ringLayout = .single
        let credits = try XCTUnwrap(CompactBarPresentation.project(request, components: choices))
        XCTAssertEqual(credits.component(.timeRemaining).entries.map(\.text), ["25%"], "Without a timed reading the provider timer remains available")
        XCTAssertEqual(credits.component(.timeRemaining).entries.map(\.reading), [nil])
    }

    func testSideStripNamesTopAndBottomAndSinglePreservesTheSecondSelection() throws {
        var options = CompactComponentOptions()
        options.firstReading = .init(provider: .codex, measure: "5h")
        options.secondReading = .init(provider: .codex, measure: "7d")
        var request = CompactBarPresentation.Request(language: "en", providers: [.codex, .claude],
            options: .init(rings: [.init(provider: .claude), .init(provider: .codex)]), context: context(snapshot: try quota()), strip: true)
        for style in [CompactComponentOptions.RingLayout.single, .sideBySide] {
            options.ringLayout = style; request.componentOptions = options.json
            let output = try XCTUnwrap(CompactBarPresentation.project(request))
            if style == .single { XCTAssertEqual(output.rings.map(\.remaining), [80]) }
            else {
                XCTAssertEqual(output.rings.map(\.remaining), [80, 30])
                XCTAssertEqual(output.component(.quotaGauge).accessibility, "Top ring, Codex 5 hours, 80% left. Bottom ring, Codex 7 days, 30% left")
            }
        }
        options.firstReading = nil; options.secondReading = nil; options.ringLayout = .concentric
        request.componentOptions = options.json
        XCTAssertEqual(CompactBarPresentation.project(request)?.rings.map(\.provider), [.claude, .codex])
    }

    func testWalletRingsRequireAnExplicitSlotWhenAloneAndHidingTheGaugeRestoresTheBalance() throws {
        let balance = DeepSeekBalance(total: 86.4, granted: nil, tokenEstimation: nil, capturedAt: now, source: .web)
        let wallet = DeepSeekWallet(balance: balance, connected: true, ledger: .init(), now: now, budgets: .init(daily: 20))
        let input = CompactBarContext(activities: [], requests: [], completions: [], sources: [], wallet: .init(wallet, preferred: .day), now: now)
        var request = CompactBarPresentation.Request(language: "en", providers: [.deepseek], context: input)
        var value = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertTrue(value.gaugeClock); XCTAssertTrue(value.rings.isEmpty)
        XCTAssertEqual(try component("quota", in: value).entries.first?.text, input.wallet?.balance)
        XCTAssertEqual(value.component(.quota).entries.map(\.reading), [nil])
        request.options.rings = [.init(provider: .deepseek), .init(provider: .deepseek)]
        value = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertFalse(value.gaugeClock); XCTAssertEqual(value.rings.count, 1)
        XCTAssertEqual(try component("quota", in: value).entries.first?.text, input.wallet?.budget)
        XCTAssertEqual(value.component(.quota).entries.map(\.reading), [.init(provider: .deepseek, measure: "dailyBudget")])
        request.layout = value.layoutJSON; request.action = .init(kind: "hide", component: "quotaGauge")
        value = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertEqual(try component("quota", in: value).entries.first?.text, input.wallet?.balance)
        XCTAssertEqual(value.component(.quota).entries.map(\.reading), [nil])
        request.layout = value.layoutJSON; request.action = .init(kind: "show", component: "priceClock"); request.options.rings = [.none, .none]
        value = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertFalse(value.gaugeClock); XCTAssertTrue(value.trailing.contains("priceClock"))
        XCTAssertFalse(try component("timeRemaining", in: value).available)
    }
    func testStatusRateAndFirstOutputHaveTheNativeVisibilityAndAccessibleValues() throws {
        let tasks = DemoScenario.tasks(stage: .responding, at: now)
        let pending = PendingAttentionRequest(id: "approval", threadID: "00000000-0000-4000-8000-000000000001", sourceHostID: nil,
            sourceName: nil, kind: .approval, detectedAt: now)
        let input = CompactBarContext(activities: tasks, requests: [pending], completions: [], sources: [], firstOutput: 1.25, now: now)
        XCTAssertNotNil(input.rate)
        let layout = CompactIslandLayout(leading: [.activity, .status, .tps, .firstOutput])
        var request = CompactBarPresentation.Request(layout: String(decoding: try JSONEncoder().encode(layout), as: UTF8.self),
            language: "en", providers: [.codex], context: input, attached: true)
        var value = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertFalse(value.leading.contains("tps")); XCTAssertEqual(try component("firstOutput", in: value).text, "1.25")
        XCTAssertEqual(try component("firstOutput", in: value).unit, "s")
        XCTAssertTrue(try component("firstOutput", in: value).accessibility.contains("1.25 s"))
        let strip = try XCTUnwrap(value.stripLanes)
        XCTAssertEqual(strip.leading, ["activity", "tps", "firstOutput"])
        request.strip = true; request.attached = false
        value = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertEqual(value.leading, strip.leading); XCTAssertEqual(value.trailing, strip.trailing)
        XCTAssertEqual(try component("firstOutput", in: value).stripText, "1.2")
        request.strip = false; request.attached = true; request.language = "zh-Hans"
        value = try XCTUnwrap(CompactBarPresentation.project(request))
        XCTAssertTrue(value.leading.contains("tps")); XCTAssertNotEqual(try component("status", in: value).text, "Approval needed")
    }
    func testRateFormattingKeepsCompactValuesShortAtRoundingBoundaries() throws {
        let request = CompactBarPresentation.Request(language: "en", providers: [.codex], context: context())
        let encoded = try JSONEncoder().encode(request)
        for (rate, horizontal, strip, stripUnit, spoken) in [(nil, "000", "000", "t/s", "0"), (7.0, "007", "007", "t/s", "7"),
            (999.4, "999", "999", "t/s", "999"), (999.5, "1000", "1", "k t/s", "1000"), (1_234.0, "1234", "1.2", "k t/s", "1234"),
            (999_999.0, "999999", "1", "M t/s", "999999")] {
            var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            var values = try XCTUnwrap(wire["context"] as? [String: Any])
            values["rate"] = rate; wire["context"] = values
            let input = try JSONDecoder().decode(CompactBarPresentation.Request.self, from: JSONSerialization.data(withJSONObject: wire))
            let output = try XCTUnwrap(CompactBarPresentation.project(input))
            let tps = try component("tps", in: output)
            XCTAssertTrue(output.leading.contains("tps")); XCTAssertTrue(output.stripLanes?.leading.contains("tps") == true)
            XCTAssertEqual(tps.text, horizontal); XCTAssertEqual(tps.stripText, strip); XCTAssertEqual(tps.stripUnit, stripUnit)
            XCTAssertEqual(tps.accessibility, spoken + " t/s")
        }
    }
    func testContextOmitsAccountCreditsAndTaskIdentityWithoutMutatingTheSource() throws {
        var snapshot = try XCTUnwrap(DemoScenario.quota(at: now).last)
        snapshot.accountScope = "PRIVATE-ACCOUNT"
        var task = try XCTUnwrap(DemoScenario.tasks(stage: .tool, at: now).first); task.project = "PRIVATE-PROJECT"
        let input = CompactBarContext(activities: [task], requests: [], completions: [], sources: [.init(provider: .codex, snapshot: snapshot, failed: false)], now: now)
        let text = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
        XCTAssertFalse(text.contains("PRIVATE-")); XCTAssertFalse(text.contains("demo-reset")); XCTAssertFalse(text.contains("accountScope"))
        XCTAssertNil(input.sources.first?.snapshot?.credits); XCTAssertNil(input.sources.first?.snapshot?.resetCredits)
        XCTAssertNotNil(snapshot.credits); XCTAssertNotNil(snapshot.resetCredits); XCTAssertEqual(snapshot.accountScope, "PRIVATE-ACCOUNT")
    }
    func testMalformedBoundedChoicesAreRejectedAndAnUnreadableSavedLayoutUsesDefaults() throws {
        var request = CompactBarPresentation.Request(layout: "broken saved JSON", language: "en", providers: [])
        XCTAssertEqual(CompactBarPresentation.project(request)?.editorLeading, ["activity", "tps"])
        var unknown = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        var options = try XCTUnwrap(unknown["options"] as? [String: Any])
        options["rings"] = ["Foreign Ring", "none"]; unknown["options"] = options
        XCTAssertNil(CompactBarPresentation.project(try JSONSerialization.data(withJSONObject: unknown)))
        options["rings"] = ["future-module", "none"]; unknown["options"] = options
        let future = try JSONDecoder().decode(CompactBarPresentation.Request.self, from: JSONSerialization.data(withJSONObject: unknown))
        XCTAssertEqual(future.options.rings, [.none, .none])
        XCTAssertEqual(CompactBarPresentation.project(future)?.rings, [],
                       "A ring from a module this version doesn't know draws nothing instead of rejecting the bar")
        request.options.rings = [.none]; XCTAssertNil(CompactBarPresentation.project(request))
        request.options = .init(); request.options.codexWindow = "bad\nwindow"; XCTAssertNil(CompactBarPresentation.project(request))
        request.options = .init(); request.action = .init(kind: "move", component: "activity", lane: "center"); XCTAssertNil(CompactBarPresentation.project(request))
        request.action = nil; request.layout = String(repeating: "x", count: 8193); XCTAssertNil(CompactBarPresentation.project(request))
        XCTAssertNil(CompactBarPresentation.project(Data("{}".utf8)))
        XCTAssertNil(CompactBarPresentation.project(Data(repeating: 32, count: 262145)))
    }
}
