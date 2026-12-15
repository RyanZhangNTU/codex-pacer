import PacerCore
import SwiftUI

enum CollapseExpandRow: String, CaseIterable {
    case hide = "show_expand.hide"
    case expand = "main.panel.expand"
    case popups = "show_expand.popups"

    /// Settings keeps pop-ups with the other alerts; the welcome guide shows
    /// them beside the island's own choices. Menu Bar mode has neither of those.
    static func shown(menuBar: Bool, welcome: Bool = false) -> [Self] {
        allCases.filter { $0 == .popups ? welcome : !menuBar }
    }
}

/// Position & Expand's lower half: how the island hides and opens, with a
/// preview. Menu Bar mode has neither, so the page leaves it out there.
struct SettingsCollapseExpandSection: View {
    @ObservedObject var model: IslandModel
    let attachesHere: Bool
    /// The top centre, or a moved island resting against a screen edge.
    private var canHide: Bool { IslandHiddenGeometry.canHide(attached: attachesHere, edge: model.dockedEdge) }

    var body: some View {
        MainCard(title: L10n.text("show_expand.collapse_expand")) {
            ForEach(CollapseExpandRow.shown(menuBar: false), id: \.self) { row in
                CollapseExpandControl(model: model, row: row, canHide: canHide)
            }
        }
        CollapseExpandPreview(settings: .init(hideMode: model.islandHideMode, canHide: canHide,
            notch: model.atHardwareNotch ? model.screenNotchSize : .zero,
            alerts: model.islandAlertPopups, expandMode: model.expandMode), appearance: model.appearance)
    }
}

struct CollapseExpandControl: View {
    @ObservedObject var model: IslandModel
    let row: CollapseExpandRow
    let canHide: Bool

    var body: some View {
        let title = L10n.text(row.rawValue)
        switch row {
        case .hide:
            CardRow(title: title, detail: canHide ? nil : L10n.text("show_expand.island_only"),
                    info: L10n.text("show_expand.hide_info")) {
                MainSegmented(options: IslandHideMode.allCases.map { ($0, L10n.text("show_expand." + $0.rawValue)) },
                              selection: $model.islandHideMode, label: title)
                    .disabled(!canHide)
            }
        case .expand:
            CardRow(title: title) {
                MainSegmented(options: IslandExpandMode.allCases.map { ($0, L10n.text("main.panel.expand." + $0.rawValue)) },
                              selection: $model.expandMode, label: title)
            }
        case .popups:
            CardToggle(title: title, info: L10n.text("show_expand.popups_info"),
                       isOn: $model.islandAlertPopups)
        }
    }
}
