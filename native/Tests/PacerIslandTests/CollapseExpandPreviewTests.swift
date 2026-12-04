import PacerCore
import XCTest
@testable import PacerIsland

final class CollapseExpandPreviewTests: XCTestCase {
    private typealias Timeline = CollapseExpandTimeline
    private let camera = CGSize(width: 180, height: 36)

    func testRestAlertAndPanelAcrossSettings() {
        for hideMode in IslandHideMode.allCases {
            for alerts in [false, true] {
                for expandMode in IslandExpandMode.allCases {
                    for (notch, canHide) in [(CGSize.zero, false), (.zero, true), (camera, true)] {
                        let settings = Timeline.Settings(hideMode: hideMode, canHide: canHide, notch: notch,
                                                         alerts: alerts, expandMode: expandMode)
                        let hidden = canHide && hideMode != .never
                        let restSize = !hidden ? CGSize(width: 300, height: 32)
                            : (notch == .zero ? CGSize(width: 44, height: 4.5) : CGSize(width: 180, height: 32))
                        let rest = Timeline.centered(restSize)

                        for time in [0, 1.199, 4.0, 4.799, 7.4, 7.6, 8.0, 12.0] {
                            let island = Timeline.frame(at: time, settings: settings).island
                            XCTAssertEqual(island.frame, rest)
                            XCTAssertEqual(island.geometry.hidden, hidden ? 1 : 0)
                            XCTAssertNil(island.alert)
                        }
                        XCTAssertEqual(Timeline.frame(at: 1.2, settings: settings).island.frame, rest)
                        for time in [1.2, 2.5, 3.599, 3.6, 3.8] {
                            XCTAssertEqual(Timeline.frame(at: time, settings: settings).island.alert != nil, alerts)
                        }
                        let alert = Timeline.frame(at: 2.5, settings: settings).island
                        XCTAssertEqual(alert.frame, alerts ? Timeline.centered(CGSize(width: 580, height: 86)) : rest)

                        XCTAssertEqual(Timeline.frame(at: 4.8, settings: settings).island.frame, rest)
                        let panel = Timeline.frame(at: 6.6, settings: settings).island
                        XCTAssertEqual(panel.frame, Timeline.centered(CGSize(width: 404, height: 174)))
                        XCTAssertEqual(panel.content, 1)
                        XCTAssertEqual(Timeline.frame(at: 7.0, settings: settings).island.frame, panel.frame)
                        let closing = Timeline.frame(at: 7.2, settings: settings).island
                        XCTAssertGreaterThan(closing.frame.height, rest.height)
                        XCTAssertLessThan(closing.frame.height, panel.frame.height)
                        for island in [alert, panel, closing] {
                            XCTAssertEqual(island.frame.midX, 320)
                            XCTAssertEqual(island.frame.maxY, 190)
                        }
                    }
                }
            }
        }
    }

    func testPointerTargetsHandleAndClickPulseStartsAtFourPointSeven() throws {
        let hover = Timeline.Settings(hideMode: .idle, canHide: true, notch: .zero, alerts: false, expandMode: .hover)
        let click = Timeline.Settings(hideMode: .idle, canHide: true, notch: camera, alerts: false, expandMode: .click)
        for (settings, target) in [(hover, CGPoint(x: 332, y: 2.25)), (click, CGPoint(x: 360, y: 8))] {
            XCTAssertNil(Timeline.frame(at: 3.999, settings: settings).pointer)
            XCTAssertEqual(Timeline.frame(at: 4.0, settings: settings).pointer?.y, 190)
            let approaching = try XCTUnwrap(Timeline.frame(at: 4.3, settings: settings).pointer)
            XCTAssertGreaterThan(approaching.y, target.y)
            XCTAssertLessThan(approaching.y, 190)
            for time in [4.6, 4.7, 4.8, 6.6] {
                let point = try XCTUnwrap(Timeline.frame(at: time, settings: settings).pointer)
                XCTAssertEqual(point.x, target.x, accuracy: 0.0001)
                XCTAssertEqual(point.y, target.y, accuracy: 0.0001)
            }
            let leaving = try XCTUnwrap(Timeline.frame(at: 6.8, settings: settings).pointer)
            XCTAssertGreaterThan(leaving.y, target.y)
            XCTAssertLessThan(leaving.y, 190)
            XCTAssertNil(Timeline.frame(at: 7.0, settings: settings).pointer)
        }
        XCTAssertNil(Timeline.frame(at: 4.699, settings: click).clickPulse)
        XCTAssertEqual(Timeline.frame(at: 4.7, settings: click).clickPulse, 0)
        XCTAssertNotNil(Timeline.frame(at: 4.8, settings: click).clickPulse)
        XCTAssertNil(Timeline.frame(at: 4.8, settings: hover).clickPulse)
        XCTAssertNil(Timeline.frame(at: 5.0, settings: click).clickPulse)
    }

    func testReduceMotionUsesLandedAlertOrRestThroughoutLoop() {
        for alerts in [false, true] {
            let settings = Timeline.Settings(hideMode: .always, canHide: true, notch: camera, alerts: alerts, expandMode: .click)
            for time in [0, 1.2, 4.7, 5.2, 7.2, 8.0] {
                let frame = Timeline.frame(at: time, settings: settings, reduceMotion: true)
                XCTAssertEqual(frame.island.frame.size, alerts ? CGSize(width: 580, height: 86) : settings.housing)
                XCTAssertEqual(frame.island.alert?.mark, alerts ? 1 : nil)
                XCTAssertEqual(frame.island.alert?.halo.opacity, alerts ? 0 : nil)
                XCTAssertNil(frame.pointer)
                XCTAssertNil(frame.clickPulse)
            }
        }
    }

    @MainActor
    func testAlertUsesLocalizedFinishedClaudeSampleWithAllColumns() throws {
        let alert = try XCTUnwrap(CollapseExpandPreview.sampleAlert)
        XCTAssertEqual(alert.app, .claude)
        XCTAssertEqual(alert.latest.name, L10n.text("demo.review_notes"))
        XCTAssertEqual(alert.latest.kind, .completed)
        XCTAssertEqual(alert.latest.columns, [.status, .model(alert.latest.model, effort: L10n.text("model.effort.high")),
                                               .speed("41.6"), .time(L10n.text("island_alert.time.minutes", 12))])
        XCTAssertTrue(alert.summary.isEmpty)
    }
}
