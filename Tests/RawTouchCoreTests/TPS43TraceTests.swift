// MIT License
// Copyright (c) 2026 RawTouch contributors

import Foundation
import RawTouchTestSupport
import XCTest

@testable import RawTouchCore

/// Recorded multi-finger traces from an Azoteq TPS43 (`bench/captures/tps43/`)
/// through the recognizer: what each two-finger phase commits to.
final class TPS43TraceTests: XCTestCase {
    private static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("bench/captures/tps43")

    /// The TPS43 on the rig: 1024 × 1024 counts over about 42 mm.
    static let pad = RawTouchCapabilities.Pad(countsPerMM: 24, xMax: 1023, yMax: 1023, maxContacts: 5)

    static func scans(_ name: String) throws -> [RawTouchScan] {
        try CaptureReplay.loadScans(path: directory.appendingPathComponent("\(name).csv").path)
    }

    /// One touch: when it began, and what each of its two-finger phases
    /// committed to (nil for a phase that never committed).
    struct Touch {
        var start: TimeInterval
        var twoFingerPhases: [GestureRecognizer.Candidate?] = []
    }

    /// Every touch of a trace, replayed through one recognizer.
    static func classify(_ scans: [RawTouchScan], switches: RawTouchGestureSwitches) -> [Touch] {
        let settings = GestureRecognizer.Settings(switches: switches, pad: pad)
        var recognizer = GestureRecognizer()
        var touches: [Touch] = []
        var phaseFingers = 0
        for scan in scans {
            if scan.touched, phaseFingers == 0 {
                touches.append(Touch(start: scan.timestamp))
            }
            _ = recognizer.take(scan, settings: settings)
            let n = scan.contacts.count
            if n != phaseFingers, n == 2 {
                touches[touches.count - 1].twoFingerPhases.append(nil)
            }
            phaseFingers = n
            if n == 2, let gesture = recognizer.gesture {
                touches[touches.count - 1].twoFingerPhases[touches[touches.count - 1].twoFingerPhases.count - 1] =
                    gesture
            }
        }
        return touches
    }

    private let all = RawTouchGestureSwitches(scroll: true, zoom: true, rotate: true)

    /// Every committed two-finger phase classifies as `expected`, except in
    /// the touches listed in `known` (by start time, seconds into the
    /// replay, to the millisecond); prints the per-touch disagreements and
    /// how many touches committed at all.
    private func check(
        _ name: String, expected: GestureRecognizer.Candidate, touchesAtLeast: Int, known: Set<String> = []
    ) throws {
        let touches = Self.classify(try Self.scans(name), switches: all)
        let committed = touches.filter { $0.twoFingerPhases.contains { $0 != nil } }
        let disagreements = committed.filter { $0.twoFingerPhases.contains { $0 != nil && $0 != expected } }
        for touch in disagreements {
            print("\(name): touch at \(touch.start) s: \(touch.twoFingerPhases)")
        }
        print(
            "\(name): \(touches.count) touches, \(committed.count) with a committed two-finger phase, "
                + "\(committed.count - disagreements.count) all \(expected)")
        XCTAssertEqual(
            Set(disagreements.map { String(format: "%.3f", $0.start) }), known,
            "\(name): the touches classified otherwise")
        XCTAssertGreaterThanOrEqual(committed.count, touchesAtLeast, name)
    }

    func testTwoFingerScrollsClassifyAsScroll() throws {
        try check("two-scroll", expected: .scroll, touchesAtLeast: 47)
    }

    func testTwoFingerScrollsWithALiftClassifyAsScroll() throws {
        try check("two-lifts", expected: .scroll, touchesAtLeast: 11)
    }

    func testPinchesAndRotationsClassifyAsTransform() throws {
        // Two known disagreements. In both, a two-finger phase opens on the
        // scan where a finger lands, and that scan's movement of the finger
        // already down counts toward the new phase's translation, so scroll
        // starts ahead: 49.483 is a twist whose first phase commits to
        // scroll; 17.822 is a pinch whose third phase (after a finger
        // briefly lifted and landed again) does.
        try check("two-transform", expected: .transform, touchesAtLeast: 24, known: ["17.822", "49.483"])
    }

    /// The recorded two-finger taps through the pipeline with smart zoom
    /// on: the six double taps are six smart zooms.
    func testRecordedDoubleTapsAreSmartZooms() throws {
        let flags =
            RawTouchCapabilities.PadFlag.parksScrollTaps
        let capabilities = RawTouchCapabilities(
            reportBytes: featureReportBytes(
                protocolVersion: 5, padsPresent: 0x01,
                capabilityBits: RawTouchCapabilities.Capability.hostLease | RawTouchCapabilities.Capability.tapConfirm,
                slots: [FeatureReportSlot(countsPerMM: 24, flags: flags, xMax: 1023, yMax: 1023, maxContacts: 5)]))!
        var configuration = RawTouchConfiguration()
        configuration.devices = ["k": .init(pads: ["0": .init(gestures: .init(smartZoom: true))])]
        let poster = RecordingGesturePoster()
        let log = CaptureReplay.run(
            scans: try Self.scans("two-taps"), pacing: .unpaced, configuration: configuration,
            capabilities: capabilities, deviceKey: "k", gesturePoster: poster)
        let confirms = log.filter { $0.contains("tapConfirm") }.count
        print("two-taps: \(poster.posted.filter { $0 == .smartZoom }.count) smart zooms, \(confirms) tap confirms")
        XCTAssertEqual(poster.posted.filter { $0 == .smartZoom }.count, 6)
    }
}
