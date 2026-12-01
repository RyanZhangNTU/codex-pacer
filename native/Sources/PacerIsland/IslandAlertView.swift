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
        return alertColor(rgb)
    }
}

private func alertColor(_ rgb: Int) -> Color {
    Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
}

struct IslandAlertView: View {
    let alert: IslandAlert
    let face: IslandAlertMotion.Face
    let camera: Bool
    var notch: CGSize = .zero
    var cameraOffset: CGFloat = 0
    let light: Bool
    let open: () -> Void

    private var tint: Color { alert.latest.kind.tint(light: light) }
    private var size: CGSize { IslandAlertMotion.size(camera: camera) }

    var body: some View {
        Button(action: open) {
            Group {
                if camera { cameraContent } else { legacyContent }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: alert.announcement(camera: camera)))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
    }

    private var legacyContent: some View {
        ZStack(alignment: .bottom) {
            Color.clear
            HStack(spacing: 12) {
                statusIcon.opacity(face.reveal(0))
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
    }

    private var cameraContent: some View {
        Color.clear.overlay(alignment: .top) {
            VStack(spacing: 4) {
                wings
                detailRow
            }
            .frame(width: size.width)
            .id(alert.id)
            .transition(.opacity)
        }
        .overlay(alignment: .top) {
            if !alert.summary.isEmpty {
                summaryRow
                    .modifier(Reveal(face: face, index: 2 + alert.latest.columns.count, rise: -6))
                    .offset(y: 84)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: alert.id)
        .animation(.easeInOut(duration: 0.15), value: alert.summary.isEmpty)
    }

    /// The task leads, as the thing to read first; its app sits on the
    /// trailing wing.
    private var wings: some View {
        let provider = alert.latest.activity.provider
        let wingWidth = (size.width - notch.width) / 2 - 16 - 8
        return HStack(spacing: 0) {
            Text(verbatim: alert.latest.name)
                .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(alertColor(0xF5F5F7))
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(Reveal(face: face, index: 0, slide: 16))
                .frame(width: max(0, wingWidth + cameraOffset), alignment: .leading)
                .clipped()
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                ProviderAppIcon(provider: provider, size: 20)
                Text(provider.displayName).font(.system(size: 13.5, weight: .medium)).foregroundStyle(alertColor(0xE9E9EE))
            }
            .modifier(Reveal(face: face, index: 1, slide: -16))
            .frame(width: max(0, wingWidth - cameraOffset), alignment: .trailing)
            .clipped()
        }
        .lineLimit(1).truncationMode(.tail)
        .frame(width: size.width - 32, height: notch.height)
    }

    private var detailRow: some View {
        let columns = alert.latest.columns
        let unit = (size.width - 24) / CGFloat(max(1, columns.count))
        return HStack(spacing: 0) {
            ForEach(columns.indices, id: \.self) { index in
                let column = columns[index]
                columnBody(column)
                    .padding(.horizontal, 6)
                    .frame(width: unit, height: 42)
                    .overlay(alignment: .leading) {
                        if index > 0 { Color.white.opacity(0.12).frame(width: 1) }
                    }
                    .modifier(Reveal(face: face, index: 2 + index, rise: -6))
            }
        }
        .lineLimit(1)
    }

    @ViewBuilder private func columnBody(_ column: IslandAlert.Item.Column) -> some View {
        switch column {
        case .status:
            Group {
                HStack(spacing: 7) {
                    cameraStatusIcon
                    Text(alert.latest.status).font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(tint)
            }
        case .model(let name, let effort):
            Group {
                HStack(spacing: 6) {
                    Text(name).fontWeight(.semibold)
                    if let effort { Text(effort).opacity(0.62).fixedSize() }
                }
                .font(.system(size: 16))
                .foregroundStyle(alert.latest.activity.provider.shade(light: false))
            }
        case .speed(let value):
            Group {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text(value).font(.system(size: 22, weight: .semibold).monospacedDigit()).foregroundStyle(alertColor(0xF5F5F7))
                    Text(" t/s").font(.system(size: 13)).foregroundStyle(alertColor(0x8E8E93))
                }
            }
        case .time(let value):
            Group {
                numberText(value, font: .system(size: 22, weight: .semibold).monospacedDigit(), color: alertColor(0xF5F5F7))
                    .font(.system(size: 13)).foregroundStyle(alertColor(0x8E8E93))
            }
        }
    }

    private var cameraStatusIcon: some View {
        let halo = face.halo
        return ZStack {
            Circle().strokeBorder(tint, lineWidth: 1.2).scaleEffect(halo.scale).opacity(halo.opacity)
            Circle().fill(tint.opacity(0.18))
            CameraStatusMark(kind: alert.latest.kind)
                .trim(from: 0, to: face.mark)
                .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                .frame(width: 10, height: 10)
        }
        .frame(width: 18, height: 18)
    }

    private var summaryRow: some View {
        HStack(spacing: 12) {
            Text(L10n.text("island_alert.summary.also"))
            ForEach(alert.summary, id: \.kind) { group in
                let tint = group.kind.tint(light: false)
                HStack(spacing: 5) {
                    Circle().fill(tint).frame(width: 6, height: 6)
                    numberText(group.text, font: .system(size: 12, weight: .semibold), color: tint)
                }
            }
        }
        .font(.system(size: 12)).foregroundStyle(alertColor(0xA1A1A6))
        .lineLimit(1)
        .padding(.top, 2)
        .frame(width: size.width - 32, height: 24)
        .overlay(alignment: .top) { Color.white.opacity(0.09).frame(height: 1) }
    }

    /// Style the digits without imposing an order or spacing on localized units.
    private func numberText(_ text: String, font: Font, color: Color) -> Text {
        var styled = AttributedString(text)
        for range in text.ranges(of: #/[0-9]+/#) {
            guard let range = Range(range, in: styled) else { continue }
            styled[range].font = font
            styled[range].foregroundColor = color
        }
        return Text(styled)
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

    /// The disc pops in, then the mark draws itself and one ring leaves it.
    /// A waiting alert's hand waves instead of drawing a mark.
    private var statusIcon: some View {
        let halo = face.halo
        return ZStack {
            Circle().stroke(tint, lineWidth: 1.5)
                .scaleEffect(halo.scale).opacity(halo.opacity)
            Circle().fill(tint.opacity(0.16)).scaleEffect(face.badge)
            switch alert.latest.kind {
            case .waiting:
                Image(systemName: "hand.raised.fill").font(.system(size: 17, weight: .semibold))
                    .rotationEffect(.degrees(face.wave), anchor: .bottom)
                    .scaleEffect(face.badge)
            case .completed, .interrupted:
                AlertMark(check: alert.latest.kind == .completed)
                    .trim(from: 0, to: face.mark)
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
        var slide: Double = 0
        var rise: Double = 0
        func body(content: Content) -> some View {
            content.opacity(face.reveal(index))
                .blur(radius: face.blur(index))
                .scaleEffect(face.scale(index))
                .offset(x: face.offset(index, distance: slide), y: face.offset(index, distance: rise))
        }
    }

    private struct CameraStatusMark: Shape {
        let kind: IslandAlert.Kind
        func path(in rect: CGRect) -> Path {
            Path { path in
                func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                    CGPoint(x: rect.minX + x * rect.width / 10, y: rect.minY + y * rect.height / 10)
                }
                switch kind {
                case .completed:
                    path.move(to: point(2.4, 5.3))
                    path.addLine(to: point(4.3, 7.1))
                    path.addLine(to: point(7.8, 3.2))
                case .interrupted:
                    path.move(to: point(3, 3))
                    path.addLine(to: point(7, 7))
                    path.move(to: point(7, 3))
                    path.addLine(to: point(3, 7))
                case .waiting:
                    path.move(to: point(5, 2.6))
                    path.addLine(to: point(5, 5.6))
                    path.move(to: point(5, 7.4))
                    path.addLine(to: point(5, 7.5))
                }
            }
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
            context.setShadow(offset: CGSize(width: 0, height: -offset), blur: 18,
                              color: tint.withAlphaComponent(glow).cgColor)
            context.fillEllipse(in: CGRect(x: shell.midX - shell.width * 0.31, y: shell.minY - 12 + offset,
                                           width: shell.width * 0.62, height: 18))
        }
    }
}
