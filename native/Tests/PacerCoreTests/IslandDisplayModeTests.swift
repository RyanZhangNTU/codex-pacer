import XCTest
@testable import PacerCore

final class IslandDisplayModeTests: XCTestCase {
    func testOldPreferencesKeepTheirBehaviorAndExplicitModeTakesPrecedence() throws {
        let name = testDefaultsName("pacer-display-mode-test")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { removeTestDefaults(name) }
        XCTAssertEqual(IslandDisplayMode.load(from: defaults), .automatic)
        defaults.set(true, forKey: "floatingIsland")
        XCTAssertEqual(IslandDisplayMode.load(from: defaults), .floating)
        defaults.set(false, forKey: "floatingIsland")
        XCTAssertEqual(IslandDisplayMode.load(from: defaults), .automatic)

        IslandDisplayMode.notch.save(to: defaults)
        XCTAssertEqual(IslandDisplayMode.load(from: defaults), .notch)
        XCTAssertFalse(defaults.bool(forKey: "floatingIsland"))
        IslandDisplayMode.menuBar.save(to: defaults)
        XCTAssertEqual(IslandDisplayMode.load(from: defaults), .menuBar)
        XCTAssertFalse(defaults.bool(forKey: "floatingIsland"))
        IslandDisplayMode.floating.save(to: defaults)
        XCTAssertEqual(IslandDisplayMode.load(from: defaults), .floating)
        XCTAssertTrue(defaults.bool(forKey: "floatingIsland"))
        defaults.set("automatic", forKey: "islandDisplayMode")
        XCTAssertEqual(IslandDisplayMode.load(from: defaults), .automatic)
        defaults.set("unknown", forKey: "islandDisplayMode")
        XCTAssertEqual(IslandDisplayMode.load(from: defaults), .floating)
    }

    func testAutomaticModeFollowsHardwareAndFloatingModeAlwaysClearsTheGap() {
        XCTAssertEqual(IslandDisplayMode.automatic.layout(safeAreaTop: 0, hardwareNotchWidth: 0),
                       IslandDisplayMode.floating.layout(safeAreaTop: 0, hardwareNotchWidth: 0))
        XCTAssertEqual(IslandDisplayMode.automatic.layout(safeAreaTop: 37, hardwareNotchWidth: 185),
                       IslandDisplayMode.notch.layout(safeAreaTop: 37, hardwareNotchWidth: 185))
        let floating = IslandDisplayMode.floating.layout(safeAreaTop: 37, hardwareNotchWidth: 185)
        XCTAssertFalse(floating.attached)
        XCTAssertEqual(floating.notchWidth, 0)
        XCTAssertEqual(floating.topHeight, 36)
        XCTAssertEqual(floating.stripWidth, 32); XCTAssertTrue(floating.sizeAdjustable)
        let menuBar = IslandDisplayMode.menuBar.layout(safeAreaTop: 37, hardwareNotchWidth: 185)
        XCTAssertFalse(menuBar.attached)
        XCTAssertFalse(menuBar.atHardwareNotch)
        XCTAssertEqual(menuBar.notchWidth, 0)
        XCTAssertTrue(menuBar.sizeAdjustable)
    }

    func testMenuBarDropdownFrameStaysBelowMenuBarAndClampsInsideVisibleArea() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let rightIcon = CGRect(x: 1380, y: 875, width: 28, height: 25)
        let rightFrame = IslandGeometry.menuBarDropdownFrame(anchor: rightIcon, visible: visible, width: 420, contentHeight: 480)
        XCTAssertEqual(rightFrame.maxX, visible.maxX - 8)
        XCTAssertEqual(rightFrame.maxY, visible.maxY - 8)
        XCTAssertEqual(rightFrame.width, 420)
        XCTAssertEqual(rightFrame.height, 480)

        let leftIcon = CGRect(x: 10, y: 875, width: 28, height: 25)
        let leftFrame = IslandGeometry.menuBarDropdownFrame(anchor: leftIcon, visible: visible, width: 420, contentHeight: 480)
        XCTAssertEqual(leftFrame.minX, visible.minX + 8)
        XCTAssertEqual(leftFrame.maxY, visible.maxY - 8)

        let smallVisible = CGRect(x: 0, y: 0, width: 380, height: 260)
        let clamped = IslandGeometry.menuBarDropdownFrame(anchor: nil, visible: smallVisible, width: 420, contentHeight: 480)
        XCTAssertEqual(clamped.width, smallVisible.width - 16)
        XCTAssertEqual(clamped.height, smallVisible.height - 16)
        XCTAssertEqual(clamped.minY, smallVisible.minY + 8)
        XCTAssertEqual(clamped.midX, smallVisible.midX)
    }

    func testThirtyPointMenuBarKeepsTheStatusItemAsTheDropdownAnchor() throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let visible = CGRect(x: 0, y: 0, width: 1920, height: 1050)
        // AX reports y = 3.5 from the top. The bottom of the button is 1052.5 in AppKit.
        let item = CGRect(x: 1286, y: 1052.5, width: 117, height: 24)
        func isInMenuBar(_ frame: CGRect) -> Bool {
            IslandGeometry.menuBarContainsItem(frame, screen: screen, visible: visible,
                                               systemThickness: 22, safeAreaTop: 0)
        }
        let anchor = try XCTUnwrap(isInMenuBar(item) ? item : nil)
        let dropdown = IslandGeometry.menuBarDropdownFrame(anchor: anchor, visible: visible, width: 404, contentHeight: 480)
        XCTAssertEqual(dropdown.minX, 1143)
        XCTAssertEqual(dropdown.maxY, 1042)
        XCTAssertTrue(isInMenuBar(item.offsetBy(dx: 0, dy: -3)), "Allow fractional-point rounding at the bottom edge")
        XCTAssertFalse(isInMenuBar(item.offsetBy(dx: 0, dy: -4)), "Reject an item below the menu bar")
    }

    func testThirtyThreePointMenuBarChecksTheCameraAndTheItemsOwnDisplay() {
        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let builtIn = CGRect(x: -1512, y: 80, width: 1512, height: 982)
        let visible = CGRect(x: builtIn.minX, y: builtIn.minY, width: builtIn.width, height: builtIn.height - 33)
        let camera = CGRect(x: builtIn.midX - 90, y: builtIn.maxY - 33, width: 180, height: 33)
        let item = CGRect(x: builtIn.maxX - 180, y: builtIn.maxY - 31.5, width: 117, height: 24)
        XCTAssertEqual(IslandGeometry.menuBarScreenIndex(anchor: item, screens: [main, builtIn]), 1)
        XCTAssertTrue(IslandGeometry.menuBarContainsItem(item, screen: builtIn, visible: visible,
                                                         systemThickness: 22, safeAreaTop: 30, camera: camera))
        let behindCamera = item.offsetBy(dx: camera.midX - item.midX, dy: 0)
        XCTAssertFalse(IslandGeometry.menuBarContainsItem(behindCamera, screen: builtIn, visible: visible,
                                                          systemThickness: 22, safeAreaTop: 33, camera: camera))
        XCTAssertFalse(IslandGeometry.menuBarContainsItem(item, screen: main, visible: main.insetBy(dx: 0, dy: 30),
                                                          systemThickness: 22, safeAreaTop: 0))
    }

    func testAutoHidingMenuBarRejectsOffscreenItemsAndAllowsARevealedItem() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let item = CGRect(x: 1286, y: 1052.5, width: 117, height: 24)
        func isInMenuBar(_ frame: CGRect) -> Bool {
            IslandGeometry.menuBarContainsItem(frame, screen: screen, visible: screen,
                                               systemThickness: 22, safeAreaTop: 0)
        }
        XCTAssertFalse(isInMenuBar(item), "There is no reserved 30-point menu bar")
        XCTAssertFalse(isInMenuBar(item.offsetBy(dx: 0, dy: 15)), "An auto-hidden item slides off the display")
        XCTAssertTrue(isInMenuBar(CGRect(x: 1286, y: 1059, width: 117, height: 20)),
                      "A temporarily revealed bar can show an item without reserving space")
    }

    func testEveryBarButOneOnAHardwareNotchFollowsTheSavedSize() {
        for (size, height, strip) in [(CompactBarSize.small, 32.0, 28.0), (.standard, 36, 32), (.large, 42, 37), (.extraLarge, 48, 43)] {
            let floating = IslandDisplayMode.floating.layout(safeAreaTop: 37, hardwareNotchWidth: 185, size: size)
            XCTAssertEqual(floating.topHeight, CGFloat(height)); XCTAssertEqual(floating.stripWidth, CGFloat(strip))
            let virtual = IslandDisplayMode.notch.layout(safeAreaTop: 0, hardwareNotchWidth: 0, size: size)
            XCTAssertEqual(virtual.topHeight, CGFloat(height)); XCTAssertTrue(virtual.sizeAdjustable)
            // The notch fixes the height; the setting is unavailable there.
            let hardware = IslandDisplayMode.notch.layout(safeAreaTop: 37, hardwareNotchWidth: 185, size: size)
            XCTAssertEqual(hardware.topHeight, 37); XCTAssertFalse(hardware.sizeAdjustable)
            XCTAssertEqual(IslandDisplayMode.automatic.layout(safeAreaTop: 37, hardwareNotchWidth: 0, size: size).topHeight, 37)
            XCTAssertEqual(size.effective(attached: true, hardwareNotch: true), .standard)
            XCTAssertEqual(size.effective(attached: false, hardwareNotch: true), size)
        }
    }

    func testNotchModeReservesOnlyRealHardwareAndAttachesWithoutIt() {
        let virtual = IslandDisplayMode.notch.layout(safeAreaTop: 0, hardwareNotchWidth: 0)
        XCTAssertTrue(virtual.attached)
        XCTAssertEqual(virtual.notchWidth, 0)
        XCTAssertEqual(virtual.topHeight, 36)
        let hardware = IslandDisplayMode.notch.layout(safeAreaTop: 37, hardwareNotchWidth: 185)
        XCTAssertTrue(hardware.attached)
        XCTAssertEqual(hardware.notchWidth, 185)
        XCTAssertEqual(hardware.topHeight, 37)
        let unmeasured = IslandDisplayMode.automatic.layout(safeAreaTop: 37, hardwareNotchWidth: 0)
        XCTAssertTrue(unmeasured.attached)
        XCTAssertEqual(unmeasured.notchWidth, 0)
        // Only a bar at a real notch turns black; attached elsewhere it keeps its material.
        XCTAssertFalse(virtual.atHardwareNotch)
        XCTAssertTrue(hardware.atHardwareNotch); XCTAssertTrue(unmeasured.atHardwareNotch)
        XCTAssertFalse(IslandDisplayMode.floating.layout(safeAreaTop: 37, hardwareNotchWidth: 185).atHardwareNotch)
        XCTAssertFalse(IslandDisplayMode.automatic.layout(safeAreaTop: 0, hardwareNotchWidth: 0).atHardwareNotch)
    }

    func testNotchAndFloatingAnchorsOnOneAndTwoTimesExternalDisplays() {
        for scale in [1.0, 2.0] {
            let screen = CGRect(x: -1920 / scale, y: -120, width: 1920 / scale, height: 1080 / scale)
            let visible = CGRect(x: screen.minX, y: screen.minY + 48,
                width: screen.width, height: screen.height - 48 - 24)
            for mode in [IslandDisplayMode.notch, .floating] {
                let layout = mode.layout(safeAreaTop: 0, hardwareNotchWidth: 0)
                var frames: [CGRect] = []
                for expanded in [false, true] {
                    let frame = IslandGeometry.frame(screen: screen, visible: visible,
                        notchWidth: layout.notchWidth, topHeight: layout.topHeight,
                        expanded: expanded, attached: layout.attached)
                    XCTAssertEqual(frame.maxY, mode == .notch ? screen.maxY : visible.maxY - 10)
                    XCTAssertEqual(frame.midX, screen.midX)
                    XCTAssertGreaterThanOrEqual(frame.minX, screen.minX)
                    XCTAssertLessThanOrEqual(frame.maxX, screen.maxX)
                    XCTAssertGreaterThanOrEqual(frame.minY, visible.minY + 8)
                    for edge in [frame.minX, frame.minY, frame.maxX, frame.maxY] {
                        XCTAssertEqual(edge, edge.rounded())
                    }
                    frames.append(frame)
                }
                XCTAssertEqual(frames[0].width, mode == .notch ? 480 : 300)
                XCTAssertEqual(frames[0].maxY, frames[1].maxY)
            }
        }
    }

    func testSmallDisplayClampsExpandedFrame() {
        let screen = CGRect(x: 0, y: 0, width: 400, height: 280)
        for mode in [IslandDisplayMode.notch, .floating] {
            let layout = mode.layout(safeAreaTop: 0, hardwareNotchWidth: 0)
            let frame = IslandGeometry.frame(screen: screen, visible: screen, notchWidth: layout.notchWidth,
                topHeight: layout.topHeight, expanded: true, attached: layout.attached)
            XCTAssertEqual(frame.midX, screen.midX)
            XCTAssertEqual(frame.maxY, mode == .notch ? screen.maxY : screen.maxY - 10)
            XCTAssertGreaterThanOrEqual(frame.minY, screen.minY + 8)
            XCTAssertLessThanOrEqual(frame.width, screen.width - 24)
        }
    }

    func testForcedNotchCollapseKeepsExternalDisplayTopFixed() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let visible = CGRect(x: 0, y: 48, width: 1920, height: 1008)
        let layout = IslandDisplayMode.notch.layout(safeAreaTop: 0, hardwareNotchWidth: 0)
        let folded = IslandGeometry.frame(screen: screen, visible: visible, notchWidth: layout.notchWidth,
            topHeight: layout.topHeight, expanded: false, attached: layout.attached)
        let expanded = IslandGeometry.frame(screen: screen, visible: visible, notchWidth: layout.notchWidth,
            topHeight: layout.topHeight, expanded: true, attached: layout.attached)
        var transition = IslandTransition(from: .resting(at: expanded, expanded: true, hasBlackHeader: true),
            to: folded, opening: false, hasBlackHeader: true, start: 0)
        var previous = expanded
        for tick in 1...120 {
            let sample = transition.sample(at: Double(tick) / 120)
            let displayed = IslandGeometry.windowFrame(sample.frame)
            XCTAssertEqual(displayed.maxY, screen.maxY)
            if sample.finished {
                XCTAssertEqual(previous, folded)
                XCTAssertEqual(displayed, folded)
                return
            }
            previous = displayed
        }
        XCTFail("Forced notch collapse did not settle")
    }
}
