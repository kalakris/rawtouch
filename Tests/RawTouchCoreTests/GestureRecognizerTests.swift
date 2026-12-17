// MIT License
// Copyright (c) 2026 RawTouch contributors

import RawTouchTestSupport
import XCTest

@testable import RawTouchCore

/// A scan on pad 0 at `t` with the given fingers as (id, x, y), strength 40.
func scan(
    _ fingers: [(UInt8, Int, Int)], at t: TimeInterval, scrollMode: Bool = true, strength: Int = 40
) -> RawTouchScan {
    RawTouchScan(
        contacts: fingers.map { RawTouchContact(id: $0.0, x: $0.1, y: $0.2, strength: strength) },
        scrollMode: scrollMode,
        timestamp: t
    )
}

final class RawTouchScanTests: XCTestCase {
    func testAProtocol4FrameIsAScanWithOneContactOrNone() {
        let touched = RawTouchFrame(
            padID: 1, x: 10, y: 20, z: 30, touched: true, scrollMode: true, seq: 7, deviceTimestampTicks: 99,
            timestamp: 1)
        let scan = RawTouchScan(frame: touched)
        XCTAssertEqual(scan.contacts, [RawTouchContact(id: 0, x: 10, y: 20, strength: 30)])
        XCTAssertEqual(scan.padID, 1)
        XCTAssertEqual(scan.seq, 7)
        XCTAssertEqual(scan.deviceTimestampTicks, 99)
        XCTAssertTrue(scan.scrollMode)

        let release = RawTouchScan(frame: releaseFrame(at: 2, scrollMode: true))
        XCTAssertTrue(release.contacts.isEmpty)
        XCTAssertFalse(release.touched)
    }

    func testContactsAreKeptInIdOrder() {
        let s = scan([(3, 0, 0), (1, 5, 5)], at: 0)
        XCTAssertEqual(s.contacts.map(\.id), [1, 3])
    }
}

final class GestureRecognizerTrackTests: XCTestCase {
    /// One finger: the track is the finger, frame for frame.
    func testOneFingerTrackIsTheFinger() {
        var recognizer = GestureRecognizer()
        let positions = [(1000, 500), (1010, 498), (1031, 490), (1060, 470)]
        for (index, p) in positions.enumerated() {
            let frames = recognizer.take(scan([(0, p.0, p.1)], at: Double(index) * 0.01))
            XCTAssertEqual(frames.count, 1)
            XCTAssertEqual(frames[0].x, p.0)
            XCTAssertEqual(frames[0].y, p.1)
            XCTAssertTrue(frames[0].touched && frames[0].scrollMode)
        }
        let release = recognizer.take(scan([], at: 0.04))
        XCTAssertEqual(release.count, 1)
        XCTAssertFalse(release[0].touched)
    }

    /// Two fingers: the track starts at their mean position and moves by
    /// their mean movement; a pinch (opposite movement) leaves it still.
    func testTwoFingerTrackMovesByTheMeanMovement() {
        var recognizer = GestureRecognizer()
        var frames = recognizer.take(scan([(0, 1000, 500), (1, 1200, 500)], at: 0))
        XCTAssertEqual(frames.map(\.x), [1100])
        frames = recognizer.take(scan([(0, 1010, 500), (1, 1230, 500)], at: 0.01))
        XCTAssertEqual(frames.map(\.x), [1120])
        frames = recognizer.take(scan([(0, 1020, 500), (1, 1220, 500)], at: 0.02))
        XCTAssertEqual(frames.map(\.x), [1120])
    }

    /// Context lost with the same fingers down ends the scroll through the
    /// engine's touched-but-not-scroll path, once; it begins again when
    /// context returns.
    func testContextLossEndsTheScrollWithoutALift() {
        var recognizer = GestureRecognizer()
        _ = recognizer.take(scan([(0, 1000, 500)], at: 0))
        var frames = recognizer.take(scan([(0, 1010, 500)], at: 0.01, scrollMode: false))
        XCTAssertEqual(frames.count, 1)
        XCTAssertTrue(frames[0].touched)
        XCTAssertFalse(frames[0].scrollMode)
        XCTAssertTrue(recognizer.take(scan([(0, 1020, 500)], at: 0.02, scrollMode: false)).isEmpty)
        frames = recognizer.take(scan([(0, 1030, 500)], at: 0.03))
        XCTAssertEqual(frames.map(\.x), [1030])
        XCTAssertTrue(frames[0].scrollMode)
    }

    /// A touch entirely in pointer context makes nothing, its release
    /// included.
    func testPointerTouchMakesNothing() {
        var recognizer = GestureRecognizer()
        XCTAssertTrue(recognizer.take(scan([(0, 1000, 500)], at: 0, scrollMode: false)).isEmpty)
        XCTAssertTrue(recognizer.take(scan([], at: 0.01, scrollMode: false)).isEmpty)
    }
}

final class TouchScrollPipelineScanTests: XCTestCase {
    /// A two-finger drag reaches the engine as the fingers' mean movement:
    /// with the harness's 0.25 points per count, 20 counts of mean
    /// movement per scan post 5 points each.
    func testATwoFingerScanStreamScrollsByTheMeanMovement() {
        let harness = PipelineHarness(resampling: false)
        for step in 0..<6 {
            let t = Double(step) * 0.01
            harness.pipeline.handle(
                wireScan: scan([(0, 1000 + 10 * step, 500), (1, 1200 + 30 * step, 520)], at: t))
        }
        harness.pipeline.handle(wireScan: scan([], at: 0.06))
        let changed = harness.captured.phases.filter { $0.scroll == .changed || $0.scroll == .began }
        XCTAssertFalse(changed.isEmpty)
        let total = harness.captured.phases.filter { $0.momentum == .none }.map(\.deltaY).reduce(0, +)
        XCTAssertEqual(abs(total), 5 * 20 * 0.25, accuracy: 1e-6)
    }
}
