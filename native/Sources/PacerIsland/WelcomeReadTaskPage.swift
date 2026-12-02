import PacerCore
import SwiftUI

struct WelcomeReadTaskPage: View {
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
            WelcomePageTitle(key: "welcome.task.title")
            example.padding(.top, 18)
            legend.padding(.top, 16)
            states.padding(.top, 20)
        }
        .frame(width: 640).padding(.top, 34)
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
        let scale: CGFloat = 1.55
        let width: CGFloat = 392
        let height = TaskRowView.height(.twoLine)
        return TaskRowView(presentation: sample(.estimated), group: nil, now: now, enabled: false, accent: accent,
                           showsGuideParts: true, guideFocus: focus, previewPalette: ink, action: {})
            .frame(width: width, height: height)
            .scaleEffect(scale)
            .frame(width: width * scale, height: height * scale)
            .padding(.horizontal, 14).padding(.vertical, 22)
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
            numberBadge(number, active: focus == nil || focus == part, pin: true)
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
        Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 13) {
            GridRow {
                legendItem(.progress, number: 1)
                legendItem(.context, number: 2)
                legendItem(.status, number: 3)
            }
            GridRow {
                legendItem(.speed, number: 4)
                legendItem(.time, number: 5)
                legendItem(.model, number: 6)
            }
        }
    }

    private func legendItem(_ part: TaskRowGuidePart, number: Int) -> some View {
        Button { pick(part) } label: {
            HStack(alignment: .top, spacing: 9) {
                numberBadge(number, active: focus == part, pin: false)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text(titleKey(part))).font(.system(size: 13, weight: .semibold))
                    Text(L10n.text(titleKey(part) + "_detail")).font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(width: (640 - 20) / 3, alignment: .topLeading)
            .background(MainPalette.fill.opacity(focus == part ? 1 : 0), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(focus == part ? .isSelected : [])
    }

    private func titleKey(_ part: TaskRowGuidePart) -> String { "welcome.task." + part.rawValue }

    private func numberBadge(_ number: Int, active: Bool, pin: Bool) -> some View {
        Text(number.formatted()).font(.system(size: pin ? 11.5 : 11, weight: .bold))
            .foregroundStyle(active || pin ? Color.white : .primary)
            .frame(width: 18, height: 18)
            .background {
                ZStack {
                    Circle().fill(pin ? Color.white.opacity(0.18) : MainPalette.button)
                    Circle().fill(accent).opacity(active ? 1 : 0)
                }
            }
            .accessibilityHidden(true)
    }

    private var states: some View {
        let palette = PacerPalette(isLight: colorScheme == .light)
        return VStack(alignment: .leading, spacing: 10) {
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
