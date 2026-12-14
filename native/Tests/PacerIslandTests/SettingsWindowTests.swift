import AppKit
import PacerCore
import SwiftUI
import XCTest
import PacerTestSupport
@testable import PacerIsland

@MainActor
final class SettingsWindowTests: XCTestCase {
    private func settingsWindow<Pane: View>(_ pane: Pane) async throws -> NSWindow {
        let host = NSHostingView(rootView: VStack { pane }.frame(width: 720, height: 850).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(x: -3000, y: 0, width: 720, height: 850), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        return window
    }

    func testSettingsPositionLinksEveryModeToTheBarEditor() async throws {
        let suite = testDefaultsName("SettingsWindowTests.position")
        defer { removeTestDefaults(suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults)
        for mode in [IslandDisplayMode.notch, .floating, .menuBar] {
            var navigation = SettingsSelection(from: defaults)
            navigation.open(.editor(.expandedPanel))
            navigation.open(.page(.position))
            let pane = SettingsPositionPane(model: model, displayMode: .constant(mode), position: .constant(nil),
                displayID: .constant(0), fullscreen: .constant(false), positionPerDisplay: .constant(false),
                openLayout: { navigation.open(.editor(.collapsedBar)) })
            let window = try await settingsWindow(pane)
            defer { window.close() }
            let host = try XCTUnwrap(window.contentView)
            let labels = accessibilityValues(.staticText, in: host)
            XCTAssertEqual(labels.contains(L10n.text("layout.collapsed_link")), mode != .menuBar)
            XCTAssertEqual(labels.contains(L10n.text("menu_bar.layout_link")), mode == .menuBar)
            let link = try XCTUnwrap(accessibilityElements(in: host).first { $0.accessibilityLabel?() == L10n.text("menu_bar.open_layout") })
            XCTAssertEqual(link.accessibilityPerformPress?(), true)
            XCTAssertEqual(navigation.destination, .editor(.collapsedBar))
        }
        await model.shutdown()
    }

    func testMenuBarLibraryAndWarningInspectorFollowTheIconMode() async throws {
        let suite = testDefaultsName("SettingsWindowTests.menuBarLibrary")
        defer { removeTestDefaults(suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults)
        let headings = ["layout.icons.when_busy", "layout.icons.when_idle", "layout.icons.when_warning"].map { L10n.text($0) }
        let groups = CompactIslandLayout.Group.allCases.map(\.label)
        let activity = CompactBarConfiguration.Item.activity.label
        let quota = L10n.text("layout.quota_component")
        let warnings = CompactBarConfiguration.Item.warnings.label
        let tiles = [activity, CompactBarConfiguration.Item.status.label, CompactBarConfiguration.Item.tps.label,
                     CompactBarConfiguration.Item.firstOutput.label, quota, CompactBarConfiguration.Item.priceClock.label, warnings]

        for (menuBar, icons) in [(true, CompactBarConfiguration.Icons.single), (true, .separate), (false, .single)] {
            var layout = CompactBarConfiguration()
            layout.icons = icons
            let pane = SettingsCollapsedBarPane(model: model, layout: .constant(layout), selection: .constant(.warnings),
                providers: [.codex, .deepseek], openNotifications: {}, menuBar: menuBar)
            let window = try await settingsWindow(pane)
            defer { window.close() }
            let single = menuBar && icons == .single
            let elements = accessibilityElements(in: try XCTUnwrap(window.contentView))
            let labels = elements.compactMap { element -> String? in
                guard element.accessibilityRole?() != .button else { return nil }
                let value: String? = element.accessibilityValue?()
                return value ?? element.accessibilityLabel?() ?? element.accessibilityTitle?()
            }
            let buttons = elements.compactMap { element -> String? in
                guard element.accessibilityRole?() == .button else { return nil }
                return element.accessibilityLabel?()
            }
            let library = labels.prefix { $0 != L10n.text("main.collapsed.selected") }
            XCTAssertEqual(library.filter { headings.contains($0) || groups.contains($0) }, single ? headings : groups)
            XCTAssertEqual(buttons.filter(tiles.contains), single ? [activity, quota, warnings] : tiles)
            XCTAssertTrue(buttons.contains(L10n.text("main.collapsed.warnings_choose")))
            XCTAssertEqual(labels.contains(L10n.text("layout.option.warning_style")), !single)
            XCTAssertEqual(labels.contains(L10n.text("layout.option.warning_limit")), !single)
        }
        await model.shutdown()
    }

    func testPartlyEnabledQuotaPreviewsTheActivePeriodsAndKeepsBothServiceRows() async throws {
        let suite = testDefaultsName("SettingsWindowTests.partlyEnabledQuota")
        defer { removeTestDefaults(suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        ProviderModules(codexMode: .disabled, claudeMode: .enabled).save(to: defaults)
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults)
        let layout = CompactBarConfiguration.standard(enabled: [.codex, .claude])
        let item = try XCTUnwrap(layout.quotaItems.first)
        let pane = SettingsCollapsedBarPane(model: model, layout: .constant(layout), selection: .constant(item),
            providers: [.claude], openNotifications: {})
        let window = try await settingsWindow(pane)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        let labels = accessibilityValues(.staticText, in: host)
        XCTAssertTrue(labels.contains("Claude · " + L10n.text("settings.window_five_hour") + " + " + L10n.text("settings.window_weekly")))
        XCTAssertFalse(labels.contains(L10n.text("layout.quota_component.disabled", "Codex", "Codex")))
        let menus = accessibilityValues(.menuButton, in: host)
        XCTAssertTrue(menus.contains(L10n.text("layout.quota_component.disabled_name", "Codex")))
        XCTAssertTrue(menus.contains("Claude"))
        await model.shutdown()
    }

    func testQuotaInspectorShowsTheBarFigureOnlyForAssignedCreditServices() async throws {
        let suite = testDefaultsName("SettingsWindowTests.creditFigure")
        defer { removeTestDefaults(suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults)
        model.setCreditSettings(.workbuddy, .init(center: .available, bar: .monthlyRemaining))
        var layout = CompactBarConfiguration.standard(enabled: [.codex])
        let item = try XCTUnwrap(layout.quotaItems.first)
        for (provider, show) in [(AgentProvider.workbuddy, CompactBarConfiguration.Quota.Show.ringAndNumber), (.claude, .ringAndNumber),
                                 (.workbuddy, .ringOnly)] {
            layout.quotas[item.rawValue]?.second = .init(provider)
            layout.quotas[item.rawValue]?.show = show
            let pane = SettingsCollapsedBarPane(model: model, layout: .constant(layout), selection: .constant(item),
                providers: [.codex, .claude, .workbuddy], openNotifications: {})
            let window = try await settingsWindow(pane)
            defer { window.close() }
            let host = try XCTUnwrap(window.contentView)
            let title = AgentProvider.workbuddy.settingsTitle + " · " + L10n.text("credits.option.bar")
            let shown = provider == .workbuddy && show != .ringOnly
            XCTAssertEqual(accessibilityValues(.staticText, in: host).contains(title), shown)
            XCTAssertEqual(accessibilityValues(.menuButton, in: host).contains(L10n.text("credits.figure.monthlyRemaining")), shown)
        }
        await model.shutdown()
    }

    func testQuotaInspectorUsesServiceRowsAndHidesRingHintsForNumberOnly() async throws {
        let suite = testDefaultsName("SettingsWindowTests.rings")
        defer { removeTestDefaults(suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = IslandModel(demo: true, demoArguments: ["--demo", "--demo-codex-windows", "--demo-collapsed"], defaults: defaults)
        var layout = CompactBarConfiguration.standard(enabled: [.codex, .claude])
        let item = try XCTUnwrap(layout.quotaItems.first)
        for show in [CompactBarConfiguration.Quota.Show.ringAndNumber, .numberOnly, .ringOnly] {
            layout.quotas[item.rawValue]?.show = show
            let pane = SettingsCollapsedBarPane(model: model, layout: .constant(layout), selection: .constant(item),
                providers: [.codex, .claude], openNotifications: {})
            let host = NSHostingView(rootView: VStack { pane }.frame(width: 720, height: 800).environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: CGRect(x: -3000, y: 0, width: 720, height: 800), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let labels = accessibilityValues(.staticText, in: host), menus = accessibilityValues(.menuButton, in: host)
            XCTAssertTrue(labels.contains(L10n.text(show == .numberOnly ? "layout.quota_component.service1" : "layout.quota_component.outer")))
            XCTAssertTrue(labels.contains(L10n.text(show == .numberOnly ? "layout.quota_component.service2" : "layout.quota_component.inner")))
            XCTAssertEqual(labels.contains(L10n.text("layout.quota_component.source")), show != .ringOnly)
            XCTAssertEqual(labels.contains(L10n.text("layout.quota_component.dim_ring")), show == .ringAndNumber)
            XCTAssertTrue(menus.contains("Codex"))
            XCTAssertTrue(menus.contains(L10n.text("settings.window_weekly")))
            window.close()
        }
        await model.shutdown()
    }

    func testQuotaInspectorShowsTheProjectedRingAndApplicableText() async throws {
        let suite = testDefaultsName("SettingsWindowTests.quotaInspector")
        defer { removeTestDefaults(suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        ProviderModules(codexMode: .enabled, claudeMode: .disabled, deepseekMode: .enabled).save(to: defaults)
        let model = IslandModel(demo: true, demoArguments: ["--demo", "--demo-codex-windows"], defaults: defaults)
        var layout = CompactBarConfiguration.standard(enabled: [.codex, .deepseek])
        let item = try XCTUnwrap(layout.quotaItems.first)
        let weekly = L10n.text("settings.window_weekly")
        let fiveHour = L10n.text("settings.window_five_hour")
        let split = L10n.text("layout.quota_component.hint.split")
        let balance = L10n.text("deepseek.mode.balance")

        func countRings(in view: NSView) -> Int {
            (view is QuotaRingsView ? 1 : 0) + view.subviews.reduce(0) { $0 + countRings(in: $1) }
        }

        for dual in [false, true] {
            layout.quotas[item.rawValue]?.second = dual ? .init(.deepseek) : nil
            layout.quotas[item.rawValue]?.show = dual ? .numberOnly : .ringAndNumber
            let pane = SettingsCollapsedBarPane(model: model, layout: .constant(layout), selection: .constant(item),
                providers: [.codex, .deepseek], openNotifications: {})
            let host = NSHostingView(rootView: VStack { pane }.frame(width: 720, height: 800).environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: CGRect(x: -3000, y: 0, width: 720, height: 800), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let labels = accessibilityValues(.staticText, in: host)
            let summary = dual ? "Codex \(weekly) · DeepSeek \(balance)" : "Codex · \(fiveHour) + \(weekly)"
            XCTAssertTrue(labels.contains(summary))
            XCTAssertEqual(labels.contains(split), !dual)
            XCTAssertEqual(labels.contains(balance), dual)
            XCTAssertEqual(countRings(in: host), dual ? 0 : 2, "The preview and inspector both draw the selected ring")
        }
        await model.shutdown()
    }

    func testSingleDeepSeekHasNoEmptyRowBeforeSharedQuotaSettings() async throws {
        let suite = testDefaultsName("SettingsWindowTests.singleDeepSeek")
        defer { removeTestDefaults(suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = IslandModel(demo: true, defaults: defaults)
        var layout = CompactBarConfiguration.standard(enabled: [.deepseek])
        let item = try XCTUnwrap(layout.quotaItems.first)
        layout.quotas[item.rawValue] = .init(first: .init(.deepseek), show: .ringAndNumber)
        let pane = SettingsCollapsedBarPane(model: model, layout: .constant(layout), selection: .constant(item),
            providers: [.deepseek], openNotifications: {})
        let host = NSHostingView(rootView: VStack { pane }.frame(width: 720, height: 800).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(x: -3000, y: 0, width: 720, height: 800), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()

        let elements = accessibilityElements(in: host)
        func frame(for key: String, role: NSAccessibility.Role? = nil) throws -> CGRect {
            let text = L10n.text("layout.quota_component." + key)
            let label = try XCTUnwrap(elements.first {
                guard role == nil || $0.accessibilityRole?() == role else { return false }
                let value: String? = $0.accessibilityValue?()
                return value == text || $0.accessibilityLabel?() == text
            }, text)
            return try XCTUnwrap(label.accessibilityFrame?())
        }

        let gap = try frame(for: "show", role: .staticText).minY - frame(for: "shared").maxY
        // The control and row padding fit in this gap. A blank CardRows child adds at least 44 points.
        XCTAssertGreaterThan(gap, 0)
        XCTAssertLessThan(gap, 80)
        await model.shutdown()
    }

    private func accessibilityValues(_ role: NSAccessibility.Role, in node: AnyObject) -> [String] {
        accessibilityElements(in: node).compactMap { element -> String? in
            guard element.accessibilityRole?() == role else { return nil }
            return element.accessibilityValue?()
        }
    }

    private func accessibilityElements(in node: AnyObject) -> [AnyObject] {
        [node] + (node.accessibilityChildren?() ?? []).flatMap { accessibilityElements(in: $0 as AnyObject) }
    }

    func testGeneralIsFullyVisibleAboveTheFooterAtDefaultWindowSize() throws {
        _ = NSApplication.shared
        let services: [AgentProvider] = [.codex, .claude, .deepseek]
        let sidebar = MainWindowSidebar(selection: SettingsSelection(), open: { _ in }, services: services, searchable: services,
                                        isDisabled: { _ in false }, needsAttention: { _ in false })
        let host = NSHostingView(rootView: sidebar.frame(maxWidth: .infinity, alignment: .leading)
            .ignoresSafeArea(.container, edges: .top)
            .environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        let size = SettingsWindow.defaultContentSize
        XCTAssertEqual(size, CGSize(width: 980, height: 660))
        let window = SettingsWindow(contentRect: NSRect(origin: CGPoint(x: -2000, y: 0), size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        let scroll = try XCTUnwrap(scrollView(in: host))
        let pages = try XCTUnwrap(scroll.documentView)
        let list = window.convertToScreen(pages.convert(pages.bounds, to: nil))
        let clip = scroll.contentView
        let viewport = window.convertToScreen(clip.convert(clip.bounds, to: nil))
        XCTAssertEqual(host.bounds.size, size)
        XCTAssertTrue(viewport.contains(list), "All sidebar pages must fit above the footer without scrolling")

        // AppKit screen coordinates increase upwards. Hit just inside the bottom of the list.
        let bottom = CGPoint(x: list.midX, y: list.minY + 1)
        let lastRow = try XCTUnwrap(host.accessibilityHitTest(bottom)) as AnyObject
        XCTAssertEqual(lastRow.accessibilityRole?(), .button)
        XCTAssertEqual(lastRow.accessibilityLabel?(), SettingsPane.general.title)
        let frame = try XCTUnwrap(lastRow.accessibilityFrame?())
        XCTAssertTrue(viewport.contains(frame))
    }

    /// Help is one page with no scrolling: at the default window size every
    /// tab fits under the About header in this launch's language. The window's
    /// minimum height is the control that shows the measurement sees content.
    func testEveryHelpTabFitsTheDefaultWindowWithoutScrolling() throws {
        _ = NSApplication.shared
        let width = SettingsWindow.defaultContentSize.width - MainWindowSidebar.width - 1
        func overflow(_ tab: HelpTab, height: CGFloat) throws -> CGFloat {
            let page = MainPage {
                PageHeader(title: SettingsPane.about.title)
                MainSegmented(options: AboutTab.allCases.map { ($0, $0.title) }, selection: .constant(AboutTab.help),
                              label: SettingsPane.about.title)
                SettingsHelpPane(onShowWelcome: {}, openPane: { _ in }, tab: tab)
            }
            let size = CGSize(width: width, height: height)
            let host = NSHostingView(rootView: page.frame(width: size.width, height: size.height))
            host.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -3000, y: 0), size: size), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            // Let the card take its measured height before reading the page.
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            host.layoutSubtreeIfNeeded()

            func scrollView(in view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
            }
            let scroll = try XCTUnwrap(scrollView(in: host))
            let document = try XCTUnwrap(scroll.documentView)
            return document.frame.height - scroll.contentView.bounds.height
        }
        for tab in HelpTab.allCases {
            let spare = try overflow(tab, height: SettingsWindow.defaultContentSize.height)
            XCTAssertLessThanOrEqual(spare, 0.5, "\(tab) in \(L10n.language) must fit the default window without scrolling")
        }
        let key = IslandExpandMode.defaultsKey, saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(IslandExpandMode.click.rawValue, forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        XCTAssertLessThanOrEqual(try overflow(.everyday, height: SettingsWindow.defaultContentSize.height), 0.5,
                                 "The click wording fits too")
        XCTAssertGreaterThan(try overflow(.bar, height: 560), 0, "At the minimum height the page scrolls")
    }

    private final class ConsumingContentView: NSView {
        var received = 0
        override func performKeyEquivalent(with event: NSEvent) -> Bool { received += 1; return true }
    }
    private final class Delegate: NSObject, NSWindowDelegate {
        var closes = 0
        func windowWillClose(_ notification: Notification) {
            closes += 1
            (notification.object as? NSWindow)?.contentView = nil
        }
    }
    private func key(_ flags: NSEvent.ModifierFlags = [], code: UInt16 = 53, characters: String = "\u{1b}",
                     window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    func testEscapeUsesNativeCloseBeforeFocusedContentCanConsumeIt() throws {
        _ = NSApplication.shared
        let modifiers: [NSEvent.ModifierFlags?] = [[], .capsLock, nil]
        for flags in modifiers {
            let window = SettingsWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let delegate = Delegate(), content = ConsumingContentView()
            window.delegate = delegate; window.contentView = content
            if let flags { XCTAssertTrue(window.performKeyEquivalent(with: try key(flags, window: window))) }
            else { window.cancelOperation(nil) }
            XCTAssertEqual(delegate.closes, 1, "Esc and responder-chain cancel use the native close path")
            XCTAssertNil(window.contentView, "Esc must use the close path that releases Settings content")
            XCTAssertEqual(content.received, 0)
        }
    }

    func testEscapeCancelsInputMethodCompositionInsteadOfClosing() throws {
        _ = NSApplication.shared
        let window = SettingsWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let delegate = Delegate(), field = NSTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 24))
        window.delegate = delegate; window.contentView = field
        XCTAssertTrue(window.makeFirstResponder(field))
        field.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(field.hasMarkedText())
        _ = window.performKeyEquivalent(with: try key(window: window))
        XCTAssertEqual(delegate.closes, 0, "Esc while composing belongs to the input method")
        field.unmarkText()
        XCTAssertTrue(window.performKeyEquivalent(with: try key(window: window)))
        XCTAssertEqual(delegate.closes, 1, "Once composition ends, Esc closes Settings again")
    }

    func testModifiedEscapeReturnAndCommandWRetainTheirResponderChain() throws {
        _ = NSApplication.shared
        let window = SettingsWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let delegate = Delegate(), content = ConsumingContentView()
        window.delegate = delegate; window.contentView = content
        for modifiers: NSEvent.ModifierFlags in [.command, .option, .control, .shift] {
            XCTAssertTrue(window.performKeyEquivalent(with: try key(modifiers, window: window)))
        }
        XCTAssertTrue(window.performKeyEquivalent(with: try key(code: 36, characters: "\r", window: window)))
        XCTAssertTrue(window.performKeyEquivalent(with: try key(.command, code: 13, characters: "w", window: window)))
        XCTAssertEqual(content.received, 6)
        XCTAssertEqual(delegate.closes, 0)
    }
}
