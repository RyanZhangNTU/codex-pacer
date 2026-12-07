import AppKit
import PacerCore

struct MenuBarStatusIconState: Equatable {
    var hasAttention: Bool
    var isActive: Bool
    var hasUnreadCompletion: Bool
}

enum MenuBarStatusIcon {
    static let size = NSSize(width: 18, height: 18)

    static func image(for state: MenuBarStatusIconState) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let ink = NSColor.labelColor.cgColor
            context.setStrokeColor(ink)
            context.setFillColor(ink)
            context.setLineCap(.round)
            context.setLineJoin(.round)

            let center = CGPoint(x: 9.0, y: 7.0)
            let radius: CGFloat = 3.7
            let ringWidth: CGFloat = 2.05

            // Pacer "p" loop with a 45-degree notch in the upper-right for the pace tick.
            let ring = CGMutablePath()
            ring.addArc(center: center, radius: radius, startAngle: -.pi / 6, endAngle: .pi, clockwise: false)
            ring.addLine(to: CGPoint(x: center.x - radius, y: 14.5))
            ring.move(to: CGPoint(x: center.x - radius, y: center.y))
            ring.addArc(center: center, radius: radius, startAngle: .pi, endAngle: 5 * .pi / 3, clockwise: false)
            context.addPath(ring)
            context.setLineWidth(ringWidth)
            context.strokePath()

            // Pace tick cutting across the gap at -45 degrees.
            let unit = CGFloat(0.70710678)
            context.setLineWidth(1.35)
            context.move(to: CGPoint(x: center.x + 2.0 * unit, y: center.y - 2.0 * unit))
            context.addLine(to: CGPoint(x: center.x + 5.5 * unit, y: center.y - 5.5 * unit))
            context.strokePath()

            if state.hasAttention {
                let dot = CGRect(x: 13.0, y: 11.4, width: 4.2, height: 4.2)
                context.setFillColor(NSColor(srgbRed: 1.0, green: 0.62, blue: 0.04, alpha: 1.0).cgColor)
                context.fillEllipse(in: dot)
            } else if state.isActive || state.hasUnreadCompletion {
                let dot = CGRect(x: 13.4, y: 11.8, width: 3.4, height: 3.4)
                context.setFillColor(ink)
                if state.isActive {
                    context.fillEllipse(in: dot)
                } else {
                    context.setLineWidth(1.2)
                    context.strokeEllipse(in: dot.insetBy(dx: 0.5, dy: 0.5))
                }
            }
            return true
        }
        image.isTemplate = !state.hasAttention
        return image
    }

    @MainActor
    static func toolTip(for model: IslandModel) -> String {
        let base = "Codex Pacer"
        let running = model.overview.running.count
        let attention = model.pendingInputRequests.count
        if attention > 0 {
            return base + " · " + model.headerDisplayStatus
        }
        if running > 0 {
            return base + " · " + L10n.text("activity.running_count", running)
        }
        return base
    }
}
