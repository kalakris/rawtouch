// MIT License
// Copyright (c) 2026 RawTouch contributors

import CoreGraphics
import Foundation
import RawTouchTestSupport
import XCTest

@testable import RawTouchCore

private func field(_ event: CGEvent, _ raw: UInt32) -> Int64 {
    event.getIntegerValueField(CGEventField(rawValue: raw)!)
}

private func double(_ event: CGEvent, _ raw: UInt32) -> Double {
    event.getDoubleValueField(CGEventField(rawValue: raw)!)
}

/// The events built for zoom, rotate, smart zoom and page swipes: built and
/// inspected, never posted.
final class RawTouchGesturePosterTests: XCTestCase {
    private var events: [CGEvent] = []

    private func makePoster(ownership: FakePointerWindowOwnership = .init()) -> RawTouchGesturePoster {
        RawTouchGesturePoster(
            eventSink: { [unowned self] in events.append($0) }, modifierFlags: { [] }, now: { 2.5 },
            windowOwnership: ownership)
    }

    /// Over RawTouch's own window nothing is posted: a transform is judged
    /// at its first step and held until both streams end, even if the
    /// pointer leaves meanwhile; discrete gestures are judged each time.
    func testNothingIsPostedForAGestureThatBeganOverOwnWindow() {
        let ownership = FakePointerWindowOwnership(isOverOwnWindow: true)
        let poster = makePoster(ownership: ownership)
        poster.post(.magnify(0.01, .began))
        ownership.isOverOwnWindow = false
        poster.post(.rotate(2, .began))
        poster.post(.magnify(0, .ended))
        poster.post(.rotate(0, .ended))
        XCTAssertTrue(events.isEmpty, "the whole transform is suppressed")
        XCTAssertEqual(ownership.callCount, 1, "judged once per transform")

        poster.post(.magnify(0.01, .began))
        XCTAssertEqual(events.count, 1, "the next transform is judged afresh")

        ownership.isOverOwnWindow = true
        poster.postSmartZoom()
        poster.postNavigationSwipe(.right)
        XCTAssertEqual(events.count, 1)
    }

    func testMagnifyAndRotateCarryTheirTypeValueAndPhase() {
        let poster = makePoster()
        poster.post(.magnify(0.05, .began))
        poster.post(.rotate(-3.5, .changed))
        poster.post(.magnify(0, .ended))
        XCTAssertEqual(events.map { $0.type.rawValue }, [29, 29, 29])
        XCTAssertEqual(events.map { field($0, 110) }, [8, 5, 8], "zoom, rotation, zoom")
        XCTAssertEqual(events.map { field($0, 132) }, [1, 2, 4], "began, changed, ended")
        XCTAssertEqual(double(events[0], 113), 0.05, accuracy: 1e-6)
        XCTAssertEqual(double(events[1], 114), -3.5, accuracy: 1e-6)
        XCTAssertEqual(events[0].timestamp, 2_500_000_000)
    }

    func testSmartZoomIsOneZoomToggleEvent() {
        makePoster().postSmartZoom()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(field(events[0], 110), 22)
        XCTAssertEqual(field(events[0], 132), 0)
    }

    /// A page swipe is a began and an ended navigation swipe; fingers
    /// moving right go back (mask swipeLeft); a vertical swipe posts
    /// nothing.
    func testNavigationSwipeIsABeganEndedPairWithTheDirectionMask() {
        let poster = makePoster()
        poster.postNavigationSwipe(.right)
        poster.postNavigationSwipe(.left)
        poster.postNavigationSwipe(.up)
        XCTAssertEqual(events.map { field($0, 110) }, [16, 16, 16, 16])
        XCTAssertEqual(events.map { field($0, 132) }, [1, 4, 1, 4])
        XCTAssertEqual(events.map { field($0, 115) }, [0x04, 0x04, 0x08, 0x08])
    }
}

/// Transforms in the full pipeline with display pacing and one event sink
/// for both posters, as the app wires them.
final class TouchScrollPipelineTransformPacingTests: XCTestCase {
    private var events: [CGEvent] = []
    private var now: TimeInterval = 0

    private func pipeline(_ gestures: RawTouchConfiguration.Gestures, ticker: ManualDisplayTicker)
        -> TouchScrollPipeline
    {
        var configuration = RawTouchConfiguration()
        configuration.devices = ["k": .init(pads: ["0": .init(gestures: gestures)])]
        let sink: (CGEvent) -> Void = { [unowned self] in events.append($0.copy() ?? $0) }
        let pipeline = TouchScrollPipeline(
            configuration: configuration,
            poster: RawTouchScrollPoster(
                eventSink: sink, modifierFlags: { [] }, now: { [unowned self] in now },
                windowOwnership: FakePointerWindowOwnership()),
            gesturePoster: RawTouchGesturePoster(
                eventSink: sink, modifierFlags: { [] }, now: { [unowned self] in now },
                windowOwnership: FakePointerWindowOwnership()),
            scheduler: FakeTimerScheduler(),
            displayTicker: ticker,
            now: { [unowned self] in now },
            pointsPerMM: { testPointsPerMM }
        )
        pipeline.fixedLatency = 0.005
        pipeline.configure(capabilities: CaptureReplay.capabilities, deviceKey: "k", systemPrefersNatural: false)
        return pipeline
    }

    /// Fingers landing then pinching and twisting: the scroll's mayBegin
    /// goes out at landing and its `cancelled` at the commit, then the
    /// transform's steps come on display ticks — never a zoom and a rotate
    /// on one tick — and both end at the lift. The link stops afterwards.
    func testTransformStepsArePacedByTheDisplayAndFollowTheScrollCancel() {
        let ticker = ManualDisplayTicker()
        let pipeline = pipeline(.init(zoom: true, rotate: true), ticker: ticker)
        var tickTime = 0.003
        var steps: [[Int64]] = []  // HID types posted per tick
        for step in 0...20 {
            let t = 0.01 * Double(step)
            now = t
            // Spread for ten scans, then turn.
            let a = step <= 10 ? 0.0 : Double(step - 10) * 0.08
            let r = 100.0 + Double(min(step, 10)) * 19
            pipeline.handle(
                wireScan: scan(
                    [
                        (0, 1000 + Int((r * cos(a)).rounded()), 700 + Int((r * sin(a)).rounded())),
                        (1, 1000 - Int((r * cos(a)).rounded()), 700 - Int((r * sin(a)).rounded())),
                    ], at: t))
            while tickTime <= t + 0.01 {
                now = tickTime
                let before = events.count
                ticker.tick(at: tickTime)
                steps.append(events[before...].map { field($0, 110) })
                tickTime += PipelineHarness.displayPeriod
            }
        }
        now = 0.25
        let beforeLift = events.count
        pipeline.handle(wireScan: scan([], at: 0.25))

        let gestureEvents = events.filter { $0.type.rawValue == 29 }
        let hidTypes = gestureEvents.map { field($0, 110) }
        XCTAssertEqual(hidTypes.first, 6, "the scroll companion")
        XCTAssertEqual(field(gestureEvents[0], 132), Int64(CGSGesturePhase.mayBegin.rawValue))
        let cancel = try? XCTUnwrap(
            gestureEvents.firstIndex {
                field($0, 110) == 6 && field($0, 132) == Int64(CGSGesturePhase.cancelled.rawValue)
            })
        let firstZoom = gestureEvents.firstIndex { field($0, 110) == 8 }
        XCTAssertNotNil(firstZoom)
        XCTAssertLessThan(cancel ?? .max, firstZoom ?? .min, "the scroll is cancelled before zoom begins")
        XCTAssertTrue(hidTypes.contains(5), "the twist rotates")
        for tick in steps {
            XCTAssertFalse(tick.contains(8) && tick.contains(5), "zoom and rotate never in one tick")
            XCTAssertLessThanOrEqual(tick.filter { $0 == 8 || $0 == 5 }.count, 1, "one step per tick")
        }
        // The lift flushes the newest sample before ending both streams.
        let transformSteps = events[..<beforeLift].filter {
            $0.type.rawValue == 29 && [5, 8].contains(field($0, 110))
        }.count
        XCTAssertGreaterThan(transformSteps, 5)
        XCTAssertEqual(
            steps.map { $0.filter { $0 == 8 || $0 == 5 }.count }.reduce(0, +), transformSteps,
            "every step before the lift was posted on a display tick")
        let ends = gestureEvents.suffix(2).map { (field($0, 110), field($0, 132)) }
        XCTAssertEqual(ends.map(\.1), [4, 4], "both end at the lift")
        XCTAssertEqual(Set(ends.map(\.0)), [8, 5])
        XCTAssertFalse(ticker.isTicking, "the link stops once the transform is over")
        XCTAssertNil(pipeline.activeSource)
    }
}
