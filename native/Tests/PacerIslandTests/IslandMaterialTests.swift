import AppKit
import SwiftUI
import XCTest
@testable import PacerCore
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class IslandMaterialTests: XCTestCase {
    override func tearDown() {
        PacerPalette.light = false
        PacerAccent.current = .multicolor
        super.tearDown()
    }

    private func rgb(_ color: Color) throws -> [Int] {
        let value = try XCTUnwrap(NSColor(color).usingColorSpace(.sRGB))
        return [value.redComponent, value.greenComponent, value.blueComponent].map { Int(($0 * 255).rounded()) }
    }
    private func alpha(_ color: Color) throws -> Double {
        Double(try XCTUnwrap(NSColor(color).usingColorSpace(.sRGB)).alphaComponent)
    }

    func testSavedMaterialsKeepLightGlassAndGraphite() throws {
        let name = testDefaultsName("IslandMaterialTests")
        defer { removeTestDefaults(name) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let fallback: IslandAppearance = IslandAppearance.supportsLiquidGlass ? .liquidGlass : .classic
        XCTAssertEqual(IslandAppearance.stored(in: defaults), fallback)
        for material in [IslandAppearance.classic, .graphite, .liquidGlassLight] {
            defaults.set(material.rawValue, forKey: "islandAppearance")
            XCTAssertEqual(IslandAppearance.stored(in: defaults), material, "\(material) is kept on every system")
        }
        defaults.set(IslandAppearance.liquidGlass.rawValue, forKey: "islandAppearance")
        XCTAssertEqual(IslandAppearance.stored(in: defaults), fallback, "Only dark glass needs the system material")
        defaults.set("frosted", forKey: "islandAppearance")
        XCTAssertEqual(IslandAppearance.stored(in: defaults), fallback, "An unknown material falls back")

        XCTAssertEqual(IslandAppearance.allCases.filter(\.isLight), [.liquidGlassLight], "Only light glass turns the island light")
        XCTAssertEqual(IslandAppearance.allCases.filter(\.isGlass), [.liquidGlass, .liquidGlassLight])
        for material in IslandAppearance.allCases {
            XCTAssertFalse(material.label.hasPrefix("settings."), "\(material) has a name")
            XCTAssertFalse(material.info.hasPrefix("appearance.material_info."), "\(material) explains itself")
        }
        XCTAssertEqual(try rgb(PacerPalette.face(.graphite)), [0x16, 0x17, 0x1B])
        XCTAssertEqual(try rgb(PacerPalette.face(.liquidGlassLight)), [236, 236, 240], "Light glass without the material keeps a light face")
        XCTAssertEqual(try rgb(PacerPalette.face(.classic)), [0, 0, 0])
        XCTAssertEqual(try rgb(PacerPalette.face(.liquidGlass)), [0, 0, 0])
    }

    func testRimFollowsTheMaterialAlongTheFreeSidesOnly() throws {
        XCTAssertEqual(IslandAppearance.graphite.rim(glassVisible: false).width, 1, "Graphite draws a solid 1-point edge")
        XCTAssertNil(IslandAppearance.graphite.rim(glassVisible: false).highlight)
        let light = IslandAppearance.liquidGlassLight.rim(glassVisible: true)
        XCTAssertNil(light.highlight, "Only the dark materials take a top highlight")
        XCTAssertEqual(try rgb(light.ink), [0, 0, 0]); XCTAssertEqual(try alpha(light.ink), 31.0 / 255, accuracy: 0.002)
        for material in [IslandAppearance.classic, .liquidGlass, .liquidGlassLight] {
            XCTAssertEqual(material.rim(glassVisible: true).width, 0.75)
        }
        XCTAssertNotNil(IslandAppearance.classic.rim(glassVisible: false).highlight)
        XCTAssertNotEqual(IslandAppearance.liquidGlass.rim(glassVisible: true), IslandAppearance.liquidGlass.rim(glassVisible: false),
            "Visible glass takes a brighter rim; without the material it draws as black")

        XCTAssertEqual(IslandFreeSides(attached: true, flatEdge: nil), [.bottom, .left, .right])
        XCTAssertEqual(IslandFreeSides(attached: false, flatEdge: .top), [.bottom, .left, .right])
        XCTAssertEqual(IslandFreeSides(attached: false, flatEdge: .bottom), [.top, .left, .right])
        XCTAssertEqual(IslandFreeSides(attached: false, flatEdge: .left), [.top, .bottom, .right])
        XCTAssertEqual(IslandFreeSides(attached: false, flatEdge: .right), [.top, .bottom, .left])
        XCTAssertEqual(IslandFreeSides(attached: false, flatEdge: nil), .all)

        let rect = CGRect(x: 0, y: 0, width: 200, height: 36), inset: CGFloat = 0.375
        func rim(_ sides: IslandFreeSides, attached: Bool) -> Path {
            let corners = IslandSurface.corners(collapsedRadius: 18, fraction: 0, attached: attached, flatEdge: nil)
            return IslandRimShape(corners: corners, sides: sides, inset: inset).path(in: rect).strokedPath(StrokeStyle(lineWidth: 0.75))
        }
        let free = rim(.all, attached: false), hanging = rim([.bottom, .left, .right], attached: true)
        XCTAssertTrue(free.contains(CGPoint(x: 100, y: inset)))
        XCTAssertFalse(hanging.contains(CGPoint(x: 100, y: inset)), "The edge against the screen draws no rim")
        XCTAssertTrue(hanging.contains(CGPoint(x: 100, y: 36 - inset)))
        XCTAssertTrue(hanging.contains(CGPoint(x: inset, y: 10)))
    }

    func testCornersGrowFromTheBarsRadiusAndStaySquareAgainstTheScreen() {
        XCTAssertEqual(IslandSurface.corners(collapsedRadius: 19, fraction: 0, attached: false, flatEdge: nil),
            IslandCorners(topLeft: 19, topRight: 19, bottomRight: 19, bottomLeft: 19))
        XCTAssertEqual(IslandSurface.corners(collapsedRadius: 15, fraction: 1, attached: true, flatEdge: nil),
            IslandCorners(topLeft: 0, topRight: 0, bottomRight: 27, bottomLeft: 27), "An open island always reaches 27")
        XCTAssertEqual(IslandSurface.corners(collapsedRadius: 16, fraction: 0.5, attached: false, flatEdge: .left),
            IslandCorners(topLeft: 0, topRight: 21.5, bottomRight: 21.5, bottomLeft: 0))
        XCTAssertEqual(IslandSurface.corners(collapsedRadius: 24, fraction: 0, attached: false, flatEdge: .bottom),
            IslandCorners(topLeft: 24, topRight: 24, bottomRight: 0, bottomLeft: 0))
    }

    func testLightGlassTurnsInksServicesAndOverlaysTogether() throws {
        PacerAccent.current = .multicolor
        PacerPalette.light = true
        XCTAssertEqual(try rgb(PacerPalette.primary), [29, 29, 31])
        XCTAssertEqual(try rgb(PacerPalette.secondary), [60, 60, 67]); XCTAssertEqual(try alpha(PacerPalette.secondary), 0.72, accuracy: 0.002)
        XCTAssertEqual(try alpha(PacerPalette.tertiary), 0.47, accuracy: 0.002)
        XCTAssertEqual(try rgb(PacerPalette.attention), [178, 106, 0])
        XCTAssertEqual(try rgb(PacerPalette.danger), [211, 58, 47])
        XCTAssertEqual(try rgb(PacerPalette.paused), [140, 109, 46])
        XCTAssertEqual(try rgb(AgentProvider.codex.tint), [14, 140, 120])
        XCTAssertEqual(try rgb(AgentProvider.claude.tint), [196, 88, 31])
        XCTAssertEqual(try rgb(AgentProvider.deepseek.tint), [62, 91, 219])
        XCTAssertEqual(try rgb(PacerPalette.overlay(0.08)), [0, 0, 0], "White washes turn black at the same strength")
        XCTAssertEqual(try alpha(PacerPalette.overlay(0.08)), 0.08, accuracy: 0.002)
        XCTAssertEqual(try rgb(PacerPalette.tick), [29, 29, 31], "Ticks and hands turn dark")
        XCTAssertEqual(try rgb(PacerPalette.surface), [236, 236, 240], "Previews of the light island sit on its light face")

        PacerPalette.light = false
        XCTAssertEqual(AgentProvider.codex.tint, AgentProvider.codex.brand)
        XCTAssertEqual(try rgb(PacerPalette.overlay(0.08)), [255, 255, 255])
        XCTAssertEqual(try rgb(PacerPalette.tick), [255, 255, 255])
        XCTAssertEqual(try rgb(AgentProvider.claude.shade(light: true)), [196, 88, 31], "A preview can draw the other tone")

        PacerAccent.current = .blue
        PacerPalette.light = false
        XCTAssertEqual(AgentProvider.codex.tint, PacerAccent.blue.color, "The dark island takes the accent at full strength")
    }

    /// WCAG relative luminance of an sRGB color.
    private func luminance(_ color: Color) throws -> Double {
        let value = try XCTUnwrap(NSColor(color).usingColorSpace(.sRGB))
        func linear(_ c: CGFloat) -> Double { let v = Double(c); return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(value.redComponent) + 0.7152 * linear(value.greenComponent) + 0.0722 * linear(value.blueComponent)
    }

    func testEveryAccentKeepsReadableShadesOnLightGlass() throws {
        let face = try luminance(IslandAppearance.lightFace)
        for accent in PacerAccent.allCases where accent != .multicolor {
            PacerAccent.current = accent
            PacerPalette.light = true
            let providers = HarnessRegistry.legacyIDs
            let shades = try providers.map { try luminance($0.tint) }
            for (provider, shade) in zip(providers, shades) {
                XCTAssertGreaterThanOrEqual((face + 0.05) / (shade + 0.05), 3.5, "\(accent) \(provider) reads on the light face")
                XCTAssertEqual(shade, PacerAccent.lightLuminance(for: provider), accuracy: 0.004)
            }
            XCTAssertEqual(shades, shades.sorted(), "\(accent): Codex, Claude, DeepSeek run strongest first, so the rings stay apart")
            XCTAssertEqual(AgentProvider.codex.shade(light: false), accent.color, "\(accent): the dark tone is unchanged")
        }
        PacerAccent.current = .yellow
        let yellow = try XCTUnwrap(NSColor(AgentProvider.deepseek.shade(light: true)).usingColorSpace(.sRGB))
        XCTAssertGreaterThan(yellow.redComponent, yellow.blueComponent * 4, "Scaling keeps the hue: yellow stays a warm olive")
    }

    func testAppliedSettingsSetTheIslandTone() async throws {
        let name = testDefaultsName("IslandMaterialTests.model")
        defer { removeTestDefaults(name) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.set(false, forKey: "monitorSSH")
        let model = IslandModel(defaults: defaults,
            installation: .init(codexInstalled: true, claudeInstalled: false, deepseekInstalled: false))
        defaults.set(IslandAppearance.liquidGlassLight.rawValue, forKey: "islandAppearance")
        model.applySettings(sourceChanged: false)
        XCTAssertTrue(PacerPalette.light)
        XCTAssertTrue(model.lightTone)
        XCTAssertEqual(model.appearance, .liquidGlassLight)

        // The black notch bar draws the dark tone over light glass, and the
        // tone stays dark through a settings change while it is covered.
        model.coverTone(true)
        XCTAssertFalse(PacerPalette.light); XCTAssertFalse(model.lightTone)
        XCTAssertEqual(try rgb(PacerPalette.primary), [245, 245, 245], "Light ink on the black bar")
        XCTAssertNotEqual(try rgb(PacerPalette.surface), [236, 236, 240], "Previews leave the light face while the bar is black")
        model.applySettings(sourceChanged: false)
        XCTAssertFalse(PacerPalette.light)
        model.coverTone(false)
        XCTAssertTrue(PacerPalette.light, "The open island shows light glass again"); XCTAssertTrue(model.lightTone)

        defaults.set(IslandAppearance.graphite.rawValue, forKey: "islandAppearance")
        model.applySettings(sourceChanged: false)
        XCTAssertFalse(PacerPalette.light, "Graphite is a dark material")
        model.coverTone(true)
        XCTAssertFalse(PacerPalette.light)
        await model.shutdown()
    }

    func testRotationsShareOneClockAndANewReadingKeepsTheirFrame() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 80, height: 24), styleMask: .borderless, backing: .buffered, defer: false)
        let view = AlternatingQuotaView(frame: NSRect(x: 0, y: 0, width: 60, height: 16))
        window.contentView?.addSubview(view)
        view.update(entries: [.init(text: "58%", color: .white), .init(text: "81%", color: .white)], animates: true)
        XCTAssertEqual(view.layer?.masksToBounds, true, "Values are clipped to their slot")
        let layers = try XCTUnwrap(view.layer?.sublayers)
        XCTAssertEqual(layers.count, 2)
        for layer in layers {
            XCTAssertEqual(try XCTUnwrap(layer.animation(forKey: "alternate")).beginTime, AlternatingQuotaText.epoch)
            let slide = try XCTUnwrap(layer.animation(forKey: "slide") as? CAKeyframeAnimation)
            XCTAssertEqual(slide.beginTime, AlternatingQuotaText.epoch, "Every rotation keeps one phase")
            let offsets = (slide.values ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }
            XCTAssertEqual(offsets.map(abs).max(), 16, "A value moves a whole line, so two never overlap")
        }
        view.update(entries: [.init(text: "57%", color: .white), .init(text: "81%", color: .white)], animates: true)
        let after = try XCTUnwrap(view.layer?.sublayers)
        XCTAssertTrue(zip(layers, after).allSatisfy { $0 === $1 }, "A new reading changes the text in place")
        for layer in after {
            XCTAssertEqual(try XCTUnwrap(layer.animation(forKey: "alternate")).beginTime, AlternatingQuotaText.epoch,
                "and the rotation keeps its running frame")
        }
    }

    func testRotatingValuesShrinkOneByOneToFitANarrowStripInsteadOfClipping() {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        let long = AlternatingQuotaText.Entry(text: "1000", color: .white, splitsUnit: false, unitBelow: "%")
        let short = AlternatingQuotaText.Entry(text: "86", color: .white, splitsUnit: false, unitBelow: "¥")
        let narrow = AlternatingQuotaText(entries: [long, short], animates: false, font: font, unitSize: 9, centered: true, maxWidth: 22)
        XCTAssertGreaterThan(narrow.attributed(long).size().width, 22)
        let scale = narrow.scale(for: long)
        XCTAssertLessThan(scale, 1)
        XCTAssertGreaterThanOrEqual(scale, AlternatingQuotaText.minimumScale)
        XCTAssertLessThanOrEqual(narrow.attributed(long, scale: scale).size().width, 22.01, "The longest reading fits its cell")
        XCTAssertEqual(narrow.scale(for: short), 1, "A short reading keeps its size beside a long one")
        let shrunk = narrow.attributed(long, scale: scale).attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(shrunk?.fontName, font.fontName, "It keeps the same face")
        // The unit sits on its own line under the number and makes the slot two lines tall.
        XCTAssertEqual(narrow.attributed(short).string, "86\n¥")
        XCTAssertGreaterThan(narrow.textHeight, ceil(font.ascender - font.descender))
        let single = AlternatingQuotaText(entries: [.init(text: "58%", color: .white, splitsUnit: false)], animates: false, font: font, maxWidth: 30)
        XCTAssertEqual(single.scale(for: single.entries[0]), 1, "A value that fits keeps its size")
        XCTAssertEqual(single.textHeight, ceil(font.ascender - font.descender), "Without a unit line it stays one line")
        let tiny = AlternatingQuotaText(entries: [.init(text: "100000000%", color: .white)], animates: false, font: font, maxWidth: 10)
        XCTAssertEqual(tiny.scale(for: tiny.entries[0]), AlternatingQuotaText.minimumScale, accuracy: 0.001, "It stops at 60%, as the other numbers do")
    }

    func testPercentKeepsItsDigitsTogetherWithAGapBeforeTheUnit() {
        let text = AlternatingQuotaText(entries: [], animates: false)
        let value = text.attributed(.init(text: "298%", color: .white))
        XCTAssertEqual(value.string, "298%")
        let kerns = (0..<value.length).map { (value.attribute(.kern, at: $0, effectiveRange: nil) as? CGFloat) ?? 0 }
        XCTAssertEqual(Array(kerns.prefix(2)), [0, 0], "Digits keep their natural spacing")
        XCTAssertEqual(kerns[2], 1.5, accuracy: 0.001, "Only the last digit opens the gap before %")
        XCTAssertEqual(kerns[3], 0)
        let plain = text.attributed(.init(text: "¥86", color: .white))
        XCTAssertNil(plain.attribute(.kern, at: 1, effectiveRange: nil), "A value without a unit is not spaced")
    }

    func testRingStyleControlsTheActualLayersAndKeepsUnknownReadingsDashed() throws {
        let rings = [
            QuotaRingsGlyph.Ring(tint: .mint, remaining: 62, stale: false, time: 0.25),
            QuotaRingsGlyph.Ring(tint: .mint, remaining: nil, stale: true)
        ]
        let size = CGSize(width: 20, height: 20)
        let glyph = QuotaRingsGlyph(rings: rings, layout: .concentric)
        XCTAssertEqual(glyph.frameSize, size)
        let host = NSHostingView(rootView: glyph.frame(width: 20, height: 20))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func quotaView(_ view: NSView) -> QuotaRingsView? {
            (view as? QuotaRingsView) ?? view.subviews.lazy.compactMap(quotaView).first
        }
        let view = try XCTUnwrap(quotaView(host))
        let groups = try XCTUnwrap(view.layer?.sublayers)
        XCTAssertEqual(groups.count, 2)
        let bodies = try groups.map { try XCTUnwrap($0.sublayers?.first) }
        let tracks = try bodies.map { try XCTUnwrap($0.sublayers?.first as? CAShapeLayer) }
        for (track, width) in zip(tracks, [17.5, 10.9]) {
            XCTAssertEqual(try XCTUnwrap(track.path).boundingBoxOfPath.width, width, accuracy: 0.02)
            XCTAssertEqual(track.lineWidth, 2.1, accuracy: 0.01)
        }
        XCTAssertEqual(bodies.map { $0.sublayers?.count }, [3, 1], "Only the fresh reading has a fill and time tick")
        XCTAssertEqual(tracks[0].strokeColor, tracks[1].strokeColor)
        XCTAssertNil(tracks[0].lineDashPattern); XCTAssertNotNil(tracks[1].lineDashPattern)
        XCTAssertEqual(view.ringOpacities, [1, 0.5])
        let split = QuotaRingsGlyph(rings: rings, layout: .split)
        XCTAssertEqual(split.arrangement, .split); XCTAssertEqual(split.frameSize, size)
        XCTAssertEqual(QuotaRingsGlyph(rings: rings, layout: .sideBySide).frameSize.width, 36)
        XCTAssertEqual(QuotaRingsGlyph(rings: [rings[0]], layout: .split).arrangement, .single)
    }

    func testSplitRingLeavesBothBreaksClearAfterRoundCaps() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let sizes = [MenuBarItemMetrics.gauge] + CompactBarSize.allCases.map { CGFloat($0.metrics.gauge) }
        for side in sizes {
            let view = QuotaRingsView(frame: CGRect(x: 0, y: 0, width: side, height: side))
            window.contentView?.addSubview(view)
            let unit = side / 20
            for (time, vertical) in [(0.0, false), (0.5, true), (1.0, false)] {
                let ring = QuotaRingsView.Ring(tint: .systemTeal, remaining: 100, stale: false, time: time,
                                               low: false, exhausted: false, reading: nil)
                view.update(.init(rings: [ring, ring], arrangement: .split, vertical: vertical, size: view.bounds.size,
                                  unit: unit, tick: .white, attention: .systemOrange, danger: .systemRed, link: nil))
                let root = try XCTUnwrap(view.layer)
                let groups = try XCTUnwrap(root.sublayers)
                let arcs = try groups.enumerated().map { index, group in
                    let body = try XCTUnwrap(group.sublayers?.first)
                    let track = try XCTUnwrap(body.sublayers?.first as? CAShapeLayer)
                    XCTAssertEqual(track.lineCap, .round)
                    let path = try XCTUnwrap(track.path)
                    var start = CGPoint.zero
                    path.applyWithBlock { if $0.pointee.type == .moveToPoint { start = $0.pointee.points[0] } }
                    let tick = try XCTUnwrap(body.sublayers?.last as? CAShapeLayer)
                    let tip = try XCTUnwrap(tick.path).currentPoint
                    let dx = tip.x - side / 2, dy = tip.y - side / 2
                    XCTAssertLessThanOrEqual(hypot(dx, dy) + tick.lineWidth / 2, side / 2 + 0.001)
                    let top = root.contentsAreFlipped() ? 0 : side
                    let midpoint = CGPoint(x: side / 2, y: index == 0 ? top : side - top)
                    let target = time == 0 ? start : time == 1 ? path.currentPoint : midpoint
                    let angle = atan2(dy, dx) - atan2(target.y - side / 2, target.x - side / 2)
                    XCTAssertEqual(angle * hypot(dx, dy), 0, accuracy: 0.251, "Tick snapping moves the tip at most half a 2× pixel")
                    return (start: start, end: path.currentPoint, width: track.lineWidth)
                }
                guard arcs.count == 2 else { return XCTFail("Expected separate 5h and 7d tracks") }
                for (a, b) in [(arcs[0], arcs[1]), (arcs[1], arcs[0])] {
                    let chord = hypot(b.start.x - a.end.x, b.start.y - a.end.y)
                    XCTAssertEqual(chord - (a.width + b.width) / 2, 2 * unit, accuracy: 0.001)
                }
            }
        }
    }

    func testSplitRingBreaksSurviveRenderingAtBarSizes() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let palette = PacerPalette(isLight: false)
        let sizes = [("menu", MenuBarItemMetrics.gauge), ("island", CGFloat(CompactBarMetrics.standard.gauge))]
        for (bar, side) in sizes {
            let view = QuotaRingsView(frame: CGRect(x: 0, y: 0, width: side, height: side))
            window.contentView?.addSubview(view)
            for (name, arrangement, low) in [("split", QuotaRingsView.Arrangement.split, false),
                                              ("split-low-5h", .split, true), ("concentric", .concentric, false)] {
                let rings = [
                    QuotaRingsView.Ring(tint: NSColor(AgentProvider.codex.brand), remaining: low ? 10 : 100,
                        stale: false, time: 0.65, low: low, exhausted: false, reading: nil),
                    QuotaRingsView.Ring(tint: NSColor((arrangement == .split ? AgentProvider.codex : .claude).brand),
                        remaining: 100, stale: false, time: 0.4, low: false, exhausted: false, reading: nil)
                ]
                view.update(.init(rings: rings, arrangement: arrangement, vertical: false, size: view.bounds.size, unit: side / 20,
                    tick: palette.tickInk, attention: NSColor(palette.attention), danger: NSColor(palette.danger), link: nil))
                for scale in [1, 2] {
                    let pixels = Int(side) * scale
                    let context = try XCTUnwrap(CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                        bytesPerRow: pixels * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                    try XCTUnwrap(view.layer).render(in: context)
                    let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
                    if let path = ProcessInfo.processInfo.environment["PACER_UI_QA_OUTPUT"] {
                        let directory = URL(fileURLWithPath: path)
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                        try png.write(to: directory.appendingPathComponent("\(bar)-\(name)@\(scale)x.png"))
                    }
                    func alpha(_ x: Int, _ y: Int) throws -> CGFloat {
                        try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent
                    }
                    // Both gap centers in the 20 pt grid lie on the outer track in concentric mode.
                    let x = Int(2.4 * Double(pixels) / 20), y = Int(7.5 * Double(pixels) / 20)
                    for column in [x, pixels - 1 - x] {
                        if arrangement == .split { XCTAssertLessThan(try alpha(column, y), 0.1) }
                        else { XCTAssertGreaterThan(try alpha(column, y), 0.4) }
                    }
                    if arrangement == .split {
                        XCTAssertGreaterThan(try alpha(pixels / 2, pixels / 10), low ? 0.2 : 0.8)
                        XCTAssertGreaterThan(try alpha(pixels / 2, pixels - 2 * scale), 0.8)
                    }
                }
            }
        }
    }

    func testPaceTickRedrawsOnlyWhenItsEndMovesAPixel() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 24), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = QuotaRingsView(frame: NSRect(x: 0, y: 0, width: 19, height: 19))
        window.contentView?.addSubview(view)
        // A week's window with 30% of its time left, drawn as the menu bar draws it.
        let week = 7 * 24 * 3600.0
        func draw(after seconds: TimeInterval) -> [CALayer] {
            let ring = QuotaRingsView.Ring(tint: .systemTeal, remaining: 60, stale: false, time: 0.3 - seconds / week,
                                           low: false, exhausted: false, reading: nil)
            view.update(.init(rings: [ring], arrangement: .single, vertical: false, size: CGSize(width: 19, height: 19),
                unit: 19.0 / 20, tick: .white, attention: .systemOrange, danger: .systemRed, link: nil))
            return view.layer?.sublayers ?? []
        }
        let drawn = draw(after: 0)
        XCTAssertEqual(drawn.count, 1)
        for seconds in [1.0, 30, 600] {
            XCTAssertTrue(draw(after: seconds).elementsEqual(drawn, by: ===), "After \(seconds) s the tick has not moved a pixel")
        }
        XCTAssertFalse(draw(after: 2 * 3600).elementsEqual(drawn, by: ===), "After two hours it has")
    }

    func testSplitAndConcentricRingsDimInStepWithTheValue() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 24), styleMask: .borderless, backing: .buffered, defer: false)
        let view = QuotaRingsView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        window.contentView?.addSubview(view)
        let five = CompactRingReading.ID(provider: .codex, measure: "5h")
        let week = CompactRingReading.ID(provider: .codex, measure: "7d")
        let claude = CompactRingReading.ID(provider: .claude, measure: "7d")
        func ring(_ reading: CompactRingReading.ID?) -> QuotaRingsView.Ring {
            .init(tint: .systemTeal, remaining: 60, stale: false, time: 0.5, low: false, exhausted: false, reading: reading)
        }
        func draw(_ link: QuotaRingsGlyph.Link?, _ arrangement: QuotaRingsView.Arrangement = .concentric, readings: [CompactRingReading.ID?]) {
            view.update(.init(rings: readings.map(ring), arrangement: arrangement, vertical: false,
                size: CGSize(width: 20, height: 20), unit: 1, tick: .white, attention: .systemOrange, danger: .systemRed, link: link))
        }
        draw(.init(order: [five, claude], animates: false), readings: [five, claude])
        XCTAssertEqual(view.linkOpacities, [1, 0.42], "The ring the value is not naming dims")
        draw(nil, readings: [five, week])
        XCTAssertEqual(view.linkOpacities, [1, 1], "Without linked dimming both rings stay at full strength")
        draw(.init(order: [five, week], animates: false), .split, readings: [five, week])
        XCTAssertEqual(view.linkOpacities, [1, 0.42], "Split arcs dim in turn")
        draw(.init(order: [week, five], animates: false), readings: [five, week])
        XCTAssertEqual(view.linkOpacities, [0.42, 1], "Matching uses the window ID even when the entry order is reversed")
        draw(.init(order: [nil, week, five], animates: false), readings: [five, week])
        XCTAssertEqual(view.linkOpacities, [0.42, 0.42], "An extra provider has a turn without highlighting a ring")
        draw(.init(order: [nil, five], animates: false), readings: [five, nil])
        XCTAssertEqual(view.linkOpacities, [0.42, 0.42], "Two absent IDs never match")
        draw(.init(order: [five, week], animates: true), readings: [five, week])
        let groups = try XCTUnwrap(view.layer?.sublayers)
        let interval = AlternatingQuotaText.interval, fade = AlternatingQuotaText.fade, total = interval * 2
        for (index, group) in groups.enumerated() {
            let animation = try XCTUnwrap(group.animation(forKey: "link") as? CAKeyframeAnimation)
            XCTAssertEqual(animation.beginTime, AlternatingQuotaText.epoch)
            XCTAssertEqual(animation.duration, total)
            XCTAssertEqual(animation.keyTimes?.map(\.doubleValue), [0, (interval - fade) / total, 0.5, (total - fade) / total, 1])
            XCTAssertEqual(animation.values as? [Double], index == 0 ? [1, 1, 0.42, 0.42, 1] : [0.42, 0.42, 1, 1, 0.42])
        }
    }
}
