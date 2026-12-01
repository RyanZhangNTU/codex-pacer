import AppKit
import PacerCore
import SwiftUI

/// The sidebar searches the same sections and rows that the pane renders.
enum ShowExpandSection: String, CaseIterable {
    case position = "appearance.position"
    case visibility = "show_expand.visibility"
    case opening = "show_expand.opening"
    case alerts = "show_expand.alerts"

    enum Row: String {
        case position = "settings.notch"
        case reset = "appearance.position_reset"
        case display = "settings.display_picker"
        case memory = "appearance.position_per_display"
        case hide = "show_expand.hide"
        case fullscreen = "settings.fullscreen"
        case expand = "main.panel.expand"
        case popups = "show_expand.popups"
        case retention = "reminders.retention"
    }
    var rows: [Row] {
        switch self {
        case .position: [.position, .reset, .display, .memory]
        case .visibility: [.hide, .fullscreen]
        case .opening: [.expand]
        case .alerts: [.popups, .retention]
        }
    }
    static var searchTerms: String {
        let labels = allCases.flatMap { [$0.rawValue] + $0.rows.map(\.rawValue) }
        let choices = ["appearance.free_move", "settings.main_display", "show_expand.never", "show_expand.idle",
                       "show_expand.always", "main.panel.expand.hover", "main.panel.expand.click"]
        return (labels + choices + ["main.search.showExpand"]).map { L10n.text($0) }.joined(separator: " ")
    }
}

struct SettingsShowExpandPane: View {
    @ObservedObject var model: IslandModel
    @Binding var displayMode: IslandDisplayMode
    @Binding var position: IslandPosition?
    @Binding var displayID: Int
    @Binding var fullscreen: Bool
    @Binding var positionPerDisplay: Bool
    @Binding var retention: Int

    private var attachesHere: Bool {
        displayMode.layout(safeAreaTop: model.screenNotchSize.height, hardwareNotchWidth: model.screenNotchSize.width).attached
    }
    /// Before a choice, the island attaches only around a notch, so the tile
    /// that matches what the island shows here is the selected one.
    private var customPosition: IslandPosition { .custom(saved: position, attached: attachesHere) }
    var customBinding: Binding<IslandPosition> {
        Binding(get: { customPosition }, set: {
            position = $0
            displayMode = .floating
        })
    }

    var body: some View {
        ForEach(ShowExpandSection.allCases, id: \.self) { section in
            MainCard(title: L10n.text(section.rawValue), titleTrailing: section == .position ? currentDisplay : nil) {
                ForEach(section.rows.filter { $0 != .reset || !attachesHere }, id: \.self) { row in
                    control(row)
                }
            }
        }
    }

    @ViewBuilder private func control(_ row: ShowExpandSection.Row) -> some View {
        let title = L10n.text(row.rawValue)
        switch row {
        case .position:
            HStack(alignment: .top, spacing: 10) {
                SettingsPictureChoice(title: title, selected: attachesHere, artHeight: nil) { displayMode = .notch } art: {
                    ModeScene { WelcomeHoverScene(width: $0) }
                }
                SettingsPictureChoice(title: L10n.text("appearance.free_move"), selected: !attachesHere, artHeight: nil) {
                    customBinding.wrappedValue = customPosition
                } art: {
                    ModeScene { WelcomeDragScene(width: $0) }
                }
            }
            .padding(.vertical, 6)
        case .reset:
            CardRow(title: L10n.text("appearance.free_move_detail")) {
                Button(title) { model.resetIslandPlacement() }
                    .buttonStyle(.main).disabled(!model.canResetIslandPlacement)
            }
        case .display:
            CardPicker(title: title, selection: $displayID,
                       options: [(0, L10n.text("settings.main_display"))] + NSScreen.screens.map { screen in
                           ((screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? 0, screen.localizedName)
                       })
        case .memory:
            CardToggle(title: title, info: L10n.text("appearance.position_per_display_info"),
                       isOn: $positionPerDisplay)
        case .hide:
            CardRow(title: title, detail: attachesHere ? nil : L10n.text("show_expand.island_only"),
                    info: L10n.text("show_expand.hide_info")) {
                MainSegmented(options: IslandHideMode.allCases.map { ($0, L10n.text("show_expand." + $0.rawValue)) },
                              selection: $model.islandHideMode, label: title)
                    .disabled(!attachesHere)
            }
        case .fullscreen:
            CardToggle(title: title, isOn: $fullscreen)
        case .expand:
            CardRow(title: title) {
                MainSegmented(options: IslandExpandMode.allCases.map { ($0, L10n.text("main.panel.expand." + $0.rawValue)) },
                              selection: $model.expandMode, label: title)
            }
        case .popups:
            CardToggle(title: title, info: L10n.text("show_expand.popups_info"),
                       isOn: $model.islandAlertPopups)
        case .retention:
            CardPicker(title: title, selection: $retention, options: [
                (5, L10n.text("settings.five_minutes")), (15, L10n.text("settings.fifteen_minutes")),
                (30, L10n.text("settings.thirty_minutes")), (60, L10n.text("settings.one_hour")),
                (240, L10n.text("settings.four_hours")), (0, L10n.text("settings.until_clicked"))])
        }
    }

    /// While each display keeps its own place, the card names the display
    /// whose place it shows.
    private var currentDisplay: AnyView? {
        guard positionPerDisplay, NSScreen.screens.count > 1, let name = model.currentDisplayName else { return nil }
        return AnyView(Text(L10n.text("appearance.position_display", name)).font(.system(size: 11.5)).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle))
    }
}

/// The welcome guide's mode scenes, scaled to the tile's width.
private struct ModeScene<Scene: View>: View {
    @ViewBuilder let scene: (CGFloat) -> Scene

    var body: some View {
        Color.clear.aspectRatio(528 / 352, contentMode: .fit)
            .overlay(GeometryReader { scene($0.size.width) })
            .frame(maxWidth: 240)
    }
}
