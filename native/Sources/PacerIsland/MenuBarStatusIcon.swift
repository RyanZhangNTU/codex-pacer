import AppKit
import PacerCore
import SwiftUI

enum MenuBarLayout {
    static let defaultsKey = "menuBarConfiguration"

    static func standard(enabled: Set<AgentProvider>) -> CompactBarConfiguration {
        CompactBarConfiguration.menuBarStandard(enabled: enabled)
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

/// The status button owns clicks and VoiceOver. The hosted view only draws.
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

struct MenuBarMiniBar: View {
    let model: IslandModel
    let snapshot: CompactBarSnapshot
    let light: Bool
    static let height: CGFloat = 22
    static let horizontalInset: CGFloat = 6
    static var fallbackMark: some View {
        Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
            .frame(width: 18, height: 18)
    }

    var body: some View {
        let items = snapshot.output.trailing.compactMap(CompactBarConfiguration.Item.init(rawValue:))
        HStack(spacing: snapshot.metrics.gap) {
            if items.isEmpty {
                Self.fallbackMark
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
        var seen = Set<AgentProvider>()
        var quotas: [String] = []
        for id in snapshot.output.trailing {
            guard let item = CompactBarConfiguration.Item(rawValue: id), let quota = model.menuBarLayout.quota(item),
                  let drawing = snapshot.output.item(id) else { continue }
            let rings = drawing.quota?.rings ?? []
            for entry in drawing.entries where !entry.dimmed {
                let remaining = rings.first { $0.reading == entry.reading }?.remaining
                    ?? (quota.number == .remaining && entry.stripUnit == "%" ? entry.value : nil)
                guard seen.insert(entry.provider).inserted else { continue }
                quotas.append(remaining.map { quotaText(entry.provider, $0) }
                    ?? L10n.text("provider.compact_quota", entry.provider.displayName, entry.text))
            }
            for ring in rings where !ring.dimmed {
                if let remaining = ring.remaining, seen.insert(ring.provider).inserted {
                    quotas.append(quotaText(ring.provider, remaining))
                }
            }
        }
        return text(running: tasks.overview.running.count, needsYou: tasks.rows.filter { $0.attention != nil }.count,
                    ended: tasks.pendingCompletions.count, quotas: quotas)
    }

    static func quotaText(_ provider: AgentProvider, _ remaining: Double, language: AppLanguage = L10n.language) -> String {
        L10n.text("menu_bar.accessibility_quota", provider.displayName, Int(remaining.rounded()), language: language)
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

/// Mouse and accessibility presses send the action directly, without a
/// button cell's highlight loop.
final class MenuBarStatusButton: NSView {
    private let icon: NSHostingView<MenuBarStatusContent>
    var press: ((NSEvent?) -> Void)?
    var windowChanged: (() -> Void)?
    var appearanceChanged: (() -> Void)?

    var isHighlighted = false {
        didSet { if oldValue != isHighlighted { updateHighlight() } }
    }

    init(frame: CGRect, content: MenuBarStatusContent) {
        icon = NSHostingView(rootView: content)
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.actions = ["backgroundColor": NSNull()]
        icon.sizingOptions = []
        icon.safeAreaRegions = []
        icon.autoresizingMask = [.width, .height]
        icon.frame = bounds
        // The icon uses an explicit palette. Isolate it from AppKit's
        // transient appearances and change its tone only with the menu bar.
        updateIconAppearance(light: isLight)
        addSubview(icon)
        setAccessibilityElement(true)
        setAccessibilityRole(.menuBarItem)
        setAccessibilityLabel("Codex Pacer")
    }

    required init?(coder: NSCoder) { nil }

    var isLight: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua }

    func updateIconAppearance(light: Bool) {
        let name: NSAppearance.Name = light ? .aqua : .darkAqua
        guard icon.appearance?.name != name else { return }
        icon.appearance = NSAppearance(named: name)
        updateHighlight()
    }

    private func updateHighlight() {
        let ink: NSColor = icon.appearance?.name == .aqua ? .black : .white
        layer?.backgroundColor = isHighlighted ? ink.withAlphaComponent(0.16).cgColor : nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { super.mouseDown(with: event) }
        else { press?(event) }
    }
    override func rightMouseDown(with event: NSEvent) { press?(event) }
    override func accessibilityPerformPress() -> Bool {
        guard let press else { return false }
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
