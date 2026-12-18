// MIT License
// Copyright (c) 2026 RawTouch contributors

import CoreGraphics
import Foundation
import RawTouchTestSupport
import XCTest

@testable import RawTouchCore

/// The recognizer inside the pipeline: ownership, posting, taps.
final class TouchScrollPipelineGestureTests: XCTestCase {
    private let key = "id:TEST"
    private let mm = 38.0

    private func harness(_ gestures: RawTouchConfiguration.Gestures) -> (PipelineHarness, RecordingGesturePoster) {
        var configuration = RawTouchConfiguration()
        configuration.devices = [key: .init(pads: ["0": .init(gestures: gestures)])]
        let poster = RecordingGesturePoster()
        let harness = PipelineHarness(
            configuration: configuration, resampling: false, capabilities: CaptureReplay.capabilities, deviceKey: key,
            gesturePoster: poster)
        return (harness, poster)
    }

    /// A spread on a pad with zoom on: the scroll's mayBegin at landing,
    /// cancelled at the commit; magnify begins, changes, and ends at the
    /// lift; the source owns the gesture throughout.
    func testASpreadZoomsAndHoldsTheGesture() {
        let (harness, poster) = harness(.init(zoom: true))
        harness.pipeline.handle(wireScan: scan([(0, 1000, 700), (1, 1200, 700)], at: 0))
        for step in 1...8 {
            let d = Int((Double(step) * 0.5 * mm).rounded())
            harness.pipeline.handle(wireScan: scan([(0, 1000 - d, 700), (1, 1200 + d, 700)], at: 0.01 * Double(step)))
        }
        XCTAssertEqual(harness.pipeline.activeSource?.padID, 0)
        harness.pipeline.handle(wireScan: scan([], at: 0.1))
        XCTAssertNil(harness.pipeline.activeSource)

        let magnify = poster.posted.compactMap { posted -> RawTouchGesturePhase? in
            if case .step(.magnify(_, let phase)) = posted {
                return phase
            }
            return nil
        }
        XCTAssertEqual(magnify.first, .began)
        XCTAssertEqual(magnify.last, .ended)
        XCTAssertEqual(magnify.filter { $0 == .began }.count, 1)
        XCTAssertFalse(poster.posted.contains { if case .step(.rotate) = $0 { true } else { false } })
        // The scroll opened as the fingers landed and was cancelled.
        let gesturePhases = harness.captured.events.filter { $0.type.rawValue == 29 }.map {
            $0.getIntegerValueField(CGEventField(rawValue: 132)!)
        }
        XCTAssertEqual(gesturePhases.first, Int64(CGSGesturePhase.mayBegin.rawValue))
        // A scroll-wheel mayBegin at landing, paired with the cancelled, as a
        // trackpad sends them when a two-finger touch becomes a transform.
        XCTAssertEqual(harness.captured.scrollPhases, [.mayBegin, .cancelled])
        XCTAssertEqual(harness.captured.phases.first?.deltaY, 0)
    }

    /// The stream going silent mid-transform ends it like any gesture.
    func testTheWatchdogEndsATransform() {
        let (harness, poster) = harness(.init(scroll: false, zoom: true))
        for step in 0...6 {
            let d = Int((Double(step) * 0.5 * mm).rounded())
            harness.pipeline.handle(wireScan: scan([(0, 1000 - d, 700), (1, 1200 + d, 700)], at: 0.01 * Double(step)))
        }
        guard case .step(.magnify(let first, .began)) = poster.posted.first else {
            return XCTFail("magnify began: \(poster.posted)")
        }
        XCTAssertEqual(
            first, 1.0 * RawTouchGestureTuning.magnificationPerMM, accuracy: 1e-9,
            "one scan's separation change (1 mm) after the commit, not the commit's")
        harness.now = 0.06 + TouchScrollPipeline.staleTouchTimeout + 0.01
        harness.scheduler.fireOneShots()
        XCTAssertEqual(poster.posted.last, .step(.magnify(0, .ended)))
        XCTAssertNil(harness.pipeline.activeSource)
    }

    /// A two-finger tap that lands and lifts through one-finger pointer
    /// scans is still a tap in the two-finger chain's context: confirmed.
    func testATwoFingerTapIsConfirmedByItsPeakContext() {
        let (harness, _) = harness(.init())
        harness.pipeline.handle(wireScan: scan([(0, 1000, 700)], at: 0, scrollMode: false))
        harness.pipeline.handle(wireScan: scan([(0, 1000, 700), (1, 1200, 700)], at: 0.01))
        harness.pipeline.handle(wireScan: scan([(0, 1000, 700), (1, 1200, 700)], at: 0.02))
        harness.pipeline.handle(wireScan: scan([(0, 1000, 700)], at: 0.03, scrollMode: false))
        harness.pipeline.handle(wireScan: scan([], at: 0.04, scrollMode: false))
        XCTAssertEqual(harness.tapConfirms.map(\.padID), [0])
    }

    private func twoFingerTap(_ harness: PipelineHarness, at t: TimeInterval) {
        harness.pipeline.handle(wireScan: scan([(0, 1000, 700), (1, 1200, 700)], at: t))
        harness.pipeline.handle(wireScan: scan([(0, 1000, 700), (1, 1200, 700)], at: t + 0.01))
        harness.pipeline.handle(wireScan: scan([], at: t + 0.02))
    }

    /// With smart zoom on, a two-finger double tap is a smart zoom and
    /// neither tap is confirmed; a lone two-finger tap is confirmed once
    /// the double-tap window has passed.
    func testSmartZoomHoldsTheConfirmForTheDoubleTapWindow() {
        let (harness, poster) = harness(.init(smartZoom: true))
        twoFingerTap(harness, at: 0)
        XCTAssertTrue(harness.tapConfirms.isEmpty, "held")
        twoFingerTap(harness, at: 0.1)
        XCTAssertEqual(poster.posted, [.smartZoom])
        harness.scheduler.fireOneShots()
        XCTAssertTrue(harness.tapConfirms.isEmpty, "a double tap confirms neither")

        twoFingerTap(harness, at: 2)
        XCTAssertTrue(harness.tapConfirms.isEmpty)
        harness.scheduler.fireOneShots()
        XCTAssertEqual(harness.tapConfirms.map(\.padID), [0])
        XCTAssertEqual(poster.posted, [.smartZoom])
    }

    /// The window runs from the first release to the next landing: a second
    /// tap landing 150 ms after the first lifted is a smart zoom even
    /// though the two releases are more than the window apart.
    func testTheDoubleTapWindowRunsFromReleaseToLanding() {
        let (harness, poster) = harness(.init(smartZoom: true))
        harness.pipeline.handle(wireScan: scan([(0, 1000, 700), (1, 1200, 700)], at: 0))
        harness.pipeline.handle(wireScan: scan([], at: 0.05))
        harness.pipeline.handle(wireScan: scan([(0, 1000, 700), (1, 1200, 700)], at: 0.20))
        harness.pipeline.handle(wireScan: scan([(0, 1000, 700), (1, 1200, 700)], at: 0.25))
        XCTAssertGreaterThan(0.30 - 0.05, RawTouchGestureTuning.doubleTapWindow)
        harness.pipeline.handle(wireScan: scan([], at: 0.30))
        XCTAssertEqual(poster.posted, [.smartZoom])
        harness.scheduler.fireOneShots()
        XCTAssertTrue(harness.tapConfirms.isEmpty)
    }

    /// A touch landing after the window is not a second tap: no smart zoom.
    /// Its landing still ends the first tap's hold, as the firmware's
    /// parked tap is dropped by any landing; it is then its own first tap.
    func testALandingAfterTheWindowIsNoSecondTap() {
        let (harness, poster) = harness(.init(smartZoom: true))
        twoFingerTap(harness, at: 0)
        twoFingerTap(harness, at: 0.02 + RawTouchGestureTuning.doubleTapWindow + 0.05)
        XCTAssertTrue(poster.posted.isEmpty)
        harness.scheduler.fireOneShots()
        XCTAssertEqual(harness.tapConfirms.count, 1, "the second tap's own confirm")
    }

    /// Without smart zoom a two-finger tap is confirmed at once and never
    /// zooms.
    func testWithoutSmartZoomTheConfirmIsImmediate() {
        let (harness, poster) = harness(.init())
        twoFingerTap(harness, at: 0)
        twoFingerTap(harness, at: 0.1)
        XCTAssertEqual(harness.tapConfirms.count, 2)
        XCTAssertTrue(poster.posted.isEmpty)
    }

    /// A three-finger swipe on a pad set to it posts one navigation swipe.
    func testAThreeFingerSwipePostsOneNavigationSwipe() {
        let (harness, poster) = harness(.init(swipeBetweenPages: 3))
        for step in 0..<15 {
            let d = step * 10
            harness.pipeline.handle(
                wireScan: scan([(0, 1000, 700 + d), (1, 1100, 720 + d), (2, 1200, 710 + d)], at: 0.01 * Double(step)))
        }
        harness.pipeline.handle(wireScan: scan([], at: 0.2))
        // Mounted rotate-90 + y-invert: raw y growing is mounted x growing.
        XCTAssertEqual(poster.posted, [.navigationSwipe(.right)])
    }

    /// One finger of two lifting off a flick coasts.
    func testATwoFingerFlickCoastsWhenOneFingerLifts() {
        let (harness, _) = harness(.init())
        for step in 0..<12 {
            let x = step * 25
            harness.pipeline.handle(wireScan: scan([(0, 1000 + x, 700), (1, 1200 + x, 700)], at: 0.01 * Double(step)))
        }
        harness.pipeline.handle(wireScan: scan([(0, 1300, 700)], at: 0.12, scrollMode: false))
        harness.scheduler.fireRepeating(count: 3)
        XCTAssertTrue(harness.captured.phases.contains { $0.momentum == .begin })
    }
}

final class RawTouchGestureConfigurationTests: XCTestCase {
    func testGesturesDecodeResolveAndAreKnownKeys() throws {
        let json = Data(
            """
            {"devices": {"id:AB": {"pads": {
                "0": {"gestures": {"zoom": true, "rotate": true, "smartZoom": true, "swipeBetweenPages": 3}},
                "1": {"gestures": {"scroll": false, "swipeBetweenPages": false}},
                "2": {"gestures": {"swipeBetweenPages": 7}}
            }}}}
            """.utf8)
        let configuration = try JSONDecoder().decode(RawTouchConfiguration.self, from: json)
        XCTAssertEqual(RawTouchConfiguration.unknownKeys(in: json), [])
        XCTAssertEqual(
            configuration.resolvedGestures(forPad: 0, deviceKey: "id:AB"),
            RawTouchGestureSwitches(scroll: true, zoom: true, rotate: true, smartZoom: true, pageSwipeFingers: 3))
        XCTAssertEqual(
            configuration.resolvedGestures(forPad: 1, deviceKey: "id:AB"), RawTouchGestureSwitches(scroll: false))
        XCTAssertEqual(configuration.resolvedGestures(forPad: 2, deviceKey: "id:AB"), RawTouchGestureSwitches())
        XCTAssertEqual(configuration.resolvedGestures(forPad: 0, deviceKey: nil), RawTouchGestureSwitches())
        XCTAssertEqual(
            RawTouchConfiguration.unknownKeys(
                in: Data(#"{"devices":{"k":{"pads":{"0":{"gestures":{"zom":true}}}}}}"#.utf8)),
            ["devices.k.pads.0.gestures.zom"])
    }

    /// The defaults: scroll on, everything else off.
    func testDefaultsAreScrollOnly() {
        XCTAssertEqual(
            RawTouchConfiguration().resolvedGestures(forPad: 0),
            RawTouchGestureSwitches(scroll: true, zoom: false, rotate: false, smartZoom: false, pageSwipeFingers: nil))
    }
}
