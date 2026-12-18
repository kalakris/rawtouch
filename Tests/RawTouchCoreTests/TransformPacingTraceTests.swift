// MIT License
// Copyright (c) 2026 RawTouch contributors

import Foundation
import RawTouchTestSupport
import XCTest

@testable import RawTouchCore

/// How transforms are paced and how their streams begin, on the recorded
/// TPS43 transforms and on synthetic ones.
final class TransformPacingTraceTests: XCTestCase {
    /// One posted zoom or rotate event from a replay log.
    struct Step {
        var time: TimeInterval
        var zoom: Bool
        var phase: Int
        var value: Double
    }

    static func steps(_ log: [String]) -> [Step] {
        log.compactMap { line in
            let fields = line.split(separator: " ")
            guard fields.count > 3, fields[1] == "gesture", let time = Double(fields[0]) else {
                return nil
            }
            let zoom = line.contains(" hid=8 ")
            guard zoom || line.contains(" hid=5 ") else {
                return nil
            }
            func value(_ key: String) -> Double? {
                fields.first { $0.hasPrefix(key + "=") }.flatMap { Double($0.dropFirst(key.count + 1)) }
            }
            return Step(
                time: time, zoom: zoom, phase: Int(value("phase") ?? 0),
                value: value(zoom ? "zoom" : "rotation") ?? 0)
        }
    }

    static func replay(_ name: String, pacing: CaptureReplay.Pacing) throws -> (log: [String], scans: [RawTouchScan]) {
        let capabilities = RawTouchCapabilities(
            reportBytes: featureReportBytes(
                protocolVersion: 5, padsPresent: 0x01,
                slots: [FeatureReportSlot(countsPerMM: 24, flags: 0, xMax: 1023, yMax: 1023, maxContacts: 5)]))!
        var configuration = RawTouchConfiguration()
        configuration.devices = ["k": .init(pads: ["0": .init(gestures: .init(zoom: true, rotate: true))])]
        let scans = try TPS43TraceTests.scans(name)
        let log = CaptureReplay.run(
            scans: scans, pacing: pacing, configuration: configuration, capabilities: capabilities, deviceKey: "k",
            logsGestures: true, exactTickGrid: true)
        return (log, scans)
    }

    /// Paced, every display tick of a moving transform posts a step: the
    /// ticks of an open transform during steady motion (scans arriving no
    /// more than 20 ms apart; the pad reports only while something moves).
    func testEveryTickOfAMovingTransformPostsAStep() throws {
        let (log, scans) = try Self.replay("two-transform", pacing: .paced)
        let steps = Self.steps(log)
        let scanTimes = scans.filter(\.touched).map(\.timestamp)
        // Open spans: from the first began to the ended, per transform.
        var spans: [(TimeInterval, TimeInterval)] = []
        var openedAt: TimeInterval?
        for step in steps {
            if step.phase == 1, openedAt == nil {
                openedAt = step.time
            }
            if step.phase == 4, let start = openedAt {
                spans.append((start, step.time))
                openedAt = nil
            }
        }
        let stepTimes = Set(steps.filter { $0.phase != 4 }.map { Int(($0.time * 1e6).rounded()) })
        var steady = 0
        var posted = 0
        var scanIndex = 0
        for (start, end) in spans {
            var k = ((start - CaptureReplay.displayPhase) / CaptureReplay.displayPeriod).rounded(.up)
            while true {
                let t = CaptureReplay.displayPhase + k * CaptureReplay.displayPeriod
                k += 1
                guard t < end - 0.020 else {
                    break
                }
                while scanIndex < scanTimes.count, scanTimes[scanIndex] <= t {
                    scanIndex += 1
                }
                // Steady motion: the last scan within 20 ms, after another
                // within 20 ms of it (the pad goes quiet while the fingers
                // are still, and resumes with a scan that may not move).
                guard scanIndex > 1, t - scanTimes[scanIndex - 1] <= 0.020,
                    scanTimes[scanIndex - 1] - scanTimes[scanIndex - 2] <= 0.020, t > start + 0.020
                else {
                    continue
                }
                steady += 1
                if stepTimes.contains(Int((t * 1e6).rounded())) {
                    posted += 1
                }
            }
        }
        let fraction = Double(posted) / Double(steady)
        print("two-transform paced: \(spans.count) transforms, \(posted) of \(steady) steady ticks posted a step")
        XCTAssertGreaterThan(steady, 500)
        XCTAssertGreaterThan(fraction, 0.98)
    }

    /// The resampler moves a transform by exactly its samples' total: what
    /// an extrapolation runs ahead is given back, and the flush lands on
    /// the newest sample.
    func testPacingKeepsTheTotal() {
        var resampler = TransformResampler()
        resampler.latency = 0.001
        var total = RawTouchTransformSample(spreadMM: 0, twistMM: 0, rotationDegrees: 0, timestamp: 0)
        var emitted: [RawTouchTransformSample] = []
        var tick = 0.003
        var t = 0.0
        for step in 0..<40 {
            // A pinch that accelerates then stops dead.
            let speed = step < 30 ? Double(step) * 0.02 : 0
            t += 0.013
            total = RawTouchTransformSample(
                spreadMM: total.spreadMM - speed, twistMM: total.twistMM + speed * 0.1,
                rotationDegrees: total.rotationDegrees + speed * 0.3, timestamp: t)
            resampler.ingest(total)
            while tick <= t + 0.013 {
                if let sample = resampler.tick(at: tick) {
                    emitted.append(sample)
                }
                tick += 1.0 / 120
            }
        }
        if let last = resampler.flush() {
            emitted.append(last)
        }
        XCTAssertEqual(emitted.last?.spreadMM ?? .nan, total.spreadMM, accuracy: 1e-12)
        XCTAssertEqual(emitted.last?.rotationDegrees ?? .nan, total.rotationDegrees, accuracy: 1e-12)
    }

    /// A pure pinch whose fingers shift a little as they lift posts no
    /// rotation: the twist never reaches the commit distance.
    func testAPurePinchWithATwistAtTheEndPostsNoRotation() {
        let switches = RawTouchGestureSwitches(zoom: true, rotate: true)
        let settings = GestureRecognizer.Settings(switches: switches, pad: .init())
        var recognizer = GestureRecognizer()
        var stepper: TransformStepper?
        var posted: [RawTouchTransformStep] = []
        func feed(_ outputs: [GestureRecognizer.Output]) {
            for output in outputs {
                switch output {
                case .transformBegan(let leader, let distance):
                    stepper = TransformStepper(
                        zoom: true, rotate: true, committedBy: leader, commitDistanceMM: distance)
                case .transform(let sample):
                    if let step = stepper?.step(to: sample) {
                        posted.append(step)
                    }
                case .transformEnded:
                    posted += stepper?.end() ?? []
                default:
                    break
                }
            }
        }
        var step = 0
        for s in 0..<20 {
            let d = s * 10
            feed(
                recognizer.take(
                    scan([(0, 900 - d, 500), (1, 1300 + d, 500)], at: 0.013 * Double(s)), settings: settings))
            step = s
        }
        // As the fingers lift they turn about a degree (12 counts across
        // 780): 0.3 mm of twist, short of the commit distance.
        for s in 1...3 {
            feed(
                recognizer.take(
                    scan([(0, 710, 500 - 2 * s), (1, 1490, 500 + 2 * s)], at: 0.013 * Double(step + s)),
                    settings: settings))
        }
        feed(recognizer.take(scan([], at: 1), settings: settings))
        XCTAssertTrue(posted.contains { if case .magnify = $0 { true } else { false } })
        XCTAssertFalse(posted.contains { if case .rotate = $0 { true } else { false } }, "\(posted)")
    }

    /// A pinch, then a real rotation: rotate begins once its own twist has
    /// reached the commit distance, later than magnify, and small — the
    /// steps before that were dropped, not saved up.
    func testRotationAfterAPinchBeginsLaterAndSmall() {
        var stepper = TransformStepper(zoom: true, rotate: true, committedBy: .zoom, commitDistanceMM: 1.5)
        var steps: [RawTouchTransformStep] = []
        var sample = RawTouchTransformSample(spreadMM: 0, twistMM: 0, rotationDegrees: 0, timestamp: 0)
        for _ in 0..<10 {
            sample.spreadMM += 0.5
            steps += [stepper.step(to: sample)].compactMap { $0 }
        }
        for _ in 0..<20 {
            sample.twistMM += 0.25
            sample.rotationDegrees += 1
            steps += [stepper.step(to: sample)].compactMap { $0 }
        }
        guard case .magnify(_, .began) = steps.first else {
            return XCTFail("magnify first: \(steps)")
        }
        let rotations = steps.compactMap { step -> (Double, RawTouchGesturePhase)? in
            if case .rotate(let degrees, let phase) = step {
                return (degrees, phase)
            }
            return nil
        }
        // Twist reaches 1.5 mm on its sixth step: the five before are dropped.
        XCTAssertEqual(rotations.count, 15)
        XCTAssertEqual(rotations.first?.1, .began)
        XCTAssertEqual(rotations.first?.0 ?? .nan, 1, accuracy: 1e-9, "one step's rotation, not six")
    }

    /// The recorded transforms: which streams each touch posts (paced).
    func testRecordedTransformsStreams() throws {
        let (log, _) = try Self.replay("two-transform", pacing: .paced)
        var touches: [(zoom: Bool, rotate: Bool)] = []
        var current: (zoom: Bool, rotate: Bool)?
        for line in log {
            if line.hasSuffix("activity idle") {
                if let current, current.zoom || current.rotate {
                    touches.append(current)
                }
                current = nil
            } else if line.contains(" activity touching") {
                current = current ?? (false, false)
            }
            if line.contains(" hid=8 "), line.contains(" phase=1 ") {
                current = (true, current?.rotate ?? false)
            }
            if line.contains(" hid=5 "), line.contains(" phase=1 ") {
                current = (current?.zoom ?? false, true)
            }
        }
        let both = touches.filter { $0.zoom && $0.rotate }.count
        let zoomOnly = touches.filter { $0.zoom && !$0.rotate }.count
        let rotateOnly = touches.filter { !$0.zoom && $0.rotate }.count
        print(
            "two-transform streams: \(touches.count) touches with a transform, \(both) both, \(zoomOnly) zoom only, \(rotateOnly) rotate only"
        )
        XCTAssertEqual(touches.count, 24)
    }
}
