// MIT License
// Copyright (c) 2026 RawTouch contributors

import RawTouchCore
import RawTouchTestSupport
import XCTest

/// A protocol-5 input-report body: pad, flags, seq, timestamp LE, the
/// contacts mask, then `slots` slots of x LE, y LE, strength.
func v5ScanBytes(
    pad: UInt8 = 0,
    flags: UInt8 = 0b110,
    seq: UInt8 = 9,
    timestampTicks: UInt16 = 0x1234,
    slots: Int,
    contacts: [(id: Int, x: UInt16, y: UInt16, strength: UInt8)]
) -> [UInt8] {
    var mask: UInt8 = 0
    var body = [UInt8](repeating: 0, count: 6 + 5 * slots)
    body[0] = pad
    body[1] = flags
    body[2] = seq
    body[3] = UInt8(timestampTicks & 0xFF)
    body[4] = UInt8(timestampTicks >> 8)
    for contact in contacts {
        mask |= 1 << contact.id
        let base = 6 + 5 * contact.id
        body[base] = UInt8(contact.x & 0xFF)
        body[base + 1] = UInt8(contact.x >> 8)
        body[base + 2] = UInt8(contact.y & 0xFF)
        body[base + 3] = UInt8(contact.y >> 8)
        body[base + 4] = contact.strength
    }
    body[5] = mask
    return body
}

final class RawTouchInputReportTests: XCTestCase {
    private func scan(_ bytes: [UInt8]) -> RawTouchScan? {
        guard case .scan(let scan) = RawTouchInputReport.parse(bytes: bytes, protocolVersion: 5, timestamp: 3) else {
            return nil
        }
        return scan
    }

    func testProtocol5ScanInBothFramings() throws {
        let body = v5ScanBytes(
            pad: 1, flags: 0b11110, slots: 5,
            contacts: [(0, 1000, 500, 40), (3, 1300, 700, 55)])
        XCTAssertEqual(body.count, 31)
        for buffer in [body, [UInt8(0x04)] + body] {
            let scan = try XCTUnwrap(self.scan(buffer))
            XCTAssertEqual(scan.padID, 1)
            XCTAssertEqual(
                scan.contacts,
                [
                    RawTouchContact(id: 0, x: 1000, y: 500, strength: 40),
                    RawTouchContact(id: 3, x: 1300, y: 700, strength: 55),
                ])
            XCTAssertTrue(scan.scrollMode)
            XCTAssertTrue(scan.leaseHeld)
            XCTAssertEqual(scan.splitLink, .wireless)
            XCTAssertEqual(scan.seq, 9)
            XCTAssertEqual(scan.deviceTimestampTicks, 0x1234)
            XCTAssertEqual(scan.timestamp, 3)
        }
    }

    /// The one-finger build: 11 bytes, the same size as a protocol-4 frame,
    /// read as a scan by a protocol-5 device and as a frame by a
    /// protocol-4 one.
    func testOneSlotBodyIsElevenBytes() throws {
        let body = v5ScanBytes(slots: 1, contacts: [(0, 900, 400, 30)])
        XCTAssertEqual(body.count, 11)
        XCTAssertEqual(scan(body)?.contacts.count, 1)
        guard case .frame = RawTouchInputReport.parse(bytes: body, protocolVersion: 4, timestamp: 0) else {
            return XCTFail("a protocol-4 device's report is a frame")
        }
    }

    /// Bit 0 means nothing in protocol 5: the mask decides. An empty mask
    /// is the release, whatever bit 0 says.
    func testTouchedFlagIsIgnoredAndAnEmptyMaskIsTheRelease() {
        let release = v5ScanBytes(flags: 0b111, slots: 2, contacts: [])
        XCTAssertEqual(scan(release)?.touched, false)
        let down = v5ScanBytes(flags: 0b110, slots: 2, contacts: [(1, 5, 6, 7)])
        XCTAssertEqual(scan(down)?.contacts.map(\.id), [1])
    }

    func testMalformedScansAreRejected() {
        // A mask bit beyond the slots the body carries.
        var body = v5ScanBytes(slots: 2, contacts: [])
        body[5] = 0b100
        XCTAssertNil(scan(body))
        // Lengths that are neither 6 + 5K nor one more than that, or too short.
        XCTAssertNil(scan(Array(repeating: 0, count: 10)))
        XCTAssertNil(scan(Array(repeating: 0, count: 13)))
        XCTAssertNil(scan([0x04] + Array(repeating: 0, count: 12)))
        // A prefixed length whose first byte is not the report ID.
        XCTAssertNil(scan([0x05] + v5ScanBytes(slots: 1, contacts: [])))
    }

    func testOtherVersionsParseNothing() {
        let body = v5ScanBytes(slots: 1, contacts: [(0, 1, 2, 3)])
        for version in [3, 6] {
            XCTAssertNil(RawTouchInputReport.parse(bytes: body, protocolVersion: version, timestamp: 0))
        }
    }

    /// Protocol 4 through the same entry point: bare and prefixed.
    func testProtocol4FramesInBothFramings() {
        let body = v3FrameBytes(pad: 1, x: 1234, flags: 0b111, seq: 5)
        for buffer in [body, [UInt8(0x04)] + body] {
            guard case .frame(let frame) = RawTouchInputReport.parse(bytes: buffer, protocolVersion: 4, timestamp: 0)
            else {
                return XCTFail("protocol 4 is a frame")
            }
            XCTAssertEqual(frame.padID, 1)
            XCTAssertEqual(frame.x, 1234)
            XCTAssertEqual(frame.seq, 5)
        }
    }

    /// A protocol-5 scan of two fingers reaches the engine through the
    /// pipeline like any scan.
    func testAProtocol5StreamScrolls() throws {
        let harness = PipelineHarness(resampling: false)
        for step in 0..<6 {
            let bytes = v5ScanBytes(
                seq: UInt8(step), timestampTicks: UInt16(step * 100), slots: 2,
                contacts: [(0, UInt16(1000 + 20 * step), 500, 40), (1, UInt16(1200 + 20 * step), 520, 40)])
            guard
                case .scan(let scan) = RawTouchInputReport.parse(
                    bytes: bytes, protocolVersion: 5, timestamp: Double(step) * 0.01)
            else {
                return XCTFail("parses")
            }
            harness.pipeline.handle(wireScan: scan)
        }
        let total = harness.captured.phases.map(\.deltaY).reduce(0, +)
        XCTAssertEqual(abs(total), 5 * 20 * 0.25, accuracy: 1e-6)
    }
}
