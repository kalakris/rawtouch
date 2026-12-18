// MIT License
// Copyright (c) 2026 RawTouch contributors

import Foundation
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

/// The pads these tests use: 38 counts/mm, mounted as read (no rotation or
/// inversion) unless a test says otherwise.
private func settings(
    _ switches: RawTouchGestureSwitches = .init(), pad: RawTouchCapabilities.Pad = .init()
) -> GestureRecognizer.Settings {
    GestureRecognizer.Settings(switches: switches, pad: pad)
}

private let mm = 38.0

extension GestureRecognizer {
    /// The scroll frames one scan makes, for tests about the track.
    fileprivate mutating func frames(_ scan: RawTouchScan, _ settings: Settings = .init()) -> [RawTouchFrame] {
        take(scan, settings: settings).compactMap {
            if case .scroll(let frame) = $0 {
                return frame
            }
            return nil
        }
    }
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

/// The scroll track: what the engine is fed.
final class GestureRecognizerTrackTests: XCTestCase {
    /// One finger: the track is the finger, frame for frame, one frame per
    /// scan.
    func testOneFingerTrackIsTheFinger() {
        var recognizer = GestureRecognizer()
        let positions = [(1000, 500), (1010, 498), (1031, 490), (1060, 470)]
        for (index, p) in positions.enumerated() {
            let frames = recognizer.frames(scan([(0, p.0, p.1)], at: Double(index) * 0.01))
            XCTAssertEqual(frames.count, 1)
            XCTAssertEqual(frames[0].x, p.0)
            XCTAssertEqual(frames[0].y, p.1)
            XCTAssertTrue(frames[0].touched && frames[0].scrollMode)
        }
        let release = recognizer.frames(scan([], at: 0.04))
        XCTAssertEqual(release.count, 1)
        XCTAssertFalse(release[0].touched)
    }

    /// Two fingers: the track starts at their mean position and moves by
    /// their mean movement; a pinch (opposite movement) leaves it still.
    func testTwoFingerTrackMovesByTheMeanMovement() {
        var recognizer = GestureRecognizer()
        XCTAssertEqual(recognizer.frames(scan([(0, 1000, 500), (1, 1200, 500)], at: 0)).map(\.x), [1100])
        XCTAssertEqual(recognizer.frames(scan([(0, 1010, 500), (1, 1230, 500)], at: 0.01)).map(\.x), [1120])
        XCTAssertEqual(recognizer.frames(scan([(0, 1020, 500), (1, 1220, 500)], at: 0.02)).map(\.x), [1120])
    }

    /// Context lost with the same fingers down ends the scroll through the
    /// engine's touched-but-not-scroll path, once; it begins again when
    /// context returns.
    func testContextLossEndsTheScrollWithoutALift() {
        var recognizer = GestureRecognizer()
        _ = recognizer.frames(scan([(0, 1000, 500)], at: 0))
        var frames = recognizer.frames(scan([(0, 1010, 500)], at: 0.01, scrollMode: false))
        XCTAssertEqual(frames.count, 1)
        XCTAssertTrue(frames[0].touched)
        XCTAssertFalse(frames[0].scrollMode)
        XCTAssertTrue(recognizer.frames(scan([(0, 1020, 500)], at: 0.02, scrollMode: false)).isEmpty)
        frames = recognizer.frames(scan([(0, 1030, 500)], at: 0.03))
        XCTAssertEqual(frames.map(\.x), [1030])
        XCTAssertTrue(frames[0].scrollMode)
    }

    /// A touch entirely in pointer context makes nothing, its release
    /// included.
    func testPointerTouchMakesNothing() {
        var recognizer = GestureRecognizer()
        XCTAssertTrue(recognizer.take(scan([(0, 1000, 500)], at: 0, scrollMode: false), settings: .init()).isEmpty)
        XCTAssertTrue(recognizer.take(scan([], at: 0.01, scrollMode: false), settings: .init()).isEmpty)
    }
}

/// Section 1's finger-count rules.
final class GestureRecognizerFingerCountTests: XCTestCase {
    /// A finger lifting finishes the scroll as a lift-off (a release frame,
    /// which may coast); the finger left behind is ignored for the settle
    /// time, then — on a pad whose one finger is in gesture context — opens
    /// a new scroll.
    func testALiftFinishesAsALiftOffAndTheRestWaitsOutTheSettleTime() {
        var recognizer = GestureRecognizer()
        for step in 0..<3 {
            _ = recognizer.frames(
                scan([(0, 1000 + 10 * step, 500), (1, 1200 + 10 * step, 500)], at: 0.01 * Double(step)))
        }
        let lift = recognizer.frames(scan([(0, 1030, 500)], at: 0.03))
        XCTAssertEqual(lift.count, 1)
        XCTAssertFalse(lift[0].touched, "a lift-off, not a cancel")
        var t = 0.04
        while t < 0.03 + RawTouchGestureTuning.settleTime - 1e-9 {
            XCTAssertTrue(recognizer.frames(scan([(0, 1030, 500)], at: t)).isEmpty, "ignored at \(t)")
            t += 0.01
        }
        let resumed = recognizer.frames(scan([(0, 1040, 500)], at: 0.03 + RawTouchGestureTuning.settleTime))
        XCTAssertEqual(resumed.map(\.x), [1040])
        XCTAssertTrue(resumed[0].touched && resumed[0].scrollMode)
    }

    /// The count is checked before the context: one finger of two lifting,
    /// leaving a finger in pointer context, is still a lift-off.
    func testTheCountComesBeforeTheContext() {
        var recognizer = GestureRecognizer()
        _ = recognizer.frames(scan([(0, 1000, 500), (1, 1200, 500)], at: 0))
        _ = recognizer.frames(scan([(0, 1010, 500), (1, 1210, 500)], at: 0.01))
        let lift = recognizer.frames(scan([(0, 1020, 500)], at: 0.02, scrollMode: false))
        XCTAssertEqual(lift.count, 1)
        XCTAssertFalse(lift[0].touched)
    }

    /// A finger landing cancels the gesture without momentum (the engine's
    /// touched-but-not-scroll path) and the new count starts at once.
    func testALandingCancelsAndTheNewCountStartsAtOnce() {
        var recognizer = GestureRecognizer()
        _ = recognizer.frames(scan([(0, 1000, 500)], at: 0))
        _ = recognizer.frames(scan([(0, 1010, 500)], at: 0.01))
        let frames = recognizer.frames(scan([(0, 1020, 500), (1, 1220, 500)], at: 0.02))
        XCTAssertEqual(frames.count, 2)
        XCTAssertTrue(frames[0].touched)
        XCTAssertFalse(frames[0].scrollMode, "cancelled, no momentum")
        XCTAssertTrue(frames[1].touched && frames[1].scrollMode, "the two-finger phase opens")
        XCTAssertEqual(frames[1].x, 1120)
    }

    /// The settle time belongs to the touch: a fresh touch right after
    /// every finger lifted is not ignored.
    func testANewTouchInsideTheSettleTimeIsNotIgnored() {
        var recognizer = GestureRecognizer()
        _ = recognizer.frames(scan([(0, 1000, 500)], at: 0))
        _ = recognizer.frames(scan([], at: 0.01))
        XCTAssertEqual(recognizer.frames(scan([(0, 900, 500)], at: 0.02)).map(\.x), [900])
    }
}

/// Scroll versus transform, swipes, and the transform's quantities.
final class GestureRecognizerDecisionTests: XCTestCase {
    private let zoomAndScroll = settings(RawTouchGestureSwitches(zoom: true, rotate: true))

    func testCommitDistanceIsZeroOnlyForScrollAlone() {
        XCTAssertEqual(GestureRecognizer.commitDistance(fingers: 1, candidates: [.scroll]), 0)
        XCTAssertGreaterThan(GestureRecognizer.commitDistance(fingers: 2, candidates: [.scroll, .transform]), 0)
        XCTAssertGreaterThan(GestureRecognizer.commitDistance(fingers: 3, candidates: [.swipe]), 0)
        XCTAssertEqual(
            GestureRecognizer.candidates(fingers: 2, switches: .init(zoom: true)), [.scroll, .transform])
        XCTAssertEqual(GestureRecognizer.candidates(fingers: 3, switches: .init(scroll: false)), [])
        XCTAssertEqual(GestureRecognizer.candidates(fingers: 3, switches: .init(pageSwipeFingers: 3)), [.swipe])
    }

    /// Two fingers spreading on a pad with zoom on: the scroll opens at
    /// landing (the poster's mayBegin), is cancelled when the spread
    /// commits the phase to a transform, and the transform runs to the lift.
    func testASpreadCommitsToATransformAndCancelsTheOpenScroll() {
        var recognizer = GestureRecognizer()
        var outputs = recognizer.take(scan([(0, 1000, 500), (1, 1200, 500)], at: 0), settings: zoomAndScroll)
        guard outputs.count == 2, outputs.first == .scrollMayBegin, case .scroll(let opened) = outputs[1] else {
            return XCTFail("the scroll opens at landing, announced as a mayBegin: \(outputs)")
        }
        XCTAssertTrue(opened.touched && opened.scrollMode)
        // Each finger 0.5 mm outward per scan: their separation grows 1 mm
        // per scan, the mean does not move.
        var step = 1
        var all: [GestureRecognizer.Output] = []
        repeat {
            let d = Int((Double(step) * 0.5 * mm).rounded())
            outputs = recognizer.take(
                scan([(0, 1000 - d, 500), (1, 1200 + d, 500)], at: 0.01 * Double(step)), settings: zoomAndScroll)
            all += outputs
            step += 1
        } while recognizer.gesture == nil && step < 20
        XCTAssertEqual(recognizer.gesture, .transform)
        guard case .scroll(let cancel) = all.first(where: { if case .scroll = $0 { true } else { false } }) else {
            return XCTFail("the open scroll is cancelled")
        }
        XCTAssertTrue(cancel.touched)
        XCTAssertFalse(cancel.scrollMode)
        guard case .transform(let sample) = all.last else {
            return XCTFail("a transform sample follows the commit")
        }
        XCTAssertEqual(sample.spreadMM, 0, "the transform counts from its commit")
        let lift = recognizer.take(scan([(0, 900, 500)], at: 1), settings: zoomAndScroll)
        XCTAssertEqual(lift, [.transformEnded(1)])
    }

    /// Fingers moving together commit the phase to scroll; the track
    /// carries on from where it opened rather than jumping by the commit
    /// distance; spreading afterwards changes nothing (locked).
    func testATranslationCommitsToScrollWithoutAJumpAndStaysScroll() {
        var recognizer = GestureRecognizer()
        _ = recognizer.take(scan([(0, 1000, 500), (1, 1200, 500)], at: 0), settings: zoomAndScroll)
        var x = 0
        var step = 1
        while recognizer.gesture == nil, step < 20 {
            x = step * 19
            XCTAssertTrue(
                recognizer.frames(
                    scan([(0, 1000 + x, 500), (1, 1200 + x, 500)], at: 0.01 * Double(step)), zoomAndScroll
                )
                .isEmpty, "nothing more until the commit, nor at it")
            step += 1
        }
        XCTAssertEqual(recognizer.gesture, .scroll)
        let next = recognizer.frames(
            scan([(0, 1000 + x + 10, 500), (1, 1200 + x + 10, 500)], at: 0.01 * Double(step)), zoomAndScroll)
        XCTAssertEqual(next.map(\.x), [1110], "the opened position plus the movement since the commit")
        let spread = recognizer.take(
            scan([(0, 900 + x, 500), (1, 1300 + x + 20, 500)], at: 0.01 * Double(step + 1)), settings: zoomAndScroll)
        XCTAssertEqual(spread.count, 1)
        guard case .scroll = spread[0] else {
            return XCTFail("a scroll stays a scroll")
        }
    }

    /// A page swipe commits once its translation reaches the commit
    /// distance, in the larger axis's direction, once per phase; three
    /// fingers resting do nothing.
    func testThreeFingerSwipeFiresOnceInTheLargerAxisDirection() {
        let swipe = settings(RawTouchGestureSwitches(pageSwipeFingers: 3))
        var recognizer = GestureRecognizer()
        var swipes: [RawTouchSwipeDirection] = []
        for step in 0..<20 {
            let d = -step * 10
            for output in recognizer.take(
                scan([(0, 1000 + d, 500), (1, 1100 + d, 520), (2, 1200 + d, 510)], at: 0.01 * Double(step)),
                settings: swipe)
            {
                if case .swipe(let direction, _) = output {
                    swipes.append(direction)
                }
            }
            if step == 0 {
                XCTAssertNil(recognizer.gesture, "no swipe at landing")
            }
        }
        XCTAssertEqual(swipes, [.left])
    }

    /// The direction is the pad's as mounted: rotated 90°, raw x is the
    /// mounted y.
    func testSwipeDirectionFollowsTheMounting() {
        let swipe = settings(RawTouchGestureSwitches(pageSwipeFingers: 3), pad: .init(rotate90: true))
        var recognizer = GestureRecognizer()
        var swipes: [RawTouchSwipeDirection] = []
        for step in 0..<20 {
            for output in recognizer.take(
                scan(
                    [(0, 1000 + step * 10, 500), (1, 1100 + step * 10, 520), (2, 1200 + step * 10, 510)],
                    at: 0.01 * Double(step)),
                settings: swipe)
            {
                if case .swipe(let direction, _) = output {
                    swipes.append(direction)
                }
            }
        }
        XCTAssertEqual(swipes, [.down])
    }

    /// Two fingers turning about their centre: the rotation is the mean
    /// turn, unwrapped across ±180°, counterclockwise positive as mounted
    /// (raw y grows downward, so a raw-positive turn is clockwise); a
    /// mirrored mounting reverses it.
    func testRotationAcrossTheWrapAndItsSenseUnderMirroring() {
        func turn(pad: RawTouchCapabilities.Pad) -> Double {
            var recognizer = GestureRecognizer()
            let rotateOnly = settings(RawTouchGestureSwitches(scroll: false, rotate: true), pad: pad)
            var last: RawTouchTransformSample?
            for (step, degrees) in stride(from: 170.0, through: 190.0, by: 2.0).enumerated() {
                let a = degrees * .pi / 180
                let r = 300.0
                let p0 = (1000 + Int((r * cos(a)).rounded()), 1000 + Int((r * sin(a)).rounded()))
                let p1 = (1000 - Int((r * cos(a)).rounded()), 1000 - Int((r * sin(a)).rounded()))
                for output in recognizer.take(
                    scan([(0, p0.0, p0.1), (1, p1.0, p1.1)], at: 0.01 * Double(step)), settings: rotateOnly)
                {
                    if case .transform(let sample) = output {
                        last = sample
                    }
                }
            }
            return last?.rotationDegrees ?? .nan
        }
        // 20° turned in all; the sample counts from the commit, which took
        // the first 6° (2° steps, 1.5 mm of arc at 600 counts' separation).
        XCTAssertEqual(turn(pad: .init()), -14, accuracy: 0.5)
        XCTAssertEqual(turn(pad: .init(rotate90: true)), 14, accuracy: 0.5)
        XCTAssertEqual(turn(pad: .init(rotate90: true, invertY: true)), -14, accuracy: 0.5)
    }
}

extension GestureRecognizerDecisionTests {
    /// Context lost mid-transform and back: the transform ends, and the
    /// phase that starts when context returns sums from there, not from
    /// before the loss.
    func testContextReturnStartsTheTransformAfresh() {
        let zoomOnly = GestureRecognizer.Settings(switches: RawTouchGestureSwitches(scroll: false, zoom: true))
        var recognizer = GestureRecognizer()
        func spread(_ d: Int, at t: TimeInterval, context: Bool = true) -> [GestureRecognizer.Output] {
            recognizer.take(
                scan([(0, 1000 - d, 500), (1, 1200 + d, 500)], at: t, scrollMode: context), settings: zoomOnly)
        }
        for step in 0...5 {
            _ = spread(step * 19, at: 0.01 * Double(step))
        }
        XCTAssertEqual(spread(114, at: 0.06, context: false), [.transformEnded(0.06)])
        var samples: [RawTouchTransformSample] = []
        for step in 7...12 {
            for case .transform(let sample) in spread(114 + (step - 6) * 19, at: 0.01 * Double(step)) {
                samples.append(sample)
            }
        }
        let first = try? XCTUnwrap(samples.first)
        XCTAssertEqual(first?.spreadMM ?? .nan, 0, accuracy: 1e-9, "counted from the new commit")
        XCTAssertEqual(
            samples.dropFirst().first?.spreadMM ?? .nan, 1.0, accuracy: 0.01, "the separation grows 1 mm a scan")
    }
}

/// The coordinator's follow-up rules: landings end the settle time, a
/// transform starts from its commit, and a count without candidates of its
/// own behaves as the nearest lower count that has some.
final class GestureRecognizerFollowUpTests: XCTestCase {
    /// After a lift nothing is recognized until the settle time has
    /// passed, a finger landing meanwhile included; the first scan after
    /// it opens a phase with the fingers then down, as its baseline.
    func testTheSettleTimeMutesLandingsToo() {
        var recognizer = GestureRecognizer()
        _ = recognizer.frames(scan([(0, 1000, 500), (1, 1200, 500)], at: 0))
        _ = recognizer.frames(scan([(0, 1010, 500), (1, 1210, 500)], at: 0.01))
        let lift = recognizer.frames(scan([(0, 1020, 500)], at: 0.02))
        XCTAssertEqual(lift.map(\.touched), [false])
        XCTAssertTrue(recognizer.frames(scan([(0, 1020, 500), (1, 1300, 500)], at: 0.04)).isEmpty, "landing, muted")
        var t = 0.05
        while t < 0.02 + RawTouchGestureTuning.settleTime - 1e-9 {
            XCTAssertTrue(recognizer.frames(scan([(0, 1020, 500), (1, 1300, 500)], at: t)).isEmpty, "muted at \(t)")
            t += 0.01
        }
        let opened = recognizer.frames(
            scan([(0, 1030, 500), (1, 1310, 500)], at: 0.02 + RawTouchGestureTuning.settleTime))
        XCTAssertEqual(opened.map(\.x), [1170], "opens where the fingers are")
        XCTAssertEqual(
            recognizer.frames(scan([(0, 1040, 500), (1, 1320, 500)], at: 0.13)).map(\.x), [1180],
            "then moves by their mean movement")
    }

    /// A phase's first scan is only its baseline: the movement of the
    /// finger already down on the scan where another lands is not counted.
    func testALandingScanIsOnlyABaseline() {
        let zoom = GestureRecognizer.Settings(switches: RawTouchGestureSwitches(zoom: true))
        var recognizer = GestureRecognizer()
        _ = recognizer.take(scan([(0, 1000, 500)], at: 0), settings: zoom)
        // Finger 0 moves 100 counts (2.6 mm) as finger 1 lands.
        _ = recognizer.take(scan([(0, 1100, 500), (1, 1300, 500)], at: 0.01), settings: zoom)
        XCTAssertNil(recognizer.gesture, "nothing counted on the landing scan")
        _ = recognizer.take(scan([(0, 1101, 500), (1, 1301, 500)], at: 0.02), settings: zoom)
        XCTAssertNil(recognizer.gesture)
    }

    /// A count with no candidates of its own falls back to scroll, never to
    /// zoom or rotate; the commit distance stays the phase's own count's.
    func testACountWithoutCandidatesFallsBackToScrollOnly() {
        XCTAssertEqual(GestureRecognizer.candidates(fingers: 3, switches: .init()), [.scroll])
        XCTAssertEqual(GestureRecognizer.candidates(fingers: 5, switches: .init()), [.scroll])
        XCTAssertEqual(GestureRecognizer.candidates(fingers: 3, switches: .init(scroll: false, zoom: true)), [])
        XCTAssertEqual(GestureRecognizer.candidates(fingers: 3, switches: .init(zoom: true, rotate: true)), [.scroll])
        XCTAssertEqual(GestureRecognizer.candidates(fingers: 4, switches: .init(pageSwipeFingers: 3)), [.scroll])
        XCTAssertEqual(GestureRecognizer.candidates(fingers: 3, switches: .init(pageSwipeFingers: 3)), [.swipe])
        XCTAssertEqual(GestureRecognizer.candidates(fingers: 2, switches: .init(pageSwipeFingers: 3)), [.scroll])
        XCTAssertEqual(
            GestureRecognizer.commitDistance(fingers: 4, candidates: [.swipe]),
            RawTouchGestureTuning.commitDistanceMM[4]!)
        XCTAssertEqual(GestureRecognizer.commitDistance(fingers: 3, candidates: [.scroll]), 0)
    }

    /// Three fingers on a scroll-only pad scroll, by their mean movement.
    func testThreeFingersScrollOnAScrollOnlyPad() {
        var recognizer = GestureRecognizer()
        XCTAssertEqual(
            recognizer.frames(scan([(0, 1000, 500), (1, 1100, 500), (2, 1200, 500)], at: 0)).map(\.x), [1100])
        XCTAssertEqual(
            recognizer.frames(scan([(0, 1030, 500), (1, 1130, 500), (2, 1230, 500)], at: 0.01)).map(\.x), [1130])
    }

    /// A transform's first posted values are the change since the commit,
    /// not the commit distance.
    func testTheFirstTransformStepIsSmall() {
        var recognizer = GestureRecognizer()
        var stepper = TransformStepper(zoom: true, rotate: true)
        let zoom = GestureRecognizer.Settings(switches: RawTouchGestureSwitches(scroll: false, zoom: true))
        var steps: [RawTouchTransformStep] = []
        for step in 0...30 {
            let d = step * 4  // about 0.1 mm per finger per scan
            for case .transform(let sample) in recognizer.take(
                scan([(0, 1000 - d, 500), (1, 1200 + d, 500)], at: 0.01 * Double(step)), settings: zoom)
            {
                if let next = stepper.step(to: sample) {
                    steps.append(next)
                }
            }
        }
        guard case .magnify(let first, .began) = steps.first else {
            return XCTFail("magnify begins: \(steps)")
        }
        XCTAssertLessThan(abs(first), 0.01)
    }
}

final class TransformStepperTests: XCTestCase {
    private func sample(spread: Double, twist: Double, degrees: Double) -> RawTouchTransformSample {
        RawTouchTransformSample(spreadMM: spread, twistMM: twist, rotationDegrees: degrees, timestamp: 0)
    }

    /// Each step goes to the larger change; each stream begins on its first
    /// emission; both end together.
    func testStepsAlternateAndBothEndTogether() {
        var stepper = TransformStepper(zoom: true, rotate: true)
        let k = RawTouchGestureTuning.magnificationPerMM
        XCTAssertEqual(stepper.step(to: sample(spread: 1, twist: 0.2, degrees: 3)), .magnify(1 * k, .began))
        XCTAssertEqual(stepper.step(to: sample(spread: 1.1, twist: 1.2, degrees: 10)), .rotate(7, .began))
        XCTAssertEqual(stepper.step(to: sample(spread: 2.1, twist: 1.3, degrees: 11)), .magnify(1 * k, .changed))
        XCTAssertNil(stepper.step(to: sample(spread: 2.1, twist: 1.3, degrees: 11)))
        XCTAssertEqual(stepper.end(), [.magnify(0, .ended), .rotate(0, .ended)])
    }

    /// A half switched off is not emitted, and never begins or ends.
    func testAHalfSwitchedOffIsNotEmitted() {
        var stepper = TransformStepper(zoom: false, rotate: true)
        XCTAssertNil(stepper.step(to: sample(spread: 1, twist: 0.2, degrees: 3)))
        XCTAssertEqual(stepper.step(to: sample(spread: 1, twist: 1.2, degrees: 10)), .rotate(7, .began))
        XCTAssertEqual(stepper.end(), [.rotate(0, .ended)])
    }
}
