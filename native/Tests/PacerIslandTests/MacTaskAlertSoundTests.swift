import SwiftUI
import UserNotifications
import XCTest
@testable import PacerCore
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class MacTaskAlertSoundTests: XCTestCase {
    private lazy var domain = testDefaultsName("task-alert-sound")
    private lazy var defaults = UserDefaults(suiteName: domain)!
    private var played: [String] = []

    private func model(arguments: [String]? = ["--demo-alert-sound"]) -> IslandModel {
        let folder = URL(fileURLWithPath: domain).deletingLastPathComponent()
        return IslandModel(demo: true, demoArguments: arguments, defaults: defaults,
                          installation: .init(codexInstalled: true, claudeInstalled: false), historyDirectory: folder,
                          playTaskAlertSound: { self.played.append($0) })
    }

    private func request(_ number: Int) -> PendingAttentionRequest {
        .init(id: "approval-\(number)", threadID: String(format: "019a0000-0000-7000-8000-%012d", number),
              sourceHostID: nil, sourceName: nil, kind: .approval, detectedAt: Date())
    }

    func testMutedBatchStaysQuietAfterEnablingAndNewBatchPlaysWithBothVisualAlertsOff() async {
        defer { removeTestDefaults(domain) }
        let model = model()
        model.islandAlertPopups = false
        XCTAssertTrue(model.expanded)
        XCTAssertTrue(model.pinned)
        XCTAssertFalse(defaults.bool(forKey: "systemNotifications"))
        XCTAssertFalse(model.taskAlertSound)
        XCTAssertEqual(model.taskAlertSoundName, "Glass")
        let first = request(1)
        model.observeAttentionRequests([first])
        XCTAssertTrue(played.isEmpty)
        model.taskAlertSound = true
        model.observeAttentionRequests([])
        model.observeAttentionRequests([first])
        XCTAssertTrue(played.isEmpty)
        model.observeAttentionRequests([request(2), request(3)])
        XCTAssertEqual(played, ["Glass"])
        XCTAssertNil(model.alert)
        model.refreshAlertSummary()
        model.close()
        model.hover(true)
        XCTAssertEqual(played, ["Glass"])
        await model.shutdown()
    }

    func testPickerPreviewAndSubsequentBatchUseTheSavedName() async {
        defer { removeTestDefaults(domain) }
        defaults.set(true, forKey: "taskAlertSound")
        defaults.set("../unavailable", forKey: "taskAlertSoundName")
        let model = model()
        XCTAssertTrue(model.taskAlertSound)
        XCTAssertEqual(model.taskAlertSoundName, "Glass")
        XCTAssertTrue(played.isEmpty)
        XCTAssertTrue(MacTaskAlertSound.names.contains("Ping"))
        model.selectTaskAlertSound("Ping")
        XCTAssertEqual(played, ["Ping"])
        XCTAssertEqual(defaults.string(forKey: "taskAlertSoundName"), "Ping")
        model.observeAttentionRequests([request(1)])
        XCTAssertEqual(played, ["Ping", "Ping"], "A preview does not consume the next event")
        await model.shutdown()
    }

    func testDemoNeedsExplicitOptInForEventsAndPreview() async {
        defer { removeTestDefaults(domain) }
        let model = model(arguments: nil)
        model.taskAlertSound = true
        model.selectTaskAlertSound("Ping")
        model.observeAttentionRequests([request(1)])
        XCTAssertTrue(played.isEmpty)
        await model.shutdown()
    }

    func testOnScreenDemoBatchPlaysOnce() async throws {
        defer { removeTestDefaults(domain) }
        defaults.set(true, forKey: "taskAlertSound")
        let model = model(arguments: ["--demo", "--demo-alert", "many", "--demo-alert-sound"])
        model.start()
        let appeared = try await TestWait.until { model.alert?.latest.kind == .completed }
        XCTAssertTrue(appeared)
        XCTAssertEqual(played, ["Glass"])
        await model.shutdown()
    }

    func testNotificationsPageRevealsThePickerAndExplainsTheSwitch() async throws {
        defer { removeTestDefaults(domain) }
        _ = NSApplication.shared
        let model = model()
        let page = SettingsNotificationsPane(model: model, notificationPreference: .init(defaults: defaults),
            layout: .constant(model.compactLayout), lowBalance: .constant(nil), spikeLimit: .constant(nil),
            providers: [], openDeepSeek: {}, retention: .constant(15))
        let host = NSHostingView(rootView: VStack { page }.frame(width: 520).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -2000, y: 0), size: host.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        func element(_ text: String, in node: AnyObject, role: NSAccessibility.Role? = nil) -> AnyObject? {
            if role == nil || node.accessibilityRole?() == role {
                if node.accessibilityLabel?() == text { return node }
                if node.accessibilityRole?() == .staticText {
                    let value: String? = node.accessibilityValue?()
                    if value == text { return node }
                }
            }
            for child in node.accessibilityChildren?() ?? [] {
                if let found = element(text, in: child as AnyObject, role: role) { return found }
            }
            return nil
        }
        let title = L10n.text("main.notify.alert_sound")
        let info = L10n.text("main.notify.alert_sound_info")
        let toggle = try XCTUnwrap(element(title, in: host, role: .checkBox))
        // Pop-ups, the sound and system notifications answer the same task events, so they share one card.
        for key in ["show_expand.popups", "settings.system_notifications"] {
            XCTAssertNotNil(element(L10n.text(key), in: host, role: .checkBox), key)
        }
        XCTAssertNotNil(element(L10n.text("main.notify.group.task_events"), in: host))
        XCTAssertNotNil(element(L10n.text("reminders.retention"), in: host))
        let sound = L10n.text("main.notify.sound")
        XCTAssertNil(element(sound, in: host))
        XCTAssertEqual(toggle.accessibilityPerformPress?(), true)
        let pickerVisible = try await TestWait.until { element(sound, in: host) != nil }
        XCTAssertTrue(pickerVisible)
        XCTAssertTrue(model.taskAlertSound)
        XCTAssertTrue(played.isEmpty)
        XCTAssertNil(element(info, in: host))
        let help = try XCTUnwrap(element(L10n.text("main.info", title), in: host))
        XCTAssertEqual(help.accessibilityPerformPress?(), true)
        let helpVisible = try await TestWait.until { element(info, in: host) != nil }
        XCTAssertTrue(helpVisible)
        XCTAssertFalse(SystemNotificationPreference(defaults: defaults).enabled)
        await model.shutdown()
    }

    func testSystemNotificationStillCarriesNoSoundWithBothSwitchesOn() async {
        defer { removeTestDefaults(domain) }
        defaults.set(true, forKey: "taskAlertSound")
        defaults.set(true, forKey: "systemNotifications")
        let delivered = expectation(description: "silent notification")
        let delivery = NotificationDelivery(defaults: defaults, authorizationStatus: { .authorized }) { request in
            XCTAssertNil(request.content.sound)
            delivered.fulfill()
        }
        delivery.deliver(.init(id: "done", kind: .completed, title: "", detail: ""))
        await fulfillment(of: [delivered], timeout: TestWait.limit)
    }
}
