import SwiftUI
import PacerCore

/// Display-frame updates must not invalidate the activity model, task rows,
/// settings, or charts. Only the shell observes this presentation state.
@MainActor
final class IslandPresentation: ObservableObject {
    @Published var sample = IslandTransition.Sample.resting(at: .zero, expanded: false, hasBlackHeader: false)
    /// Keep the outgoing content through the last retract frame.
    @Published var alert: IslandAlert?
    @Published var alertCameraCenter: CGFloat = 0
    /// Where the alert sits: beside the notch, or in place of the collapsed island.
    @Published var alertPlacement: IslandAlertPlacement.Result?
    @Published var canvas = CGSize(width: IslandWidth.expandedRange.lowerBound, height: 510)

    var expansion: Double { min(1, max(0, sample.expansion)) }
    var contentVisibility: Double { sample.content }
    var blackOpacity: Double { sample.blackOpacity }
}

/// AppKit screen coordinates. Keep the drawing's half-point thickness even
/// when its borderless host window needs a whole-point enclosing rectangle.
enum HiddenIsland {
    static func frame(bar: CGRect, camera: CGRect, feedback: Bool) -> CGRect {
        let bounds = camera.isEmpty ? bar : camera
        let size: CGSize
        if camera.isEmpty {
            size = feedback ? CGSize(width: 52, height: 6) : CGSize(width: 44, height: 4.5)
        } else {
            size = feedback ? CGSize(width: 198, height: 37) : camera.size
        }
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.maxY - size.height, width: size.width, height: size.height)
    }
}
