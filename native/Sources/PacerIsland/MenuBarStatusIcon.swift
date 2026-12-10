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
        } ?? standard(enabled: enabled)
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
        let leading = snapshot.output.leading.compactMap(CompactBarConfiguration.Item.init(rawValue:))
        let trailing = snapshot.output.trailing.compactMap(CompactBarConfiguration.Item.init(rawValue:))
        HStack(spacing: snapshot.metrics.gap) {
            if leading.isEmpty && trailing.isEmpty {
                Self.fallbackMark
            } else {
                lane(leading)
                if !leading.isEmpty && !trailing.isEmpty {
                    Rectangle().fill(PacerPalette(isLight: light).overlay(0.16))
                        .frame(width: 1, height: snapshot.metrics.divider)
                }
                lane(trailing)
            }
        }
        .padding(.horizontal, Self.horizontalInset)
        .frame(height: Self.height)
        .fixedSize()
        .environment(\.pacerPreviewPalette, PacerPalette(isLight: light))
        .environment(\.colorScheme, light ? .light : .dark)
        .environment(\.locale, L10n.locale)
    }

    @ViewBuilder private func lane(_ items: [CompactBarConfiguration.Item]) -> some View {
        if !items.isEmpty {
            HStack(spacing: snapshot.metrics.gap) {
                ForEach(items) { item in
                    CompactIslandComponent(model: model, component: item, snapshot: snapshot)
                }
            }
        }
    }
}

enum MenuBarStatusLabel {
    @MainActor static func text(model: IslandModel, snapshot: CompactBarSnapshot) -> String {
        let tasks = model.taskPresentation
        var seen = Set<AgentProvider>()
        var quotas: [String] = []
        for id in snapshot.output.leading + snapshot.output.trailing {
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

final class MenuBarStatusHost: NSHostingView<MenuBarStatusContent> {
    var windowChanged: (() -> Void)?
    var appearanceChanged: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowChanged?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        appearanceChanged?()
    }
}
