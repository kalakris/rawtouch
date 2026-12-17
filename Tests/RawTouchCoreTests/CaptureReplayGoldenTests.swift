// MIT License
// Copyright (c) 2026 RawTouch contributors

import Foundation
import RawTouchCore
import RawTouchTestSupport
import XCTest

/// The single-contact regression gate: every recorded capture, replayed
/// through the real pipeline in both pacings, must post exactly the events
/// its golden file lists (`CaptureReplay`). Set `RAWTOUCH_WRITE_GOLDENS=1`
/// to rewrite the goldens instead — only for a change that is meant to
/// alter what a one-finger stream produces, and say so in the commit.
final class CaptureReplayGoldenTests: XCTestCase {
    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let captures = repository.appendingPathComponent("bench/captures")
    private static let goldens = captures.appendingPathComponent("goldens")

    private static var writing: Bool {
        ProcessInfo.processInfo.environment["RAWTOUCH_WRITE_GOLDENS"] == "1"
    }

    private static func captureFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: captures, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "csv" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Compares `lines` with the golden `name`, or writes it.
    private func check(
        _ lines: [String], golden name: String, detail: (Int) -> String = { _ in "" },
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let url = Self.goldens.appendingPathComponent(name)
        let text = lines.joined(separator: "\n") + "\n"
        if Self.writing {
            try FileManager.default.createDirectory(at: Self.goldens, withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let expected = try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let actual = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = zip(expected, actual).enumerated().first(where: { $0.element.0 != $0.element.1 }) else {
            XCTAssertEqual(actual.count, expected.count, "\(name): line count differs", file: file, line: line)
            return
        }
        XCTFail(
            "\(name): first difference at line \(first.offset + 1)\n  golden: \(first.element.0)\n  now:    \(first.element.1)\n"
                + detail(first.offset),
            file: file, line: line)
    }

    /// A replay's log cut into segments, each starting where the pipeline's
    /// activity changes (touching, coasting, idle), one golden line per segment: its time span, line
    /// count and digest. A difference names the gesture it is in; the
    /// failure message prints that segment as replayed now. Set
    /// `RAWTOUCH_DUMP_REPLAYS=<directory>` to also write the full logs.
    static func segmentLines(_ log: [String]) -> (golden: [String], segments: [[String]]) {
        var segments: [[String]] = []
        for line in log {
            if segments.isEmpty || line.contains(" activity ") {
                segments.append([])
            }
            segments[segments.count - 1].append(line)
        }
        let golden = segments.map { segment in
            let span = "\(segment.first!.prefix { $0 != " " })-\(segment.last!.prefix { $0 != " " })"
            return "\(span) \(segment.count) lines \(fnv1a(segment.joined(separator: "\n")))"
        }
        return (golden, segments)
    }

    func testCaptureReplaysMatchTheirGoldens() throws {
        let files = try Self.captureFiles()
        XCTAssertFalse(files.isEmpty)
        let dump = ProcessInfo.processInfo.environment["RAWTOUCH_DUMP_REPLAYS"]
        for url in files {
            let scans = try CaptureReplay.loadScans(path: url.path)
            for pacing in CaptureReplay.Pacing.allCases {
                let log = CaptureReplay.run(scans: scans, pacing: pacing)
                let name = url.deletingPathExtension().lastPathComponent + ".\(pacing.rawValue)"
                if let dump {
                    try (log.joined(separator: "\n") + "\n").write(
                        toFile: (dump as NSString).appendingPathComponent(name + ".log"), atomically: true,
                        encoding: .utf8)
                }
                let (golden, segments) = Self.segmentLines(log)
                try check(golden, golden: name + ".txt") { index in
                    index < segments.count ? segments[index].joined(separator: "\n") : "(no such segment now)"
                }
            }
        }
    }

    /// What the captures never do, built by hand on the same 10 ms cadence:
    /// taps (confirmed), a quick re-touch catching a coast, a context loss
    /// and its return mid-touch, a stream that goes silent mid-touch (the
    /// watchdog), a lease lapse, and a pointer touch on one pad while the
    /// other coasts.
    static func scenarioFrames() -> [RawTouchFrame] {
        var frames: [RawTouchFrame] = []
        var t = 10.0
        var seq: [UInt8: UInt8] = [0: 0, 1: 0]
        func emit(pad: UInt8 = 1, x: Int = 1000, y: Int = 700, z: Int = 40, flags: UInt8, advance: Bool = true) {
            let s = seq[pad]!
            seq[pad] = s &+ 1
            var frame = RawTouchFrame(
                padID: pad, x: flags & 1 != 0 ? x : 0, y: flags & 1 != 0 ? y : 0, z: flags & 1 != 0 ? z : 0,
                touched: flags & 1 != 0, scrollMode: flags & 2 != 0, leaseHeld: flags & 4 != 0,
                seq: s, deviceTimestampTicks: deviceTicks(at: t), timestamp: t + 0.002)
            frame.splitLink = pad == 1 ? .wired : nil
            frames.append(frame)
            if advance {
                t += 0.010
            }
        }
        func drag(pad: UInt8 = 1, from x0: Int, step: Int, frames count: Int, flags: UInt8 = 7) -> Int {
            var x = x0
            for _ in 0..<count {
                emit(pad: pad, x: x, flags: flags)
                x += step
            }
            return x
        }
        // Taps: still and short, then nudged.
        for nudge in [0, 3] {
            for i in 0..<6 { emit(x: 1000 + (i == 3 ? nudge : 0), flags: 7) }
            emit(flags: 6)
            t += 0.4
        }
        // A flick, and a re-touch 40 ms after the lift that catches it.
        var x = drag(from: 900, step: 30, frames: 12)
        emit(flags: 6)
        t += 0.03
        x = drag(from: x, step: -2, frames: 4)
        emit(flags: 6)
        t += 1.0
        // Context lost mid-drag and back, then a flick.
        x = drag(from: 1000, step: 8, frames: 8)
        x = drag(from: x, step: 8, frames: 6, flags: 5)
        x = drag(from: x, step: 25, frames: 10)
        emit(flags: 6)
        t += 1.5
        // Silence mid-touch: the watchdog ends it; a fresh touch later.
        x = drag(from: 1000, step: 10, frames: 10)
        t += 0.4
        x = drag(from: 1100, step: 10, frames: 10)
        emit(flags: 6)
        t += 1.0
        // A lease lapse mid-touch: one trailing release without the lease
        // bit, then the firmware's own frames are not seen.
        x = drag(from: 1000, step: 15, frames: 10)
        emit(flags: 2)
        t += 1.0
        // A flick on pad 1, and a pointer-context touch on pad 0 while it
        // coasts; then a tap on pad 0 in scroll context during the coast.
        x = drag(from: 900, step: 35, frames: 10)
        emit(flags: 6)
        for i in 0..<8 { emit(pad: 0, x: 500 + 5 * i, flags: 5) }
        emit(pad: 0, flags: 4)
        t += 0.05
        for _ in 0..<5 { emit(pad: 0, x: 600, flags: 7) }
        emit(pad: 0, flags: 6)
        t += 2.0
        // A slow drag that never moves a whole point: ends as cancelled.
        for _ in 0..<20 { emit(x: 1000, flags: 7) }
        emit(flags: 6)
        _ = x
        return frames
    }

    func testScenarioReplaysMatchTheirGoldens() throws {
        let scans = Self.scenarioFrames().map(RawTouchScan.init(frame:))
        for pacing in CaptureReplay.Pacing.allCases {
            let log = CaptureReplay.run(scans: scans, pacing: pacing)
            XCTAssertTrue(log.contains { $0.contains("tapConfirm") }, "the scenarios confirm a tap")
            let (golden, segments) = Self.segmentLines(log)
            if let dump = ProcessInfo.processInfo.environment["RAWTOUCH_DUMP_REPLAYS"] {
                try (log.joined(separator: "\n") + "\n").write(
                    toFile: (dump as NSString).appendingPathComponent("scenarios.\(pacing.rawValue).log"),
                    atomically: true, encoding: .utf8)
            }
            try check(golden, golden: "scenarios.\(pacing.rawValue).txt") { index in
                index < segments.count ? segments[index].joined(separator: "\n") : "(no such segment now)"
            }
        }
    }

    /// The replay itself is deterministic: two runs, the same lines.
    func testReplayIsDeterministic() throws {
        let url = try XCTUnwrap(Self.captureFiles().first)
        let scans = try CaptureReplay.loadScans(path: url.path)
        XCTAssertEqual(
            CaptureReplay.run(scans: scans, pacing: .paced),
            CaptureReplay.run(scans: scans, pacing: .paced))
    }

    /// The gate can fail: one row's position moved by one count changes the
    /// output.
    func testAPerturbedRowChangesTheOutput() throws {
        let url = Self.captures.appendingPathComponent("usb-host_wired-split.csv")
        var scans = try CaptureReplay.loadScans(path: url.path)
        let original = CaptureReplay.run(scans: scans, pacing: .paced)
        let index = try XCTUnwrap(scans.indices.first { scans[$0].touched && scans[$0].scrollMode && $0 > 200 })
        scans[index].contacts[0].x += 1
        XCTAssertNotEqual(CaptureReplay.run(scans: scans, pacing: .paced), original)
    }

    /// `CaptureTrace`, which the offline bench's replays and the latency
    /// estimator's tests load, reads every capture exactly as before.
    func testCaptureTraceLoadsMatchTheirGolden() throws {
        var lines: [String] = []
        for url in try Self.captureFiles() {
            for pad in try CaptureTrace.pads(inFile: url.path) {
                guard let trace = try? CaptureTrace.load(path: url.path, pad: pad) else {
                    lines.append("\(url.lastPathComponent) pad \(pad): no run")
                    continue
                }
                for (index, run) in trace.runs.enumerated() {
                    let fields = run.frames.map {
                        "\($0.deviceTime),\($0.lateness),\($0.x),\($0.y),\($0.z)"
                    }
                    lines.append(
                        "\(url.lastPathComponent) pad \(pad) run \(index): \(run.frames.count) frames, "
                            + "span \(run.span), digest \(Self.fnv1a(fields.joined(separator: ";")))")
                }
            }
        }
        try check(lines, golden: "capture-trace.txt")
    }

    static func fnv1a(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }
}
