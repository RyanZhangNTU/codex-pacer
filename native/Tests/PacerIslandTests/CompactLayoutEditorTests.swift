import PacerMacSupport
import AppKit
import SwiftUI
import XCTest
@testable import PacerCore
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class CompactLayoutEditorTests: XCTestCase {
    private func fixture() throws -> (IslandModel, UserDefaults, String, URL) {
        let name = testDefaultsName("compact-editor-tests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-compact-editor-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults.set(directory.path, forKey: "codexHome")
        defaults.set(directory.path, forKey: "claudeHome")
        ProviderModules(codexMode: .enabled, claudeMode: .enabled).save(to: defaults)
        let model = IslandModel(demo: true, demoArguments: nil, defaults: defaults,
            installation: .init(codexInstalled: false, claudeInstalled: false),
            completionDismissalStore: CompletionDismissalStore(fileURL: directory.appendingPathComponent("dismissals.json")))
        return (model, defaults, name, directory)
    }

    func testChoosingAScreenPositionLeavesAutomaticModeAcrossDisplayChanges() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        var mode = IslandDisplayMode.automatic
        var position: IslandPosition?
        let pane = SettingsPositionPane(model: model, displayMode: Binding(get: { mode }, set: { mode = $0 }),
            position: Binding(get: { position }, set: { position = $0 }),
            displayID: .constant(0), fullscreen: .constant(false), positionPerDisplay: .constant(true), openLayout: {})
        model.screenNotchSize = .zero
        XCTAssertEqual(pane.customBinding.wrappedValue, .center)
        XCTAssertNil(position, "Showing the legacy Automatic choice must not save a position")
        for chosen in IslandPosition.allCases {
            mode = .automatic; position = nil
            pane.customBinding.wrappedValue = chosen
            XCTAssertEqual(mode, .floating, "Choosing even the already displayed Center is an explicit Custom choice")
            XCTAssertEqual(position, chosen)
            mode.save(to: defaults); position?.save(to: defaults)
            model.screenNotchSize = CGSize(width: 180, height: 36)
            XCTAssertFalse(IslandDisplayMode.load(from: defaults).layout(safeAreaTop: 36, hardwareNotchWidth: 180).attached,
                "A selected Custom position must stay floating when the island moves to a notched display")
            XCTAssertEqual(IslandPosition.load(from: defaults), chosen)
            model.screenNotchSize = .zero
        }
        await model.shutdown()
    }

    func testQuotaComponentsFollowEnabledProvidersWithoutDiscardingLayout() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        var layout = model.compactLayout
        let item = try XCTUnwrap(layout.quotaItems.first)
        layout.move(item, to: .leading, before: .tps)
        model.saveCompactConfiguration(layout)
        let configurations: [Set<AgentProvider>] = [[], [.codex], [.claude], [.codex, .claude]]
        for enabled in configurations {
            ProviderModules(codexMode: enabled.contains(.codex) ? .enabled : .disabled,
                claudeMode: enabled.contains(.claude) ? .enabled : .disabled).save(to: defaults)
            model.applySettings(sourceChanged: false)
            XCTAssertEqual(model.compactLayout, layout, "Applying module choices must keep the saved position and services")
            XCTAssertEqual(CompactIslandComponent.isVisible(item, model: model), !enabled.isEmpty)
            let snapshot = model.compactBarSnapshot(preview: layout)
            let editor = CompactLayoutEditor(model: model, layout: .constant(layout), providers: enabled, snapshot: snapshot)
            XCTAssertEqual(editor.liveItem(for: item), enabled.isEmpty ? nil : item)
            XCTAssertTrue(CompactIslandComponent.isVisible(.activity, model: model), "Tasks remain one global component")
            XCTAssertEqual(Set(model.enabledProviders), enabled)
        }
        await model.shutdown()
    }

    func testUnsavedQuotaMetricAndWindowPreviewDoesNotChangeSavedSelectionOrInventPace() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000); model.now = now
        let data = try JSONSerialization.data(withJSONObject: ["rateLimits": [
            "primary": ["usedPercent": 20, "windowDurationMins": 300, "resetsAt": now.addingTimeInterval(9000).timeIntervalSince1970],
            "secondary": ["usedPercent": 70, "windowDurationMins": 10080, "resetsAt": now.addingTimeInterval(151200).timeIntervalSince1970]]])
        model.quota = try QuotaSnapshot.decode(data, capturedAt: now)
        let primary = try XCTUnwrap(model.quota?.windows.first { $0.durationMinutes == 300 })
        defaults.set(primary.id, forKey: "quotaWindowID"); defaults.set("remaining", forKey: "compactMetric")
        var draft = model.compactLayout
        let item = try XCTUnwrap(draft.quotaItems.first)
        draft.quotas[item.rawValue] = .init(first: .init(.codex, period: .fiveHour), show: .numberOnly, numberFrom: .first)
        func preview() -> String? { model.compactBarSnapshot(preview: draft).output.item(item.rawValue)?.entries.first?.text }
        let originallySaved = defaults.data(forKey: CompactBarConfiguration.defaultsKey)
        XCTAssertEqual(preview(), "80%")
        draft.quotas[item.rawValue]?.number = .pace
        draft.quotas[item.rawValue]?.numberFrom = .second
        XCTAssertEqual(preview(), "120%")
        XCTAssertEqual(defaults.data(forKey: CompactBarConfiguration.defaultsKey), originallySaved)
        XCTAssertEqual(defaults.string(forKey: "quotaWindowID"), primary.id)
        XCTAssertEqual(defaults.string(forKey: "compactMetric"), "remaining")
        model.errorMessage = "Synthetic unavailable quota"
        XCTAssertEqual(preview(), "—")
        await model.shutdown()
    }

    func testInlineEditorFitsSettingsPaneAndFollowsProvidersWithoutSaving() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        var draft = CompactBarConfiguration.standard(enabled: [.codex])
        draft.hide(.tps); draft.hide(.warnings)
        let original = draft
        let binding = Binding(get: { draft }, set: { draft = $0 })
        func render(_ providers: [AgentProvider], name: String) async throws -> Data {
            let view = CompactLayoutEditor(model: model, layout: binding, providers: Set(providers),
                snapshot: model.compactBarSnapshot(preview: draft))
                .padding(16).frame(width: 524).background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: view)
            let size = host.fittingSize
            XCTAssertLessThanOrEqual(size.width, 525, "The editor must fit the sidebar Settings content, not its old 740-point sheet")
            let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 524, height: size.height),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.title = "Pacer synthetic layout check"; window.contentView = host
            host.frame = NSRect(x: 0, y: 0, width: 524, height: size.height); window.orderFront(nil)
            defer { window.orderOut(nil); window.close() }
            try await Task.sleep(nanoseconds: 100_000_000)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            if let path = ProcessInfo.processInfo.environment["PACER_UI_QA_OUTPUT"] {
                let output = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try png.write(to: output.appendingPathComponent(name + ".png"))
            }
            return png
        }
        let before = defaults.persistentDomain(forName: name) as NSDictionary?
        let codex = try await render([.codex], name: "compact-editor-codex")
        let none = try await render([], name: "compact-editor-none")
        XCTAssertNotEqual(codex, none, "A disabled quota keeps a placeholder in the editor")
        XCTAssertEqual(draft, original)
        XCTAssertEqual(defaults.persistentDomain(forName: name) as NSDictionary?, before, "Rendering drafts must not save Settings")
        await model.shutdown()
    }

    func testMenuBarStripDragCanMoveToEitherEndOfTheSameRow() throws {
        var layout = CompactBarConfiguration.menuBarStandard(enabled: [.claude])
        let quota = try XCTUnwrap(layout.quotaItems.first)
        let settings = layout.quotas
        func drag(_ item: CompactBarConfiguration.Item, to x: CGFloat) {
            let strip = CGRect(x: 0, y: 0, width: 524, height: 24)
            let chips = layout.trailing.enumerated().map { index, item in
                CompactEditorDropRegion(lane: .trailing, before: item,
                    frame: CGRect(x: 400 + index * 40, y: 0, width: 36, height: 22))
            }
            CompactEditorDropRegion.move(item, at: CGPoint(x: x, y: 12),
                regions: [.init(lane: .trailing, before: nil, frame: strip)] + chips, layout: &layout)
        }
        drag(.warnings, to: 50)
        XCTAssertEqual(layout.trailing, [.warnings, .activity, quota])
        drag(.activity, to: 523)
        XCTAssertEqual(layout.trailing, [.warnings, quota, .activity])
        XCTAssertTrue(layout.leading.isEmpty)
        XCTAssertEqual(layout.quotas, settings)
    }

    func testIconPickerOnlyAppearsAboveTheMenuBarPreviewAndSavesWithoutRearranging() async throws {
        let (model, defaults, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let providers = Set(model.enabledProviders)
        var draft = CompactBarConfiguration.menuBarStandard(enabled: [.codex])
        let second = try XCTUnwrap(draft.addQuota(enabled: [.claude]))
        draft.move(second, to: .trailing, before: .activity)
        model.saveMenuBarLayout(draft)
        let savedIsland = defaults.data(forKey: CompactBarConfiguration.defaultsKey)
        let island = CompactLayoutEditor(model: model, layout: .constant(draft), providers: providers,
                                         snapshot: model.compactBarSnapshot(preview: draft))
        XCTAssertNil(island.iconPicker)
        let islandSize = NSHostingView(rootView: island.frame(width: 524)).fittingSize
        XCTAssertEqual(islandSize.height, 122)

        let binding = Binding(get: { model.menuBarLayout }, set: { model.saveMenuBarLayout($0) })
        func editor() -> CompactLayoutEditor {
            CompactLayoutEditor(model: model, layout: binding, providers: providers,
                                snapshot: model.compactBarSnapshot(menuBar: true))
        }
        let picker = try XCTUnwrap(editor().iconPicker)
        XCTAssertEqual(picker.label, L10n.text("layout.icons"))
        XCTAssertEqual(picker.options.map(\.value), [.single, .separate])
        XCTAssertEqual(picker.options.map(\.title), [L10n.text("layout.icons.single"), L10n.text("layout.icons.separate")])
        XCTAssertEqual(picker.selection, .separate)
        let menuSize = NSHostingView(rootView: editor().frame(width: 524)).fittingSize
        XCTAssertGreaterThan(menuSize.height, islandSize.height)
        XCTAssertEqual(menuSize.width, islandSize.width)
        for mode in [CompactBarConfiguration.Icons.single, .separate] {
            picker.selection = mode
            draft.icons = mode
            XCTAssertEqual(editor().iconPicker?.selection, mode)
            XCTAssertEqual(model.menuBarLayout, draft)
            XCTAssertEqual(MenuBarLayout.load(from: defaults, enabled: providers), draft)
            XCTAssertEqual(NSHostingView(rootView: editor().frame(width: 524)).fittingSize, menuSize)
        }
        XCTAssertEqual(defaults.data(forKey: CompactBarConfiguration.defaultsKey), savedIsland)
        await model.shutdown()
    }

    func testSingleIconQuotaTileAndSelectionFollowTheModeWithoutChangingHiddenItems() async throws {
        let (model, _, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        var draft = CompactBarConfiguration()
        var selection: CompactBarConfiguration.Item?
        func library(menuBar: Bool = true) -> SettingsCollapsedBarPane.LibraryState {
            let pane = SettingsCollapsedBarPane(model: model, layout: Binding(get: { draft }, set: { draft = $0 }),
                selection: Binding(get: { selection }, set: { selection = $0 }),
                providers: [.codex, .claude], openNotifications: {}, menuBar: menuBar)
            return pane.libraryState(visible: model.compactBarSnapshot(preview: draft, menuBar: menuBar).output.trailing)
        }
        var menu: SettingsCollapsedBarPane.LibraryState { library() }
        XCTAssertEqual(menu.selected, .activity)
        XCTAssertFalse(menu.quotaTile.locked)
        XCTAssertFalse(menu.quotaTile.placed)
        XCTAssertNil(menu.quotaTile.count, "One Icon's quota tile is a check like the others")
        menu.quotaTile.toggle()
        let removed = try XCTUnwrap(draft.quotaItems.first)
        XCTAssertEqual(menu.selected, removed)
        XCTAssertTrue(menu.quotaTile.placed)
        XCTAssertFalse(menu.quotaTile.locked)
        menu.quotaTile.toggle()
        XCTAssertTrue(draft.quotaItems.isEmpty, "The check removes the quota the icon draws")
        menu.quotaTile.toggle()
        let first = try XCTUnwrap(draft.quotaItems.first)
        XCTAssertEqual(draft.quotaItems, [first])

        draft.icons = .separate
        XCTAssertFalse(menu.quotaTile.locked)
        menu.quotaTile.toggle()
        let second = try XCTUnwrap(selection)
        XCTAssertNotEqual(second, first)
        draft.trailing = [.status, .warnings, first, .tps, second, .firstOutput, .priceClock]
        let saved = draft
        XCTAssertEqual(menu.quotaTile.count, 2)
        XCTAssertEqual(menu.selected, second)
        draft.icons = .single
        selection = second
        XCTAssertEqual(menu.selected, first, "A selected quota follows the one the icon draws")
        XCTAssertEqual(library(menuBar: false).selected, second)
        for hidden in [CompactBarConfiguration.Item.status, .tps, .firstOutput, .priceClock] {
            selection = hidden
            XCTAssertEqual(menu.selected, .activity, "The first tile is selectable even when the badge is unplaced")
            XCTAssertEqual(library(menuBar: false).selected, hidden)
        }
        selection = .warnings
        XCTAssertEqual(menu.selected, .warnings)
        XCTAssertFalse(menu.quotaTile.locked)
        XCTAssertTrue(menu.quotaTile.placed)
        XCTAssertNil(menu.quotaTile.count)
        menu.quotaTile.select()
        menu.quotaTile.select()
        XCTAssertEqual(selection, first)
        XCTAssertEqual(menu.selected, first)
        XCTAssertFalse(library(menuBar: false).quotaTile.locked)
        XCTAssertEqual(library(menuBar: false).quotaTile.count, 2)
        draft.icons = .separate
        menu.quotaTile.select()
        XCTAssertEqual(menu.selected, second)
        XCTAssertEqual(draft, saved)
        await model.shutdown()
    }

    func testMenuBarPreviewFiltersOnlySingleIconChipsAndLeavesIslandProjectionAlone() async throws {
        let (model, _, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let providers = Set(model.enabledProviders)
        var draft = CompactBarConfiguration.menuBarStandard(enabled: [.codex])
        draft.icons = .single
        let first = try XCTUnwrap(draft.quotaItems.first)
        let second = try XCTUnwrap(draft.addQuota(enabled: [.claude]))
        draft.hide(.warnings)
        let saved = model.menuBarLayout
        let placed = draft.trailing
        let island = model.compactBarSnapshot(preview: draft)
        XCTAssertNil(island.menuBarFace)
        XCTAssertEqual(island.output.trailing, placed.map(\.rawValue))
        func preview(_ expected: [CompactBarConfiguration.Item], idleQuota: CompactBarConfiguration.Item) {
            let snapshot = model.compactBarSnapshot(preview: draft, menuBar: true)
            let editor = CompactLayoutEditor(model: model, layout: .constant(draft), providers: providers, snapshot: snapshot)
            XCTAssertEqual(editor.menuBarItems, draft.icons == .single ? [.activity, idleQuota] : placed)
            XCTAssertEqual(editor.menuBarItems.compactMap { editor.liveItem(for: $0) }, expected)
            XCTAssertEqual(snapshot.menuBarFace?.items, expected)
            XCTAssertEqual(draft.editorItems(in: .trailing, enabled: providers), placed)
            XCTAssertEqual(snapshot.output.editorTrailing, placed.map(\.rawValue))
            XCTAssertNotNil(snapshot.output.item(second.rawValue)?.quota)
        }
        preview([first], idleQuota: first)
        draft.quotas[first.rawValue] = .init(first: .init(.deepseek), second: .init(.codex))
        preview([first], idleQuota: first)
        draft.quotas[first.rawValue] = .init(first: .init(.deepseek))
        preview([second], idleQuota: second)
        var selection: CompactBarConfiguration.Item? = first
        let pane = SettingsCollapsedBarPane(model: model, layout: Binding(get: { draft }, set: { draft = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            providers: model.enabledProviders, openNotifications: {}, menuBar: true)
        var library: SettingsCollapsedBarPane.LibraryState {
            pane.libraryState(visible: model.compactBarSnapshot(preview: draft, menuBar: true).output.trailing)
        }
        XCTAssertEqual(library.selected, second, "A selected quota outside the slot follows the one the icon draws")
        library.quotaTile.select()
        XCTAssertEqual(selection, second)
        XCTAssertEqual(library.selected, second)
        XCTAssertTrue(library.quotaTile.selected)
        draft.quotas[second.rawValue] = .init(first: .init(.deepseek))
        preview([.activity], idleQuota: first)
        library.quotaTile.select()
        XCTAssertEqual(library.selected, first, "Keep the first placement editable when no quota is visible")
        draft.quotas[second.rawValue] = .init(first: .init(.claude))
        model.setDemoStage(.thinking)
        preview([.activity], idleQuota: second)
        library.quotaTile.select()
        XCTAssertEqual(library.selected, second, "The activity badge leaves the idle quota editable")
        draft.quotas[first.rawValue] = .init(first: .init(.codex))
        preview([.activity], idleQuota: first)
        draft.icons = .separate
        preview(placed, idleQuota: first)
        XCTAssertEqual(model.compactBarSnapshot(preview: draft).output.trailing, island.output.trailing)
        draft.trailing = [.status, .warnings, first, .tps, second, .firstOutput, .activity, .priceClock]
        draft.warnings = [.quotaDelay]
        model.errorMessage = "Synthetic quota failure"
        func editor() -> CompactLayoutEditor {
            CompactLayoutEditor(model: model, layout: .constant(draft), providers: providers.union([.deepseek]),
                                snapshot: model.compactBarSnapshot(preview: draft, menuBar: true))
        }
        XCTAssertEqual(editor().menuBarItems, draft.trailing)
        draft.icons = .single
        let single = editor()
        XCTAssertEqual(single.menuBarItems, [.warnings, first, .activity])
        XCTAssertEqual(single.snapshot.menuBarFace?.warningDot, true)
        XCTAssertNil(single.liveItem(for: .warnings))
        XCTAssertNil(single.liveItem(for: first))
        XCTAssertEqual(single.liveItem(for: .activity), .activity)
        XCTAssertEqual(model.menuBarLayout, saved)
        await model.shutdown()
    }
}
