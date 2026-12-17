// MIT License
// Copyright (c) 2026 RawTouch contributors

import RawTouchCore
import RawTouchTestSupport
import XCTest

/// Capture CSVs with a row per contact: rows of one pad sharing a sequence
/// number and device timestamp are one scan.
final class CaptureRowsTests: XCTestCase {
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("bench/captures/synthetic/two-finger-lift.csv")
        .path

    func testRowsSharingSeqAndTimestampAreOneScan() throws {
        let scans = try CaptureReplay.loadScans(path: Self.fixture)
        XCTAssertEqual(scans.map(\.contacts.count), [2, 2, 2, 2, 2, 2, 1, 1, 0])
        XCTAssertEqual(scans.map(\.seq), (0..<9).map { UInt8($0) })
        XCTAssertEqual(scans[1].contacts.map(\.id), [0, 1])
        XCTAssertEqual(scans[1].contacts.map(\.x), [1020, 1220])
        XCTAssertEqual(scans[1].deviceTimestampTicks, 1100)
        XCTAssertEqual(scans[1].timestamp - scans[0].timestamp, 0.010, accuracy: 1e-9)
        XCTAssertTrue(scans[0].scrollMode && scans[0].leaseHeld)
        // The row with bit 0 clear is contact 1's release: it is not down.
        XCTAssertEqual(scans[6].contacts.map(\.id), [0])
        XCTAssertFalse(scans[8].touched)
    }

    /// The bench's loader takes each scan as one delivery, at its contacts'
    /// mean position.
    func testCaptureTraceReadsOneFramePerScan() throws {
        let trace = try CaptureTrace.load(path: Self.fixture, pad: 0, minimumRun: 1)
        XCTAssertEqual(trace.runs.count, 1)
        XCTAssertEqual(trace.runs[0].frames.count, 8)
        XCTAssertEqual(trace.runs[0].frames.map(\.x), [1100, 1120, 1140, 1160, 1180, 1200, 1120, 1140])
        XCTAssertEqual(trace.runs[0].frames[1].deviceTime, 0.010, accuracy: 1e-9)
    }

    /// The scans replay through the pipeline: a two-finger scroll that ends
    /// as a lift.
    func testAMultiContactCaptureReplays() throws {
        let log = CaptureReplay.run(scans: try CaptureReplay.loadScans(path: Self.fixture), pacing: .unpaced)
        XCTAssertTrue(log.contains { $0.contains("scroll ") && $0.contains("phase=1 ") })
        XCTAssertTrue(log.contains { $0.hasSuffix("activity idle") })
    }
}
