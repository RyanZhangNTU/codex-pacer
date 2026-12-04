import Foundation

/// Where a hidden island waits. At the top centre it tucks into the camera
/// notch, or leaves a short line at the top of the screen. Against any other
/// screen edge it leaves the line on the side the bar or strip rests against:
/// across a top or bottom edge, upright beside a side strip. A free bar does
/// not hide. AppKit coordinates, as in `IslandGeometry`.
public enum IslandHiddenGeometry {
    public static let line = CGSize(width: 44, height: 4.5)
    public static let hoverLine = CGSize(width: 52, height: 6)
    /// The notch's hover feedback reaches a little past the housing.
    public static let hoverNotch = CGSize(width: 198, height: 37)

    /// The top centre, or a bar or strip against a screen edge.
    public static func canHide(attached: Bool, edge: IslandPlacement.Edge?) -> Bool {
        attached || (edge.map { $0 != .free } ?? false)
    }

    /// `edge` is nil for the island at the top centre; `camera` is its housing,
    /// when the screen has one. Nil for a free bar, which never hides.
    public static func frame(bar: CGRect, edge: IslandPlacement.Edge?, camera: CGRect?, feedback: Bool) -> CGRect? {
        let housing = camera.flatMap { $0.isEmpty ? nil : $0 }
        if edge == nil, let housing {
            guard feedback else { return housing }
            return CGRect(x: housing.midX - hoverNotch.width / 2, y: housing.maxY - hoverNotch.height,
                          width: hoverNotch.width, height: hoverNotch.height)
        }
        let across = feedback ? hoverLine : line, upright = CGSize(width: across.height, height: across.width)
        switch edge ?? .top {
        case .top: return CGRect(x: bar.midX - across.width / 2, y: bar.maxY - across.height, width: across.width, height: across.height)
        case .bottom: return CGRect(x: bar.midX - across.width / 2, y: bar.minY, width: across.width, height: across.height)
        case .left: return CGRect(x: bar.minX, y: bar.midY - upright.height / 2, width: upright.width, height: upright.height)
        case .right: return CGRect(x: bar.maxX - upright.width, y: bar.midY - upright.height / 2, width: upright.width, height: upright.height)
        case .free: return nil
        }
    }
}
