import AppKit
import PacerCore
import SwiftUI

extension IslandAlert.Kind {
    func tint(light: Bool) -> Color {
        let rgb: Int = switch self {
        case .completed: light ? 0x13906F : 0x5FD0B0
        case .interrupted: light ? 0xC2453A : 0xFF8A7A
        case .waiting: light ? 0xB5690F : 0xF0B260
        }
        return Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

struct IslandAlertView: View {
    let alert: IslandAlert
    let face: IslandAlertMotion.Face
    let camera: Bool
    let light: Bool
    let open: () -> Void

    private var tint: Color { alert.latest.kind.tint(light: light) }
    private var size: CGSize { IslandAlertMotion.size(camera: camera) }

    var body: some View {
        Button(action: open) {
            ZStack(alignment: .bottom) {
                Color.clear
                HStack(spacing: 12) {
                    statusIcon.modifier(Reveal(face: face, index: 0))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(alert.title).font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(light ? Color.black : .white)
                            .modifier(Reveal(face: face, index: 1))
                        subtitle.font(.system(size: 12))
                            .modifier(Reveal(face: face, index: 2))
                    }
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    trailing.fixedSize().modifier(Reveal(face: face, index: 3))
                }
                .padding(.horizontal, 20)
                .frame(width: size.width, height: 72)
                .id(alert.id)
                .transition(.opacity)
            }
            .animation(.easeInOut(duration: 0.15), value: alert.id)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: alert.announcement))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
        .overlay(alignment: .bottom) {
            if let sweep = face.sweep {
                GeometryReader { proxy in
                    let radius: CGFloat = camera ? 33 : 30
                    let corners = IslandCorners(topLeft: 0, topRight: 0, bottomRight: radius, bottomLeft: radius)
                    IslandRimShape(corners: corners, sides: [.left, .bottom, .right], inset: 1)
                        .stroke(light ? Color.white : tint, lineWidth: 2)
                        .mask(alignment: .bottomLeading) {
                            LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 84, height: radius)
                                .offset(x: (proxy.size.width + 84) * sweep - 84)
                        }
                }
                .opacity(face.reveal(0))
                .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }

    private var subtitle: Text {
        let detail = Text(verbatim: alert.subtitle).foregroundColor(light ? .black.opacity(0.65) : .white.opacity(0.67))
        guard alert.items.count == 1 else { return detail }
        let model = Text(verbatim: alert.latest.model).foregroundColor(alert.latest.activity.provider.shade(light: light))
        return alert.subtitle.isEmpty ? model : model + Text(" · ").foregroundColor(.secondary) + detail
    }

    @ViewBuilder private var trailing: some View {
        if alert.latest.kind == .waiting {
            Text(alert.trailing).font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 12).frame(height: 30)
                .foregroundStyle(tint).background(tint.opacity(0.18), in: Capsule())
        } else {
            Text(alert.trailing).font(.system(size: 17, weight: .bold)).foregroundStyle(tint)
        }
    }

    private var statusIcon: some View {
        ZStack {
            Circle().fill(tint.opacity(0.15))
            switch alert.latest.kind {
            case .waiting:
                Circle().stroke(tint.opacity(0.7 * face.pulse), lineWidth: 1.5)
                    .scaleEffect(0.76 + 0.21 * face.pulse)
                Image(systemName: "hand.raised.fill").font(.system(size: 17, weight: .semibold))
            case .completed, .interrupted:
                if alert.latest.kind == .completed {
                    Circle().trim(from: 0, to: face.ring)
                        .stroke(style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .frame(width: 25, height: 25).rotationEffect(.degrees(-90))
                        .opacity(1 - face.mark)
                }
                AlertMark(check: alert.latest.kind == .completed)
                    .trim(from: 0, to: alert.latest.kind == .completed ? face.mark : face.ring)
                    .stroke(style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    .frame(width: 19, height: 15)
            }
        }
        .foregroundStyle(tint)
        .frame(width: 40, height: 40)
    }

    private struct Reveal: ViewModifier {
        let face: IslandAlertMotion.Face
        let index: Int
        func body(content: Content) -> some View {
            let visibility = face.reveal(index)
            content.opacity(visibility)
                .blur(radius: face.reduced ? 0 : 8 * (1 - visibility))
                .scaleEffect(face.scale(index))
        }
    }

    private struct AlertMark: Shape {
        let check: Bool
        func path(in rect: CGRect) -> Path {
            Path { path in
                if check {
                    path.move(to: CGPoint(x: 0, y: rect.midY))
                    path.addLine(to: CGPoint(x: rect.width * 0.36, y: rect.maxY))
                    path.addLine(to: CGPoint(x: rect.maxX, y: 0))
                } else {
                    let inset = (rect.width - rect.height) / 2
                    path.move(to: CGPoint(x: inset, y: 0))
                    path.addLine(to: CGPoint(x: rect.width - inset, y: rect.maxY))
                    path.move(to: CGPoint(x: rect.width - inset, y: 0))
                    path.addLine(to: CGPoint(x: inset, y: rect.maxY))
                }
            }
        }
    }
}

/// Depth outside the shell must neither enlarge its hover target nor tint the
/// desktop sampled by Liquid Glass. This child window only paints outside it.
final class IslandAlertDepthPanel: NSPanel {
    private let depthView = DepthView()

    init(above island: NSWindow) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .statusBar
        isReleasedWhenClosed = false
        contentView = depthView
        depthView.setAccessibilityElement(false)
        // Glass refracts nearby pixels in windows behind it, including pixels outside its outline.
        island.addChildWindow(self, ordered: .above)
    }

    override var canBecomeKey: Bool { false }

    func show(shell: CGRect, shape: UnevenRoundedRectangle, depth: Double, glow: Double, tint: NSColor) {
        let padding: CGFloat = 68
        let frame = CGRect(x: shell.minX - padding, y: shell.minY - padding,
                           width: shell.width + 2 * padding, height: shell.height + padding)
        if self.frame != frame { setFrame(frame, display: false) }
        depthView.shell = convertFromScreen(shell)
        depthView.shape = shape
        depthView.depth = depth
        depthView.glow = glow
        depthView.tint = tint
        depthView.needsDisplay = true
        if !isVisible { orderFront(nil) }
    }

    private final class DepthView: NSView {
        var shell = CGRect.zero
        var shape = UnevenRoundedRectangle()
        var depth = 0.0, glow = 0.0
        var tint = NSColor.clear

        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            context.clear(dirtyRect)
            // Map the actual SwiftUI outline (Y down) into the panel (Y up).
            let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: shell.minX, ty: shell.maxY)
            let outline = shape.path(in: CGRect(origin: .zero, size: shell.size)).applying(flip).cgPath
            context.addRect(bounds)
            context.addPath(outline)
            context.clip(using: .evenOdd)
            context.setShadow(offset: CGSize(width: 0, height: -14), blur: 34,
                              color: NSColor.black.withAlphaComponent(0.32 * depth).cgColor)
            context.setFillColor(NSColor.black.cgColor)
            context.addPath(outline)
            context.fillPath()
            // Cast only the softened ellipse into view, keeping its solid core offscreen.
            context.clip(to: CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: shell.minY - bounds.minY))
            let offset: CGFloat = bounds.height + 64
            context.setShadow(offset: CGSize(width: 0, height: -offset), blur: 16,
                              color: tint.withAlphaComponent(glow).cgColor)
            context.fillEllipse(in: CGRect(x: shell.midX - 140, y: shell.minY - 16 + offset, width: 280, height: 24))
        }
    }
}
