import PacerEngineSupport
import Foundation
import PacerCore

// Stable C ABI: Windows calls the original Swift transition at display time.
// The bridge converts coordinate systems; it contains no animation equation.
private final class MotionBox {
    var latest: IslandTransition.Sample
    var transition: IslandTransition?
    var anchor: IslandGeometry.Anchor
    init(frame: CGRect, rest: IslandMotion.Rest, black: Bool, anchor: IslandGeometry.Anchor) {
        latest = .resting(at: frame, rest: rest, hasBlackHeader: black)
        self.anchor = anchor
    }
}

private func motionRest(_ value: Int32) -> IslandMotion.Rest? {
    switch value {
    case 0: .hidden
    case 1: .hiddenHover
    case 2: .bar
    case 3: .alert
    case 4: .panel
    default: nil
    }
}

private let motionAnchors = [IslandPosition.center, .topLeft, .bottomLeft, .topRight, .bottomRight].map(\.anchor)
    + [IslandGeometry.Anchor(horizontal: .center, vertical: .bottom)]
private let placementEdges: [IslandPlacement.Edge] = [.free, .top, .bottom, .left, .right]

private func anchor(_ position: Int32) -> IslandGeometry.Anchor? {
    motionAnchors.indices.contains(Int(position)) ? motionAnchors[Int(position)] : nil
}

private func frame(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> CGRect? {
    guard [x, y, width, height].allSatisfy(\.isFinite), abs(x) <= 1e8, abs(y) <= 1e8,
          width > 0, height > 0, width <= 100_000, height <= 100_000 else { return nil }
    return CGRect(x: x, y: -y - height, width: width, height: height)
}

@_cdecl("pacer_motion_abi_version")
public func pacerMotionABIVersion() -> Int32 { 2 }

@_cdecl("pacer_motion_create")
public func pacerMotionCreate(_ x: Double, _ y: Double, _ width: Double, _ height: Double,
                              _ rest: Int32, _ blackHeader: Int32, _ position: Int32) -> UnsafeMutableRawPointer? {
    guard let frame = frame(x, y, width, height), let anchor = anchor(position), let rest = motionRest(rest) else { return nil }
    return Unmanaged.passRetained(MotionBox(frame: frame, rest: rest, black: blackHeader != 0, anchor: anchor)).toOpaque()
}

@_cdecl("pacer_motion_destroy")
public func pacerMotionDestroy(_ handle: UnsafeMutableRawPointer?) {
    if let handle { Unmanaged<MotionBox>.fromOpaque(handle).release() }
}

@_cdecl("pacer_motion_retarget")
public func pacerMotionRetarget(_ handle: UnsafeMutableRawPointer?, _ x: Double, _ y: Double, _ width: Double, _ height: Double,
                                _ rest: Int32, _ blackHeader: Int32, _ position: Int32, _ reduceMotion: Int32, _ time: Double) -> Int32 {
    guard let handle, let frame = frame(x, y, width, height), let anchor = anchor(position),
          let rest = motionRest(rest), time.isFinite else { return 0 }
    let box = Unmanaged<MotionBox>.fromOpaque(handle).takeUnretainedValue()
    box.anchor = anchor
    // PanelController retargets from the last displayed sample, including its
    // velocity. Do the same when a hover reverses between display callbacks.
    box.transition = IslandTransition(from: box.latest, to: frame, rest: rest,
        hasBlackHeader: blackHeader != 0, anchor: anchor, start: time, reduceMotion: reduceMotion != 0)
    return 1
}

// ABI 2, 50 doubles. 0..3 raw x/y/w/h, 4..7 expansion/content/black opacity/finished,
// 8..12 width/height/anchor-x/anchor-y/expansion velocities, 13..16 integral window x/y/w/h,
// 17..20 hidden/feedback/header/handle opacity. 21..26 hasAlert/shape/surface opacity/header blur/didLand/reduced,
// 27..42 four values each for reveal, unit-distance offset, blur and scale (icon/title/detail/trailing).
// 43..49 badge/mark/halo scale/halo opacity/wave/depth/glow. With capacity 62,
// 50..61 carry reveal/unit offset/blur/scale for indices 4..6. Absent alerts zero their fields.
@_cdecl("pacer_motion_sample")
public func pacerMotionSample(_ handle: UnsafeMutableRawPointer?, _ time: Double,
                              _ output: UnsafeMutablePointer<Double>?, _ capacity: Int32) -> Int32 {
    guard let handle, let output, capacity >= 50, time.isFinite else { return 0 }
    let box = Unmanaged<MotionBox>.fromOpaque(handle).takeUnretainedValue()
    if var transition = box.transition {
        box.latest = transition.sample(at: time)
        box.transition = box.latest.finished ? nil : transition
    }
    let sample = box.latest, bounds = sample.frame
    let window = sample.geometry.hidden > 0 ? bounds.integral : IslandGeometry.windowFrame(bounds, anchor: box.anchor)
    let velocity = sample.geometry.velocity
    let values: [Double] = [bounds.minX, -bounds.maxY, bounds.width, bounds.height,
        sample.expansion, sample.content, sample.blackOpacity, sample.finished ? 1.0 : 0.0,
        velocity.width, velocity.height, velocity.anchorX, -velocity.anchorY, velocity.expansion,
        window.minX, -window.maxY, window.width, window.height,
        sample.geometry.hidden, sample.geometry.feedback, sample.header, sample.handleOpacity]
    for index in values.indices { output[index] = values[index] }
    if let face = sample.alert {
        let status: [Double] = [1, face.shape, face.surfaceOpacity, face.headerBlur, face.didLand ? 1 : 0, face.reduced ? 1 : 0]
        for index in status.indices { output[21 + index] = status[index] }
        for index in 0..<4 {
            output[27 + index] = face.reveal(index)
            output[31 + index] = face.offset(index, distance: 1)
            output[35 + index] = face.blur(index)
            output[39 + index] = face.scale(index)
        }
        if capacity >= 62 {
            for index in 4...6 {
                let i = index - 4
                output[50 + i] = face.reveal(index)
                output[53 + i] = face.offset(index, distance: 1)
                output[56 + i] = face.blur(index)
                output[59 + i] = face.scale(index)
            }
        }
        let halo = face.halo
        let detail = [face.badge, face.mark, halo.scale, halo.opacity, face.wave, face.depth, face.glow]
        for index in detail.indices { output[43 + index] = detail[index] }
    } else {
        for index in 21..<(capacity >= 62 ? 62 : 50) { output[index] = 0 }
    }
    return 1
}

@_cdecl("pacer_alert_width")
public func pacerAlertWidth() -> Double { IslandAlertMotion.size().width }

@_cdecl("pacer_alert_height")
public func pacerAlertHeight(_ summary: Int32) -> Double { IslandAlertMotion.size(summary: summary != 0).height }

@_cdecl("pacer_alert_radius")
public func pacerAlertRadius(_ height: Double) -> Double { IslandAlertMotion.radius(height: height) }

// Hidden placement uses -1 for Island mode (nil edge) and the alert edge indices otherwise.
@_cdecl("pacer_hidden_can_hide")
public func pacerHiddenCanHide(_ place: Int32) -> Int32 {
    guard place == -1 || placementEdges.indices.contains(Int(place)) else { return 0 }
    let edge = place == -1 ? nil : placementEdges[Int(place)]
    return IslandHiddenGeometry.canHide(attached: place == -1, edge: edge) ? 1 : 0
}

// Input: the collapsed Windows frame (x/y/width/height), placement and feedback (0/1).
// Return 1 with the Windows line frame, 0 for a free island, or -1 for invalid input.
@_cdecl("pacer_hidden_frame")
public func pacerHiddenFrame(_ input: UnsafePointer<Double>?, _ count: Int32,
                             _ output: UnsafeMutablePointer<Double>?, _ capacity: Int32) -> Int32 {
    guard let input, count == 6, let output, capacity >= 4,
          let bar = frame(input[0], input[1], input[2], input[3]),
          let place = Int(exactly: input[4]), place == -1 || placementEdges.indices.contains(place),
          input[5] == 0 || input[5] == 1 else { return -1 }
    let edge = place == -1 ? nil : placementEdges[place]
    guard let line = IslandHiddenGeometry.frame(bar: bar, edge: edge, camera: nil, feedback: input[5] == 1) else { return 0 }
    output[0] = line.minX; output[1] = -line.maxY
    output[2] = line.width; output[3] = line.height
    return 1
}

// ABI 2. Input (17 doubles) uses Windows logical x/y/width/height for the screen
// [0..3], work area [4..7] and collapsed island [8..11]. [12] is the origin
// (0 top center, 1 island), [13] the edge (0 free, 1 top, 2 bottom, 3 left,
// 4 right), [14] the motion position, and [15..16] the requested width/height.
// Output [0..3] is the placed Windows frame. [4] is the motion position
// (0 top center, 1 top left, 2 bottom left, 3 top right, 4 bottom right,
// 5 bottom center), [5] the flat mask (top 1, bottom 2, left 4, right 8),
// and [6] atNotch (0 on Windows). Return 1 on success or 0 for invalid input.
@_cdecl("pacer_alert_place")
public func pacerAlertPlace(_ input: UnsafePointer<Double>?, _ count: Int32,
                            _ output: UnsafeMutablePointer<Double>?, _ capacity: Int32) -> Int32 {
    guard let input, count == 17, let output, capacity >= 7 else { return 0 }
    let values = UnsafeBufferPointer(start: input, count: Int(count))
    guard let screen = frame(values[0], values[1], values[2], values[3]),
          let visible = frame(values[4], values[5], values[6], values[7]),
          let bar = frame(values[8], values[9], values[10], values[11]),
          let size = frame(0, 0, values[15], values[16])?.size,
          values[12] == 0 || values[12] == 1,
          let edgeIndex = Int(exactly: values[13]), placementEdges.indices.contains(edgeIndex),
          let position = Int32(exactly: values[14]), let barAnchor = anchor(position) else { return 0 }
    let origin: IslandAlertPlacement.Origin = values[12] == 0 ? .topCenter(notch: nil)
        : .island(bar, edge: placementEdges[edgeIndex], anchor: barAnchor)
    let placed = IslandAlertPlacement.place(origin, size: size, screen: screen, visible: visible)
    // A Windows taskbar can reserve the top edge even in attached mode.
    let bounds = IslandGeometry.clamp(placed.frame, to: visible)
    guard let moving = motionAnchors.firstIndex(of: placed.anchor) else { return 0 }
    let result: [Double] = [bounds.minX, -bounds.maxY, bounds.width, bounds.height, Double(moving),
                            Double(placed.flat.rawValue), placed.atNotch ? 1 : 0]
    for index in result.indices { output[index] = result[index] }
    return 1
}

/// A read-only allocation bound for the Windows transparent drawing surface.
/// Geometry is evaluated on copies of the original transition. Neither the
/// displayed sample nor the state used by the next retarget is advanced.
@_cdecl("pacer_motion_canvas")
public func pacerMotionCanvas(_ handle: UnsafeMutableRawPointer?, _ time: Double,
                              _ output: UnsafeMutablePointer<Double>?, _ capacity: Int32) -> Int32 {
    guard let handle, let output, capacity >= 4, time.isFinite else { return 0 }
    let box = Unmanaged<MotionBox>.fromOpaque(handle).takeUnretainedValue()
    var bounds = box.latest.frame
    func evaluate(_ instant: Double) -> (CGRect, [Double]) {
        var transition = box.transition
        let sample = transition?.sample(at: instant) ?? box.latest
        let velocity = sample.geometry.velocity
        let horizontal: Double = box.anchor.horizontal == .left ? 0 : box.anchor.horizontal == .right ? 1 : 0.5
        let vertical: Double = box.anchor.vertical == .top ? 1 : 0
        return (sample.frame, [velocity.anchorX - horizontal * velocity.width,
            velocity.anchorX + (1 - horizontal) * velocity.width,
            velocity.anchorY - vertical * velocity.height,
            velocity.anchorY + (1 - vertical) * velocity.height])
    }
    var previousTime = time, previous = evaluate(time)
    bounds = bounds.union(previous.0)
    // Every edge of the original critically damped spring has at most one
    // velocity reversal. Bracket it, then ask that same spring for its extremum.
    for step in 1...75 {
        let nextTime = time + Double(step) / 50
        let next = evaluate(nextTime)
        bounds = bounds.union(next.0)
        for edge in 0..<4 where previous.1[edge] * next.1[edge] < 0 {
            var lower = previousTime, upper = nextTime
            let sign = previous.1[edge] > 0
            for _ in 0..<48 {
                let middle = (lower + upper) / 2
                if (evaluate(middle).1[edge] > 0) == sign { lower = middle } else { upper = middle }
            }
            bounds = bounds.union(evaluate((lower + upper) / 2).0)
        }
        previousTime = nextTime; previous = next
    }
    // Cover the original integral-window quantization, including odd widths.
    bounds = bounds.insetBy(dx: -2, dy: -2).integral
    let values: [Double] = [bounds.minX, -bounds.maxY, bounds.width, bounds.height]
    for index in values.indices { output[index] = values[index] }
    return 1
}

// Input: screen x/y/w/h, work area x/y/w/h (Windows coordinates), display
// mode (automatic/notch/floating), safe top, notch width, position, expanded,
// measured content width/height, measured header width, measured strip height
// and, optionally, the bar size (an index into `CompactBarSize.allCases`).
// Output: target x/y/w/h, expanded canvas w/h, header height, attached,
// effective position and notch width, then the strip width when there is room.
// All measurements are logical points.
@_cdecl("pacer_layout_frame")
public func pacerLayoutFrame(_ input: UnsafePointer<Double>?, _ count: Int32,
                             _ output: UnsafeMutablePointer<Double>?, _ capacity: Int32) -> Int32 {
    guard let input, count == 17 || count == 18, let output, capacity >= 10 else { return 0 }
    let values = Array(UnsafeBufferPointer(start: input, count: Int(count)))
    guard values.allSatisfy(\.isFinite), values[8].rounded() == values[8], (0...2).contains(values[8]),
          values[11].rounded() == values[11], (0...4).contains(values[11]),
          count == 17 || (values[17].rounded() == values[17] && (0..<Double(CompactBarSize.allCases.count)).contains(values[17])),
          let screen = frame(values[0], values[1], values[2], values[3]),
          let visible = frame(values[4], values[5], values[6], values[7]),
          values[9...10].allSatisfy({ $0 >= 0 && $0 <= 10_000 }),
          values[13...16].allSatisfy({ $0 >= 0 && $0 <= 100_000 }) else { return 0 }
    let mode = [IslandDisplayMode.automatic, .notch, .floating][Int(values[8])]
    let size = count == 18 ? CompactBarSize.allCases[Int(values[17])] : .standard
    let layout = mode.layout(safeAreaTop: values[9], hardwareNotchWidth: values[10], size: size)
    let positionIndex = layout.attached ? 0 : Int(values[11])
    let position = [IslandPosition.center, .topLeft, .bottomLeft, .topRight, .bottomRight][positionIndex]
    func bounds(expanded: Bool) -> CGRect {
        if position.side != nil {
            return IslandGeometry.sideFrame(visible: visible, position: position, stripHeight: values[16], expanded: expanded,
                panelWidth: IslandWidth.sidePanel(contentWidth: values[13]), contentHeight: values[14], stripWidth: layout.stripWidth)
        }
        let width = IslandWidth.desired(expanded: expanded, notchWidth: layout.notchWidth, leading: 80, trailing: 65,
            contentWidth: values[13], headerWidth: values[15])
        return IslandGeometry.frame(screen: screen, visible: visible, notchWidth: layout.notchWidth,
            topHeight: layout.topHeight, expanded: expanded, attached: layout.attached,
            contentHeight: values[14], desiredWidth: width)
    }
    let target = bounds(expanded: values[12] != 0), canvas = bounds(expanded: true)
    var result: [Double] = [target.minX, -target.maxY, target.width, target.height, canvas.width, canvas.height,
        layout.topHeight, layout.attached ? 1 : 0, Double(positionIndex), layout.notchWidth]
    if capacity >= 11 { result.append(layout.stripWidth) }
    for index in result.indices { output[index] = result[index] }
    return 1
}
