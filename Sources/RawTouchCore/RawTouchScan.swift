// MIT License
// Copyright (c) 2026 RawTouch contributors

import Foundation

/// One finger on a pad in one scan: a stable id for as long as it stays
/// down, its raw position and its touch strength.
public struct RawTouchContact: Equatable {
    public var id: UInt8
    public var x: Int
    public var y: Int
    public var strength: Int

    public init(id: UInt8, x: Int, y: Int, strength: Int) {
        self.id = id
        self.x = x
        self.y = y
        self.strength = strength
    }
}

/// Everything a pad reported at one sample time: the fingers down (none
/// on the scan that ends a touch), the flags, and the stream bookkeeping.
/// The unit the pipeline works in: the device clock, the sequence check,
/// the stale-touch watchdog and the latency estimator take one scan at a
/// time, whatever number of fingers it carries.
///
/// A protocol-4 frame is a scan with one contact, or none on a release
/// (`init(frame:)`); a protocol-5 input report is a scan as it stands.
public struct RawTouchScan: Equatable {
    public var padID: UInt8
    /// The fingers down, in ascending id order.
    public var contacts: [RawTouchContact]
    /// The scan reached a listener chain marked as the host's (flags bit 1):
    /// gesture context.
    public var scrollMode: Bool
    /// Flags bit 2, as on `RawTouchFrame.leaseHeld`.
    public var leaseHeld: Bool
    public var splitLink: RawTouchSplitLink?
    /// The per-pad sequence counter, one per scan; nil on synthesized scans.
    public var seq: UInt8?
    /// The device sample time in 100 µs ticks; nil on synthesized scans.
    public var deviceTimestampTicks: UInt16?
    public var transport: RawTouchTransport = .unknown
    public var endpoint: RawTouchEndpointID = .default
    /// Host arrival time as parsed; the device-side sample time once the
    /// pipeline's per-source clock has rewritten it.
    public var timestamp: TimeInterval

    public init(
        padID: UInt8 = 0,
        contacts: [RawTouchContact],
        scrollMode: Bool,
        leaseHeld: Bool = true,
        splitLink: RawTouchSplitLink? = nil,
        seq: UInt8? = nil,
        deviceTimestampTicks: UInt16? = nil,
        transport: RawTouchTransport = .unknown,
        endpoint: RawTouchEndpointID = .default,
        timestamp: TimeInterval
    ) {
        self.padID = padID
        self.contacts = contacts.sorted { $0.id < $1.id }
        self.scrollMode = scrollMode
        self.leaseHeld = leaseHeld
        self.splitLink = splitLink
        self.seq = seq
        self.deviceTimestampTicks = deviceTimestampTicks
        self.transport = transport
        self.endpoint = endpoint
        self.timestamp = timestamp
    }

    /// A protocol-4 frame as a scan: its one contact while touched, none on
    /// the release.
    public init(frame: RawTouchFrame) {
        self.init(
            padID: frame.padID,
            contacts: frame.touched
                ? [RawTouchContact(id: frame.contactID, x: frame.x, y: frame.y, strength: frame.z)] : [],
            scrollMode: frame.scrollMode,
            leaseHeld: frame.leaseHeld,
            splitLink: frame.splitLink,
            seq: frame.seq,
            deviceTimestampTicks: frame.deviceTimestampTicks,
            transport: frame.transport,
            endpoint: frame.endpoint,
            timestamp: frame.timestamp
        )
    }

    /// At least one finger is down.
    public var touched: Bool {
        !contacts.isEmpty
    }

    /// The scan's source: the pad on the endpoint it arrived on.
    public var source: RawTouchSourceID {
        RawTouchSourceID(endpoint: endpoint, padID: padID)
    }

    /// A one-finger frame carrying this scan's flags and bookkeeping, at a
    /// given position and strength: what the scroll engine takes. A
    /// release (`touched` false) carries a zero position, as on the wire.
    func frame(touched: Bool, scrollMode: Bool, x: Int = 0, y: Int = 0, z: Int = 0) -> RawTouchFrame {
        RawTouchFrame(
            padID: padID,
            contactID: 0,
            x: touched ? x : 0,
            y: touched ? y : 0,
            z: touched ? z : 0,
            touched: touched,
            scrollMode: scrollMode,
            leaseHeld: leaseHeld,
            splitLink: splitLink,
            seq: seq,
            deviceTimestampTicks: deviceTimestampTicks,
            transport: transport,
            endpoint: endpoint,
            timestamp: timestamp
        )
    }
}
