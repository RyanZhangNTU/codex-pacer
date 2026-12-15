import Foundation
import XCTest
@testable import PacerCore

final class CompactBarConfigurationTests: XCTestCase {
    private typealias Configuration = CompactBarConfiguration
    private typealias Quota = Configuration.Quota
    private let enabled: Set<AgentProvider> = [.codex, .claude]
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testNewDefaultsUseWeeklyReadingsAndKeepTheWarningsPosition() throws {
        let both = Configuration.standard(enabled: enabled)
        let item = try XCTUnwrap(both.quotaItems.first)
        XCTAssertEqual(both.leading, [.activity, .tps])
        XCTAssertEqual(both.trailing, [.warnings, item])
        XCTAssertEqual(both.quota(item), Quota(first: .init(.codex), second: .init(.claude),
            show: .ringAndNumber, numberFrom: .alternate))
        XCTAssertEqual(both.shared, .init(paceTick: true, lowColor: true))

        let one = Configuration.standard(enabled: [.claude])
        XCTAssertEqual(one.quota(try XCTUnwrap(one.quotaItems.first)),
            Quota(first: .init(.claude), show: .ringAndNumber, numberFrom: .second))
        XCTAssertTrue(Configuration.standard(enabled: []).quotaItems.isEmpty)
    }

    func testMenuBarDefaultUsesTheFirstStandardQuotaBetweenActivityAndWarnings() {
        let providerSets: [Set<AgentProvider>] = [[], [.codex], [.claude], [.codex, .claude], [.deepseek]]
        for providers in providerSets {
            let standard = Configuration.standard(enabled: providers)
            let menuBar = Configuration.menuBarStandard(enabled: providers)
            let mac = Configuration.menuBarStandard(enabled: providers, includeTPS: true)
            let firstQuota = Array(standard.quotaItems.prefix(1))
            let providerNames = providers.map(\.rawValue).sorted().joined(separator: ", ")
            XCTAssertEqual(menuBar.leading, [], providerNames)
            XCTAssertEqual(menuBar.trailing, [.activity] + firstQuota + [.warnings], providerNames)
            XCTAssertEqual(menuBar.icons, .separate)
            XCTAssertEqual(mac.icons, .separate)
            XCTAssertEqual(mac.trailing, menuBar.trailing + [.tps])
            XCTAssertEqual(mac.quotas, menuBar.quotas)
            XCTAssertEqual(menuBar.quotaItems.count, providers.isEmpty ? 0 : 1, providerNames)
            XCTAssertEqual(menuBar.quotas.count, firstQuota.count, providerNames)
            for item in firstQuota {
                XCTAssertEqual(menuBar.quota(item), standard.quota(item), providerNames)
            }
        }
    }

    func testMenuBarIconsDefaultAndRoundTripThroughTheHostProjection() throws {
        var layout = Configuration.menuBarStandard(enabled: enabled)
        XCTAssertEqual(layout.icons, .separate)
        layout.icons = .single
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(layout.json.utf8)) as? [String: Any])
        XCTAssertEqual(object["icons"] as? String, "single")
        for value: String? in [nil, "future"] {
            object["icons"] = value
            let data = try JSONSerialization.data(withJSONObject: object)
            XCTAssertEqual(Configuration.decode(String(decoding: data, as: UTF8.self)), layout)
        }

        let request = CompactBarPresentation.Request(providers: Array(enabled),
            action: .init(kind: "icons", value: "separate"), useQuotaComponents: true, configuration: layout.json)
        let output = try XCTUnwrap(CompactBarPresentation.project(request))
        layout.icons = .separate
        XCTAssertEqual(output.configurationJSON, layout.json)
        XCTAssertEqual(Configuration.decode(layout.json), layout)
        XCTAssertEqual(output.editorTrailing, layout.trailing.map(\.rawValue))
        var invalid = request
        invalid.action = .init(kind: "icons", value: "future")
        XCTAssertNil(CompactBarPresentation.project(invalid))
    }

    func testDeepSeekOnlyStandardProjectsThePriceClockBeforeTheWalletNumber() throws {
        let balance = DeepSeekBalance(total: 86, capturedAt: now, source: .apiKey)
        let wallet = DeepSeekWallet(balance: balance, connected: true, ledger: .init(), now: now, budgets: .init(weekly: 40))
        let context = CompactBarContext(activities: [], requests: [], completions: [], sources: [],
            wallet: .init(wallet, preferred: .day), now: now)
        let request = CompactBarPresentation.Request(language: "en", providers: [.deepseek], context: context, useQuotaComponents: true)
        let output = try XCTUnwrap(CompactBarPresentation.project(request))
        let config = try XCTUnwrap(output.configurationJSON.flatMap(Configuration.decode))
        XCTAssertEqual(config, .standard(enabled: [.deepseek]))
        let item = try XCTUnwrap(config.quotaItems.first)
        XCTAssertEqual(config.trailing, [.warnings, .priceClock, item])
        XCTAssertEqual(config.quota(item), Quota(first: .init(.deepseek), show: .numberOnly))
        XCTAssertEqual(output.trailing, ["priceClock", item.rawValue])
        XCTAssertEqual(output.stripLanes?.trailing, output.trailing)
        XCTAssertEqual(output.item(item.rawValue)?.entries.first?.text, "¥86")
        XCTAssertTrue(output.item(item.rawValue)?.quota?.rings.isEmpty == true)
    }

    func testMigrationKeepsTheDeepSeekClockAtTheGaugePositionAndTheSeparateNumber() throws {
        let layout = #"{"version":11,"leading":["activity","quotaGauge","quota","tps"],"trailing":["warnings"]}"#
        var choices = CompactComponentOptions()
        choices.clockShow = .peak
        let request = CompactBarPresentation.Request(layout: layout, language: "en", providers: [.deepseek],
            componentOptions: choices.json, useQuotaComponents: true)
        let output = try XCTUnwrap(CompactBarPresentation.project(request))
        let config = try XCTUnwrap(output.configurationJSON.flatMap(Configuration.decode))
        let item = try XCTUnwrap(config.quotaItems.first)
        XCTAssertEqual(config.leading, [.activity, .priceClock, item, .tps])
        XCTAssertEqual(config.trailing, [.warnings])
        XCTAssertEqual(config.options.clockShow, .always)
        XCTAssertEqual(config.quota(item), Quota(first: .init(.deepseek), show: .numberOnly))
        XCTAssertEqual(output.editorLeading, ["activity", "priceClock", item.rawValue, "tps"])
        XCTAssertTrue(output.leading.contains("priceClock"))

        let existing = Configuration.migrate(layout: .init(leading: [.quotaGauge, .quota], trailing: [.priceClock]),
            options: .init(), choices: choices, enabled: [.deepseek])
        XCTAssertEqual(existing.leading, existing.quotaItems)
        XCTAssertEqual(existing.trailing, [.priceClock])
        XCTAssertEqual(existing.options.clockShow, .peak)

        let selectedWallet = Configuration.migrate(layout: .init(trailing: [.quotaGauge, .quota]),
            options: .init(rings: [.init(provider: .deepseek), .none]), choices: choices, enabled: [.deepseek])
        XCTAssertEqual(selectedWallet.trailing, [.priceClock] + selectedWallet.quotaItems)
        XCTAssertEqual(selectedWallet.quotaItems.compactMap(selectedWallet.quota).map(\.show), [.numberOnly])
    }

    func testAdjacentNumberMergesOnEitherSideAndMigratesEveryMultipleChoice() throws {
        for order: [CompactIslandLayout.Component] in [[.quotaGauge, .quota], [.quota, .quotaGauge]] {
            for multiple in CompactComponentOptions.QuotaMultiple.allCases {
                var choices = CompactComponentOptions()
                choices.quotaMultiple = multiple; choices.paceTick = false; choices.lowColor = false
                choices.ringDim = false; choices.timeStyle = .countdown; choices.statusWidth = .long
                let result = Configuration.migrate(layout: .init(leading: [.status], trailing: [.warnings] + order + [.firstOutput, .timeRemaining],
                    warnings: [.ssh]), options: .init(singleTask: .percent, metric: .pace, codexWindow: "5h", claudeWindow: "auto"),
                    choices: choices, enabled: enabled)
                let item = try XCTUnwrap(result.quotaItems.first)
                XCTAssertEqual(result.leading, [.status])
                XCTAssertEqual(result.trailing, [.warnings, item, .firstOutput])
                XCTAssertEqual(result.warnings, [.ssh])
                XCTAssertEqual(result.quota(item), Quota(first: .init(.codex, period: .fiveHour), second: .init(.claude),
                    show: .ringAndNumber, number: .pace, numberFrom: .alternate))
                XCTAssertEqual(result.shared, .init(paceTick: false, lowColor: false))
                XCTAssertEqual(result.options.statusWidth, .long)
                XCTAssertEqual(result.singleTask, .percent)
                XCTAssertEqual(Configuration.decode(result.json), result)
                for retired in ["ringDim", "timeStyle", "quotaMultiple", "ringLayout"] {
                    XCTAssertFalse(result.json.contains(retired))
                }
            }
        }
    }

    func testSideBySideExpandsInPlaceAndItsNumberStaysSeparate() throws {
        var choices = CompactComponentOptions(); choices.ringLayout = .sideBySide
        let layout = CompactIslandLayout(leading: [.tps, .quotaGauge, .quota, .activity], trailing: [.warnings])
        let config = Configuration.migrate(layout: layout, options: .init(codexWindow: "5h", claudeWindow: "7d",
            rings: [.init(provider: .claude), .init(provider: .codex)]), choices: choices, enabled: enabled)
        XCTAssertEqual(config.quotaItems.count, 3)
        let quotas = config.quotaItems.compactMap(config.quota)
        XCTAssertEqual(quotas.map(\.show), [.ringOnly, .ringOnly, .numberOnly])
        XCTAssertEqual(quotas.map { $0.services.map(\.provider) }, [[.claude], [.codex], [.claude, .codex]])
        XCTAssertEqual(quotas.map(\.numberFrom), [.second, .first, .alternate])
        XCTAssertEqual(config.leading, [.tps] + config.quotaItems + [.activity])
        XCTAssertEqual(config.trailing, [.warnings])
    }

    func testSplitAndDraftSingleUseOneServiceAndDiscardDraftReadingOverrides() throws {
        var choices = CompactComponentOptions()
        choices.firstReading = .init(provider: .workbuddy, measure: "5h", bucket: "other")
        choices.secondReading = .init(provider: .antigravity, measure: "window:custom")
        let layout = CompactIslandLayout(leading: [.quotaGauge, .quota], trailing: [])
        let context = CompactBarContext(activities: [], requests: [], completions: [],
            sources: [.init(provider: .claude, snapshot: snapshot(.claude, minutes: [300, 10080]), failed: false)], now: now)
        choices.ringLayout = .split
        let split = Configuration.migrate(layout: layout, options: .init(claudeWindow: "window-300"),
            choices: choices, enabled: enabled, context: context)
        XCTAssertEqual(split.quotaItems.count, 1)
        let quota = try XCTUnwrap(split.quota(try XCTUnwrap(split.quotaItems.first)))
        XCTAssertEqual(quota.services, [.init(.claude, period: .fiveHour)])
        XCTAssertEqual(quota.numberFrom, .first)
        XCTAssertEqual(quota.show, .ringAndNumber)
        XCTAssertNil(quota.singleRing)
        choices.ringLayout = .single
        let single = Configuration.migrate(layout: layout, options: .init(), choices: choices, enabled: enabled, context: context)
        let item = try XCTUnwrap(single.quotaItems.first)
        XCTAssertEqual(single.quota(item)?.services, [.init(.codex)])
        XCTAssertEqual(single.quota(item)?.singleRing, true)
        XCTAssertFalse(single.json.contains("custom"))
    }

    func testCustomSavedWindowIDResolvesOnTheFirstQuotaRead() throws {
        let layout = CompactIslandLayout(trailing: [.quotaGauge, .quota])
        let config = Configuration.migrate(layout: layout, options: .init(codexWindow: "window-300"),
            choices: .init(), enabled: [.codex])
        let item = try XCTUnwrap(config.quotaItems.first)
        XCTAssertEqual(config.quota(item)?.first.migrationWindowID, "window-300")
        XCTAssertEqual(config.quota(item)?.first.period, .weekly)
        let context = CompactBarContext(activities: [], requests: [], completions: [],
            sources: [.init(provider: .codex, snapshot: snapshot(.codex, minutes: [300, 10080]), failed: false)], now: now)
        let output = try XCTUnwrap(CompactBarPresentation.project(.init(providers: [.codex], context: context, configuration: config.json)))
        let saved = try XCTUnwrap(output.configurationJSON.flatMap(Configuration.decode))
        XCTAssertEqual(saved.quota(item)?.first.period, .fiveHour)
        XCTAssertEqual(saved.quota(item)?.numberFrom, .first)
        XCTAssertNil(saved.quota(item)?.first.migrationWindowID)
    }

    func testMigrationUsesTheSelectedQuotaGroupBeforeOrAfterTheFirstRead() throws {
        let layout = CompactIslandLayout(trailing: [.quotaGauge, .quota])
        let options = CompactBarPresentation.Options(moduleWindows: ["antigravity": "3p-5h"],
            rings: [.init(provider: .antigravity), .init(provider: .codex)])
        var choices = CompactComponentOptions(); choices.ringLayout = .split
        let providers: Set<AgentProvider> = [.antigravity, .codex]
        let gemini = QuotaBucket(id: "gemini", name: nil, plan: nil, windows: [
            .init(id: "gemini-7d", usedPercent: 34, durationMinutes: 10080, resetsAt: nil)
        ], credits: nil)
        let thirdParty = QuotaBucket(id: "3p", name: nil, plan: nil, windows: [
            .init(id: "3p-5h", usedPercent: 0, durationMinutes: 300, resetsAt: nil),
            .init(id: "3p-7d", usedPercent: 0, durationMinutes: 10080, resetsAt: nil)
        ], credits: nil)
        let groups = QuotaSnapshot(buckets: [gemini, thirdParty], capturedAt: now, accountScope: nil, resetCredits: nil)
        let context = CompactBarContext(activities: [], requests: [], completions: [], sources: [
            .init(provider: .antigravity, snapshot: groups, failed: false, selectedBucketID: "3p"),
            .init(provider: .codex, snapshot: snapshot(.codex, minutes: [300, 10080]), failed: false)
        ], now: now)
        let migrated = Configuration.migrate(layout: layout, options: options, choices: choices, enabled: providers, context: context)
        let item = try XCTUnwrap(migrated.quotaItems.first)
        XCTAssertEqual(migrated.quota(item), Quota(first: .init(.antigravity, period: .fiveHour), show: .ringAndNumber, numberFrom: .first))

        let pending = Configuration.migrate(layout: layout, options: options, choices: choices, enabled: providers)
        XCTAssertEqual(pending.quota(item)?.first.migrationWindowID, "3p-5h")
        let output = try XCTUnwrap(CompactBarPresentation.project(.init(providers: [.antigravity, .codex],
            context: context, configuration: pending.json)))
        XCTAssertEqual(output.configurationJSON.flatMap(Configuration.decode), migrated)
    }

    func testNonAdjacentAndCrossLaneNumbersPreserveTheirPositions() {
        for layout in [CompactIslandLayout(leading: [.quotaGauge, .activity, .quota], trailing: [.warnings]),
                       CompactIslandLayout(leading: [.activity, .quotaGauge], trailing: [.quota, .warnings])] {
            let config = Configuration.migrate(layout: layout, options: .init(), choices: .init(), enabled: enabled)
            XCTAssertEqual(config.quotaItems.count, 2)
            let expectedLeading: [Configuration.Item] = layout.leading.map {
                switch $0 {
                case .quotaGauge: config.quotaItems[0]
                case .quota: config.quotaItems[1]
                default: .standard($0)
                }
            }
            XCTAssertEqual(config.leading, expectedLeading)
            XCTAssertEqual(config.quotaItems.compactMap(config.quota).map(\.show), [.ringOnly, .numberOnly])
        }
    }

    func testMigrationKeepsExplicitRingsEvenWhenTheirServicesAreOff() throws {
        let options = CompactBarPresentation.Options(claudeWindow: "5h",
            rings: [.init(provider: .claude), .init(provider: .codex)])
        for providers: Set<AgentProvider> in [[], [.codex], [.deepseek]] {
            let config = Configuration.migrate(layout: .init(leading: [.quotaGauge, .quota], trailing: [.activity]),
                options: options, choices: .init(), enabled: providers)
            XCTAssertEqual(config.leading, config.quotaItems)
            XCTAssertEqual(config.quotaItems.compactMap(config.quota), [
                Quota(first: .init(.claude, period: .fiveHour), second: .init(.codex),
                      show: .ringAndNumber, numberFrom: .alternate)
            ])
        }
    }

    func testUnknownServiceDropsOnlyItsInstanceAndLaneReferences() throws {
        var layout = Configuration.standard(enabled: [.claude])
        layout.icons = .separate
        layout.shared.lowColor = false
        layout.warnings = [.ssh]
        let expected = layout
        let unknown = try XCTUnwrap(layout.addQuota(enabled: [.codex]))
        layout.move(unknown, to: .leading, before: .tps)
        let future = layout.json.replacingOccurrences(of: #""codex""#, with: #""future-module""#)
        let read = try XCTUnwrap(CompactBarPresentation.project(.init(providers: [.claude], configuration: future)))
        XCTAssertEqual(read.configurationJSON, future, "A passive projection must not trigger a preference write")
        XCTAssertEqual(read.editorLeading, expected.leading.map(\.rawValue))
        XCTAssertEqual(read.editorTrailing, expected.trailing.map(\.rawValue))
        XCTAssertNil(read.item(unknown.rawValue))

        let malformed = try XCTUnwrap(layout.addQuota(enabled: [.workbuddy]))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(layout.json.utf8)) as? [String: Any])
        var quotas = try XCTUnwrap(object["quotas"] as? [String: Any])
        quotas[malformed.rawValue] = 123
        object["quotas"] = quotas
        let json = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
            .replacingOccurrences(of: #""codex""#, with: #""future-module""#)
        XCTAssertEqual(Configuration.decode(json), expected)
        let request = CompactBarPresentation.Request(providers: [.claude], action: .init(kind: "icons", value: "single"),
                                                     configuration: json)
        var edited = expected
        edited.icons = .single
        XCTAssertEqual(CompactBarPresentation.project(request)?.configurationJSON, edited.json)
    }

    func testMigrationWithOneRingNoRingsOrNoServices() throws {
        let layout = CompactIslandLayout(leading: [.quotaGauge, .quota, .timeRemaining], trailing: [.status])
        let only = Configuration.migrate(layout: layout, options: .init(claudeWindow: "5h",
            rings: [.none, .init(provider: .claude)]), choices: .init(), enabled: enabled)
        XCTAssertEqual(only.quotaItems.count, 1)
        XCTAssertEqual(only.quotaItems.compactMap(only.quota),
            [Quota(first: .init(.claude, period: .fiveHour), show: .ringAndNumber, numberFrom: .first)])

        let number = Configuration.migrate(layout: layout, options: .init(rings: [.none, .none]), choices: .init(), enabled: enabled)
        XCTAssertEqual(number.quotaItems.compactMap(number.quota),
            [Quota(first: .init(.codex), second: .init(.claude), show: .numberOnly, numberFrom: .alternate)])
        XCTAssertEqual(number.leading, number.quotaItems)
        let gaugeOnly = Configuration.migrate(layout: .init(trailing: [.quotaGauge]), options: .init(rings: [.none, .none]),
            choices: .init(), enabled: enabled)
        XCTAssertTrue(gaugeOnly.trailing.isEmpty)

        let none = Configuration.migrate(layout: layout, options: .init(), choices: .init(), enabled: [])
        XCTAssertEqual(none.leading, [])
        XCTAssertEqual(none.trailing, [.status])
        let numericLayout = Configuration.migrate(layout: .init(trailing: [.quota]), options: .init(codexWindow: "5h"),
            choices: .init(), enabled: [.codex])
        XCTAssertEqual(numericLayout.quotaItems.compactMap(numericLayout.quota),
            [Quota(first: .init(.codex, period: .fiveHour), show: .numberOnly, numberFrom: .first)])
    }

    func testAutomaticPrefersQuotaThenAvailableCreditsAndFillsFreeSlotWithDeepSeek() {
        let credits = HarnessAccountCredits(state: .ready, remaining: 25, total: 100, reserved: 0, plan: nil, cycle: nil, expiration: nil)
        let context = CompactBarContext(activities: [], requests: [], completions: [], sources: [],
            credits: [.init(provider: .workbuddy, credits: credits, stale: false, now: now)], now: now)
        let available: Set<AgentProvider> = [.claude, .codex, .deepseek, .workbuddy]
        func picked(_ enabled: Set<AgentProvider>) -> [AgentProvider] {
            let config = Configuration.migrate(layout: .standard, options: .init(), choices: .init(), enabled: enabled, context: context)
            return config.quotaItems.compactMap(config.quota).flatMap { $0.services.map(\.provider) }
        }
        XCTAssertEqual(picked(available), [.codex, .claude])
        XCTAssertEqual(picked(available.subtracting([.codex])), [.claude, .workbuddy])
        XCTAssertEqual(picked([.codex, .deepseek]), [.codex, .deepseek])
        XCTAssertEqual(picked([.codex]), [.codex])
        XCTAssertEqual(picked([.workbuddy, .deepseek]), [.workbuddy, .deepseek])
    }

    func testAutomaticMigrationIncludesUnreadCreditServicesAndSkipsAReadingWithoutPercent() {
        let credits = HarnessAccountCredits(state: .ready, remaining: 0, total: 0, reserved: 0,
            plan: nil, cycle: nil, expiration: nil)
        let placeholder = CompactBarContext.Credits(provider: .workbuddy, credits: nil, stale: false, now: now)
        let withoutPercent = CompactBarContext.Credits(provider: .workbuddy, credits: credits, stale: false, now: now)
        XCTAssertNil(withoutPercent.percent)
        func migrate(_ providers: Set<AgentProvider>, credits: [CompactBarContext.Credits]) -> Configuration {
            let context = CompactBarContext(activities: [], requests: [], completions: [], sources: [], credits: credits, now: now)
            return Configuration.migrate(layout: .standard, options: .init(), choices: .init(), enabled: providers, context: context)
        }
        for readings in [[], [placeholder]] {
            let config = migrate([.codex, .workbuddy], credits: readings)
            XCTAssertEqual(config.quotaItems.compactMap(config.quota).map { $0.services.map(\.provider) }, [[.codex, .workbuddy]])
        }
        let config = migrate([.codex, .workbuddy], credits: [withoutPercent])
        XCTAssertEqual(config.quotaItems.compactMap(config.quota).map { $0.services.map(\.provider) }, [[.codex]])
        let clock = migrate([.deepseek, .workbuddy], credits: [withoutPercent])
        XCTAssertEqual(clock.trailing, [.warnings, .priceClock] + clock.quotaItems)
        XCTAssertEqual(clock.quotaItems.compactMap(clock.quota).map(\.show), [.numberOnly])
    }

    func testEditorAddsUnusedServicesCyclesSwapsMovesAndRemovesByIdentity() throws {
        var config = Configuration.standard(enabled: [.codex])
        let first = try XCTUnwrap(config.nextQuota(after: nil))
        let second = try XCTUnwrap(config.addQuota(enabled: enabled))
        let third = try XCTUnwrap(config.addQuota(enabled: enabled))
        XCTAssertEqual(config.quota(second), Quota(first: .init(.claude)))
        XCTAssertEqual(config.quota(third), Quota(first: .init(.codex)))
        XCTAssertEqual(config.nextQuota(after: first), second)
        XCTAssertEqual(config.nextQuota(after: second), third)
        XCTAssertEqual(config.nextQuota(after: third), first)
        XCTAssertNil(config.addQuota(enabled: []))
        var quota = try XCTUnwrap(config.quota(first))
        quota.trackTwo(true, enabled: enabled, supported: enabled)
        XCTAssertEqual(quota.numberFrom, .alternate)
        quota.first.period = .fiveHour
        quota.selectService(.claude, row: 0)
        XCTAssertEqual(quota.services, [.init(.claude), .init(.codex, period: .fiveHour)])
        quota.selectService(.claude, row: 1)
        XCTAssertEqual(quota.services, [.init(.codex, period: .fiveHour), .init(.claude)])
        quota.trackTwo(false, enabled: enabled, supported: enabled)
        XCTAssertEqual(quota.numberFrom, .first)
        config.quotas[first.rawValue] = quota
        config.move(first, to: .leading, before: .tps)
        XCTAssertEqual(config.leading, [.activity, first, .tps])
        XCTAssertEqual(config.quota(first), quota)
        config.hide(second)
        XCTAssertNil(config.quota(second))
        XCTAssertEqual(config.nextQuota(after: first), third)
        config.shared.paceTick = false; config.shared.lowColor = false
        XCTAssertEqual(Configuration.decode(config.json), config)
    }

    func testWireMovesAndAddsInstancesAndOnlyUsesNewConfigurationOncePresent() throws {
        typealias Presentation = CompactBarPresentation
        var request = Presentation.Request(layout: #"{"version":11,"leading":["quota"],"trailing":["timeRemaining"]}"#,
            language: "en", providers: [.codex, .claude], useQuotaComponents: true)
        let migrated = try XCTUnwrap(Presentation.project(request))
        let config = try XCTUnwrap(migrated.configurationJSON.flatMap(Configuration.decode))
        let oldID = try XCTUnwrap(config.quotaItems.first?.rawValue)
        XCTAssertEqual(migrated.editorLeading, [oldID])
        XCTAssertEqual(migrated.groups.first { $0.id == "quota" }?.components, ["quotaComponent", "priceClock"])
        request.configuration = migrated.configurationJSON
        request.layout = #"{"version":11,"leading":["status"],"trailing":["timeRemaining"]}"#
        request.action = .init(kind: "addQuota")
        let bytes = try XCTUnwrap(Presentation.project(JSONEncoder().encode(request)))
        let added = try JSONDecoder().decode(Presentation.Output.self, from: bytes)
        let newID = try XCTUnwrap(added.addedQuota)
        XCTAssertEqual(added.editorLeading, [oldID])
        XCTAssertEqual(added.editorTrailing, [newID])
        XCTAssertEqual(added.quotaServices?.first(where: { $0.provider == .codex })?.enabled, true)
        request.configuration = added.configurationJSON
        request.action = .init(kind: "move", component: newID, lane: "leading", before: oldID)
        XCTAssertEqual(Presentation.project(request)?.editorLeading, [newID, oldID])
        request.action = .init(kind: "hide", component: newID)
        XCTAssertEqual(Presentation.project(request)?.editorTrailing, [])
        request.configuration = "{}"
        XCTAssertNil(Presentation.project(request))
    }

    func testQuotaActionValidationAndFieldFallback() throws {
        typealias Action = CompactBarPresentation.Action
        var seed = Configuration.standard(enabled: [.codex])
        seed.options.endMark = false
        seed.options.statusWidth = .long
        let id = try XCTUnwrap(seed.quotaItems.first?.rawValue)
        var request = CompactBarPresentation.Request(providers: [.codex], useQuotaComponents: true, configuration: seed.json)
        for action in [
            Action(kind: "quota", component: "quota:" + UUID().uuidString, field: "show", value: "ringOnly"),
            Action(kind: "quota", component: id, field: "track", value: "three"),
            Action(kind: "quota", component: id, field: "service", value: "codex"),
            Action(kind: "quota", component: id, offset: -1, field: "service", value: "claude"),
            Action(kind: "quota", component: id, offset: 1, field: "period", value: "5h"),
            Action(kind: "quota", component: id, offset: 2, field: "period", value: "7d"),
            Action(kind: "quota", component: id, offset: 0, field: "service", value: "missing"),
            Action(kind: "quota", component: id, offset: 0, field: "period", value: "day"),
            Action(kind: "quota", component: id, field: "number", value: "balance"),
            Action(kind: "quota", component: id, field: "numberFrom", value: "last"),
            Action(kind: "shared", field: "lowColor", value: "1"),
            Action(kind: "shared", field: "ringDim", value: "false"),
            Action(kind: "singleTask", value: "unknown"),
            Action(kind: "option", field: "statusWidth", value: "broken"),
            Action(kind: "option", field: "statusWidth", value: "42"),
            Action(kind: "option", field: "statusWidth", value: #""wide""#),
            Action(kind: "option", field: "firstReading", value: "null")
        ] {
            request.action = action
            XCTAssertNil(CompactBarPresentation.project(request), String(describing: action))
        }
        request.action = .init(kind: "option", field: "statusWidth", value: #""short""#)
        let options = try XCTUnwrap(CompactBarPresentation.project(request)?.configurationJSON.flatMap(Configuration.decode)?.options)
        XCTAssertEqual(options.statusWidth, .short)
        XCTAssertFalse(options.endMark)
        for (field, value) in [("number", "pace"), ("numberFrom", "alternate")] {
            request.action = .init(kind: "quota", component: id, field: field, value: value)
            request.configuration = try XCTUnwrap(CompactBarPresentation.project(request)?.configurationJSON)
        }
        let quota = try XCTUnwrap(request.configuration.flatMap(Configuration.decode)?.quotas[id])
        XCTAssertEqual(quota.number, .pace)
        XCTAssertEqual(quota.numberFrom, .alternate)
    }

    private func snapshot(_ provider: AgentProvider, minutes: [Int]) -> QuotaSnapshot {
        .init(buckets: [.init(id: provider.rawValue, name: nil, plan: nil, windows: minutes.map {
            .init(id: "window-\($0)", usedPercent: 40, durationMinutes: $0, resetsAt: now.addingTimeInterval(3600))
        }, credits: nil)], capturedAt: now, accountScope: nil, resetCredits: nil)
    }
}
