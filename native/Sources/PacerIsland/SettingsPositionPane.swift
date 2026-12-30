import AppKit
import PacerCore
import SwiftUI

enum PositionRow: String, CaseIterable {
    case position = "settings.notch"
    case collapsedLayout = "layout.collapsed_link"
    case reset = "appearance.position_reset"
    case display = "settings.display_picker"
    case memory = "appearance.position_per_display"
    case menuBarLayout = "menu_bar.layout_link"
    case fullscreen = "settings.fullscreen"
    case menuBarWarning = "menu_bar.hidden"

    static func shown(menuBar: Bool, attached: Bool, iconVisible: Bool?) -> [Self] {
        if menuBar {
            return [.position] + (iconVisible == false ? [.menuBarWarning] : []) + [.menuBarLayout, .fullscreen]
        }
        return [.position, .collapsedLayout] + (attached ? [] : [.reset]) + [.display, .memory, .fullscreen]
    }
}

extension IslandDisplayMode {
    func attaches(at notchSize: CGSize) -> Bool {
        layout(safeAreaTop: notchSize.height, hardwareNotchWidth: notchSize.width).attached
    }
}

struct SettingsPositionPane: View {
    @ObservedObject var model: IslandModel
    @Binding var displayMode: IslandDisplayMode
    @Binding var position: IslandPosition?
    @Binding var displayID: Int
    @Binding var fullscreen: Bool
    @Binding var positionPerDisplay: Bool
    let openLayout: () -> Void

    private var isMenuBar: Bool { displayMode == .menuBar }
    private var attachesHere: Bool {
        displayMode.attaches(at: model.screenNotchSize)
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
        MainCard(titleTrailing: currentDisplay) {
            ForEach(PositionRow.shown(menuBar: isMenuBar, attached: attachesHere, iconVisible: model.menuBarItemVisible), id: \.self) { row in
                control(row)
            }
        }
    }

    @ViewBuilder private func control(_ row: PositionRow) -> some View {
        let title = L10n.text(row.rawValue)
        switch row {
        case .position:
            HStack(alignment: .top, spacing: 10) {
                SettingsPictureChoice(title: title, selected: attachesHere, artHeight: nil) { displayMode = .notch } art: {
                    ModeScene { WelcomeHoverScene(width: $0) }
                }
                SettingsPictureChoice(title: L10n.text("appearance.free_move"), selected: !attachesHere && !isMenuBar, artHeight: nil) {
                    customBinding.wrappedValue = customPosition
                } art: {
                    ModeScene { WelcomeDragScene(width: $0) }
                }
                SettingsPictureChoice(title: L10n.text("appearance.menu_bar"), selected: isMenuBar, artHeight: nil) {
                    displayMode = .menuBar
                } art: {
                    ModeScene { WelcomeMenuBarScene(model: model, width: $0) }
                }
            }
            .padding(.vertical, 6)
        case .reset:
            CardRow(title: L10n.text("appearance.free_move_detail")) {
                Button(title) { model.resetIslandPlacement() }
                    .buttonStyle(.main).disabled(!model.canResetIslandPlacement)
            }
        case .display:
            CardPicker(title: title, selection: $displayID, options: Self.displayOptions)
        case .memory:
            CardToggle(title: title, info: L10n.text("appearance.position_per_display_info"),
                       isOn: $positionPerDisplay)
        case .collapsedLayout, .menuBarLayout:
            CardRow(title: title) {
                Button(L10n.text("menu_bar.open_layout"), action: openLayout).buttonStyle(.link)
            }
        case .fullscreen:
            CardToggle(title: title, detail: isMenuBar ? L10n.text("menu_bar.fullscreen_detail") : nil, isOn: $fullscreen)
        case .menuBarWarning:
            MenuBarVisibilityWarning()
        }
    }

    static var displayOptions: [(Int, String)] {
        [(0, L10n.text("settings.main_display")), (DisplayIdentity.followPointer, L10n.text("settings.follow_pointer"))]
            + NSScreen.screens.map { (DisplayIdentity.number($0), $0.localizedName) }
    }

    /// While each display keeps its own place, the card names the display
    /// whose place it shows.
    private var currentDisplay: AnyView? {
        guard !isMenuBar, positionPerDisplay, NSScreen.screens.count > 1, let name = model.currentDisplayName else { return nil }
        return AnyView(Text(L10n.text("appearance.position_display", name)).font(.system(size: 11.5)).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle))
    }
}

struct MenuBarVisibilityWarning: View {
    var body: some View {
        Label(L10n.text("menu_bar.hidden"), systemImage: "exclamationmark.triangle")
            .font(.system(size: 12)).foregroundStyle(MainPalette.attention).fixedSize(horizontal: false, vertical: true)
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
