import AppKit
import ObjectiveC
import SwiftUI
import PacerCore
import QuartzCore

private final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PanelController: NSObject {
    private let model: IslandModel
    private let panel: IslandPanel
    private let presentation: IslandPresentation
    private let hosting: NSHostingView<IslandView>
    private let screens: () -> [NSScreen]
    private let pointerLocation: () -> CGPoint
    private var currentScreenNumber: Int?
    private var followsPointer = false
    private var wasHeld = false
    private let hardwareCameraFrame: (NSScreen) -> CGRect
    private let mediaTime: () -> TimeInterval
    private let makeDisplayLink: (NSScreen, Any, Selector) -> CADisplayLink?
    private let statusBar: NSStatusBar?
    private var usesExpandedInterface: Bool { statusView?.usesExpandedInterface == true }
    private var statusItem: NSStatusItem?
    private var statusView: MenuBarStatusView?
    private var statusSessionLayoutAnimated: Bool?
    private var statusSessionCancelling = false
    /// When the current macOS 27 session began, on the event clock.
    private var statusSessionBegan: TimeInterval?
    private var statusObservers: [NSObjectProtocol] = []
    private var statusVisibilityObservation: NSKeyValueObservation?
    private var statusLayoutQueued = false
    private var pendingStatusWidth: CGFloat?
    private var pendingStatusLabel: String?
    private var statusMenuOpen = false
    private typealias MenuBarAnchor = (screen: NSScreen, frame: CGRect)
    private var menuBarClick: MenuBarAnchor?
    private var statusMenuClick: MenuBarAnchor?
    private var statusItemStarted = 0.0
    private var menuBarPopup: MenuBarPopup?
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var displayLink: CADisplayLink?
    private var motion: IslandTransition?
    private var motionRevision = 0
    private var displayKey: String?
    /// The point the current frame keeps fixed; set before each frame is applied.
    private var anchor = IslandGeometry.Anchor.topCenter
    /// The collapsed bar's two shapes from the last layout, for Free Move.
    private var headerSize = CGSize(width: 300, height: 38)
    private var stripSize = CGSize(width: IslandGeometry.stripWidth, height: 132)
    private struct Move {
        /// The pointer's place on the bar, as fractions from its top left.
        var grab: CGPoint
        var size: CGSize
        var screen: NSScreen
        var edge = IslandPlacement.Edge.free
        var placement: IslandPlacement?
    }
    /// While set, the move owns the panel's frame and layout waits.
    private var move: Move?
    private var snapPreview: SnapPreviewPanel?
    private var decoration: IslandDecorationPanel?
    private var alertDepth: IslandAlertDepthPanel?
    private var lostMouseUpCheck: DispatchWorkItem?

    init(model: IslandModel, screens: @escaping () -> [NSScreen] = { NSScreen.screens },
         pointerLocation: @escaping () -> CGPoint = { NSEvent.mouseLocation },
         mediaTime: @escaping () -> TimeInterval = CACurrentMediaTime,
         makeDisplayLink: @escaping (NSScreen, Any, Selector) -> CADisplayLink? = { $0.displayLink(target: $1, selector: $2) },
         hardwareCameraFrame: ((NSScreen) -> CGRect)? = nil,
         statusBar: NSStatusBar? = .system) {
        self.model = model
        self.screens = screens
        self.pointerLocation = pointerLocation
        self.hardwareCameraFrame = hardwareCameraFrame ?? Self.cameraFrame(on:)
        self.mediaTime = mediaTime
        self.makeDisplayLink = makeDisplayLink
        self.statusBar = statusBar
        let presentation = IslandPresentation()
        self.presentation = presentation
        hosting = NSHostingView(rootView: IslandView(model: model, presentation: presentation))
        panel = IslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.title = "Codex Pacer"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        model.onLayoutChange = { [weak self] in self?.layout() }
        model.onShowPanel = { [weak self] in self?.show() }
        model.onWillPresentAlert = { [weak self] in self?.followPointer() }
        model.onAlertAnnouncement = { [weak panel] message in
            guard let panel else { return }
            NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
                .announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ])
        }
        model.onFocusRequested = { [weak self] in
            guard let self, !self.model.interactionSuspended else { return }
            self.panel.makeKey()
        }
        model.onBeginMove = { [weak self] grab in self?.beginMove(grab: grab) }
        model.pointerInAlertArea = { [weak self] in
            guard let self else { return false }
            let frame = self.model.isMenuBar ? self.menuBarPopup?.targetFrame : self.presentation.alertPlacement?.frame
            return frame?.contains(NSEvent.mouseLocation) == true
        }
        model.permitsMenuBarAlert = { [weak self] in
            guard let self, let screen = self.menuBarScreen else { return false }
            return self.model.showInFullscreen || !self.menuBarScreenIsFullscreen(screen)
        }
        model.onEndMoveGesture = { [weak self] in self?.finishMove() }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.layout(animated: false, checkPointer: true) }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            Task { @MainActor in
                guard let self else { return }
                if !self.model.isMenuBar {
                    if pid != ProcessInfo.processInfo.processIdentifier { self.followPointer() }
                    return
                }
                if pid != ProcessInfo.processInfo.processIdentifier, self.model.expanded, !self.model.pinned { self.model.close() }
                self.queueStatusLayout()
            }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.followPointer(); self?.queueStatusLayout() }
        })
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.followPointer() }
            })
        }
        observers.append(workspace.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                if self?.menuBarPopup != nil { self?.layout() }
            }
        })
        // A pinned panel covered by full-screen windows or on a dark display is not being read.
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: panel, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.model.setVisibilityBlocked(.occluded, self.panel.isVisible && !self.panel.occlusionState.contains(.visible))
            }
        })
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            let primary = event.type == .leftMouseDown, time = event.timestamp, location = event.locationInWindow
            Task { @MainActor in
                guard let self else { return }
                self.followPointer()
                if primary, self.expandedSessionClickCloses(at: location, time: time) {
                    self.model.close()
                    return
                }
                // Clicks elsewhere while collapsed have nothing to close.
                guard self.move != nil || self.model.expanded || self.model.pinned,
                      !self.keepsMenuBarPanelOpen,
                      !self.panel.frame.contains(NSEvent.mouseLocation),
                      !self.isMouseInStatusItem() else { return }
                self.cancelMove()
                self.model.close()
            }
        }) { monitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            self?.followPointer()
            if let self, (self.model.expandMode == .click || self.model.isMenuBar), self.move == nil, self.model.expanded || self.model.pinned,
               !self.keepsMenuBarPanelOpen,
               Self.isOutsideIsland(event.window, panel: self.panel, preview: self.snapPreview),
               !self.isEventInStatusItem(event) {
                self.cancelMove()
                self.model.close()
            }
            return event
        }) { monitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self else { return event }
            // A drag takes Escape before Escape-to-close.
            if event.keyCode == 53, self.move != nil { self.cancelMove(); return nil }
            if event.keyCode == 53, event.window === self.panel { self.model.close(); return nil }
            return event
        }) { monitors.append(monitor) }
        // The panel moves with the pointer, so follow AppKit's events rather
        // than the drag gesture's local coordinates.
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp], handler: { [weak self] event in
            guard let self, self.move != nil else { return event }
            if event.type == .leftMouseUp { self.finishMove() } else { self.updateMove(cursor: NSEvent.mouseLocation) }
            return event
        }) { monitors.append(monitor) }
        layout(animated: false)
        if !model.isMenuBar { panel.orderFrontRegardless() }
        if model.pinned { panel.makeKey() }
    }

    static func isOutsideIsland(_ window: NSWindow?, panel: NSWindow, preview: NSWindow?) -> Bool {
        // Menu tracking normally consumes its own events. A popup menu window can also be unparented.
        guard let window, window.level != .popUpMenu else { return false }
        for ancestor in sequence(first: window, next: { $0.parent ?? $0.sheetParent }) {
            if ancestor === panel || ancestor === preview { return false }
        }
        return true
    }

    func show() {
        guard !model.interactionSuspended else { return }
        if !model.isMenuBar { model.pinned = true }
        // AppKit provides no public equivalent to cancel() for starting a
        // session. Requests from Pacer can still show its standalone panel.
        model.setExpanded(true)
        if !model.isMenuBar { panel.orderFrontRegardless() }
        panel.makeKey()
    }

    private static func number(_ screen: NSScreen) -> Int { DisplayIdentity.number(screen) }
    private var displayHeld: Bool { model.expanded || model.pinned || model.islandMoving || model.alert != nil }

    /// Only desktop events and the start of an alert sample the pointer here.
    func followPointer() {
        guard followsPointer, !displayHeld,
              let target = selectedScreen(among: screens(), checkPointer: true),
              Self.number(target) != currentScreenNumber else { return }
        currentScreenNumber = Self.number(target)
        layout(animated: false)
    }

    /// The chosen display, found by its UUID, or the main one when none is
    /// chosen or it is gone. A choice saved before the UUID uses its number.
    private func selectedScreen(among screens: [NSScreen], checkPointer: Bool = false) -> NSScreen? {
        if followsPointer {
            let pointer = checkPointer && screens.count > 1 && !displayHeld ? pointerLocation() : nil
            return DisplayIdentity.following(pointer, among: screens, current: currentScreenNumber, held: displayHeld)
        }
        if model.displayID != 0, let saved = model.defaults.string(forKey: DisplayIdentity.defaultsKey) {
            return screens.first { DisplayIdentity.uuid($0) == saved } ?? screens.first
        }
        return screens.first { Self.number($0) == model.displayID } ?? screens.first
    }
    /// Keeps the chosen display's number and UUID in step: a display plugged
    /// in again may get a new number, and a choice from before the UUID gains one.
    private func syncDisplayChoice(_ screen: NSScreen) {
        let defaults = model.defaults, chosen = model.displayID
        guard chosen != 0, let uuid = DisplayIdentity.uuid(screen) else { return }
        let saved = defaults.string(forKey: DisplayIdentity.defaultsKey)
        if saved == uuid, Self.number(screen) != chosen {
            defaults.set(Self.number(screen), forKey: "displayID")
            model.islandPlacementSaved()
        } else if saved == nil, Self.number(screen) == chosen {
            defaults.set(uuid, forKey: DisplayIdentity.defaultsKey)
        }
    }

    private static var buttonHeld: Bool { NSEvent.pressedMouseButtons & 1 != 0 }

    private static func cameraFrame(on screen: NSScreen) -> CGRect {
        let height = screen.safeAreaInsets.top
        if height > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            return CGRect(x: left.maxX, y: screen.frame.maxY - height,
                          width: max(0, right.minX - left.maxX), height: height)
        }
        return CGRect(x: screen.frame.midX, y: screen.frame.maxY - height, width: 0, height: height)
    }

    func layout(animated: Bool = true, checkPointer: Bool = false) {
        if move != nil, !Self.buttonHeld { checkForLostMouseUp() }
        guard move == nil else { return }
        // Ordering out resigns key after the fade. Keep the glass in its
        // current activation state while the dropdown is still on screen.
        let closingMenuBar = menuBarPopup != nil && model.displayMode == .menuBar && model.alert == nil
        if !model.expanded && !closingMenuBar { panel.resignKey() }
        // Ordinary layout changes keep the last target. Sample again on
        // enabling Follow Pointer or releasing the panel, drag or alert.
        let displays = screens(), wasFollowing = followsPointer
        followsPointer = displays.count > 1 && !model.displayMode.isMenuBar && model.followsPointer
        let samplePointer = checkPointer || !wasFollowing || (wasHeld && !displayHeld)
        wasHeld = displayHeld
        guard let screen = selectedScreen(among: displays, checkPointer: samplePointer) else { return }
        let forceNotch = model.isDemo && CommandLine.arguments.contains("--demo-notch")
        if !forceNotch && model.displayMode.isMenuBar {
            layoutMenuBar(fallbackScreen: screen, animated: animated)
            return
        }
        let hardware = hardwareCameraFrame(screen)
        let camera = forceNotch && hardware.height == 0
            ? CGRect(x: screen.frame.midX - 90, y: screen.frame.maxY - 36, width: 180, height: 36) : hardware
        currentScreenNumber = Self.number(screen)
        if !followsPointer { syncDisplayChoice(screen) }
        let key = DisplayIdentity.key(screen, among: displays)
        // Leaving Menu Bar is an explicit position choice, even on the first
        // island layout after a relaunch. A saved place must not replace it.
        if menuBarPopup != nil {
            model.placeMoved(toDisplay: key, name: screen.localizedName)
        }
        _ = model.arrive(onDisplay: key, name: screen.localizedName, hasNotch: camera.height > 0)
        let mode: IslandDisplayMode = forceNotch ? .notch : model.displayMode
        if mode == .menuBar {
            layoutMenuBar(fallbackScreen: screen, animated: animated)
            return
        }
        let animated = animated && menuBarPopup == nil
        if menuBarPopup != nil {
            stopMotion()
            panel.orderOut(nil)
            panel.contentView = hosting
            menuBarPopup = nil
        }
        removeStatusItem()
        panel.becomesKeyOnlyIfNeeded = true
        if model.isMenuBar { model.isMenuBar = false }
        let screenNotchSize = camera.size
        if model.screenNotchSize != screenNotchSize { model.screenNotchSize = screenNotchSize }
        let layout = mode.layout(safeAreaTop: screenNotchSize.height, hardwareNotchWidth: screenNotchSize.width,
            size: CompactBarSize.load(from: model.defaults))
        if model.isAttached != layout.attached { model.isAttached = layout.attached }
        if model.atHardwareNotch != layout.atHardwareNotch { model.atHardwareNotch = layout.atHardwareNotch }
        if model.stripWidth != layout.stripWidth { model.stripWidth = layout.stripWidth }
        if model.notchWidth != layout.notchWidth { model.notchWidth = layout.notchWidth }
        if model.baseHeaderHeight != layout.topHeight { model.baseHeaderHeight = layout.topHeight }
        let headerHeight = layout.topHeight
        if model.topHeight != headerHeight { model.topHeight = headerHeight }
        let collapsedWidth = IslandWidth.desired(expanded: false, notchWidth: layout.notchWidth,
            leading: 80, trailing: 65,
            headerWidth: model.measuredCompactWidth)
        let expandedWidth = IslandWidth.desired(expanded: true, notchWidth: layout.notchWidth,
            leading: 80, trailing: 65,
            contentWidth: model.measuredContentWidth, headerWidth: model.measuredCompactWidth)
        headerSize = CGSize(width: max(1, min(screen.frame.width - 24, collapsedWidth)), height: model.topHeight)
        stripSize = CGSize(width: layout.stripWidth, height: model.stripHeight)
        let sidePanelWidth = IslandWidth.sidePanel(contentWidth: model.measuredContentWidth)
        let anchor: IslandGeometry.Anchor, dock: IslandPosition?, opensUp: Bool, edge: IslandPlacement.Edge?
        let islandFrame: (Bool) -> CGRect
        let alertOrigin: (CGRect) -> IslandAlertPlacement.Origin
        if !layout.attached, let placement = IslandPlacement.load(from: model.defaults) {
            // Free Move: the dragged place, opening toward the room it has.
            let vertical = placement.vertical, visible = screen.visibleFrame, content = model.panelContentHeight
            let barSize = vertical ? stripSize : headerSize
            let width = vertical ? layout.stripWidth + sidePanelWidth : expandedWidth
            let arranged = { (expanded: Bool) in
                IslandGeometry.arrange(placement, visible: visible, barSize: barSize, expandedWidth: width,
                    contentHeight: content, expanded: expanded)
            }
            let open = arranged(true)
            anchor = open.anchor
            dock = vertical ? .corner(side: placement.edge == .left ? .left : .right, bottom: open.opensUp) : nil
            opensUp = !vertical && open.opensUp
            edge = placement.edge == .free ? nil : placement.edge
            alertOrigin = { .island($0, edge: placement.edge, anchor: open.anchor) }
            islandFrame = { arranged($0).frame }
        } else {
            // The notch, or a saved position from before Free Move.
            let position = layout.attached ? IslandPosition.center : model.islandPosition
            let side = position.side == nil ? nil : position
            anchor = position.anchor; dock = side; opensUp = false
            edge = position.side.map { $0 == .left ? .left : .right }
            // The floating top centre sits below the menu bar, against no edge.
            alertOrigin = { bar in
                layout.attached ? .topCenter(notch: camera.isEmpty ? nil : camera)
                    : .island(bar, edge: edge ?? .free, anchor: position.anchor)
            }
            islandFrame = { expanded in
                if let side {
                    return IslandGeometry.sideFrame(visible: screen.visibleFrame, position: side, stripHeight: self.model.stripHeight,
                        expanded: expanded, panelWidth: sidePanelWidth, contentHeight: self.model.panelContentHeight,
                        stripWidth: layout.stripWidth)
                }
                return IslandGeometry.frame(screen: screen.frame, visible: screen.visibleFrame, notchWidth: layout.notchWidth,
                    topHeight: self.model.topHeight, expanded: expanded, attached: layout.attached,
                    contentHeight: self.model.panelContentHeight, desiredWidth: expanded ? expandedWidth : collapsedWidth)
            }
        }
        if model.sideDock != dock { model.sideDock = dock }
        if model.opensUp != opensUp { model.opensUp = opensUp }
        if model.dockedEdge != edge { model.dockedEdge = edge }
        let bar = islandFrame(false), expandedFrame = islandFrame(true)
        let rest: IslandMotion.Rest = model.alert != nil ? .alert : model.showsHiddenIsland ? (model.hiddenHoverFeedback ? .hiddenHover : .hidden)
            : (model.expanded ? .panel : .bar)
        let alertPlacement = IslandAlertPlacement.place(alertOrigin(bar),
            size: IslandAlertMotion.size(summary: model.alert?.summary.isEmpty == false),
            screen: screen.frame, visible: screen.visibleFrame)
        let frame: CGRect
        switch rest {
        case .hidden, .hiddenHover:
            frame = IslandHiddenGeometry.frame(bar: bar, edge: layout.attached ? nil : edge ?? .free,
                camera: layout.attached ? camera : nil, feedback: rest == .hiddenHover) ?? bar
        case .alert: frame = alertPlacement.frame
        case .bar: frame = bar
        case .panel: frame = expandedFrame
        }
        // Keep native controls and glass in the chosen material's appearance.
        // At rest the line tracks the app's changing system label colors.
        if let alert = model.alert, presentation.alert?.id != alert.id || presentation.alert?.summary != alert.summary {
            presentation.alert = alert
        }
        let cameraCenter = camera.isEmpty ? screen.frame.midX : camera.midX
        if presentation.alertCameraCenter != cameraCenter { presentation.alertCameraCenter = cameraCenter }
        if rest == .alert, presentation.alertPlacement != alertPlacement { presentation.alertPlacement = alertPlacement }
        let material = rest == .alert ? model.appearance.alertMaterial(camera: alertPlacement.atNotch) : model.appearance
        let appearance = rest.isHidden ? nil : NSAppearance(named: material.isLight ? .aqua : .darkAqua)
        if panel.appearance?.name != appearance?.name { panel.appearance = appearance }
        if presentation.canvas != expandedFrame.size { presentation.canvas = expandedFrame.size }
        panel.collectionBehavior = model.showInFullscreen ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.canJoinAllSpaces]
        let current = presentation.sample
        // At a hardware notch the collapsed bar is black whatever the material;
        // attached to a screen without one, it keeps its material.
        let hasBlackHeader = rest == .alert ? alertPlacement.atNotch : layout.atHardwareNotch
        // Only a free capsule casts a shadow; an island against an edge flares into it.
        let floating = rest != .alert && !layout.attached && dock == nil && edge == nil
        if panel.hasShadow != floating { panel.hasShadow = floating }
        let target = IslandTransition.Sample.resting(at: frame, rest: rest, hasBlackHeader: hasBlackHeader)
        // An alert grows from and folds back to its own anchor.
        let moving = rest == .alert ? alertPlacement.anchor : anchor
        let from = moving.point(in: current.frame), to = moving.point(in: frame)
        // A tall panel that slides inward to fit moves its anchor between the
        // bar and the open panel; that still springs like any open or close.
        let resting = [bar, expandedFrame].map { anchor.point(in: $0).y }
        let onTrack = { (y: CGFloat) in y >= resting.min()! - 1 && y <= resting.max()! + 1 }
        let sameAnchor = displayKey == key && moving == self.anchor && abs(from.x - to.x) < 1
            && (abs(from.y - to.y) < 1 || (onTrack(from.y) && onTrack(to.y)))
        // A camera housing can be off center. Its anchor travels with the spring
        // on this display, just as the shell dimensions do.
        let followsHandle = displayKey == key && moving == self.anchor && (rest.isHidden || current.geometry.hidden > 0)
        let followsAlert = displayKey == key && (rest == .alert || current.alert != nil)
        displayKey = key
        self.anchor = moving
        if animated && (sameAnchor || followsHandle || followsAlert) && !model.islandMoving {
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            // Quota/settings updates must not restart an unchanged destination.
            if let motion, motion.target.frame == frame, motion.rest == rest, motion.reduceMotion == reduceMotion,
               motion.hasBlackHeader == hasBlackHeader { return }
            if current.finished, (current.alert != nil) == (rest == .alert), current.frame == frame, current.expansion == target.expansion,
               current.geometry.hidden == target.geometry.hidden, current.geometry.feedback == target.geometry.feedback,
               current.blackOpacity == target.blackOpacity {
                stopMotion(); return
            }
            motion = IslandTransition(from: current, to: frame, rest: rest,
                                      hasBlackHeader: hasBlackHeader, anchor: moving, start: mediaTime(), reduceMotion: reduceMotion)
            motionRevision += 1
            startDisplayLink(on: screen)
        } else {
            stopMotion()
            apply(target)
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    // MARK: Menu Bar Mode

    private var keepsMenuBarPanelOpen: Bool { model.isMenuBar && model.pinned }

    private var statusItemButtonScreenFrame: CGRect? {
        guard let button = statusItem?.button, let window = button.window else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        return frame.isEmpty ? nil : frame
    }

    private func screen(containing frame: CGRect) -> NSScreen? {
        let displays = screens()
        return IslandGeometry.menuBarScreenIndex(anchor: frame, screens: displays.map(\.frame)).map { displays[$0] }
    }

    private var menuBarScreen: NSScreen? {
        if let click = menuBarClick, screens().contains(click.screen) { return click.screen }
        return statusItemButtonScreenFrame.flatMap(screen(containing:)) ??
            statusItem?.button?.window?.screen ??
            screens().first { $0.frame.contains(NSEvent.mouseLocation) } ?? screens().first
    }

    private var visibleStatusFrame: CGRect? {
        guard let statusItem, statusItem.isVisible, let button = statusItem.button,
              !button.isHiddenOrHasHiddenAncestor, button.visibleRect.contains(button.bounds),
              let window = button.window, window.isVisible, window.alphaValue > 0,
              window.occlusionState.contains(.visible),
              let frame = statusItemButtonScreenFrame, let screen = screen(containing: frame),
              IslandGeometry.menuBarContainsItem(frame, screen: screen.frame, visible: screen.visibleFrame,
                  systemThickness: statusBar?.thickness ?? 0, safeAreaTop: screen.safeAreaInsets.top,
                  camera: hardwareCameraFrame(screen)) else { return nil }
        return frame
    }

    private func isMouseInStatusItem(_ location: CGPoint = NSEvent.mouseLocation) -> Bool {
        if let click = menuBarClick, click.frame.contains(location) { return true }
        return visibleStatusFrame?.contains(location) == true
    }

    /// macOS 27 consumes clicks on the item and keeps an active session through
    /// another click, so that click closes the panel here. The opening click
    /// can arrive after the session began; its earlier timestamp excludes it.
    private func expandedSessionClickCloses(at location: CGPoint, time: TimeInterval) -> Bool {
        guard usesExpandedInterface, model.expanded,
              Self.clickFollowsSession(clickTime: time, sessionBegan: statusSessionBegan) else { return false }
        return isMouseInStatusItem(location)
    }

    static func clickFollowsSession(clickTime: TimeInterval, sessionBegan: TimeInterval?) -> Bool {
        guard let sessionBegan else { return false }
        return clickTime > sessionBegan
    }

    private func isEventInStatusItem(_ event: NSEvent) -> Bool {
        guard let window = statusItem?.button?.window else { return false }
        return event.window === window
    }

    static func dismissesPinnedMenuBarPanel(event: NSEvent?, statusWindow: NSWindow?) -> Bool {
        // AppKit uses the same end callback for focus changes and explicit dismissals.
        guard let event else { return false }
        switch event.type {
        case .keyDown:
            return event.keyCode == 53
        case .leftMouseDown, .rightMouseDown:
            return statusWindow != nil && event.window === statusWindow
        default:
            return false
        }
    }

    private func ensureStatusItem() {
        guard statusItem == nil, let statusBar else { return }
        let item = statusBar.statusItem(withLength: 30)
        guard let button = item.button else {
            statusBar.removeStatusItem(item)
            return
        }
        statusItem = item
        statusItemStarted = mediaTime()
        item.autosaveName = "CodexPacer"
        statusVisibilityObservation = item.observe(\.isVisible) { [weak self] _, _ in
            Task { @MainActor in self?.queueStatusLayout() }
        }
        let content = MenuBarStatusContent(model: model, updateWidth: { [weak self, weak item] width in
            guard let self, let item, self.statusItem === item, width > 0,
                  ceil(width) != (self.pendingStatusWidth ?? item.length) else { return }
            self.pendingStatusWidth = ceil(width)
            self.queueStatusLayout()
        }, updateLabel: { [weak self, weak item] label in
            guard let self, let item, self.statusItem === item else { return }
            self.pendingStatusLabel = label
            self.queueStatusLayout()
        })
        let usesExpandedInterface: Bool
        if #available(macOS 27.0, *) {
            usesExpandedInterface = StatusItemExpandedInterface.install(delegate: self, on: item)
        } else {
            usesExpandedInterface = false
        }
        button.postsFrameChangedNotifications = true
        let view = MenuBarStatusView(button: button, content: content, thickness: statusBar.thickness,
                                     usesExpandedInterface: usesExpandedInterface)
        statusView = view
        // AppKit dims a custom view on an inactive display's menu bar only when
        // the button has a non-template image; an empty one draws nothing.
        button.image = NSImage()
        view.press = { [weak self] event in self?.statusItemClicked(event: event) }
        view.windowChanged = { [weak self] in self?.observeStatusWindow() }
        view.appearanceChanged = { [weak self, weak view] in
            guard let self, let view, view.isLight != self.model.menuBarLight else { return }
            self.queueStatusLayout()
        }
        view.updateAccessibilityLabel("Codex Pacer")
        button.target = self
        if usesExpandedInterface {
            // Clicks go to the session delegate; only accessibility presses reach the button.
            button.action = #selector(performAccessibilityStatusItemPress(_:))
        } else {
            button.setAccessibilityElement(false)
            button.action = #selector(performStatusItemAction(_:))
        }
        updateStatusAppearance()
        observeStatusWindow()
        // The system can install the button's window after this layout.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak item] in
            guard let self, let item, self.statusItem === item else { return }
            self.queueStatusLayout()
        }
    }

    private func observeStatusWindow() {
        statusObservers.forEach { NotificationCenter.default.removeObserver($0) }
        statusObservers.removeAll()
        if let button = statusItem?.button {
            statusObservers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                object: button, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.queueStatusLayout() }
            })
        }
        if let window = statusItem?.button?.window {
            for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                         NSWindow.didChangeScreenNotification, NSWindow.didChangeOcclusionStateNotification] {
                statusObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.queueStatusLayout() }
                })
            }
        }
        queueStatusLayout()
    }

    private func queueStatusLayout() {
        guard statusItem != nil, !statusLayoutQueued else { return }
        statusLayoutQueued = true
        scheduleStatusLayoutIfIdle()
    }

    private func scheduleStatusLayoutIfIdle() {
        guard statusLayoutQueued, statusSessionLayoutAnimated == nil, !statusSessionCancelling,
              menuBarPopup?.isAnimating != true else { return }
        DispatchQueue.main.async { [weak self, weak item = statusItem] in
            // A press can start or reverse a fade after the work was queued.
            guard let self, let item, self.statusItem === item, self.statusLayoutQueued,
                  self.statusSessionLayoutAnimated == nil, !self.statusSessionCancelling,
                  self.menuBarPopup?.isAnimating != true else { return }
            self.statusLayoutQueued = false
            if let width = self.pendingStatusWidth {
                self.pendingStatusWidth = nil
                if item.length != width { item.length = width }
            }
            if let label = self.pendingStatusLabel {
                self.pendingStatusLabel = nil
                self.statusView?.updateAccessibilityLabel(label)
            }
            self.statusView?.updateButtonHeight()
            self.updateStatusAppearance()
            self.layout(animated: false)
        }
    }

    private func updateStatusAppearance() {
        guard let view = statusView else { return }
        let light = view.isLight
        view.updateIconAppearance(light: light)
        if model.menuBarLight != light { model.menuBarLight = light }
    }

    private func removeStatusItem() {
        guard let statusItem else { return }
        self.statusItem = nil
        if #available(macOS 27.0, *), usesExpandedInterface {
            if !statusSessionCancelling, let session = StatusItemExpandedInterface.session(on: statusItem) {
                StatusItemExpandedInterface.cancel(session)
            }
            StatusItemExpandedInterface.setDelegate(nil, on: statusItem)
        }
        statusSessionLayoutAnimated = nil
        statusSessionCancelling = false
        statusVisibilityObservation = nil
        statusView?.windowChanged = nil
        statusView?.removeFromSuperview()
        statusView = nil
        statusObservers.forEach { NotificationCenter.default.removeObserver($0) }
        statusObservers.removeAll()
        statusLayoutQueued = false
        pendingStatusWidth = nil
        pendingStatusLabel = nil
        statusBar?.removeStatusItem(statusItem)
        menuBarClick = nil
        model.menuBarItemVisible = nil
        model.menuBarLight = nil
    }

    /// A full-screen window fills the display in the active space. The window
    /// server provides its bounds without reading titles or requesting capture.
    private func menuBarScreenIsFullscreen(_ screen: NSScreen) -> Bool {
        guard let primary = screens().first,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                  as? [[String: Any]] else { return false }
        let frame = screen.frame
        let bounds = CGRect(x: frame.minX, y: primary.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
        return windows.contains { window in
            guard let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = window[kCGWindowOwnerPID as String] as? Int32, pid != ProcessInfo.processInfo.processIdentifier,
                  let raw = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let rect = CGRect(dictionaryRepresentation: raw as CFDictionary) else { return false }
            return rect.insetBy(dx: -1, dy: -1).contains(bounds) && bounds.insetBy(dx: -1, dy: -1).contains(rect)
        }
    }

    private func menuBarAnchor(for event: NSEvent?) -> MenuBarAnchor? {
        guard statusItem?.isVisible == true, let frame = statusItemButtonScreenFrame,
              let source = screen(containing: frame) else { return nil }
        guard let event, [.leftMouseDown, .rightMouseDown, .leftMouseUp, .rightMouseUp].contains(event.type),
              isEventInStatusItem(event) else { return (source, frame) }
        let location = NSEvent.mouseLocation
        guard let clicked = screens().first(where: { $0.frame.contains(location) }) else { return nil }
        if source == clicked { return (clicked, frame) }
        // The system can mirror a status button on a second display.
        let mirrored = frame.offsetBy(dx: clicked.frame.maxX - source.frame.maxX, dy: clicked.frame.maxY - source.frame.maxY)
        let anchor = mirrored.contains(location) ? mirrored : CGRect(x: location.x - frame.width / 2, y: mirrored.minY,
                                                                     width: frame.width, height: frame.height)
        return (clicked, anchor)
    }

    @objc private func performStatusItemAction(_ sender: Any?) {
        statusItemClicked(event: NSApp.currentEvent)
    }

    @objc private func performAccessibilityStatusItemPress(_ sender: Any?) {
        guard !model.interactionSuspended else { return }
        if model.expanded {
            model.close()
        } else {
            menuBarClick = menuBarAnchor(for: nil)
            show()
        }
    }

    private func statusItemClicked(event: NSEvent?) {
        guard let view = statusView else { return }
        if MenuBarStatusView.isContextPress(event) {
            showStatusItemMenu(from: view, event: event)
            return
        }
        guard !usesExpandedInterface, !model.interactionSuspended,
              event?.modifierFlags.contains(.command) != true else { return }
        if model.expanded {
            model.close()
        } else {
            menuBarClick = menuBarAnchor(for: event)
            show()
        }
    }

    private func showStatusItemMenu(from view: MenuBarStatusView, event: NSEvent?) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ key: String, _ action: Selector, shortcut: String = "", enabled: Bool = true) {
            let item = NSMenuItem(title: L10n.text(key), action: action, keyEquivalent: shortcut)
            item.target = self
            item.isEnabled = enabled
            menu.addItem(item)
        }
        if model.expanded {
            add("menu_bar.close_panel", #selector(closeMenuBarDropdown), enabled: !model.interactionSuspended)
        } else {
            add("menu_bar.open_panel", #selector(openMenuBarDropdown), enabled: !model.interactionSuspended)
        }
        add("activity.mark_all_read", #selector(markAllReadFromStatusMenu), enabled: model.canMarkAllRead)
        menu.addItem(.separator())
        add("common.refresh", #selector(refreshFromStatusMenu),
            enabled: !model.enabledProviders.allSatisfy { model.providerRefreshing($0) })
        add("common.settings_menu", #selector(openSettingsFromStatusMenu), shortcut: ",")
        menu.addItem(.separator())
        add("common.quit", #selector(quitFromStatusMenu), shortcut: "q")
        statusMenuClick = menuBarAnchor(for: event)
        statusMenuOpen = true
        updateStatusHighlight()
        defer {
            statusMenuClick = nil
            statusMenuOpen = false
            updateStatusHighlight()
        }
        let bottom = view.isFlipped ? view.bounds.maxY : view.bounds.minY
        menu.popUp(positioning: nil, at: CGPoint(x: view.bounds.minX, y: bottom), in: view)
    }

    @objc private func closeMenuBarDropdown() { model.close() }
    @objc private func openMenuBarDropdown() {
        guard !model.interactionSuspended, let item = statusItem else { return }
        let click = statusMenuClick
        // Finish the context menu's tracking before presenting the panel.
        DispatchQueue.main.async { [weak self, weak item] in
            guard let self, let item, self.statusItem === item else { return }
            self.menuBarClick = click
            self.show()
        }
    }
    @objc private func markAllReadFromStatusMenu() { model.markAllRead() }
    @objc private func refreshFromStatusMenu() {
        model.refreshQuota()
        model.refreshTaskSources()
    }
    @objc private func openSettingsFromStatusMenu() {
        model.onSettings?(nil)
    }
    @objc private func quitFromStatusMenu() {
        model.onQuit?()
    }

    private func layoutMenuBar(fallbackScreen: NSScreen, animated: Bool) {
        ensureStatusItem()
        guard statusSessionLayoutAnimated == nil, !statusSessionCancelling else { return }
        if #available(macOS 27.0, *), usesExpandedInterface, !model.expanded,
           let item = statusItem, let session = StatusItemExpandedInterface.session(on: item) {
            statusSessionCancelling = true
            StatusItemExpandedInterface.cancel(session)
            return
        }
        let visibleFrame = visibleStatusFrame
        if statusItem != nil, visibleFrame != nil || mediaTime() - statusItemStarted >= 0.45 {
            let visible = visibleFrame != nil
            if model.menuBarItemVisible != visible { model.menuBarItemVisible = visible }
        }
        if !model.expanded { menuBarClick = nil }
        let screen = menuBarScreen ?? fallbackScreen
        let hardware = hardwareCameraFrame(screen)
        if model.screenNotchSize != hardware.size { model.screenNotchSize = hardware.size }
        if !model.isMenuBar { model.isMenuBar = true }
        if model.isAttached { model.isAttached = false }
        if model.atHardwareNotch { model.atHardwareNotch = false }
        if model.notchWidth != 0 { model.notchWidth = 0 }
        if model.sideDock != nil { model.sideDock = nil }
        if model.opensUp { model.opensUp = false }
        if model.dockedEdge != nil { model.dockedEdge = nil }
        panel.becomesKeyOnlyIfNeeded = false
        let buttonFrame = visibleFrame.flatMap {
            self.screen(containing: $0) == screen ? $0 : nil
        } ?? (menuBarClick?.screen == screen ? menuBarClick?.frame : nil)
        let workArea = screen.visibleFrame
        let dropdownFrame = { [model] in
            IslandGeometry.menuBarDropdownFrame(anchor: buttonFrame, visible: workArea,
                width: IslandWidth.sidePanel(contentWidth: model.measuredContentWidth), contentHeight: model.panelContentHeight)
        }
        let expandedFrame = dropdownFrame()
        let alertSize = IslandAlertMotion.size(summary: model.alert?.summary.isEmpty == false)
        let alertPlacement = model.alert.flatMap { _ in
            IslandAlertPlacement.menuBar(anchor: buttonFrame, size: alertSize, visible: screen.visibleFrame,
                fullScreen: !model.showInFullscreen && menuBarScreenIsFullscreen(screen), showsInFullscreen: model.showInFullscreen)
        }
        if alertPlacement == nil { model.dismissAlert(layout: false) }
        let appearance = NSAppearance(named: model.appearance.isLight ? .aqua : .darkAqua)
        if panel.appearance?.name != appearance?.name { panel.appearance = appearance }
        model.coverTone(false)
        // A click can open the panel from a temporarily revealed menu bar.
        // The full-screen preference gates unsolicited alerts above.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if !panel.hasShadow { panel.hasShadow = true }
        if menuBarPopup == nil {
            stopMotion()
            panel.orderOut(nil)
            decoration?.orderOut(nil)
            alertDepth?.orderOut(nil)
            presentation.alert = nil
            let popup = MenuBarPopup(model: model, mediaTime: mediaTime)
            popup.didFinishFade = { [weak self] in
                self?.updateStatusHighlight()
                self?.scheduleStatusLayoutIfIdle()
            }
            menuBarPopup = popup
            panel.contentView = popup
            if !model.expanded && model.alert == nil { popup.prepareDropdown(frame: expandedFrame) }
        }
        let frame = alertPlacement?.frame ?? (model.expanded ? expandedFrame : nil)
        if model.expanded { updateStatusHighlight() }
        menuBarPopup?.update(frame: frame, item: buttonFrame, alert: model.alert, animated: animated,
                             reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) { [model] measured in
            model.settleMeasuredContent(height: measured.height, width: measured.width)
            return dropdownFrame()
        }
        if menuBarPopup?.isAnimating == true {
            startDisplayLink(on: screen)
        } else if displayLink != nil {
            stopMotion()
        }
    }

    private func updateStatusHighlight() {
        guard !usesExpandedInterface, menuBarPopup?.isAnimating != true, let button = statusItem?.button else { return }
        let highlighted = model.expanded || statusMenuOpen
        guard button.isHighlighted != highlighted else { return }
        button.highlight(highlighted)
        // Submit the native selection while a synchronous draw is safe.
        button.displayIfNeeded()
    }

    private func startDisplayLink(on screen: NSScreen) {
        guard displayLink == nil, let link = makeDisplayLink(screen, self, #selector(step(_:))) else { return }
        let refreshRate = Float(max(30, screen.maximumFramesPerSecond))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, refreshRate),
                                                        maximum: refreshRate, preferred: refreshRate)
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func step(_ link: CADisplayLink) { advanceMotion(to: link.targetTimestamp) }

    func advanceMotion(to time: TimeInterval) {
        if let popup = menuBarPopup {
            popup.advanceFade(to: time)
            if !popup.isAnimating { stopMotion() }
            return
        }
        guard var motion else { stopMotion(); return }
        let revision = motionRevision
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion != motion.reduceMotion {
            layout()
            return
        }
        let sample = motion.sample(at: time)
        self.motion = motion
        apply(sample)
        if sample.finished, revision == motionRevision { stopMotion() }
    }

    private func apply(_ sample: IslandTransition.Sample) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        withTransaction(transaction) {
            presentation.sample = sample
            if sample.alert == nil && model.alert == nil && presentation.alert != nil { presentation.alert = nil }
            model.coverTone(sample.blackOpacity >= 0.5)
            let frame = sample.geometry.hidden > 0 ? sample.frame.integral : IslandGeometry.windowFrame(sample.frame, anchor: anchor)
            if panel.frame != frame { panel.setFrame(frame, display: false) }
            // Resolve SwiftUI geometry in the same frame without forcing a
            // second synchronous window redraw or implicit glass animation.
            hosting.layoutSubtreeIfNeeded()
            // A transparent window caches its silhouette. Update it with the
            // shell, not just at rest, which makes the floating shadow pop.
            if panel.hasShadow { panel.invalidateShadow() }
            updateDecoration(frame, sample: sample)
            updateAlertDepth(frame, sample: sample)
        }
        CATransaction.commit()
        if sample.alert?.didLand == true { model.alertLanded() }
    }

    private func updateAlertDepth(_ frame: CGRect, sample: IslandTransition.Sample) {
        guard let face = sample.alert, face.depth > 0, let alert = presentation.alert else {
            alertDepth?.orderOut(nil)
            return
        }
        let depth = alertDepth ?? IslandAlertDepthPanel(above: panel)
        alertDepth = depth
        let material = model.appearance.alertMaterial(camera: presentation.alertPlacement?.atNotch == true)
        depth.collectionBehavior = panel.collectionBehavior.union(.ignoresCycle)
        let surface = IslandSurface(model: model, presentation: presentation)
        depth.show(shell: frame, shape: surface.shape, depth: face.depth, glow: face.glow,
                   tint: NSColor(alert.latest.kind.tint(light: material.isLight)))
    }

    /// Shoulders where a bar against a screen edge meets it, drawn in a child
    /// panel that never takes a click. Glass cannot paint outside its window,
    /// so only the opaque materials have them. A bar at a hardware notch has
    /// none: like the camera housing, it ends at its own outline.
    private func updateDecoration(_ frame: CGRect, sample: IslandTransition.Sample) {
        let sides = IslandFreeSides(attached: model.isAttached, flatEdge: model.dockedEdge)
        let screenSide = IslandFreeSides.all.subtracting(sides)
        let appearance = model.appearance
        let glass = appearance.isGlass && IslandAppearance.supportsLiquidGlass && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let radius = CGFloat(model.barMetrics.shoulder) * (1 - (sample.alert?.shape ?? 0)) * min(1, max(0, 1 - sample.geometry.hidden))
        guard move == nil, panel.isVisible, !model.atHardwareNotch, !glass, !screenSide.isEmpty, radius > 0,
              frame.width > 1, frame.height > 1 else {
            decoration?.orderOut(nil); return
        }
        let fill = NSColor(appearance == .graphite ? IslandAppearance.graphiteFace : appearance.isLight ? IslandAppearance.lightFace : .black)
        let rim = appearance.rim(glassVisible: false)
        let shoulders = decoration ?? IslandDecorationPanel()
        if decoration == nil {
            decoration = shoulders
            panel.addChildWindow(shoulders, ordered: .below)
        }
        shoulders.collectionBehavior = panel.collectionBehavior.union(.ignoresCycle)
        shoulders.present(island: frame, side: screenSide, radius: radius, fill: fill,
            rim: NSColor(rim.ink), rimWidth: rim.width)
    }

    private func stopMotion() {
        motionRevision += 1
        displayLink?.invalidate(); displayLink = nil; motion = nil
    }

    // MARK: Free Move

    /// Collapses the island in place and lets the pointer carry the bar until
    /// it is placed or cancelled.
    private func beginMove(grab: CGPoint) {
        guard move == nil, model.canMoveIsland, panel.isVisible, let screen = panel.screen ?? selectedScreen(among: screens()) else { return }
        model.setIslandMoving(true)
        if model.expanded { model.setExpanded(false) }
        layout(animated: false)
        let bar = panel.frame
        move = Move(grab: grab, size: bar.size, screen: screen)
        updateMove(cursor: pointerLocation())
    }

    private func updateMove(cursor: CGPoint) {
        guard var move else { return }
        guard model.canMoveIsland else { cancelMove(); return }
        let screen = screens().first { $0.frame.contains(cursor) } ?? move.screen
        if screen != move.screen { move.screen = screen; move.edge = .free }
        let visible = screen.visibleFrame
        let raw = CGRect(x: cursor.x - move.grab.x * move.size.width, y: cursor.y - (1 - move.grab.y) * move.size.height,
            width: move.size.width, height: move.size.height)
        move.edge = IslandGeometry.snapEdge(visible: visible, bar: raw, previous: move.edge)
        let placement = IslandGeometry.placement(edge: move.edge, visible: visible, bar: raw)
        move.placement = placement
        self.move = move
        stopMotion()
        apply(.resting(at: IslandGeometry.windowFrame(IslandGeometry.clamp(raw, to: visible), anchor: anchor),
            expanded: false, hasBlackHeader: false))
        if move.edge == .free { snapPreview?.orderOut(nil); return }
        let target = IslandGeometry.windowFrame(IslandGeometry.collapsedFrame(placement, visible: visible,
            size: placement.vertical ? stripSize : headerSize), anchor: anchor)
        let preview = snapPreview ?? SnapPreviewPanel()
        snapPreview = preview
        preview.show(target, edge: move.edge, below: panel)
    }

    /// Saves the place, on the display under the bar, and shows the island there.
    private func finishMove() {
        guard let move else { return }
        guard model.canMoveIsland, let placement = move.placement else { cancelMove(); return }
        endMove()
        let defaults = model.defaults
        placement.save(to: defaults)
        // A drag that stays on the fallback display keeps the chosen one, so
        // the island returns there when it reconnects.
        if model.followsPointer { currentScreenNumber = Self.number(move.screen) }
        else if selectedScreen(among: screens()) != move.screen { DisplayIdentity.choose(Self.number(move.screen), in: defaults) }
        if IslandDisplayMode.load(from: defaults) != .floating { IslandDisplayMode.floating.save(to: defaults) }
        model.placeMoved(toDisplay: DisplayIdentity.key(move.screen, among: screens()), name: move.screen.localizedName)
        model.islandPlacementSaved()
        if model.pinned { model.setExpanded(true) }
        layout(animated: model.alert != nil)
    }

    private func cancelMove() {
        guard move != nil else { return }
        endMove()
        if model.pinned { model.setExpanded(true) }
        layout(animated: model.alert != nil)
    }

    /// A drag whose mouse-up never arrived would hold layout forever. The
    /// button reads as released before its queued drag events and mouse-up
    /// are handled, so wait briefly before deciding the mouse-up is lost.
    private func checkForLostMouseUp() {
        guard lostMouseUpCheck == nil else { return }
        let check = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lostMouseUpCheck = nil
            if self.move != nil, !Self.buttonHeld { self.cancelMove() }
        }
        lostMouseUpCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: check)
    }

    private func endMove() {
        lostMouseUpCheck?.cancel(); lostMouseUpCheck = nil
        move = nil
        snapPreview?.orderOut(nil)
        model.setIslandMoving(false)
    }

    func stop() {
        cancelMove()
        panel.orderOut(nil)
        stopMotion()
        removeStatusItem()
        if menuBarPopup != nil {
            panel.contentView = nil
            menuBarPopup = nil
        }
        snapPreview?.close(); snapPreview = nil
        if let decoration { panel.removeChildWindow(decoration); decoration.close() }
        decoration = nil
        if let alertDepth { panel.removeChildWindow(alertDepth); alertDepth.close() }
        alertDepth = nil
        monitors.forEach { NSEvent.removeMonitor($0) }
        observers.forEach {
            NotificationCenter.default.removeObserver($0)
            NSWorkspace.shared.notificationCenter.removeObserver($0)
        }
    }
}

@available(macOS 27.0, *)
extension PanelController {
    #if compiler(>=6.4)
    typealias ExpandedInterfaceSession = NSStatusItemExpandedInterfaceSession
    #else
    typealias ExpandedInterfaceSession = NSObject
    #endif

    @objc(statusItem:didBeginExpandedInterfaceSession:)
    func statusItem(_ item: NSStatusItem, didBegin session: ExpandedInterfaceSession) {
        guard statusItem === item, StatusItemExpandedInterface.session(on: item) === session else { return }
        guard model.displayMode == .menuBar, !model.interactionSuspended else {
            statusSessionCancelling = true
            StatusItemExpandedInterface.cancel(session)
            return
        }
        // A standalone panel can already be up after an Open Panel command.
        // Treat activation in that state as a close, just as for a tracked panel.
        if model.expanded {
            model.close()
            return
        }
        statusSessionBegan = mediaTime()
        queueStatusSessionLayout(item: item, animated: true)
        menuBarClick = menuBarAnchor(for: NSApp.currentEvent)
        model.setExpanded(true)
    }

    @objc(statusItemDidEndExpandedInterfaceSession:animated:)
    func statusItemDidEndExpandedInterfaceSession(_ item: NSStatusItem, animated: Bool) {
        guard statusItem === item, StatusItemExpandedInterface.session(on: item) == nil else { return }
        let cancelledByPacer = statusSessionCancelling
        statusSessionCancelling = false
        statusSessionBegan = nil
        queueStatusSessionLayout(item: item, animated: animated)
        if !cancelledByPacer, !keepsMenuBarPanelOpen ||
            Self.dismissesPinnedMenuBarPanel(event: NSApp.currentEvent, statusWindow: item.button?.window) {
            model.close()
        }
    }

    private func queueStatusSessionLayout(item: NSStatusItem, animated: Bool) {
        let alreadyQueued = statusSessionLayoutAnimated != nil
        statusSessionLayoutAnimated = animated
        guard !alreadyQueued else { return }
        // Let AppKit unwind menu navigation before starting the popup fade.
        DispatchQueue.main.async { [weak self, weak item] in
            guard let self, let item, self.statusItem === item,
                  let animated = self.statusSessionLayoutAnimated else { return }
            self.statusSessionLayoutAnimated = nil
            self.layout(animated: animated)
            self.scheduleStatusLayoutIfIdle()
        }
    }
}

#if compiler(>=6.4)
// The SDK checks both required Objective-C selectors against the methods above.
@available(macOS 27.0, *)
extension PanelController: @preconcurrency NSStatusItemExpandedInterfaceDelegate {}
#endif

@available(macOS 27.0, *)
@MainActor
private enum StatusItemExpandedInterface {
    #if compiler(>=6.4)
    private static let delegateSetter = #selector(setter: NSStatusItem.expandedInterfaceDelegate)
    private static let sessionGetter = #selector(getter: NSStatusItem.expandedInterfaceSession)
    private static let cancelSelector = #selector(NSStatusItemExpandedInterfaceSession.cancel)
    #else
    private static let delegateSetter = NSSelectorFromString("setExpandedInterfaceDelegate:")
    private static let sessionGetter = NSSelectorFromString("expandedInterfaceSession")
    private static let cancelSelector = NSSelectorFromString("cancel")
    #endif

    // Use direct AppKit API once CI builds with the macOS 27 SDK.
    static func install(delegate: PanelController, on item: NSStatusItem) -> Bool {
        guard item.responds(to: delegateSetter), item.responds(to: sessionGetter) else { return false }
        if let delegateProtocol = objc_getProtocol("NSStatusItemExpandedInterfaceDelegate"),
           !class_conformsToProtocol(PanelController.self, delegateProtocol) {
            class_addProtocol(PanelController.self, delegateProtocol)
        }
        // AppDelegate owns the controller for the life of this weak delegate.
        setDelegate(delegate, on: item)
        return true
    }

    static func setDelegate(_ delegate: PanelController?, on item: NSStatusItem) {
        typealias Setter = @convention(c) (NSStatusItem, Selector, PanelController?) -> Void
        let implementation = unsafeBitCast(item.method(for: delegateSetter), to: Setter.self)
        implementation(item, delegateSetter, delegate)
    }

    static func session(on item: NSStatusItem) -> NSObject? {
        item.value(forKey: NSStringFromSelector(sessionGetter)) as? NSObject
    }

    static func cancel(_ session: NSObject) {
        typealias Cancel = @convention(c) (NSObject, Selector) -> Void
        guard session.responds(to: cancelSelector) else { return }
        let implementation = unsafeBitCast(session.method(for: cancelSelector), to: Cancel.self)
        implementation(session, cancelSelector)
    }
}

/// The outline of the edge a released drag docks to. It never takes input or focus.
private final class SnapPreviewPanel: NSPanel {
    private let outline = SnapOutline()

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false; backgroundColor = .clear; hasShadow = false; ignoresMouseEvents = true
        level = .statusBar; hidesOnDeactivate = false; isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        contentView = outline
    }

    override var canBecomeKey: Bool { false }

    func show(_ frame: CGRect, edge: IslandPlacement.Edge, below window: NSWindow) {
        if outline.edge != edge { outline.edge = edge; outline.needsDisplay = true }
        if self.frame != frame { setFrame(frame, display: true) }
        order(.below, relativeTo: window.windowNumber)
    }
}

private final class SnapOutline: NSView {
    var edge = IslandPlacement.Edge.free

    override func draw(_ dirtyRect: NSRect) {
        let line: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 3 : 2
        let rect = bounds.insetBy(dx: line / 2, dy: line / 2)
        let radius = min(19, rect.width / 2, rect.height / 2)
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSColor.controlAccentColor.withAlphaComponent(0.16).setFill(); path.fill()
        NSColor.controlAccentColor.setStroke(); path.lineWidth = line; path.stroke()
    }
}

/// The island's shoulders: concave fillets where an island against the screen
/// edge flares into it, with a sliver reaching under the island so no seam
/// shows. A child panel that passes every click through.
private final class IslandDecorationPanel: NSPanel {
    private let shoulders = IslandShoulderView()

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false; backgroundColor = .clear; hasShadow = false; ignoresMouseEvents = true
        level = .statusBar; hidesOnDeactivate = false; isReleasedWhenClosed = false
        contentView = shoulders
    }

    override var canBecomeKey: Bool { false }

    func present(island: CGRect, side: IslandFreeSides, radius: CGFloat, fill: NSColor, rim: NSColor?, rimWidth: CGFloat) {
        let margin = radius + 2
        let frame = island.insetBy(dx: -margin, dy: -margin)
        let shell = CGRect(x: margin, y: margin, width: island.width, height: island.height)
        let next = IslandShoulderView.Drawing(shell: shell, side: side, radius: radius, fill: fill, rim: rim, rimWidth: rimWidth)
        if shoulders.drawing != next { shoulders.drawing = next; shoulders.needsDisplay = true }
        if self.frame != frame { setFrame(frame, display: false) }
        if !isVisible { orderFront(nil) }
    }
}

private final class IslandShoulderView: NSView {
    struct Drawing: Equatable {
        var shell: CGRect
        var side: IslandFreeSides
        var radius: CGFloat
        var fill: NSColor
        var rim: NSColor?
        var rimWidth: CGFloat
    }
    var drawing: Drawing?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let drawing, let context = NSGraphicsContext.current?.cgContext else { return }
        let (fills, curves) = Self.shoulders(drawing.shell, side: drawing.side, radius: drawing.radius)
        context.addPath(fills); context.setFillColor(drawing.fill.cgColor); context.fillPath()
        if let rim = drawing.rim, drawing.rimWidth > 0 {
            context.addPath(curves); context.setStrokeColor(rim.cgColor); context.setLineWidth(drawing.rimWidth); context.strokePath()
        }
    }

    /// Two quarter circles of `radius` at the island's ends against `side`,
    /// in this flipped view: the screen edge runs along the island's outer side.
    static func shoulders(_ shell: CGRect, side: IslandFreeSides, radius r: CGFloat) -> (CGPath, CGPath) {
        let fills = CGMutablePath(), curves = CGMutablePath(), seam: CGFloat = 1.5
        func fillet(corner: CGPoint, outer: CGPoint, inner: CGPoint, center: CGPoint, from: CGFloat, to: CGFloat, clockwise: Bool, overlap: CGRect) {
            fills.move(to: corner); fills.addLine(to: outer)
            fills.addArc(center: center, radius: r, startAngle: from, endAngle: to, clockwise: clockwise)
            fills.closeSubpath(); fills.addRect(overlap)
            curves.move(to: outer); curves.addArc(center: center, radius: r, startAngle: from, endAngle: to, clockwise: clockwise)
        }
        let half = CGFloat.pi / 2
        let left = shell.minX, right = shell.maxX, top = shell.minY, bottom = shell.maxY
        if side.contains(.top) {
            fillet(corner: CGPoint(x: left, y: top), outer: CGPoint(x: left - r, y: top), inner: CGPoint(x: left, y: top + r),
                center: CGPoint(x: left - r, y: top + r), from: -half, to: 0, clockwise: false, overlap: CGRect(x: left, y: top, width: seam, height: r))
            fillet(corner: CGPoint(x: right, y: top), outer: CGPoint(x: right + r, y: top), inner: CGPoint(x: right, y: top + r),
                center: CGPoint(x: right + r, y: top + r), from: -half, to: -.pi, clockwise: true, overlap: CGRect(x: right - seam, y: top, width: seam, height: r))
        } else if side.contains(.bottom) {
            fillet(corner: CGPoint(x: left, y: bottom), outer: CGPoint(x: left - r, y: bottom), inner: CGPoint(x: left, y: bottom - r),
                center: CGPoint(x: left - r, y: bottom - r), from: half, to: 0, clockwise: true, overlap: CGRect(x: left, y: bottom - r, width: seam, height: r))
            fillet(corner: CGPoint(x: right, y: bottom), outer: CGPoint(x: right + r, y: bottom), inner: CGPoint(x: right, y: bottom - r),
                center: CGPoint(x: right + r, y: bottom - r), from: half, to: .pi, clockwise: false, overlap: CGRect(x: right - seam, y: bottom - r, width: seam, height: r))
        } else if side.contains(.left) {
            fillet(corner: CGPoint(x: left, y: top), outer: CGPoint(x: left, y: top - r), inner: CGPoint(x: left + r, y: top),
                center: CGPoint(x: left + r, y: top - r), from: .pi, to: half, clockwise: true, overlap: CGRect(x: left, y: top, width: r, height: seam))
            fillet(corner: CGPoint(x: left, y: bottom), outer: CGPoint(x: left, y: bottom + r), inner: CGPoint(x: left + r, y: bottom),
                center: CGPoint(x: left + r, y: bottom + r), from: .pi, to: 3 * half, clockwise: false, overlap: CGRect(x: left, y: bottom - seam, width: r, height: seam))
        } else if side.contains(.right) {
            fillet(corner: CGPoint(x: right, y: top), outer: CGPoint(x: right, y: top - r), inner: CGPoint(x: right - r, y: top),
                center: CGPoint(x: right - r, y: top - r), from: 0, to: half, clockwise: false, overlap: CGRect(x: right - r, y: top, width: r, height: seam))
            fillet(corner: CGPoint(x: right, y: bottom), outer: CGPoint(x: right, y: bottom + r), inner: CGPoint(x: right - r, y: bottom),
                center: CGPoint(x: right - r, y: bottom + r), from: 0, to: -half, clockwise: true, overlap: CGRect(x: right - r, y: bottom - seam, width: r, height: seam))
        }
        return (fills, curves)
    }
}
