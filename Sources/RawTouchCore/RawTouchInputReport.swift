// MIT License
// Copyright (c) 2026 RawTouch contributors

import Foundation

/// One touch input report (report ID `RawTouchFrame.reportID`), parsed by
/// the layout of the protocol version the device's feature report
/// declared: a protocol-4 frame (one contact) or a protocol-5 scan (every
/// finger down on the pad at one sample time).
///
/// Protocol 5's body is pad_id, flags, seq, the 100 µs timestamp (uint16
/// little-endian), a contacts bitmask (bit i set: contact i is down), then
/// K slots of x (uint16 LE), y (uint16 LE) and strength — slot i is contact
/// i, zero when it is not down — so the body is 6 + 5K bytes, K being the
/// most contacts any pad of the build reports. Flags keep their protocol-4
/// meaning except bit 0 (`touched`), which protocol 5 does not use: the
/// mask says who is down, and an empty mask is the release.
public enum RawTouchInputReport: Equatable {
    case frame(RawTouchFrame)
    case scan(RawTouchScan)

    /// Bytes before protocol 5's first slot.
    public static let scanHeaderLength = 6
    /// One protocol-5 contact slot: x, y, strength.
    public static let scanSlotLength = 5
    /// The mask is one byte, so no body carries more slots than this.
    public static let maximumScanSlots = 8

    /// The body length of a protocol-5 report with `slots` contact slots.
    public static func scanPayloadLength(slots: Int) -> Int {
        scanHeaderLength + scanSlotLength * slots
    }

    /// Parses a report buffer as the transport delivered it, bare or
    /// report-ID-prefixed, for a device speaking `protocolVersion`. Nil for
    /// a buffer that is not a valid report of that version, and for any
    /// version other than 4 or 5.
    public static func parse(
        buffer: UnsafeRawBufferPointer,
        protocolVersion: Int,
        timestamp: TimeInterval
    ) -> RawTouchInputReport? {
        let reportID = UInt8(RawTouchFrame.reportID)
        let firstByte = buffer.first
        switch protocolVersion {
        case 4:
            guard
                let offset = ReportFraming.payloadOffset(
                    bufferLength: buffer.count, firstByte: firstByte, reportID: reportID,
                    payloadLength: RawTouchFrame.payloadLength),
                let frame = RawTouchFrame(reportBytes: buffer, offset: offset, timestamp: timestamp)
            else {
                return nil
            }
            return .frame(frame)
        case 5:
            guard let offset = scanPayloadOffset(bufferLength: buffer.count, firstByte: firstByte, reportID: reportID)
            else {
                return nil
            }
            return RawTouchScan(protocol5Bytes: buffer, offset: offset, timestamp: timestamp).map { .scan($0) }
        default:
            return nil
        }
    }

    /// Array convenience over `parse(buffer:...)`, for tests and fixtures.
    public static func parse(bytes: [UInt8], protocolVersion: Int, timestamp: TimeInterval) -> RawTouchInputReport? {
        bytes.withUnsafeBytes { parse(buffer: $0, protocolVersion: protocolVersion, timestamp: timestamp) }
    }

    /// Where a protocol-5 body starts: the body is 6 + 5K bytes, so a bare
    /// one has a length of 6 plus a multiple of 5 and a prefixed one a
    /// length one more — no length is both, so the framing is never a
    /// guess. Nil for a length that is neither, or too short for one slot.
    static func scanPayloadOffset(bufferLength: Int, firstByte: UInt8?, reportID: UInt8) -> Int? {
        let shortest = scanPayloadLength(slots: 1)
        if bufferLength >= shortest, (bufferLength - scanHeaderLength) % scanSlotLength == 0 {
            return 0
        }
        if firstByte == reportID, bufferLength - 1 >= shortest,
            (bufferLength - 1 - scanHeaderLength) % scanSlotLength == 0
        {
            return 1
        }
        return nil
    }

    /// The report's pad and whether anyone is touching it, whichever
    /// version it is.
    public var padID: UInt8 {
        switch self {
        case .frame(let frame): frame.padID
        case .scan(let scan): scan.padID
        }
    }

    public var touched: Bool {
        switch self {
        case .frame(let frame): frame.touched
        case .scan(let scan): scan.touched
        }
    }
}

extension RawTouchScan {
    /// Parses a protocol-5 body starting at `offset`, whose slot count is
    /// what its length carries. Nil when a mask bit names a slot the body
    /// does not carry.
    init?(protocol5Bytes bytes: UnsafeRawBufferPointer, offset: Int, timestamp: TimeInterval) {
        let length = bytes.count - offset
        let slots = min(
            (length - RawTouchInputReport.scanHeaderLength) / RawTouchInputReport.scanSlotLength,
            RawTouchInputReport.maximumScanSlots)
        guard slots >= 1 else {
            return nil
        }
        func byte(_ index: Int) -> UInt8 {
            bytes[offset + index]
        }
        func uint16(_ index: Int) -> Int {
            Int(byte(index)) | (Int(byte(index + 1)) << 8)
        }
        let flags = byte(1)
        let mask = byte(5)
        guard Int(mask) >> slots == 0 else {
            return nil
        }
        var contacts: [RawTouchContact] = []
        for slot in 0..<slots where mask & (1 << slot) != 0 {
            let base = RawTouchInputReport.scanHeaderLength + RawTouchInputReport.scanSlotLength * slot
            contacts.append(
                RawTouchContact(id: UInt8(slot), x: uint16(base), y: uint16(base + 2), strength: Int(byte(base + 4))))
        }
        self.init(
            padID: byte(0),
            contacts: contacts,
            scrollMode: flags & RawTouchFrame.Flag.scrollMode != 0,
            leaseHeld: flags & RawTouchFrame.Flag.leaseHeld != 0,
            splitLink: RawTouchSplitLink(flags: flags),
            seq: byte(2),
            deviceTimestampTicks: UInt16(byte(3)) | (UInt16(byte(4)) << 8),
            timestamp: timestamp
        )
    }
}
