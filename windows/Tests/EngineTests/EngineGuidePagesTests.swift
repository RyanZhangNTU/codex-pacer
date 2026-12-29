import Foundation
import XCTest
@testable import PacerEngineSupport
@testable import PacerCore

final class EngineGuidePagesTests: XCTestCase {
    private func plan(_ current: String = "4.2.0", seen: String? = nil, welcomed: Int = 4, demo: Bool = false,
                      settings: Bool = false, welcome: Bool = false, note: Bool = false, help: Bool = false,
                      collapseExpand: Bool? = nil, language: String = "en") throws -> EngineGuidePages.Value {
        try XCTUnwrap(EngineGuidePages.project(.init(current: current, seen: seen, welcomed: welcomed, language: language,
            demo: demo, settings: settings, forceWelcome: welcome, forceWhatsNew: note, help: help, collapseExpand: collapseExpand)))
    }
    func testFreshInstallAndMajorUpgradePreferWelcomeAndRecordOnlyTheNoteAtLaunch() throws {
        for old in [0, 3] {
            let value = try plan(seen: "3.3.0", welcomed: old)
            XCTAssertEqual(value.page, "welcome"); XCTAssertEqual(value.major, WelcomeGuide.currentMajor)
            XCTAssertEqual(value.nextSeen, "4.2.0"); XCTAssertTrue(value.recordLaunch); XCTAssertTrue(value.recordClose)
        }
        XCTAssertNil(try plan(seen: "4.2.0").page)
        XCTAssertNil(try plan(seen: "5.0.0", welcomed: 5).page)
    }
    func testDemoAndSettingsAreQuietAndOnlyDemoSuppressesForcedPageRecords() throws {
        for pair in [(true, false), (false, true), (true, true)] {
            let quiet = try plan(welcomed: 0, demo: pair.0, settings: pair.1)
            XCTAssertNil(quiet.page); XCTAssertFalse(quiet.recordLaunch); XCTAssertEqual(quiet.recordClose, !pair.0)
            let guide = try plan(welcomed: 0, demo: pair.0, settings: pair.1, welcome: true)
            XCTAssertEqual(guide.page, "welcome"); XCTAssertEqual(guide.recordLaunch, !pair.0); XCTAssertEqual(guide.recordClose, !pair.0)
            let note = try plan(demo: pair.0, settings: pair.1, note: true)
            XCTAssertEqual(note.page, "whatsNew"); XCTAssertFalse(note.recordLaunch); XCTAssertEqual(note.recordClose, !pair.0)
        }
    }
    func testCumulativeNotesTargetedBaselineAndSilentVersionsReuseMacSelection() throws {
        for seen in [nil, "3.1.0", "3.2.0", "3.2.1", "4.1.0"] as [String?] {
            let value = try plan(seen: seen)
            XCTAssertEqual(value.releases.map(\.version), WhatsNew.pending(current: "4.2.0", seen: seen).map(\.version))
            XCTAssertEqual(value.page, "whatsNew"); XCTAssertFalse(value.recordLaunch); XCTAssertTrue(value.recordClose)
        }
        XCTAssertEqual(try plan("3.2.1", seen: "3.2.0").releases.map(\.version), ["3.2.1"])
        XCTAssertTrue(try plan("3.2.1", seen: "3.1.2").releases.allSatisfy { $0.version != "3.2.1" })
        let silent = try plan("4.2.1", seen: "4.2.0")
        XCTAssertNil(silent.page); XCTAssertTrue(silent.recordLaunch); XCTAssertEqual(silent.nextSeen, "4.2.1")
    }
    func testRecordedVersionNeverMovesBackwardsAndForcedNotesHaveContent() throws {
        for seen in ["4.2.0", "4.10.0", "5.0.0"] {
            let value = try plan(seen: seen)
            XCTAssertEqual(value.nextSeen, seen); XCTAssertNil(value.page)
            let forced = try plan(seen: seen, note: true)
            XCTAssertEqual(forced.page, "whatsNew"); XCTAssertEqual(forced.nextSeen, seen); XCTAssertFalse(forced.releases.isEmpty)
        }
    }
    func test424UpgradeShowsTheSharedMoveNoteOnceAndFreshInstallKeepsWelcome() throws {
        for language in AppLanguage.allCases {
            let upgrade = try plan("4.2.4", seen: "4.2.3", language: language.rawValue)
            XCTAssertEqual(upgrade.page, "whatsNew")
            let item = try XCTUnwrap(upgrade.releases.first?.items.first)
            XCTAssertEqual(upgrade.releases.map(\.version), ["4.2.4"])
            XCTAssertEqual(item.title, L10n.text("whats_new.free_move", language: language))
            XCTAssertNotEqual(item.title, "whats_new.free_move")
            XCTAssertEqual(try plan("4.2.4", seen: "4.2.3", welcomed: 0).page, "welcome")
            XCTAssertNil(try plan("4.2.4", seen: "4.2.4").page)
            XCTAssertEqual(WhatsNew.history(upTo: "4.2.4").first?.version, "4.2.4", "Mac and Windows share one release list")
        }
    }
    func test4110NoteAndHistoryUseTaskbarCopyAndSettingsDestinations() throws {
        for language in AppLanguage.allCases {
            let value = try plan("4.11.0", seen: "4.10.0", language: language.rawValue)
            XCTAssertEqual(value.page, "whatsNew")
            XCTAssertEqual(value.releases.map(\.version), ["4.11.0"])
            let earlier = try XCTUnwrap(value.history.first { $0.version == "4.10.0" })
            XCTAssertEqual(earlier.items.map(\.control), ["openCollapseExpand", "openNotifications"])
            for release in [try XCTUnwrap(value.releases.first), try XCTUnwrap(value.history.first)] {
                XCTAssertEqual(release.version, "4.11.0")
                XCTAssertEqual(release.items.map(\.symbol), ["menubar.rectangle", "chart.pie", "bell.badge"])
                XCTAssertEqual(release.items.map(\.control), ["useMenuBar", "openCollapsedBar", "openNotifications"])
                for (item, key) in zip(release.items, ["menu_bar_windows", "quota_components", "alert_sound"]) {
                    XCTAssertEqual(item.title, L10n.text("whats_new." + key, language: language))
                    XCTAssertEqual(item.detail, L10n.text("whats_new." + key + "_detail", language: language))
                    let copy = (item.title + " " + item.detail).lowercased()
                    XCTAssertFalse(copy.contains("menu bar") || copy.contains("菜单栏") || copy.contains("whats_new."))
                }
            }
        }
    }
    func test500UpgradeShowsTheHistoryNoteInsteadOfTheWelcomeGuide() throws {
        for language in AppLanguage.allCases {
            let value = try plan("5.0.0", seen: "4.11.0", language: language.rawValue)
            XCTAssertEqual(value.page, "whatsNew"); XCTAssertEqual(value.releases.map(\.version), ["5.0.0"])
            let items = try XCTUnwrap(value.releases.first).items
            XCTAssertEqual(items.map(\.control), ["openOverview", "openStats", "openQuota"])
            XCTAssertEqual(items.map(\.title), ["overview", "history", "weekly_limit"].map { L10n.text("whats_new." + $0, language: language) })
            XCTAssertEqual(try plan("5.0.0", seen: nil, welcomed: 0, language: language.rawValue).page, "welcome", "A fresh install starts with the guide")
        }
    }
    /// 4.6.1's note is the Codex setup: it opens only with the Codex module on, and
    /// with Codex off the version updates quietly and is recorded as seen at launch.
    func test461NoteOpensOnlyWithCodexOnAndCarriesItsSetup() throws {
        func plan(_ modules: [String]?) throws -> EngineGuidePages.Value {
            try XCTUnwrap(EngineGuidePages.project(.init(current: "4.6.1", seen: "4.6.0", welcomed: 4, language: "en", demo: false, settings: false,
                forceWelcome: false, forceWhatsNew: false, modules: modules)))
        }
        let on = try plan(["codex", "claude"])
        XCTAssertEqual(on.page, "whatsNew"); XCTAssertEqual(on.releases.map(\.version), ["4.6.1"])
        XCTAssertEqual(on.releases.first?.items.map(\.control), ["codexHooksSetup"])
        let off = try plan(["claude", "deepseek", "not-a-module"])
        XCTAssertNil(off.page); XCTAssertTrue(off.recordLaunch); XCTAssertEqual(off.nextSeen, "4.6.1")
        XCTAssertTrue(off.history.contains { $0.version == "4.6.1" }, "Help & Updates still lists it")
        XCTAssertEqual(try plan(nil).page, "whatsNew", "Without the modules the note opens")
        XCTAssertEqual(try plan([]).page, nil)
        let wire = try JSONSerialization.data(withJSONObject: ["current": "4.6.1", "seen": "4.6.0", "welcomed": 4, "language": "en", "demo": false,
            "settings": false, "forceWelcome": false, "forceWhatsNew": false, "modules": ["deepseek"]])
        XCTAssertNil(EngineGuidePages.project(try JSONDecoder().decode(EngineGuidePages.Request.self, from: wire))?.page)
    }
    func testHistoryContainsEveryReleaseAndUsesBothAuthoritativeCatalogs() throws {
        for language in AppLanguage.allCases {
            let value = try plan(language: language.rawValue)
            let expected = WhatsNew.history(upTo: "4.2.0")
            XCTAssertEqual(value.history.map(\.version), expected.map(\.version)); XCTAssertEqual(value.steps.count, 5)
            for (actual, release) in zip(value.history, expected) {
                XCTAssertEqual(actual.items.count, release.items.count)
                for (item, source) in zip(actual.items, release.items) {
                    XCTAssertEqual(item.title, L10n.text(source.titleKey, language: language))
                    XCTAssertEqual(item.detail, L10n.text(source.detailKey, language: language))
                    XCTAssertFalse(item.title.isEmpty); XCTAssertFalse(item.detail.isEmpty)
                }
            }
            XCTAssertEqual(value.moduleOff.count, HarnessRegistry.ids.count, "Every registered module has its onboarding text")
        }
    }
    func testWelcomeAndHelpProjectTheSixCoreRowsAndTheAverageBadge() throws {
        let welcome = try XCTUnwrap(plan(welcome: true).samples)
        let page = try plan(settings: true, help: true)
        let help = try XCTUnwrap(page.samples)
        XCTAssertNil(page.page)
        XCTAssertFalse(page.recordLaunch)
        XCTAssertNil(welcome.help)
        for samples in [welcome, help] {
            XCTAssertEqual(samples.badge.activeCount, 2)
            XCTAssertEqual(try XCTUnwrap(samples.badge.progressAverage), 0.62, accuracy: 0.00001)
            XCTAssertEqual(samples.tasks.map(\.state), DemoScenario.WelcomeTaskState.allCases.map(\.rawValue))
            let measured = try XCTUnwrap(samples.tasks.first?.row.contextLevel)
            let date = Date(timeIntervalSince1970: measured.measuredAt)
            for (sample, state) in zip(samples.tasks, DemoScenario.WelcomeTaskState.allCases) {
                let expected = ActivityTaskRowPresentation(activity: DemoScenario.welcomeTask(state, at: date), unread: true,
                    options: .init(progressRingProviders: [.codex]), at: date)
                XCTAssertEqual(sample.row, EngineTaskRow(expected))
            }
        }
        let extra = try XCTUnwrap(help.help)
        let now = Date(timeIntervalSince1970: try XCTUnwrap(help.tasks.first?.row.contextLevel).measuredAt)
        XCTAssertEqual(extra.endedTask, EngineTaskRow(ActivityTaskRowPresentation(activity: DemoScenario.helpEndedTask(at: now),
            unread: true, options: .init(progressRingProviders: [.codex]), at: now)))
        XCTAssertEqual(extra.attention.attention, "approval")
        XCTAssertEqual(extra.attention.activeCount, 2)
        XCTAssertEqual(extra.ended.coreSymbol, EngineTaskRow.symbol(.completed))
        XCTAssertTrue(extra.ended.endingIsCore)
        XCTAssertEqual(extra.beforeRead.endingProvider, "claude")
        XCTAssertFalse(extra.beforeRead.endingIsCore)
        XCTAssertEqual(extra.beforeRead.activeCount, 1)
        XCTAssertEqual(extra.afterRead.activeCount, 1)
        XCTAssertNil(extra.afterRead.ending)
        XCTAssertEqual(extra.warning?.kind, .fiveHour)
        XCTAssertEqual(extra.warning?.provider, "claude")
        XCTAssertEqual(extra.warning?.solid, false)
        XCTAssertTrue(try XCTUnwrap(extra.warning).help.contains("12%"))
        XCTAssertNil(try plan(note: true).samples)
        XCTAssertNil(try plan(settings: true).samples)
    }

    func testCollapseExpandAlertIsOptInAndUsesTheLaunchLanguage() throws {
        for flag in [nil, false] as [Bool?] {
            let data = try JSONEncoder().encode(plan(settings: true, help: true, collapseExpand: flag))
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(wire["collapseExpandAlert"]); XCTAssertNil(wire["alertPalette"])
        }
        let value = try plan(settings: true, collapseExpand: true, language: L10n.language.rawValue)
        let alert = try XCTUnwrap(value.collapseExpandAlert)
        XCTAssertEqual(value.alertPalette, .shared)
        XCTAssertEqual(alert.kind, "completed"); XCTAssertEqual(alert.app, "claude")
        XCTAssertEqual(alert.date, Date(timeIntervalSinceReferenceDate: 0).timeIntervalSince1970)
        XCTAssertEqual(alert.layout, "centered"); XCTAssertEqual(alert.notchWidth, 0); XCTAssertFalse(alert.projectsHidden)
        XCTAssertEqual(alert.columns.map(\.kind), ["status", "model", "speed", "time"])
        XCTAssertEqual(alert.name, L10n.text("demo.review_notes")); XCTAssertNotEqual(alert.name, "demo.review_notes")
        XCTAssertEqual(alert.status, L10n.text("island_alert.completed"))
        let model = try XCTUnwrap(alert.columns.first { $0.kind == "model" })
        XCTAssertEqual(model.text, "Opus 5.5"); XCTAssertEqual(model.effort, ModelDisplay.effortLabel("high"))
        XCTAssertEqual(alert.columns.first { $0.kind == "speed" }?.text, "41.6")
        let time = L10n.text("island_alert.time.minutes", 12)
        XCTAssertEqual(alert.columns.last?.text, time)
        XCTAssertTrue(alert.announcement.contains(L10n.text("island_alert.duration", time)))
    }

    func testPublicLinksAndPackagedQRCodeUseProjectSupport() throws {
        let english = try plan(), chinese = try plan(language: "zh-Hans")
        XCTAssertEqual(english.links["star"], ProjectSupport.star.absoluteString)
        XCTAssertEqual(english.links["feature"], ProjectSupport.featureRequest.absoluteString)
        XCTAssertEqual(english.links["bug"], ProjectSupport.bugReport.absoluteString)
        XCTAssertEqual(english.links["donate"], ProjectSupport.donationLinks.first?.url.absoluteString)
        XCTAssertTrue(chinese.links["manual"]!.hasSuffix("guide.zh-CN.md"))
        XCTAssertEqual(english.supportCode, "support-wechat.png")
        XCTAssertEqual(english.qqGroup, ProjectSupport.qqGroupNumber)
        XCTAssertEqual(english.qqCode, "support-qq-group.png")
        XCTAssertFalse(String(data: try JSONEncoder().encode(english), encoding: .utf8)!.contains(NSHomeDirectory()))
    }
    func testReadOnlyWireAndMalformedRequests() throws {
        let input: [String: Any] = ["current": "4.2.0", "welcomed": 0, "language": "en", "demo": true, "settings": false, "forceWelcome": true, "forceWhatsNew": false]
        func command(_ request: [String: Any]) throws -> EngineCommand {
            try EngineCommand.decode(JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "id": "guide-qa", "method": "guidePages", "params": ["shell": ["guide": request]]]))
        }
        XCTAssertTrue(EngineShellProjection.methods.contains("guidePages"))
        let reply = try XCTUnwrap(EngineShellProjection.reply(command(input)))
        XCTAssertTrue(String(data: reply, encoding: .utf8)!.contains("guide-qa"))
        for (key, bad) in [("current", "../private" as Any), ("language", "unknown" as Any), ("welcomed", -1 as Any), ("seen", String(repeating: "x", count: 65) as Any)] {
            var request = input; request[key] = bad; XCTAssertNil(try EngineShellProjection.reply(command(request)))
        }
    }
}
