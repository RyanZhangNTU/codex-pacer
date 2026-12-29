import Foundation
import XCTest
@testable import PacerCore

final class CompactQuotaPresentationTests: XCTestCase {
    private typealias Configuration = CompactBarConfiguration
    private typealias Quota = Configuration.Quota
    private typealias Presentation = CompactBarPresentation
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testOneServiceSplitsMainBucketAndLinksBothPeriodsInOrder() throws {
        var quota = Quota(first: .init(.codex), show: .ringAndNumber, numberFrom: .alternate)
        let codex = source(.codex, five: 80, week: 90, extraWeek: 2)
        let item = try project(quota, sources: [codex])
        XCTAssertEqual(item.quota?.ringStyle, .split)
        XCTAssertEqual(item.quota?.rings.map(\.window), ["5h", "7d"])
        XCTAssertEqual(item.quota?.rings.map(\.remaining), [80, 90])
        XCTAssertEqual(item.entries.map(\.text), ["80%", "90%"])
        XCTAssertEqual(item.quota?.dimOrder, item.quota?.rings.compactMap(\.reading))
        XCTAssertEqual(item.quota?.dimOrder, item.entries.compactMap(\.reading))
        quota.numberFrom = .second; quota.number = .pace
        let pace = try project(quota, sources: [codex])
        XCTAssertEqual(pace.entries.map(\.text), ["180%"])
        XCTAssertNil(pace.quota?.dimOrder)
        quota.singleRing = true
        let legacy = try project(quota, sources: [codex])
        XCTAssertEqual(legacy.quota?.ringStyle, .single)
        XCTAssertEqual(legacy.quota?.rings.map(\.window), ["7d"])
    }

    func testAntigravityUsesTheSelectedGroupForBothRingsAndTheWeeklyNumber() throws {
        let gemini = QuotaBucket(id: "gemini", name: nil, plan: nil, windows: [
            .init(id: "gemini-5h", usedPercent: 20, durationMinutes: 300, resetsAt: nil),
            .init(id: "gemini-7d", usedPercent: 34, durationMinutes: 10080, resetsAt: now)
        ], credits: nil)
        let thirdParty = QuotaBucket(id: "3p", name: nil, plan: nil, windows: [
            .init(id: "3p-5h", usedPercent: 0, durationMinutes: 300, resetsAt: nil),
            .init(id: "3p-7d", usedPercent: 0, durationMinutes: 10080, resetsAt: nil)
        ], credits: nil)
        let snapshot = QuotaSnapshot(buckets: [gemini, thirdParty], capturedAt: now, accountScope: nil, resetCredits: nil)
        let source = CompactBarContext.Source(provider: .antigravity, snapshot: snapshot, failed: false, selectedBucketID: "3p")
        let quota = Quota(first: .init(.antigravity), show: .ringAndNumber)
        let (output, id) = try output(quota, enabled: [.antigravity], sources: [source])
        let item = try XCTUnwrap(output.item(id))
        XCTAssertEqual(item.entries.map(\.text), ["100%"])
        XCTAssertEqual(item.entries.map(\.dimmed), [false])
        XCTAssertEqual(item.quota?.ringStyle, .split)
        XCTAssertEqual(item.quota?.rings.map(\.window), ["5h", "7d"])
        XCTAssertEqual(item.quota?.rings.map(\.remaining), [100, 100])
        XCTAssertEqual(item.quota?.rings.map(\.dimmed), [false, false])
        XCTAssertEqual(output.quotaServices?.first { $0.provider == .antigravity }?.periods, [.fiveHour, .weekly])
        XCTAssertTrue(item.accessibility.contains("Claude and GPT"))
    }

    func testMissingPeriodFallsBackToTheOneInTheMainBucket() throws {
        let codex = source(.codex, five: 80, extraWeek: 2)
        let quota = Quota(first: .init(.codex), show: .ringAndNumber, numberFrom: .second)
        let single = try project(quota, sources: [codex])
        XCTAssertEqual(single.quota?.ringStyle, .single)
        XCTAssertEqual(single.quota?.rings.map(\.window), ["5h"])
        XCTAssertEqual(single.entries.map(\.text), ["80%"])
        let missing = try project(quota, sources: [source(.codex, extraWeek: 2)])
        XCTAssertNil(missing.quota?.rings.first?.remaining)
        XCTAssertEqual(missing.entries.map(\.text), ["—"])
    }

    func testTwoServicesUseConcentricAndNumberOnlyKeepsTheSameSourceInTheStrip() throws {
        var quota = Quota(first: .init(.codex, period: .fiveHour), second: .init(.claude, period: .fiveHour),
            show: .ringAndNumber, numberFrom: .alternate)
        let sources = [source(.codex, five: 80, week: 25), source(.claude, week: 40)]
        let combined = try project(quota, sources: sources)
        XCTAssertEqual(combined.quota?.ringStyle, .concentric)
        XCTAssertEqual(combined.quota?.rings.map(\.window), ["5h", "7d"])
        XCTAssertEqual(combined.entries.map(\.text), ["80%", "40%"])
        XCTAssertEqual(combined.quota?.dimOrder, combined.entries.compactMap(\.reading))
        quota.show = .numberOnly; quota.numberFrom = .second
        let numeric = try project(quota, sources: sources, strip: true)
        XCTAssertTrue(numeric.quota?.rings.isEmpty == true)
        XCTAssertNil(numeric.quota?.ringStyle)
        XCTAssertNil(numeric.quota?.dimOrder)
        XCTAssertEqual(numeric.entries.map(\.stripText), ["40"])
        XCTAssertEqual(numeric.stripUnit, "%")
        quota.show = .ringOnly
        let rings = try project(quota, sources: sources)
        XCTAssertEqual(rings.quota?.ringStyle, .concentric)
        XCTAssertTrue(rings.entries.isEmpty)
    }

    func testEitherServiceAloneDrawsLikeASingleServiceWithoutChangingTheSavedPair() throws {
        let sources = [source(.codex, five: 80, week: 25), source(.claude, five: 60, week: 40)]
        let pair = Quota(first: .init(.codex), second: .init(.claude, period: .fiveHour),
                         show: .ringAndNumber, number: .pace, numberFrom: .alternate)
        for service in pair.services {
            let (projection, id) = try output(pair, enabled: [service.provider], sources: sources)
            let single = Quota(first: service, show: pair.show, number: pair.number, numberFrom: pair.numberFrom)
            let expected = try project(single, enabled: [service.provider], sources: sources)
            XCTAssertEqual(projection.item(id), expected)
            XCTAssertEqual(projection.trailing.last, id)
            XCTAssertEqual(projection.stripLanes?.trailing.last, id)
            XCTAssertEqual(projection.editorTrailing.last, id)
            let saved = try XCTUnwrap(projection.configurationJSON.flatMap(Configuration.decode))
            XCTAssertEqual(saved.quotas[id], pair)
            let restored = try project(try XCTUnwrap(saved.quotas[id]), sources: sources)
            XCTAssertEqual(restored.quota?.ringStyle, .concentric)
            XCTAssertEqual(restored.quota?.rings.map(\.remaining), [25, 60])
        }
    }

    func testAllServicesOffKeepTheInstanceInTheEditorOnly() throws {
        let quota = Quota(first: .init(.codex), second: .init(.claude), show: .ringAndNumber, numberFrom: .alternate)
        let (output, id) = try output(quota, enabled: [.deepseek], sources: [source(.codex, week: 30)])
        XCTAssertEqual(output.editorTrailing.last, id)
        XCTAssertFalse(output.trailing.contains(id))
        XCTAssertFalse(output.stripLanes?.trailing.contains(id) == true)
        let item = try XCTUnwrap(output.item(id))
        XCTAssertFalse(item.available)
        XCTAssertFalse(item.visible)
        XCTAssertTrue(item.entries.isEmpty)
        XCTAssertTrue(item.quota?.rings.isEmpty == true)
    }

    func testDeepSeekUsesTheSelectedOrAvailableBudgetAndKeepsTheWalletNumber() throws {
        let without = CompactBarContext.Wallet(wallet(), preferred: .day)
        var quota = Quota(first: .init(.deepseek), show: .ringAndNumber, number: .pace, numberFrom: .alternate)
        let item = try project(quota, enabled: [.deepseek], wallet: without)
        XCTAssertEqual(item.entries.map(\.text), ["¥86"])
        XCTAssertTrue(item.quota?.rings.isEmpty == true)
        quota.show = .ringOnly
        XCTAssertFalse(try project(quota, enabled: [.deepseek], wallet: without).visible)
        let weekly = CompactBarContext.Wallet(wallet(budgets: .init(weekly: 40)), preferred: .day)
        let fallback = try project(quota, enabled: [.deepseek], wallet: weekly)
        XCTAssertTrue(fallback.visible)
        XCTAssertEqual(weekly.budgetWindow?.id, "deepseek-week")
        XCTAssertEqual(fallback.quota?.ringStyle, .single)
        XCTAssertEqual(fallback.quota?.rings.first?.time, weekly.budgetWindow?.remainingTimePercent(at: now).map { $0 / 100 })

        quota.show = .ringAndNumber
        let funded = CompactBarContext.Wallet(wallet(budgets: .init(daily: 15, weekly: 40)), preferred: .week)
        let budget = try project(quota, enabled: [.deepseek], wallet: funded)
        XCTAssertEqual(budget.quota?.ringStyle, .single)
        XCTAssertEqual(budget.quota?.rings.first?.remaining, 100)
        XCTAssertEqual(budget.quota?.rings.first?.time, funded.budgetWindow?.remainingTimePercent(at: now).map { $0 / 100 })
        XCTAssertEqual(budget.entries.map(\.text), ["¥86"])

        quota.first = .init(.codex); quota.second = .init(.deepseek); quota.number = .remaining
        let alternate = try project(quota, enabled: [.codex, .deepseek], sources: [source(.codex, week: 50)], wallet: without)
        XCTAssertEqual(alternate.entries.map(\.text), ["50%", "¥86"])
        XCTAssertEqual(alternate.quota?.dimOrder?.map(\.provider), [.codex, .deepseek])
        XCTAssertEqual(alternate.quota?.rings.map(\.provider), [.codex])
    }

    func testDollarBalanceAndBudgetInTheBarAndStrip() throws {
        let quota = Quota(first: .init(.deepseek), show: .ringAndNumber, number: .remaining, numberFrom: .alternate)
        let wallet = DeepSeekWallet(balance: .init(total: 8.4, capturedAt: now, source: .web, currency: .usd),
                                    connected: true, ledger: .init(), now: now, budgets: .init(daily: 2))
        let context = CompactBarContext.Wallet(wallet, preferred: .day)
        XCTAssertEqual(context.budget, "$2.0")
        XCTAssertEqual(context.stripBudgetUnit, "$")
        for strip in [true, false] {
            let item = try project(quota, enabled: [.deepseek], wallet: context, strip: strip)
            XCTAssertEqual(item.entries.first?.text, "$8.40")
            XCTAssertEqual(item.entries.first?.stripUnit, "$")
        }
        let missing = DeepSeekWallet(balance: nil, connected: true, ledger: .init(), now: now, history: .init(currency: .usd))
        XCTAssertEqual(CompactBarContext.Wallet(missing, preferred: .day).balance, "$—")
    }

    func testCreditNumbersAndSharedSettingsDoNotDependOnPace() throws {
        let credits = CompactBarContext.Credits(provider: .workbuddy,
            credits: .init(state: .ready, remaining: 25, total: 100, reserved: 0, plan: nil, cycle: nil, expiration: nil),
            stale: false, now: now)
        let dual = Quota(first: .init(.codex), second: .init(.workbuddy), show: .ringAndNumber, number: .pace, numberFrom: .alternate)
        let sources = [source(.codex, week: 10)]
        for on in [true, false] {
            let item = try project(dual, enabled: [.codex, .workbuddy], sources: sources, credits: [credits],
                shared: .init(paceTick: on, lowColor: on))
            XCTAssertEqual(item.entries.map(\.text), ["20%", credits.text])
            XCTAssertEqual(item.quota?.rings.map(\.remaining), [10, 25])
            XCTAssertEqual(item.quota?.rings.first?.low == true, on)
            XCTAssertEqual(item.quota?.rings.first?.time != nil, on)
            XCTAssertNil(item.quota?.rings.last?.time)
        }
    }

    private func source(_ provider: AgentProvider, five: Double? = nil, week: Double? = nil,
                        extraWeek: Double? = nil) -> CompactBarContext.Source {
        func window(_ remaining: Double, minutes: Int) -> QuotaWindow {
            .init(id: String(minutes), usedPercent: 100 - remaining, durationMinutes: minutes,
                resetsAt: now.addingTimeInterval(Double(minutes) * 30))
        }
        let windows = [five.map { window($0, minutes: 300) }, week.map { window($0, minutes: 10080) }].compactMap { $0 }
        var buckets = [QuotaBucket(id: provider.rawValue, name: nil, plan: nil, windows: windows, credits: nil)]
        if let extraWeek { buckets.append(.init(id: "extra", name: "Extra", plan: nil, windows: [window(extraWeek, minutes: 10080)], credits: nil)) }
        return .init(provider: provider, snapshot: .init(buckets: buckets, capturedAt: now, accountScope: nil, resetCredits: nil), failed: false)
    }

    private func wallet(budgets: DeepSeekBudgets = .init()) -> DeepSeekWallet {
        .init(balance: .init(total: 86, capturedAt: now, source: .apiKey), connected: true,
            ledger: .init(), now: now, budgets: budgets)
    }

    private func output(_ quota: Quota, enabled: [AgentProvider] = [.codex, .claude],
                        sources: [CompactBarContext.Source] = [], wallet: CompactBarContext.Wallet? = nil,
                        credits: [CompactBarContext.Credits] = [], shared: Configuration.Shared = .init(),
                        strip: Bool = false) throws -> (Presentation.Output, String) {
        var configuration = Configuration.standard(enabled: Set(enabled))
        let item = try XCTUnwrap(configuration.quotaItems.first)
        configuration.quotas[item.rawValue] = quota; configuration.shared = shared
        let context = CompactBarContext(activities: [], requests: [], completions: [], sources: sources, wallet: wallet, credits: credits, now: now)
        let request = Presentation.Request(language: "en", providers: enabled, context: context, strip: strip, configuration: configuration.json)
        return (try XCTUnwrap(Presentation.project(request)), item.rawValue)
    }

    private func project(_ quota: Quota, enabled: [AgentProvider] = [.codex, .claude],
                         sources: [CompactBarContext.Source] = [], wallet: CompactBarContext.Wallet? = nil,
                         credits: [CompactBarContext.Credits] = [], shared: Configuration.Shared = .init(),
                         strip: Bool = false) throws -> Presentation.Component {
        let (projection, id) = try output(quota, enabled: enabled, sources: sources, wallet: wallet, credits: credits, shared: shared, strip: strip)
        XCTAssertEqual(projection.trailing.contains(id), projection.item(id)?.visible)
        return try XCTUnwrap(projection.item(id))
    }
}
