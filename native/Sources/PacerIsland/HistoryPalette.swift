import AppKit
import PacerCore
import SwiftUI

/// History draws on the window's own cards, so its colors follow the window's
/// appearance, not the island's. Each set keeps 3:1 against both cards and
/// stays apart for readers who confuse red and green.
enum HistoryPalette {
    private static func pair(_ dark: UInt32, _ light: UInt32) -> Color {
        func ink(_ rgb: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255,
                    blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        }
        return MainPalette.dynamic(dark: ink(dark), light: ink(light))
    }

    /// A service's own color, or its shade of the chosen accent.
    static func service(_ provider: AgentProvider) -> Color {
        MainPalette.dynamic(dark: NSColor(provider.shade(light: false)), light: NSColor(provider.shade(light: true)))
    }

    /// A service's quota. Its second one has a color of its own.
    static func quota(_ meter: HistoryQuotaMeter) -> Color {
        guard let place = meter.group.flatMap({ meter.provider.quotaGroups?.ids.firstIndex(of: $0) }), place > 0 else { return service(meter.provider) }
        return PacerAccent.current == .multicolor ? cool[1] : deeper(service(meter.provider), by: place)
    }

    /// Token kinds, the same on every page.
    static let read = pair(0x37A3D0, 0x1F8DB8)
    static let write = pair(0xD58820, 0xCC7A0A)
    static let input = pair(0x8059DC, 0x7450D8)
    static let output = pair(0xE0608E, 0xC93F78)

    /// Folders, sources and agents in the order a chart lists them.
    static let groups = [read, write, input, output, pair(0x86D98E, 0x3E6B1E)]
    /// Calls and background jobs on a time chart; solid, so calls that ran at
    /// once don't add up to a brighter gray.
    static let tool = pair(0x6C6E77, 0xB4B7BF)
    static let background = pair(0x50525A, 0xCFD1D7)
    static let other = Color.secondary.opacity(0.4)
    /// Amounts that belong to no one service, such as task time per day.
    static let amount = read

    /// The same hue one or two shades deeper, solid so the grid never shows through.
    static func deeper(_ color: Color, by step: Int) -> Color {
        guard step > 0 else { return color }
        let base = NSColor(color)
        return Color(nsColor: NSColor(name: nil) { appearance in
            var solid = base
            appearance.performAsCurrentDrawingAppearance { solid = base.usingColorSpace(.sRGB) ?? base }
            guard solid.colorSpace.colorSpaceModel == .rgb else { return base }
            return NSColor(hue: solid.hueComponent, saturation: min(1, solid.saturationComponent * (step == 1 ? 1.25 : 1.35)),
                           brightness: solid.brightnessComponent * (step == 1 ? 0.78 : 0.6), alpha: solid.alphaComponent)
        })
    }

    fileprivate static let warm = [pair(0xB95689, 0xD4609D), pair(0xF3DA7A, 0x880947), pair(0x827525, 0x7A4306)]
    fileprivate static let cool = [pair(0xB3A9F0, 0x2F58C8), pair(0x2098DB, 0x4F91E2), pair(0x765FCA, 0x393A76)]
    /// Beside the color of a service that offers several vendors' models.
    fileprivate static let mixed = [write, groups[4], output, cool[1]]
}

/// A model's color: its family picks the hue, and older versions take deeper
/// shades of it, so a color stays with its model whatever a page shows. With
/// several vendors' models, each takes the next hue when it is first used.
struct HistoryModelColors {
    private var steps: [HistoryModelChoice: Int] = [:]

    /// `order` lists the models by the day each was first used.
    init(_ order: [HistoryModelChoice] = []) {
        var seen: [String: Int] = [:]
        for choice in order where choice.provider.mixesVendors && steps[choice] == nil {
            steps[choice] = seen[choice.provider.rawValue, default: 0]
            seen[choice.provider.rawValue, default: 0] += 1
        }
        for choice in order.reversed() where steps[choice] == nil {
            let family = choice.provider.rawValue + "/\(Self.family(choice))"
            steps[choice] = seen[family, default: 0]
            seen[family, default: 0] += 1
        }
    }

    func color(_ provider: AgentProvider, _ model: String) -> Color {
        let choice = HistoryModelChoice(provider: provider, model: model), family = Self.family(choice)
        if provider.mixesVendors {
            let place = steps[choice] ?? 0, own = HistoryPalette.service(provider)
            guard PacerAccent.current == .multicolor else { return own.opacity([1, 0.62, 0.4, 0.26][place % 4]) }
            let hues = [own] + HistoryPalette.mixed
            return HistoryPalette.deeper(hues[place % hues.count], by: min(place / hues.count, 2))
        }
        let age = min(steps[choice] ?? 0, 2)
        guard family > 0 else { return HistoryPalette.deeper(HistoryPalette.service(provider), by: age) }
        // A single accent leaves the models as shades of it.
        guard PacerAccent.current == .multicolor else {
            return HistoryPalette.service(provider).opacity([0.62, 0.4, 0.26][family - 1])
        }
        return HistoryPalette.deeper((provider == .claude ? HistoryPalette.warm : HistoryPalette.cool)[family - 1], by: age)
    }

    private static func family(_ choice: HistoryModelChoice) -> Int {
        let families: [[String]]
        switch choice.provider {
        case .claude: families = [["opus"], ["sonnet"], ["haiku"], ["fable", "mythos"]]
        case .codex: families = [["astra"], ["sol"], ["luna"], ["terra"]]
        default: return 0
        }
        let id = choice.model.lowercased()
        return families.firstIndex { $0.contains { id.contains($0) } } ?? families.count - 1
    }
}
