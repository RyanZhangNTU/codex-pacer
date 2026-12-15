import AppKit
import PacerCore
import SwiftUI

enum MenuBarLayout {
    static let defaultsKey = "menuBarConfiguration"

    static func standard(enabled: Set<AgentProvider>) -> CompactBarConfiguration {
        CompactBarConfiguration.menuBarStandard(enabled: enabled, includeTPS: true)
    }

    static func load(from defaults: UserDefaults, enabled: Set<AgentProvider>) -> CompactBarConfiguration {
        defaults.data(forKey: defaultsKey).flatMap {
            CompactBarConfiguration.decode(String(decoding: $0, as: UTF8.self))
        }.map(singleRow) ?? standard(enabled: enabled)
    }

    static func singleRow(_ layout: CompactBarConfiguration) -> CompactBarConfiguration {
        var row = layout
        row.trailing = layout.leading + layout.trailing
        row.leading = []
        return row
    }

    static func save(_ layout: CompactBarConfiguration, to defaults: UserDefaults) {
        defaults.set(Data(layout.json.utf8), forKey: defaultsKey)
    }
}

/// Choose what to draw without changing the saved row or the drawings
/// Settings needs to inspect and rearrange hidden items.
struct MenuBarFace {
    typealias Item = CompactBarConfiguration.Item
    let items: [Item]
    let warningDot: Bool

    init(layout: CompactBarConfiguration, visible: [String], activity: HeaderActivity) {
        let row = visible.compactMap(Item.init(rawValue:))
        switch layout.icons {
        case .single:
            warningDot = row.contains(.warnings)
            let busy = activity.activeCount > 0 || activity.attention != nil || activity.ending != nil
            let hasActivity = row.contains(.activity)
            if busy && hasActivity {
                items = [.activity]
            } else if let first = row.first(where: { $0.quotaID != nil }) {
                items = [first]
            } else {
                items = hasActivity ? [.activity] : []
            }
        case .separate:
            items = row
            warningDot = false
        }
    }
}

/// Keep the opposite corner free for the activity badge's ending mark.
struct MenuBarWarningDot: ViewModifier {
    let snapshot: CompactBarSnapshot
    @Environment(\.pacerPreviewPalette) private var previewPalette

    func body(content: Content) -> some View {
        content.overlay(alignment: .topLeading) {
            if snapshot.menuBarFace?.warningDot == true {
                let palette = previewPalette ?? .current
                WarningMark(label: nil, symbol: nil, tint: palette.attention, solid: true, height: 11, dot: true)
                    .background(Circle().fill(palette.isLight ? .white : .black).padding(-1))
                    .offset(y: -2)
            }
        }
    }
}

/// The hosted view only draws. The status item supplies the accessibility element.
struct MenuBarStatusContent: View {
    @ObservedObject var model: IslandModel
    let updateWidth: (CGFloat) -> Void
    let updateLabel: (String) -> Void

    var body: some View {
        let snapshot = model.compactBarSnapshot(menuBar: true)
        let label = MenuBarStatusLabel.text(model: model, snapshot: snapshot)
        MenuBarMiniBar(model: model, snapshot: snapshot, light: model.menuBarLight ?? false)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }, action: updateWidth)
            .onChange(of: label, initial: true) { _, value in updateLabel(value) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityHidden(true)
    }
}

enum MenuBarItemMetrics {
    static let fontSize = NSFont.menuBarFont(ofSize: 0).pointSize
    static let gap: CGFloat = 6
    static let badge: CGFloat = 21
    static let gauge: CGFloat = 19
    static let warning: CGFloat = 17
    static let stopwatchScale: CGFloat = 1.4
}

struct MenuBarMiniBar: View {
    let model: IslandModel
    let snapshot: CompactBarSnapshot
    let light: Bool
    static let height: CGFloat = 22
    /// The row draws to its edges. AppKit pads a fixed-length status item by
    /// 8 pt on each side, the same room a standard image item keeps inside its button.
    static let horizontalInset: CGFloat = 0
    /// That system padding, drawn around the item in the Settings preview.
    static let systemPadding: CGFloat = 8
    static func fallbackMark(_ snapshot: CompactBarSnapshot) -> some View {
        Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
            .frame(width: 18, height: 18)
            .modifier(MenuBarWarningDot(snapshot: snapshot))
    }

    var body: some View {
        let items = snapshot.menuBarFace?.items ?? []
        HStack(spacing: MenuBarItemMetrics.gap) {
            if items.isEmpty {
                Self.fallbackMark(snapshot)
            } else {
                ForEach(items) { item in
                    CompactIslandComponent(model: model, component: item, snapshot: snapshot)
                }
            }
        }
        .padding(.horizontal, Self.horizontalInset)
        .frame(height: Self.height)
        .fixedSize()
        .environment(\.pacerPreviewPalette, PacerPalette(isLight: light))
        .environment(\.colorScheme, light ? .light : .dark)
        .environment(\.locale, L10n.locale)
    }
}

enum MenuBarStatusLabel {
    @MainActor static func text(model: IslandModel, snapshot: CompactBarSnapshot) -> String {
        let tasks = model.taskPresentation
        var seen = Set<CompactRingReading.ID>()
        var quotas: [String] = []
        for item in snapshot.menuBarFace?.items ?? [] {
            guard let quota = model.menuBarLayout.quota(item),
                  let drawing = snapshot.output.item(item.rawValue) else { continue }
            for entry in drawing.entries where !entry.dimmed {
                guard let reading = entry.reading, seen.insert(reading).inserted else { continue }
                if QuotaDashboardPresentation.Period(rawValue: reading.measure) != nil, let value = entry.value {
                    quotas.append(quotaText(reading, value, metric: quota.number))
                } else {
                    quotas.append(L10n.text("provider.compact_quota", entry.provider.displayName, entry.text))
                }
            }
            for ring in drawing.quota?.rings ?? [] where !ring.dimmed {
                if let reading = ring.reading, let remaining = ring.remaining, seen.insert(reading).inserted {
                    quotas.append(quotaText(reading, remaining))
                }
            }
        }
        return text(running: tasks.overview.running.count, needsYou: tasks.rows.filter { $0.attention != nil }.count,
                    ended: tasks.pendingCompletions.count, quotas: quotas)
    }

    static func quotaText(_ reading: CompactRingReading.ID, _ value: Double, metric: CompactBarPresentation.Metric = .remaining,
                          language: AppLanguage = L10n.language) -> String {
        var name = reading.provider.displayName
        if QuotaDashboardPresentation.Period(rawValue: reading.measure) != nil {
            name += " " + CompactRingReading.label(for: reading, language: language)
        }
        let percent = Int(value.rounded())
        if metric == .pace {
            let pace = L10n.text("quota.pace_value", percent, language: language)
            return L10n.text("provider.compact_quota", name, pace, language: language)
        }
        return L10n.text("menu_bar.accessibility_quota", name, percent, language: language)
    }

    static func text(running: Int, needsYou: Int, ended: Int, quotas: [String], language: AppLanguage = L10n.language) -> String {
        var parts = ["Codex Pacer"]
        if running > 0 {
            parts.append(L10n.text(running == 1 ? "menu_bar.accessibility_running_one" : "activity.running_count", running, language: language))
        }
        if needsYou > 0 {
            parts.append(L10n.text(needsYou == 1 ? "menu_bar.accessibility_attention_one" : "menu_bar.accessibility_attention", needsYou, language: language))
        }
        if running == 0 && needsYou == 0 {
            parts.append(ended > 0 ? L10n.text("activity.ended_compact", ended, language: language)
                         : L10n.text("activity.idle", language: language))
        }
        return (parts + quotas).joined(separator: language == .simplifiedChinese ? "，" : ", ")
    }
}

/// Fills the registered button and handles the secondary menu on every macOS version.
/// Before macOS 27 it also handles primary presses without cell tracking.
final class MenuBarStatusView: NSView {
    private let icon: NSHostingView<MenuBarStatusContent>
    private let nominalThickness: CGFloat
    private lazy var buttonHeight = heightAnchor.constraint(equalToConstant: nominalThickness)
    let usesExpandedInterface: Bool
    var press: ((NSEvent?) -> Void)?
    var windowChanged: (() -> Void)?
    var appearanceChanged: (() -> Void)?

    init(button: NSStatusBarButton, content: MenuBarStatusContent, thickness: CGFloat, usesExpandedInterface: Bool) {
        icon = NSHostingView(rootView: content)
        nominalThickness = thickness
        self.usesExpandedInterface = usesExpandedInterface
        super.init(frame: button.bounds)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        icon.sizingOptions = []
        icon.safeAreaRegions = []
        icon.translatesAutoresizingMaskIntoConstraints = false
        // The icon uses an explicit palette. Isolate it from AppKit's
        // transient appearances and change its tone only with the menu bar.
        updateIconAppearance(light: isLight)
        addSubview(icon)
        button.addSubview(self)
        updateButtonHeight()
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: button.leadingAnchor),
            trailingAnchor.constraint(equalTo: button.trailingAnchor),
            topAnchor.constraint(equalTo: button.topAnchor),
            bottomAnchor.constraint(equalTo: button.bottomAnchor),
            buttonHeight,
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.trailingAnchor.constraint(equalTo: trailingAnchor),
            icon.topAnchor.constraint(equalTo: topAnchor),
            icon.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        setAccessibilityElement(!usesExpandedInterface)
        if !usesExpandedInterface { setAccessibilityRole(.menuBarItem) }
    }

    required init?(coder: NSCoder) { nil }

    var isLight: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua }

    func updateButtonHeight() {
        // The button's slot reflects the display's menu bar height. On macOS 27
        // the status window is taller than the slot, so only the slot counts.
        // NSStatusBar.thickness supplies the nominal height before it attaches.
        let slot = superview?.superview?.bounds.height ?? 0
        let height = slot > 0 ? slot : nominalThickness
        if buttonHeight.constant != height { buttonHeight.constant = height }
    }

    func updateIconAppearance(light: Bool) {
        let name: NSAppearance.Name = light ? .aqua : .darkAqua
        guard icon.appearance?.name != name else { return }
        icon.appearance = NSAppearance(named: name)
    }

    func updateAccessibilityLabel(_ label: String) {
        if usesExpandedInterface { superview?.setAccessibilityLabel(label) }
        else { setAccessibilityLabel(label) }
    }

    static func isContextPress(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        return event.type == .rightMouseDown ||
            (event.type == .leftMouseDown && event.modifierFlags.contains(.control)
             && !event.modifierFlags.contains(.command))
    }

    func handlesPress(_ event: NSEvent?) -> Bool {
        if Self.isContextPress(event) { return true }
        return !usesExpandedInterface && event?.modifierFlags.contains(.command) != true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard handlesPress(NSApp.currentEvent), super.hitTest(point) != nil else { return nil }
        return self
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if handlesPress(event) { press?(event) }
        else { super.mouseDown(with: event) }
    }
    override func rightMouseDown(with event: NSEvent) { press?(event) }
    override func accessibilityPerformPress() -> Bool {
        guard !usesExpandedInterface, let press else { return false }
        press(nil)
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowChanged?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        appearanceChanged?()
    }
}
