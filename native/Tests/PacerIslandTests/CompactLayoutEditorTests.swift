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
            XCTAssertEqual(CompactIslandComponent.isVisible(item, model: model), enabled.count == 2)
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

    func testMenuBarEditorMatchesIslandDesktopWhenTheItemIsNarrow() async throws {
        let (model, _, name, directory) = try fixture()
        defer { removeTestDefaults(name); try? FileManager.default.removeItem(at: directory) }
        let providers = Set(model.enabledProviders)
        var draft = CompactBarConfiguration()
        draft.trailing = [.activity]
        let snapshot = model.compactBarSnapshot(preview: draft, menuBar: true)
        XCTAssertEqual(snapshot.output.trailing, [CompactBarConfiguration.Item.activity.rawValue])
        let editor = CompactLayoutEditor(model: model, layout: .constant(draft), providers: providers, snapshot: snapshot)
        let host = NSHostingView(rootView: editor.frame(width: 524))
        let island = CompactLayoutEditor(model: model, layout: .constant(draft), providers: providers,
                                         snapshot: model.compactBarSnapshot(preview: draft))
        XCTAssertEqual(host.fittingSize.height, 122)
        XCTAssertEqual(host.fittingSize, NSHostingView(rootView: island.frame(width: 524)).fittingSize)
        await model.shutdown()
    }
}
