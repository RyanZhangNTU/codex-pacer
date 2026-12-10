import PacerCore
import XCTest
@testable import PacerIsland

final class QuotaInspectorTextTests: XCTestCase {
    private typealias Quota = CompactBarConfiguration.Quota
    private typealias Period = QuotaDashboardPresentation.Period

    func testOneServiceWithBothPeriodsUsesTheHintForItsDisplayMode() {
        let periods: [Period] = [.fiveHour, .weekly]
        var quota = Quota(first: .init(.codex), show: .ringAndNumber)
        XCTAssertEqual(QuotaInspectorText.summary(for: quota, periods: { _ in periods }, language: .simplifiedChinese),
            "Codex · 5 小时 + 7 天")
        XCTAssertEqual(QuotaInspectorText.hint(for: quota, periods: periods, language: .simplifiedChinese),
            "圆环分 5 小时和 7 天两段")
        quota.show = .numberOnly
        XCTAssertEqual(QuotaInspectorText.summary(for: quota, periods: { _ in periods }, language: .english),
            "Codex · 5 hours + 7 days")
        XCTAssertEqual(QuotaInspectorText.hint(for: quota, periods: periods, language: .english),
            "Has 5 hours and 7 days.")
    }

    func testOneServiceWithOnePeriodUsesTheAvailablePeriod() {
        let quota = Quota(first: .init(.codex, period: .fiveHour))
        XCTAssertEqual(QuotaInspectorText.summary(for: quota, periods: { _ in [.weekly] }, language: .simplifiedChinese),
            "Codex · 7 天")
        XCTAssertEqual(QuotaInspectorText.hint(for: quota, periods: [.weekly], language: .simplifiedChinese), "只有 7 天")
        XCTAssertEqual(QuotaInspectorText.hint(for: quota, periods: [.fiveHour], language: .english), "Only 5 hours.")
    }

    func testDeepSeekSummarySwitchesFromBudgetToBalanceInNumberOnlyMode() {
        var quota = Quota(first: .init(.deepseek), show: .ringOnly)
        XCTAssertEqual(QuotaInspectorText.summary(for: quota, periods: { _ in [] }, language: .simplifiedChinese), "DeepSeek · 预算")
        XCTAssertEqual(QuotaInspectorText.hint(for: quota, periods: [], language: .simplifiedChinese), "圆环显示预算，数字显示余额")
        quota.show = .numberOnly
        XCTAssertEqual(QuotaInspectorText.summary(for: quota, periods: { _ in [] }, language: .simplifiedChinese), "DeepSeek · 余额")
        XCTAssertEqual(QuotaInspectorText.hint(for: quota, periods: [], language: .english),
            "The ring shows the budget, the number the balance.")
    }

    func testCreditsUseTheSameLabelInBothDisplayModes() {
        for show in Quota.Show.allCases {
            let quota = Quota(first: .init(.workbuddy), show: show)
            XCTAssertEqual(QuotaInspectorText.summary(for: quota, periods: { _ in [] }, language: .simplifiedChinese),
                "WorkBuddy · 积分")
            XCTAssertEqual(QuotaInspectorText.hint(for: quota, periods: [], language: .english), "The ring and number show credits.")
            XCTAssertEqual(QuotaInspectorText.serviceContent(for: quota.first, periods: [], show: show, dual: true, language: .english),
                "Credits")
        }
    }

    func testTwoServicesUseTheChosenOrOnlyPeriodAndTheDeepSeekLabel() {
        var quota = Quota(first: .init(.codex, period: .weekly), second: .init(.deepseek), show: .ringAndNumber)
        let periods: (AgentProvider) -> [Period] = { $0 == .codex ? [.fiveHour, .weekly] : [] }
        XCTAssertEqual(QuotaInspectorText.summary(for: quota, periods: periods, language: .simplifiedChinese),
            "Codex 7 天 · DeepSeek 预算")
        XCTAssertNil(QuotaInspectorText.hint(for: quota, periods: periods(.codex)))
        quota.show = .numberOnly
        XCTAssertEqual(QuotaInspectorText.summary(for: quota, periods: periods, language: .simplifiedChinese),
            "Codex 7 天 · DeepSeek 余额")
        XCTAssertEqual(QuotaInspectorText.summary(for: quota, periods: { $0 == .codex ? [.fiveHour] : [] }, language: .english),
            "Codex 5 hours · DeepSeek Balance")
    }

    func testUnknownPeriodsLeaveOnlyTheServiceName() {
        var quota = Quota(first: .init(.codex))
        XCTAssertEqual(QuotaInspectorText.summary(for: quota, periods: { _ in [] }), "Codex")
        XCTAssertNil(QuotaInspectorText.hint(for: quota, periods: []))
        quota.second = .init(.deepseek)
        XCTAssertEqual(QuotaInspectorText.summary(for: quota, periods: { _ in [] }, language: .simplifiedChinese), "Codex · DeepSeek 预算")
    }
}
