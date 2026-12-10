import PacerCore
import SwiftUI

enum CollapseExpandRow: String, CaseIterable {
    case hide = "show_expand.hide"
    case expand = "main.panel.expand"
    case popups = "show_expand.popups"
    case retention = "reminders.retention"

    static func shown(menuBar: Bool, welcome: Bool = false) -> [Self] {
        allCases.filter { !(menuBar && ($0 == .hide || $0 == .expand)) && !(welcome && $0 == .retention) }
    }
}

struct SettingsCollapseExpandPane: View {
    @ObservedObject var model: IslandModel
    let attachesHere: Bool
    let menuBar: Bool
    @Binding var retention: Int
    /// The top centre, or a moved island resting against a screen edge.
    private var canHide: Bool { IslandHiddenGeometry.canHide(attached: attachesHere, edge: model.dockedEdge) }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if !menuBar {
                CollapseExpandPreview(settings: .init(hideMode: model.islandHideMode, canHide: canHide,
                    notch: model.atHardwareNotch ? model.screenNotchSize : .zero,
                    alerts: model.islandAlertPopups, expandMode: model.expandMode), appearance: model.appearance)
            }
            MainCard {
                ForEach(CollapseExpandRow.shown(menuBar: menuBar), id: \.self) { row in
                    if row == .retention {
                        CardPicker(title: L10n.text(row.rawValue), selection: $retention, options: [
                            (5, L10n.text("settings.five_minutes")), (15, L10n.text("settings.fifteen_minutes")),
                            (30, L10n.text("settings.thirty_minutes")), (60, L10n.text("settings.one_hour")),
                            (240, L10n.text("settings.four_hours")), (0, L10n.text("settings.until_clicked"))])
                    } else {
                        CollapseExpandControl(model: model, row: row, canHide: canHide)
                    }
                }
            }
        }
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
        case .retention:
            EmptyView()
        }
    }
}
