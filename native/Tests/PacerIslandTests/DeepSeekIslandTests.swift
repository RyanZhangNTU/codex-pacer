import XCTest
import UserNotifications
@testable import PacerCore
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class DeepSeekIslandTests: XCTestCase {
    private func defaults(_ modules: ProviderModules) throws -> (UserDefaults, String) {
        let domain = testDefaultsName("deepseek-island-tests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defaults.set(false, forKey: "monitorSSH")
        defaults.set(0, forKey: "completedRetentionMinutes")
        defaults.set("/private/tmp/pacer-deepseek-tests-" + UUID().uuidString, forKey: "deepseekHome")
        modules.save(to: defaults)
        addTeardownBlock { removeTestDefaults(domain) }
        return (defaults, domain)
    }
    private func ended(_ provider: AgentProvider, session: String, cost: Double? = nil) -> SessionActivity {
        let at = Date().addingTimeInterval(-5)
        var activity = SessionActivity(id: provider.activityID(sessionID: session, sourceHostID: nil), provider: provider)
        activity.applyRuntime(["method": "turn/started", "threadId": session, "turnId": "1.4", "at": at.timeIntervalSince1970])
        if let cost { activity.setTurnCost(cost, turnID: "1.4") }
        activity.applyRuntime(["method": "turn/completed", "threadId": session, "turnId": "1.4", "status": "completed",
            "at": at.timeIntervalSince1970 + 2])
        return activity
    }

    func testTurnCostFollowsItsSettingAndDisablingDeepSeekKeepsTheOtherModule() async throws {
        let (defaults, _) = try defaults(ProviderModules(codexMode: .enabled, claudeMode: .disabled, deepseekMode: .enabled))
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults, installation: ProviderInstallationDetection(codexInstalled: false, claudeInstalled: false))
        model.activities = []
        let session = "019a0000-0000-7000-8000-000000000a01"
        let codex = ended(.codex, session: session, cost: 0.5), deepseek = ended(.deepseek, session: session, cost: 0.42)
        XCTAssertNil(codex.turnCost, "Only DeepSeek turns carry an estimate")
        model.receiveRemoteUpdate([codex], statuses: [:], unavailable: [], requests: [], names: [])
        model.receiveDeepSeekUpdate([deepseek], statuses: ["local": RuntimeStreamStatus()], requests: [])
        XCTAssertEqual(model.enabledProviders, [.codex, .deepseek])
        XCTAssertEqual(Set(model.visibleActivities.map(\.id)), [codex.id, deepseek.id])
        let row = try XCTUnwrap(model.visibleActivities.first { $0.provider == .deepseek })
        XCTAssertEqual(model.displayedTurnCost(row) ?? 0, 0.42, accuracy: 0.0001, "An ended turn keeps its final estimate")
        XCTAssertNil(model.displayedTurnCost(codex))
        defaults.set(false, forKey: IslandModel.deepseekTurnCostKey)
        XCTAssertNil(model.displayedTurnCost(row))
        XCTAssertTrue(model.isUnreadCompletion(codex))

        var modules = ProviderModules.load(from: defaults)
        modules.setMode(.disabled, for: .deepseek); modules.save(to: defaults)
        model.applySettings(sourceChanged: false)
        await Task.yield()
        XCTAssertEqual(model.enabledProviders, [.codex])
        XCTAssertEqual(model.visibleActivities.map(\.id), [codex.id])
        XCTAssertTrue(model.isUnreadCompletion(codex), "Disabling DeepSeek cannot acknowledge another module's completion")
        XCTAssertEqual(QuotaDashboardLayout.slots(providers: [.deepseek, .codex]).map(\.provider), [.codex, .deepseek])
        await model.shutdown()
    }

    func testLiveProjectionPreservesPreDisableCompletionsAndDeepSeekRequests() async throws {
        let now = Date()
        let session = "019a0000-0000-7000-8000-000000000a21"
        var codex = ended(.codex, session: session)
        codex.setCodexOrigin(.init(embedded: true, ignored: false))
        let deepseek = ended(.deepseek, session: "019a0000-0000-7000-8000-000000000a22")
        let request = PendingAttentionRequest(id: "synthetic-pre-disable-request", threadID: session,
            sourceHostID: nil, sourceName: nil, kind: .input, detectedAt: now.addingTimeInterval(-2), provider: .deepseek)
        var retained = CompletionInbox()
        retained.observe([codex], at: now, retention: 0)

        // The inbox and queued update predate these module choices. Source
        // cleanup owns disabling; the live projection keeps its existing rules.
        let (defaults, _) = try defaults(ProviderModules(codexMode: .disabled, claudeMode: .disabled, deepseekMode: .disabled))
        let root = URL(fileURLWithPath: try XCTUnwrap(defaults.string(forKey: "deepseekHome")))
        defaults.set(root.appendingPathComponent("codex").path, forKey: "codexHome")
        defaults.set(root.appendingPathComponent("claude").path, forKey: "claudeHome")
        defaults.set(false, forKey: "monitorRemoteControl")
        defaults.set(false, forKey: "systemNotifications")
        let model = IslandModel(demo: false, defaults: defaults,
            installation: .init(codexInstalled: false, claudeInstalled: false),
            completionDismissalStore: CompletionDismissalStore(fileURL: root.appendingPathComponent("dismissals.json")))
        model.hostApplicationResolver = { _, _, _ in [:] }
        model.completionInbox = retained
        model.refilterEmbeddedSessions()
        XCTAssertFalse(model.isDemo)
        XCTAssertTrue(model.enabledProviders.isEmpty)
        XCTAssertEqual(model.visibleActivities.map(\.id), [codex.id])
        XCTAssertTrue(model.isUnreadCompletion(codex))

        model.receiveDeepSeekUpdate([deepseek], statuses: [:], requests: [request])
        let endings: Set<String> = [codex.id, deepseek.id]
        let visible = endings.union([request.activity.id])
        XCTAssertEqual(Set(model.activities.map(\.id)), endings)
        XCTAssertEqual(Set(model.visibleActivities.map(\.id)), visible)
        XCTAssertEqual(Set(model.pendingCompletions.map(\.id)), endings)
        XCTAssertEqual(model.pendingInputRequests, [request])

        model.receiveDeepSeekUpdate([], statuses: [:], requests: [request])
        XCTAssertEqual(Set(model.visibleActivities.map(\.id)), visible, "Reader eviction keeps independently retained cards")
        XCTAssertEqual(model.pendingInputRequests, [request])
        defaults.set(false, forKey: IslandModel.showsEmbeddedCodexSessionsKey)
        model.refilterEmbeddedSessions()
        XCTAssertEqual(Set(model.visibleActivities.map(\.id)), [deepseek.id, request.activity.id])
        XCTAssertEqual(model.pendingInputRequests, [request], "Hiding a Codex session cannot hide the DeepSeek request with the same UUID")
        XCTAssertTrue(model.isUnreadCompletion(codex), "Hiding still does not acknowledge the retained ending")
        await model.shutdown()
    }

    func testBalanceReadsFollowTheChosenSourceAndStopAskingAfterARejectedKey() async throws {
        let (defaults, _) = try defaults(ProviderModules(codexMode: .disabled, claudeMode: .disabled, deepseekMode: .enabled))
        defaults.set(DeepSeekBalanceSource.apiKey.rawValue, forKey: DeepSeekBalanceSource.defaultsKey)
        let model = IslandModel(defaults: defaults, installation: ProviderInstallationDetection(codexInstalled: false, claudeInstalled: false))
        var key: String? = nil, apiReads = 0, webReads = 0
        var reply: Result<Double, DeepSeekBalanceError> = .success(8.4)
        model.deepseekBalanceReads.apiKey = { key }
        model.deepseekBalanceReads.api = { sent in
            apiReads += 1
            XCTAssertEqual(sent, key)
            return DeepSeekBalance(total: try reply.get(), capturedAt: Date(), source: .apiKey)
        }
        model.deepseekBalanceReads.web = {
            webReads += 1
            return DeepSeekBalance(total: 120, alertBound: 150, capturedAt: Date(), source: .web, sessionFingerprint: String(repeating: "1", count: 64))
        }
        // A busy full-suite run can take well over a second; a refresh that never
        // finishes must fail here rather than in the assertions that follow.
        func settle(line: UInt = #line) async {
            _ = try? await TestWait.until { !model.deepseekRefreshing }
            XCTAssertFalse(model.deepseekRefreshing, "The DeepSeek balance refresh did not finish", line: line)
        }

        model.refreshDeepSeekBalance(force: true)
        XCTAssertEqual(model.deepseekBalanceError, .missingKey, "No key means asking for one, without a request")
        XCTAssertTrue(model.deepseekConnectionNeeded)
        XCTAssertEqual(apiReads, 0)

        key = "sk-0123456789abcdef0123"
        model.refreshDeepSeekBalance(force: true); await settle()
        XCTAssertEqual(apiReads, 1)
        XCTAssertEqual(model.deepseekBalance?.total, 8.4)
        XCTAssertNil(model.deepseekBalanceError)
        XCTAssertEqual(model.deepseekWallet.state, .low)
        let item = try XCTUnwrap(model.compactLayout.quotaItems.first)
        let figure = model.compactPresentation().item(item.rawValue)?.entries.first
        XCTAssertEqual(figure?.stripText, "8.4")
        XCTAssertEqual(figure?.stripUnit, "¥")

        reply = .failure(.invalidKey)
        model.refreshDeepSeekBalance(force: true); await settle()
        XCTAssertEqual(model.deepseekBalanceError, .invalidKey)
        XCTAssertNil(model.deepseekBalance, "A rejected key clears the old balance")
        model.refreshDeepSeekBalance(); await settle()
        XCTAssertEqual(apiReads, 2, "A periodic refresh does not retry a key that needs replacing")

        reply = .failure(.connectionFailed)
        model.refreshDeepSeekBalance(force: true); await settle()
        XCTAssertEqual(model.deepseekBalanceError, .connectionFailed)
        XCTAssertFalse(model.deepseekConnectionNeeded)

        defaults.set(DeepSeekBalanceSource.web.rawValue, forKey: DeepSeekBalanceSource.defaultsKey)
        model.applySettings(sourceChanged: false); await settle()
        XCTAssertEqual(webReads, 1, "A new source reads the wallet again at once")
        XCTAssertEqual(model.deepseekBalance?.source, .web)
        XCTAssertEqual(model.deepseekWallet.state, .low, "The platform's alert line decides low")
        await model.shutdown()
    }

    /// The ⋯ menu offers every balance source, each with words in both
    /// languages, so switching to an API key is always one click away.
    func testTheSourceMenuOffersEverySourceWithItsName() {
        XCTAssertEqual(SettingsDeepSeekSections.sources.map(\.0), DeepSeekBalanceSource.allCases)
        for language in [AppLanguage.english, .simplifiedChinese] {
            for (_, key) in SettingsDeepSeekSections.sources {
                let title = L10n.text(key, language: language)
                XCTAssertFalse(title.isEmpty); XCTAssertNotEqual(title, key, "\(key) in \(language)")
            }
        }
    }

    func testBalanceNoticesFireOnceEachTimeTheLineIsCrossed() {
        let now = Date()
        func wallet(_ total: Double) -> DeepSeekWallet {
            DeepSeekWallet(balance: DeepSeekBalance(total: total, capturedAt: now, source: .web, sessionFingerprint: String(repeating: "1", count: 64)), connected: true,
                ledger: DeepSeekSpendLedger(), now: now)
        }
        var attention = DeepSeekNoticePolicy()
        XCTAssertTrue(attention.balanceNotices(wallet(50)).isEmpty)
        XCTAssertEqual(attention.balanceNotices(wallet(8)).map(\.id), ["deepseek:balance:low"])
        XCTAssertTrue(attention.balanceNotices(wallet(7)).isEmpty, "Staying low does not repeat")
        XCTAssertEqual(attention.balanceNotices(wallet(0)).map(\.id), ["deepseek:balance:exhausted"])
        XCTAssertTrue(attention.balanceNotices(wallet(5)).isEmpty, "A small top-up after running out is not a new low warning")
        XCTAssertTrue(attention.balanceNotices(wallet(80)).isEmpty)
        let again = attention.balanceNotices(wallet(9))
        XCTAssertEqual(again.map(\.id), ["deepseek:balance:low"], "Crossing again after recovering warns again")
        XCTAssertEqual(again.first?.kind, .lowQuota, "Balance notices stay readable when project names are hidden")
    }

    func testSpikeAndBudgetNoticesTakeABaselineThenFireOncePerCrossing() {
        let now = Date()
        var ledger = DeepSeekSpendLedger()
        func wallet(_ spent: Double, recent: Bool = false) -> DeepSeekWallet {
            ledger = DeepSeekSpendLedger()
            ledger.record(id: "early", at: Calendar.current.startOfDay(for: now).addingTimeInterval(1), cost: spent)
            if recent { ledger.record(id: "recent", at: now.addingTimeInterval(-60), cost: 6) }
            return DeepSeekWallet(balance: DeepSeekBalance(total: 80, capturedAt: now, source: .web, sessionFingerprint: String(repeating: "1", count: 64)), connected: true,
                ledger: ledger, now: now, budgets: DeepSeekBudgets(daily: 10), spikeLimit: 5)
        }
        var attention = DeepSeekNoticePolicy()
        func ids(_ wallet: DeepSeekWallet, snoozed: Date = .distantPast) -> [String] {
            attention.spendNotices(wallet, spike: true, budget: true, snoozedUntil: snoozed, now: now).map { $0.id.components(separatedBy: ":").prefix(2).joined(separator: ":") }
        }
        XCTAssertTrue(ids(wallet(9)).isEmpty, "A relaunch already past a line does not notify again")
        XCTAssertEqual(ids(wallet(11)), ["deepseek:budget"], "Exceeding is a new crossing")
        XCTAssertTrue(ids(wallet(12)).isEmpty)
        XCTAssertEqual(ids(wallet(1, recent: true)), ["deepseek:spike"])
        XCTAssertTrue(ids(wallet(1, recent: true)).isEmpty, "A spike that continues does not repeat")
        XCTAssertTrue(ids(wallet(1)).isEmpty)
        XCTAssertTrue(ids(wallet(1, recent: true), snoozed: now.addingTimeInterval(60)).isEmpty, "Not for an hour quiets a new spike")
        let spike = attention.spendNotices(wallet(1), spike: true, budget: true, snoozedUntil: .distantPast, now: now)
        XCTAssertTrue(spike.isEmpty)
        let notice = attention.spendNotices(wallet(1, recent: true), spike: true, budget: true, snoozedUntil: .distantPast, now: now).first
        XCTAssertEqual(notice?.category, DeepSeekBalanceAttention.spikeCategory, "A spike offers Open Harness and Not for an Hour")
    }

    func testDeepSeekRingUsesTheSavedBudgetPeriodAndKeepsTheBalanceNumber() async throws {
        let (defaults, domain) = try defaults(ProviderModules(codexMode: .enabled, claudeMode: .disabled, deepseekMode: .enabled))
        defer { removeTestDefaults(domain) }
        let model = IslandModel(demo: true, defaults: defaults, installation: ProviderInstallationDetection(codexInstalled: false, claudeInstalled: false))
        model.deepseekUsage = DeepSeekLocalUsage(); model.deepseekHistory = DeepSeekBalanceHistory()
        let id = try XCTUnwrap(model.compactLayout.quotaItems.first?.rawValue)
        func item() -> CompactBarPresentation.Component? { model.compactPresentation().item(id) }
        XCTAssertEqual(item()?.quota?.rings.map(\.provider), [.codex], "Without a budget DeepSeek has no ring")
        XCTAssertEqual(item()?.entries.last?.text, "¥86")
        defaults.set(15.0, forKey: IslandModel.deepseekDailyBudgetKey)
        XCTAssertEqual(item()?.quota?.rings.map(\.provider), [.codex], "An amount alone does nothing in balance mode")
        XCTAssertFalse(model.deepseekShowsBudgetDial)
        defaults.set("budget", forKey: IslandModel.deepseekModeKey)
        XCTAssertEqual(item()?.quota?.rings.map(\.provider), [.codex, .deepseek])
        XCTAssertEqual(model.compactBarSnapshot().context.wallet?.budgetWindow?.id, "deepseek-day")
        XCTAssertEqual(item()?.entries.last?.text, "¥86")
        XCTAssertTrue(model.deepseekShowsBudgetDial, "Budget mode shows the budget dial")

        defaults.set(40.0, forKey: IslandModel.deepseekWeeklyBudgetKey)
        defaults.set("week", forKey: IslandModel.deepseekRingPeriodKey)
        XCTAssertEqual(model.compactBarSnapshot().context.wallet?.budgetWindow?.id, "deepseek-week")
        let week = try XCTUnwrap(model.deepseekWallet.weekly?.window)
        XCTAssertEqual(item()?.quota?.rings.last?.time, week.remainingTimePercent(at: model.now).map { $0 / 100 })
        DeepSeekBudgetSettings.load(from: defaults).save(to: defaults)
        XCTAssertEqual(defaults.string(forKey: IslandModel.deepseekRingPeriodKey), "week")
        defaults.removeObject(forKey: IslandModel.deepseekRingPeriodKey)
        defaults.removeObject(forKey: IslandModel.deepseekDailyBudgetKey)
        XCTAssertEqual(model.compactBarSnapshot().context.wallet?.budgetWindow?.id, "deepseek-week")
        XCTAssertEqual(item()?.quota?.rings.last?.provider, .deepseek)
        XCTAssertEqual(item()?.entries.last?.text, "¥86")
        let saved = model.compactLayout
        model.saveCompactConfiguration(saved)
        var modules = ProviderModules.load(from: defaults)
        modules.setMode(.disabled, for: .codex); modules.save(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertEqual(item()?.quota?.rings.map(\.provider), [.deepseek])
        XCTAssertEqual(item()?.entries.map(\.text), ["¥86"])
        XCTAssertEqual(model.compactLayout, saved)
        modules.setMode(.disabled, for: .deepseek); modules.save(to: defaults)
        model.applySettings(sourceChanged: false)
        XCTAssertFalse(item()?.visible == true)
        XCTAssertTrue(model.compactPresentation().editorTrailing.contains(id))
        await model.shutdown()
    }

    func testSimultaneousSpikeAndBudgetCrossingsDeliverEveryNotificationOnce() async throws {
        let (defaults, _) = try defaults(.init(codexMode: .disabled, claudeMode: .disabled, deepseekMode: .enabled))
        defaults.set(true, forKey: "systemNotifications")
        let model = IslandModel(defaults: defaults, installation: .init(codexInstalled: false, claudeInstalled: false))
        var delivered: [UNNotificationRequest] = []
        model.notifications = NotificationDelivery(defaults: defaults, authorizationStatus: { .authorized }, addRequest: { delivered.append($0) })
        let now = Date()
        var ledger = DeepSeekSpendLedger(), attention = DeepSeekNoticePolicy()
        func wallet() -> DeepSeekWallet {
            DeepSeekWallet(balance: .init(total: 80, capturedAt: now, source: .web, sessionFingerprint: String(repeating: "1", count: 64)), connected: true,
                ledger: ledger, now: now, budgets: .init(daily: 5, weekly: 5), spikeLimit: 5)
        }
        XCTAssertTrue(attention.spendNotices(wallet(), spike: true, budget: true, snoozedUntil: .distantPast, now: now).isEmpty)
        ledger.record(id: "burst", at: now.addingTimeInterval(-1), cost: 6)
        let notices = attention.spendNotices(wallet(), spike: true, budget: true, snoozedUntil: .distantPast, now: now)
        model.present(notices)
        await waitUntil { delivered.count == 3 }
        XCTAssertEqual(Set(delivered.map(\.identifier)), Set(notices.map { "pacer-" + $0.id }))
        XCTAssertEqual(delivered.filter { $0.content.categoryIdentifier == DeepSeekBalanceAttention.spikeCategory }.count, 1,
            "The spike retains its Open Harness and Not for an Hour actions beside both budgets")
        XCTAssertTrue(attention.spendNotices(wallet(), spike: true, budget: true, snoozedUntil: .distantPast, now: now).isEmpty)
        await model.shutdown()
    }

    func testBalanceHistoryWritesCoalesceUntilQuitAndAnEmptyHistoryClearsAtOnce() async throws {
        let (defaults, _) = try defaults(.init(codexMode: .disabled, claudeMode: .disabled, deepseekMode: .enabled))
        let model = IslandModel(defaults: defaults, installation: .init(codexInstalled: false, claudeInstalled: false))
        var history = DeepSeekBalanceHistory()
        history.record(total: 100, at: Date(timeIntervalSince1970: 1_800_000_000), source: "web")
        model.saveDeepSeekHistory(history)
        history.record(total: 90, at: Date(timeIntervalSince1970: 1_800_000_060), source: "web")
        model.saveDeepSeekHistory(history)
        XCTAssertNil(defaults.data(forKey: DeepSeekBalanceHistory.defaultsKey), "Readings wait for the coalesced write")
        await model.shutdown()
        let saved = try XCTUnwrap(defaults.data(forKey: DeepSeekBalanceHistory.defaultsKey))
        XCTAssertEqual(try JSONDecoder().decode(DeepSeekBalanceHistory.self, from: saved), history, "Quitting writes the newest one")
        model.saveDeepSeekHistory(DeepSeekBalanceHistory())
        XCTAssertNil(defaults.data(forKey: DeepSeekBalanceHistory.defaultsKey))
    }

    func testBalanceHistoryIsClearedBeforeAChangedSourceCanReadAndCheckedOnRelaunch() async throws {
        let (defaults, _) = try defaults(.init(codexMode: .disabled, claudeMode: .disabled, deepseekMode: .enabled))
        defaults.set("web", forKey: DeepSeekBalanceSource.defaultsKey)
        defaults.set("budget", forKey: IslandModel.deepseekModeKey)
        defaults.set(10, forKey: IslandModel.deepseekDailyBudgetKey)
        let start = Calendar.current.startOfDay(for: Date()), now = start.addingTimeInterval(3600)
        var history = DeepSeekBalanceHistory()
        history.record(total: 100, at: start, source: "web")
        history.record(total: 50, at: now, source: "web")
        history.save(to: defaults)
        let model = IslandModel(defaults: defaults, installation: .init(codexInstalled: false, claudeInstalled: false))
        model.now = now
        XCTAssertEqual(model.deepseekWallet.elsewhereToday, 50, accuracy: 1e-9)
        model.deepseekBalanceReads.apiKey = { nil }
        defaults.set("apiKey", forKey: DeepSeekBalanceSource.defaultsKey)
        model.applyDeepSeekBalanceSource()
        XCTAssertEqual(model.deepseekBalanceError, .missingKey)
        XCTAssertNil(model.deepseekHistory.since)
        XCTAssertNil(defaults.data(forKey: DeepSeekBalanceHistory.defaultsKey))
        XCTAssertEqual(model.deepseekWallet.daily?.spent ?? 0, 0, accuracy: 1e-9)
        await model.shutdown()
        history.save(to: defaults)
        let relaunched = IslandModel(defaults: defaults, installation: .init(codexInstalled: false, claudeInstalled: false))
        XCTAssertNil(relaunched.deepseekHistory.since, "A persisted history from the other source is rejected before any balance read")
        await relaunched.shutdown()
        defaults.set("web", forKey: DeepSeekBalanceSource.defaultsKey)
        history.save(to: defaults)
        let matching = IslandModel(defaults: defaults, installation: .init(codexInstalled: false, claudeInstalled: false))
        matching.now = now
        XCTAssertEqual(matching.deepseekWallet.elsewhereToday, 50, accuracy: 1e-9, "Relaunch retains the matching source's history")
        await matching.shutdown()
    }

    func testAutomaticBillingOnlyUsesSavedChargesAfterItsSourceIsKnown() async throws {
        let (defaults, _) = try defaults(.init(codexMode: .disabled, claudeMode: .disabled, deepseekMode: .enabled))
        let start = Calendar.current.startOfDay(for: Date()), now = start.addingTimeInterval(3600)
        var history = DeepSeekBalanceHistory()
        history.record(total: 100, at: start, source: "web")
        history.record(total: 50, at: now, source: "web")
        history.save(to: defaults)
        let model = IslandModel(defaults: defaults, installation: .init(codexInstalled: false, claudeInstalled: false))
        model.now = now
        XCTAssertNil(model.deepseekBalanceMode)
        XCTAssertEqual(model.deepseekHistory, history, "Unresolved startup detection does not delete the saved readings")
        XCTAssertEqual(model.deepseekWallet.elsewhereToday, 0, accuracy: 1e-9, "Unverified readings cannot affect budgets")
        model.deepseekBalanceReads.web = { throw DeepSeekBalanceError.connectionFailed }
        model.deepseekUsage = DeepSeekLocalUsage(provider: "deepseek-account")
        model.applyDeepSeekBalanceSource()
        await waitUntil { !model.deepseekRefreshing }
        XCTAssertEqual(model.deepseekWallet.elsewhereToday, 50, accuracy: 1e-9, "Matching billing restores the saved history even when offline")
        await model.shutdown()
    }

    func testUnresolvedAutomaticBillingSignsInAndReadsThroughTheWeb() async throws {
        // #308: Settings promised web sign-in, yet a successful sign-in never read the balance.
        let (model, _) = try balanceModel(source: .automatic)
        var webReads = 0, apiReads = 0
        model.deepseekBalanceReads.web = {
            webReads += 1
            return .init(total: 120, capturedAt: Date(), source: .web, sessionFingerprint: String(repeating: "1", count: 64))
        }
        model.deepseekBalanceReads.api = { _ in
            apiReads += 1
            return .init(total: 80, capturedAt: Date(), source: .apiKey)
        }
        model.receiveDeepSeekUpdate([], statuses: [:], requests: [], usage: .init(provider: "third-party-channel"))
        XCTAssertNil(model.deepseekBalanceMode, "Harness's billing is still unknown")
        model.completeDeepSeekSignIn(newSession: true)
        await waitUntil { model.deepseekBalance?.total == 120 && !model.deepseekRefreshing }
        XCTAssertGreaterThanOrEqual(webReads, 1)
        XCTAssertEqual(apiReads, 0, "An unknown billing mode never sends the pasted key")
        XCTAssertNil(model.deepseekBalanceError)
        XCTAssertFalse(model.deepseekConnectionNeeded)
        XCTAssertNil(model.deepseekBalanceMode, "The wallet history stays unbound until Harness's billing is known")
        await model.shutdown()
    }

    func testDemoDollarTurnAndWalletFollowTheSameCurrency() async throws {
        let (defaults, _) = try defaults(.init(codexMode: .disabled, claudeMode: .disabled, deepseekMode: .enabled))
        let model = IslandModel(demo: true, demoArguments: ["--demo", "--demo-usd", "--demo-deepseek"], defaults: defaults)
        XCTAssertEqual(model.deepseekWallet.currency, .usd)
        let row = try XCTUnwrap(model.taskPresentation.rows.first { $0.activity.provider == .deepseek })
        let price = try XCTUnwrap(row.activity.turnCostUSD)
        XCTAssertEqual(row.cost, DeepSeekWallet.turnAmount(price, currency: .usd))
        XCTAssertEqual(model.displayedTurnCost(row.activity), price)
        XCTAssertTrue(model.deepseekSoloPresentation.todayText.hasPrefix("$"))
        await model.shutdown()
    }

    func testSavedCurrencyAndTypedAmountsStayWithTheirWallet() async throws {
        let (defaults, _) = try defaults(.init(codexMode: .disabled, claudeMode: .disabled, deepseekMode: .enabled))
        defaults.set("web", forKey: DeepSeekBalanceSource.defaultsKey)
        var history = DeepSeekBalanceHistory()
        history.record(total: 8, at: Date(), source: "web", currency: .usd)
        history.save(to: defaults)
        var yuan = DeepSeekBudgetSettings.load(from: defaults)
        yuan.budgetMode = true; yuan.daily = 30; yuan.weekly = 100; yuan.lowLine = 11; yuan.spikeLimit = 8
        yuan.save(to: defaults)
        let model = IslandModel(defaults: defaults, installation: .init(codexInstalled: false, claudeInstalled: false))
        XCTAssertEqual(model.deepseekWallet.currency, .usd)
        XCTAssertTrue(model.deepseekBudgets.isEmpty)
        XCTAssertEqual(model.deepseekWallet.lowLine, 2)
        XCTAssertEqual(model.deepseekWallet.spikeLimit, 1)
        var usd = DeepSeekBudgetSettings.load(from: defaults, currency: .usd)
        usd.daily = 3; usd.weekly = 15; usd.lowLine = 4; usd.spikeLimit = 2
        usd.save(to: defaults)
        XCTAssertEqual(defaults.double(forKey: "deepseekDailyBudgetUSD"), 3)
        XCTAssertEqual(model.deepseekBudgets, usd.active)
        XCTAssertEqual(model.deepseekWallet.lowLine, 4)
        XCTAssertEqual(model.deepseekWallet.spikeLimit, 2)
        model.deepseekBalance = .init(total: 40, capturedAt: Date(), source: .web)
        XCTAssertEqual(model.deepseekBudgets, yuan.active)
        XCTAssertEqual(model.deepseekWallet.lowLine, 11)
        XCTAssertEqual(model.deepseekWallet.spikeLimit, 8)
        XCTAssertEqual(DeepSeekBudgetSettings.load(from: defaults), yuan)
        await model.shutdown()
    }

    func testBudgetModeFillsInSuggestionsOnceAndKeepsAmountsWhenSwitchedOff() throws {
        let (defaults, _) = try defaults(ProviderModules(codexMode: .disabled, claudeMode: .disabled, deepseekMode: .enabled))
        var settings = DeepSeekBudgetSettings.load(from: defaults)
        XCTAssertFalse(settings.budgetMode, "Balance mode is the default")
        XCTAssertTrue(settings.isEmpty)
        let suggestion = DeepSeekBudgets(daily: 20, weekly: 120)
        settings.setBudgetMode(true, suggestion: suggestion)
        XCTAssertEqual(settings.active, suggestion, "Switching to budgets fills in the suggestion")
        settings.daily = 30; settings.weekly = nil
        settings.setBudgetMode(false, suggestion: suggestion)
        XCTAssertTrue(settings.isEmpty, "Balance mode counts no budget")
        settings.save(to: defaults)
        settings = DeepSeekBudgetSettings.load(from: defaults)
        XCTAssertEqual(settings.daily, 30, "The amounts are kept for the next switch")
        settings.setBudgetMode(true, suggestion: suggestion)
        XCTAssertEqual(settings.active, DeepSeekBudgets(daily: 30), "An amount already chosen is not replaced, nor a cleared one refilled")
    }

    func testTypedAmountsKeepTheirDecimalsInEveryRegion() throws {
        for id in ["de_DE", "ro_RO", "fr_FR", "en_US", "zh_CN"] {
            let style = DeepSeekAmountFormat(locale: Locale(identifier: id))
            for text in ["12.5", "12,5", "12.50", "12,50", " 12.50 "] {
                XCTAssertEqual(try style.parseStrategy.parse(text), 12.5, "\(id) must read \(text) as twelve and a half")
            }
            for amount in [0.05, 12.5, 1234, 1234.56] {
                XCTAssertEqual(try style.parseStrategy.parse(style.format(amount)), amount, "\(id) reads back the \(amount) it shows")
            }
            for invalid in ["abc", "12.5abc", "1,23,45", "12..50", "1.2,34", "12.3456", "NaN", "1e999"] {
                XCTAssertThrowsError(try style.parseStrategy.parse(invalid), "\(id) must reject \(invalid)")
            }
        }
        let german = DeepSeekAmountFormat(locale: Locale(identifier: "de_DE")).parseStrategy
        XCTAssertEqual(try german.parse("1.234"), 1234, "A grouped amount keeps its regional meaning")
        XCTAssertEqual(try german.parse("1.234,56"), 1234.56)
        XCTAssertEqual(try german.parse("1.234,50"), 1234.5)
        XCTAssertNil(try german.parse("  "))
        XCTAssertThrowsError(try german.parse("1,234.56"))
        let english = DeepSeekAmountFormat(locale: Locale(identifier: "en_US")).parseStrategy
        XCTAssertEqual(try english.parse("1,234.56"), 1234.56)
        XCTAssertThrowsError(try english.parse("1.234"))
        let (defaults, _) = try defaults(ProviderModules(codexMode: .disabled, claudeMode: .disabled, deepseekMode: .enabled))
        for currency in [DeepSeekCurrency.cny, .usd] {
            var settings = DeepSeekBudgetSettings(budgetMode: true, currency: currency)
            settings.daily = try german.parse("1.25")
            settings.weekly = try english.parse("12,50")
            settings.lowLine = try german.parse("0.05")
            settings.spikeLimit = try english.parse("0,50")
            settings.save(to: defaults)
            XCTAssertThrowsError(settings.lowLine = try german.parse("0.05x"))
            let saved = DeepSeekBudgetSettings.load(from: defaults, currency: currency)
            XCTAssertEqual(saved, settings)
            XCTAssertEqual(saved.active, DeepSeekBudgets(daily: 1.25, weekly: 12.5))
            XCTAssertEqual(saved.lowLine, 0.05)
            XCTAssertEqual(saved.spikeLimit, 0.5)
        }
    }

    func testEmptyAmountsFollowTheRulesAndOnlyAChosenLowLineCarriesOver() throws {
        let (defaults, _) = try defaults(ProviderModules(codexMode: .disabled, claudeMode: .disabled, deepseekMode: .enabled))
        XCTAssertNil(IslandModel.deepseekLowLine(in: defaults))
        defaults.set(10.0, forKey: IslandModel.legacyDeepSeekLowBalanceKey)
        XCTAssertNil(IslandModel.deepseekLowLine(in: defaults), "4.0 stored its ¥10 default whenever Settings changed")
        defaults.set(1.0, forKey: IslandModel.legacyDeepSeekLowBalanceKey)
        XCTAssertEqual(IslandModel.deepseekLowLine(in: defaults), 1, "Another 4.0 amount was chosen and carries over")
        defaults.set(25.0, forKey: IslandModel.deepseekLowBalanceKey)
        XCTAssertEqual(IslandModel.deepseekLowLine(in: defaults), 25, "A line saved by this version wins")
        defaults.set(0.0, forKey: IslandModel.deepseekLowBalanceKey)
        XCTAssertNil(IslandModel.deepseekLowLine(in: defaults), "Zero follows the rules rather than turning the reminder off")
        XCTAssertEqual(DeepSeekPanelStyle.load(from: defaults), .detailed)
    }

    private func balanceModel(source: DeepSeekBalanceSource) throws -> (IslandModel, UserDefaults) {
        let (defaults, _) = try defaults(ProviderModules(codexMode: .disabled, claudeMode: .disabled, deepseekMode: .enabled))
        defaults.set(source.rawValue, forKey: DeepSeekBalanceSource.defaultsKey)
        let model = IslandModel(defaults: defaults, installation: .init(codexInstalled: false, claudeInstalled: false))
        model.deepseekBalanceReads.apiKey = { "synthetic-balance-test-key" }
        return (model, defaults)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        _ = try? await TestWait.until(condition)
        XCTAssertTrue(condition(), "The controlled balance read did not start or settle")
    }

    func testSourceSwitchRejectsCancelledSuccessAndFailureBeforeAndAfterReplacement() async throws {
        for staleSucceeds in [true, false] {
            for staleReturnsFirst in [true, false] {
                let (model, defaults) = try balanceModel(source: .web)
                var web: CheckedContinuation<Result<DeepSeekBalance, DeepSeekBalanceError>, Never>?
                var api: CheckedContinuation<DeepSeekBalance, Never>?
                model.deepseekBalanceReads.web = { try await withCheckedContinuation { web = $0 }.get() }
                model.deepseekBalanceReads.api = { _ in await withCheckedContinuation { api = $0 } }
                model.refreshDeepSeekBalance(force: true)
                await waitUntil { web != nil }
                let obsolete = try XCTUnwrap(model.deepseekBalanceTask)
                defaults.set(DeepSeekBalanceSource.apiKey.rawValue, forKey: DeepSeekBalanceSource.defaultsKey)
                model.applySettings(sourceChanged: false)
                await waitUntil { api != nil }
                let replacement = try XCTUnwrap(model.deepseekBalanceTask)
                let stale: Result<DeepSeekBalance, DeepSeekBalanceError> = staleSucceeds
                    ? .success(.init(total: 1, capturedAt: Date(), source: .web, sessionFingerprint: String(repeating: "1", count: 64))) : .failure(.signedOut)
                let fresh = DeepSeekBalance(total: 80, capturedAt: Date(), source: .apiKey)
                if staleReturnsFirst {
                    try XCTUnwrap(web).resume(returning: stale); await obsolete.value
                    XCTAssertTrue(model.deepseekRefreshing, "An obsolete read cannot release its replacement's slot")
                    XCTAssertNotNil(model.deepseekBalanceTask)
                    XCTAssertNil(model.deepseekBalance)
                    XCTAssertNil(model.deepseekBalanceError)
                    try XCTUnwrap(api).resume(returning: fresh); await replacement.value
                } else {
                    try XCTUnwrap(api).resume(returning: fresh); await replacement.value
                    try XCTUnwrap(web).resume(returning: stale); await obsolete.value
                }
                XCTAssertEqual(model.deepseekBalance, fresh)
                XCTAssertNil(model.deepseekBalanceError)
                XCTAssertFalse(model.deepseekRefreshing)
                XCTAssertEqual(model.deepseekFailureCount, 0)
                await model.shutdown()
            }
        }
    }

    func testSignInReplacesPendingReadsAndOnlyNewSessionsClearHistory() async throws {
        for newSession in [false, true] {
            for staleSucceeds in [true, false] {
                for staleReturnsFirst in [true, false] {
                    let (model, defaults) = try balanceModel(source: .web)
                    let now = Date()
                    var history = DeepSeekBalanceHistory()
                    history.record(total: 100, at: now.addingTimeInterval(-600), source: "web")
                    history.record(total: 95, at: now.addingTimeInterval(-60), source: "web")
                    history.save(to: defaults); model.deepseekHistory = history
                    var oldRead: CheckedContinuation<Result<DeepSeekBalance, DeepSeekBalanceError>, Never>?
                    var newRead: CheckedContinuation<Result<DeepSeekBalance, DeepSeekBalanceError>, Never>?
                    var reads = 0
                    defer {
                        model.cancelDeepSeekBalanceRead()
                        oldRead?.resume(returning: .failure(.connectionFailed))
                        newRead?.resume(returning: .failure(.connectionFailed))
                    }
                    model.deepseekBalanceReads.web = {
                        reads += 1
                        return try await withCheckedContinuation { continuation in
                            if reads == 1 { oldRead = continuation } else { newRead = continuation }
                        }.get()
                    }
                    model.refreshDeepSeekBalance(force: true)
                    await waitUntil { oldRead != nil }
                    let obsolete = try XCTUnwrap(model.deepseekBalanceTask)

                    model.completeDeepSeekSignIn(newSession: newSession)
                    var expectedHistory = newSession ? DeepSeekBalanceHistory() : history
                    XCTAssertEqual(model.deepseekHistory, expectedHistory)
                    XCTAssertEqual(DeepSeekBalanceHistory.load(from: defaults), expectedHistory,
                        "Only a new session removes saved account readings")
                    await waitUntil { newRead != nil }
                    let replacement = try XCTUnwrap(model.deepseekBalanceTask)
                    let stale: Result<DeepSeekBalance, DeepSeekBalanceError> = staleSucceeds
                        ? .success(.init(total: 1, capturedAt: now.addingTimeInterval(10), source: .web, sessionFingerprint: String(repeating: "1", count: 64))) : .failure(.challenge)
                    let fresh = DeepSeekBalance(total: 80, capturedAt: now, source: .web, sessionFingerprint: String(repeating: "1", count: 64))
                    if staleReturnsFirst {
                        let pending = try XCTUnwrap(oldRead); oldRead = nil
                        pending.resume(returning: stale); await obsolete.value
                        XCTAssertTrue(model.deepseekRefreshing, "A pre-sign-in result cannot release the new read's slot")
                        XCTAssertNotNil(model.deepseekBalanceTask)
                        XCTAssertNil(model.deepseekBalance)
                        XCTAssertNil(model.deepseekBalanceError)
                        let current = try XCTUnwrap(newRead); newRead = nil
                        current.resume(returning: .success(fresh)); await replacement.value
                    } else {
                        let current = try XCTUnwrap(newRead); newRead = nil
                        current.resume(returning: .success(fresh)); await replacement.value
                        let pending = try XCTUnwrap(oldRead); oldRead = nil
                        pending.resume(returning: stale); await obsolete.value
                    }
                    expectedHistory.record(total: fresh.total, at: fresh.capturedAt, source: "web",
                        credentialFingerprint: DeepSeekHistoryCredential(defaults: defaults).fingerprint(source: .web, identity: String(repeating: "1", count: 64)))
                    XCTAssertEqual(reads, 2)
                    XCTAssertEqual(model.deepseekBalance, fresh)
                    XCTAssertNil(model.deepseekBalanceError)
                    XCTAssertFalse(model.deepseekConnectionNeeded)
                    XCTAssertFalse(model.deepseekRefreshing)
                    XCTAssertEqual(model.deepseekFailureCount, 0)
                    XCTAssertEqual(model.deepseekHistory, expectedHistory, "A stale result cannot record a balance drop")
                    await model.shutdown()
                    XCTAssertEqual(DeepSeekBalanceHistory.load(from: defaults), expectedHistory, "Quitting writes the coalesced history")
                }
            }
        }
    }

    func testAutomaticBillingChangeClearsOldConnectionErrorInBothDirections() async throws {
        for startsWithAccount in [true, false] {
            let (model, _) = try balanceModel(source: .automatic)
            var webReads = 0, apiReads = 0
            model.deepseekBalanceReads.web = {
                webReads += 1
                if startsWithAccount { throw DeepSeekBalanceError.signedOut }
                return .init(total: 120, capturedAt: Date(), source: .web, sessionFingerprint: String(repeating: "1", count: 64))
            }
            model.deepseekBalanceReads.api = { _ in
                apiReads += 1
                if !startsWithAccount { throw DeepSeekBalanceError.invalidKey }
                return .init(total: 80, capturedAt: Date(), source: .apiKey)
            }
            let first = startsWithAccount ? "deepseek-account" : "deepseek-official"
            let second = startsWithAccount ? "deepseek-official" : "deepseek-account"
            model.receiveDeepSeekUpdate([], statuses: [:], requests: [], usage: .init(provider: first))
            model.refreshDeepSeekBalance(force: true)
            await model.deepseekBalanceTask?.value
            XCTAssertEqual(model.deepseekBalanceError, startsWithAccount ? .signedOut : .invalidKey)
            model.receiveDeepSeekUpdate([], statuses: [:], requests: [], usage: .init(provider: second))
            await waitUntil { model.deepseekBalance != nil }
            XCTAssertEqual(webReads, 1)
            XCTAssertEqual(apiReads, 1)
            XCTAssertEqual(model.deepseekBalance?.source, startsWithAccount ? .apiKey : .web)
            XCTAssertNil(model.deepseekBalanceError)
            XCTAssertEqual(model.deepseekFailureCount, 0)
            await model.shutdown()
        }
    }

    func testProfileChangeDuringSuspendedReadImmediatelyUsesItsNewBillingSource() async throws {
        let (model, defaults) = try balanceModel(source: .automatic)
        let home = URL(fileURLWithPath: try XCTUnwrap(defaults.string(forKey: "deepseekHome")))
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appendingPathComponent("profiles/desktop/cordis.patch.yml")
        try FileManager.default.createDirectory(at: profile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "provider: deepseek-account\n".write(to: profile, atomically: true, encoding: .utf8)
        var web: CheckedContinuation<DeepSeekBalance, Never>?, apiReads = 0
        model.deepseekBalanceReads.web = { await withCheckedContinuation { web = $0 } }
        model.deepseekBalanceReads.api = { _ in
            apiReads += 1
            return .init(total: 80, capturedAt: Date(), source: .apiKey)
        }
        model.refreshDeepSeekBalance(force: true)
        await waitUntil { web != nil }
        let obsolete = try XCTUnwrap(model.deepseekBalanceTask)
        try "provider: deepseek-official\n".write(to: profile, atomically: true, encoding: .utf8)
        try XCTUnwrap(web).resume(returning: .init(total: 1, capturedAt: Date(), source: .web, sessionFingerprint: String(repeating: "1", count: 64)))
        await obsolete.value
        await waitUntil { model.deepseekBalance?.source == .apiKey }
        XCTAssertEqual(apiReads, 1)
        XCTAssertEqual(model.deepseekBalance?.total, 80)
        XCTAssertNil(model.deepseekBalanceError)
        await model.shutdown()
    }
}
