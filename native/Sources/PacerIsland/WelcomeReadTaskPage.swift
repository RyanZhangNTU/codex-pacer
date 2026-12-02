import PacerCore
import SwiftUI

struct WelcomeReadTaskPage: View {
    var body: some View {
        VStack(spacing: 0) {
            WelcomePageTitle(key: "welcome.task.title")
            TaskRowGuide(style: .welcome).padding(.top, 18)
        }
        .frame(width: 640).padding(.top, 34)
    }
}

/// A sample task line with its six parts numbered, what each part means, and
/// the faces its icon takes. The parts light up in turn until one is picked.
/// The welcome guide shows it as a page; Help shows it a little smaller.
struct TaskRowGuide: View {
    enum Style { case welcome, help }
    let style: Style
    @Environment(\.pacerAccent) private var accent
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var focus: TaskRowGuidePart?
    @State private var pickedPart = false
    @State private var now = Date()

    private let parts = TaskRowGuidePart.allCases
    private let ink = PacerPalette(isLight: false)
    private let card = Color(white: 0.055)
    private var autoplays: Bool { !reduceMotion && !pickedPart }

    var body: some View {
        VStack(spacing: 0) {
            example
            legend.padding(.top, style == .welcome ? 16 : 12)
            states.padding(.top, style == .welcome ? 20 : 12)
        }
        .task(id: autoplays) {
            guard autoplays else { return }
            var index = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(2400)) } catch { return }
                guard !Task.isCancelled, !pickedPart else { return }
                index = (index + 1) % (parts.count + 1)
                withAnimation(.easeInOut(duration: 0.28)) {
                    focus = index == 0 ? nil : parts[index - 1]
                }
            }
        }
    }

    private func sample(_ state: DemoScenario.WelcomeTaskState) -> ActivityTaskRowPresentation {
        ActivityTaskRowPresentation(activity: DemoScenario.welcomeTask(state, at: now), unread: true,
            options: .init(progressRingProviders: [.codex]), at: now)
    }

    private var example: some View {
        let scale: CGFloat = style == .welcome ? 1.55 : 1.4
        let width: CGFloat = 392
        let height = TaskRowView.height(.twoLine)
        return TaskRowView(presentation: sample(.estimated), group: nil, now: now, enabled: false, accent: accent,
                           showsGuideParts: true, guideFocus: focus, previewPalette: ink, action: {})
            .frame(width: width, height: height)
            .scaleEffect(scale)
            .frame(width: width * scale, height: height * scale)
            .padding(.horizontal, 14).padding(.vertical, style == .welcome ? 22 : 16)
            .background(card, in: RoundedRectangle(cornerRadius: 18))
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.22), radius: 14, y: 8)
            .environment(\.pacerPreviewPalette, ink)
            .overlayPreferenceValue(TaskRowGuideAnchors.self) { anchors in
                GeometryReader { geometry in
                    ForEach(Array(parts.enumerated()), id: \.element) { index, part in
                        if let anchor = anchors[part] {
                            pin(part, number: index + 1).position(pinPosition(part, bounds: geometry[anchor]))
                        }
                    }
                }
            }
    }

    private func pin(_ part: TaskRowGuidePart, number: Int) -> some View {
        Button { pick(part) } label: {
            GuideNumber(number: number, active: focus == nil || focus == part, onPicture: true)
                .overlay { Circle().strokeBorder(card, lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(number). \(L10n.text(titleKey(part)))")
        .accessibilityAddTraits(focus == part ? .isSelected : [])
    }

    private func pinPosition(_ part: TaskRowGuidePart, bounds: CGRect) -> CGPoint {
        switch part {
        case .progress: CGPoint(x: bounds.minX, y: bounds.minY - 5)
        case .context: CGPoint(x: bounds.minX, y: bounds.maxY + 5)
        case .status, .speed: CGPoint(x: bounds.minX, y: bounds.minY - 5)
        case .time: CGPoint(x: bounds.maxX + 2, y: bounds.minY - 7)
        case .model: CGPoint(x: bounds.maxX + 2, y: bounds.maxY + 6)
        }
    }

    private var legend: some View {
        GuideLegend(items: parts.map { .init(title: L10n.text(titleKey($0)), detail: L10n.text(titleKey($0) + "_detail")) },
                    focus: focus.flatMap(parts.firstIndex), columnSpacing: style == .welcome ? 10 : 8,
                    rowSpacing: style == .welcome ? 13 : 4, itemPadding: style == .welcome ? 8 : 6) { pick(parts[$0]) }
    }

    private func titleKey(_ part: TaskRowGuidePart) -> String { "welcome.task." + part.rawValue }

    private var states: some View {
        let palette = PacerPalette(isLight: colorScheme == .light)
        return VStack(alignment: .leading, spacing: style == .welcome ? 10 : 9) {
            Text(L10n.text("welcome.task.states"))
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.leading, 10).accessibilityAddTraits(.isHeader)
            HStack(spacing: 0) {
                ForEach(DemoScenario.WelcomeTaskState.allCases, id: \.self) { state in
                    let row = sample(state)
                    VStack(spacing: 6) {
                        TaskStatusIconView(id: row.activity.id + "-state", ring: row.progressRing, face: TaskRowView.face(row),
                            contextFraction: row.contextLevel?.fraction, compactingSince: row.compactingSince,
                            color: TaskRowView.color(row, palette: palette), animates: !reduceMotion, completionPulseOnly: true)
                            .frame(width: 28, height: 28).scaleEffect(CGFloat(30) / 28)
                            .frame(width: 30, height: 30)
                            .environment(\.pacerPreviewPalette, palette)
                            .accessibilityHidden(true)
                        Text(L10n.text("welcome.task.state." + state.rawValue))
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 10)
        }
    }

    private func pick(_ part: TaskRowGuidePart) {
        withAnimation(.easeInOut(duration: 0.28)) {
            focus = pickedPart && focus == part ? nil : part
            pickedPart = true
        }
    }
}
