// MIT License
// Copyright (c) 2026 RawTouch contributors

import Foundation

/// Turns one source's scans into one gesture per phase (a stretch of the
/// touch with the same number of fingers down), and that gesture into what
/// its poster takes. One per source, fed after the per-source bookkeeping.
///
/// Scroll is fed to the scroll engine as a synthetic one-finger track: the
/// position is the phase's start plus the running sum of the fingers' mean
/// movement, the strength the fingers' mean strength. With one finger the
/// track is the finger itself, so a single-contact pad scrolls exactly as
/// the engine always has.
struct GestureRecognizer {
    /// The gestures a phase can become.
    enum Gesture: Equatable {
        case scroll
    }

    /// Fingers down in the current phase.
    private(set) var fingers = 0
    /// The gesture this phase committed to, if it has.
    private(set) var gesture: Gesture?
    /// The fingers' summed mean movement since the phase began, raw counts.
    private var translate = (x: 0.0, y: 0.0)
    /// The scroll track's position at `translate` zero: chosen at commit so
    /// the track starts where the fingers' mean position is.
    private var trackOrigin = (x: 0.0, y: 0.0)
    /// The previous scan's contacts, by id: what this scan's movement is
    /// measured against.
    private var previous: [UInt8: RawTouchContact] = [:]

    /// Takes one scan (on the source's device timeline) and returns the
    /// frames for the scroll engine, in order.
    mutating func take(_ scan: RawTouchScan) -> [RawTouchFrame] {
        let n = scan.contacts.count
        var out: [RawTouchFrame] = []
        defer { previous = Dictionary(uniqueKeysWithValues: scan.contacts.map { ($0.id, $0) }) }

        if n < fingers, gesture == .scroll {
            // A finger lifted (all of them, at a release): a lift-off.
            out.append(scan.frame(touched: false, scrollMode: scan.scrollMode))
        }
        if n != fingers {
            fingers = n
            gesture = nil
            translate = (0, 0)
        }
        guard n > 0 else {
            return out
        }
        guard scan.scrollMode else {
            // Context lost with the same fingers down: the gesture ends
            // without momentum (the engine's touched-but-not-scroll path).
            if gesture == .scroll {
                let position = meanPosition(scan)
                out.append(
                    scan.frame(
                        touched: true, scrollMode: false, x: Int(position.x.rounded()), y: Int(position.y.rounded()),
                        z: meanStrength(scan)))
                gesture = nil
            }
            return out
        }

        accumulate(scan)
        if gesture == nil {
            // Scroll is the only candidate, so it commits at once.
            let position = meanPosition(scan)
            trackOrigin = (position.x - translate.x, position.y - translate.y)
            gesture = .scroll
        }
        out.append(
            scan.frame(
                touched: true, scrollMode: true,
                x: Int((trackOrigin.x + translate.x).rounded()), y: Int((trackOrigin.y + translate.y).rounded()),
                z: meanStrength(scan)))
        return out
    }

    /// Adds the mean movement of the fingers present in this scan and the
    /// previous one.
    private mutating func accumulate(_ scan: RawTouchScan) {
        var sum = (x: 0.0, y: 0.0)
        var count = 0
        for contact in scan.contacts {
            guard let before = previous[contact.id] else {
                continue
            }
            sum.x += Double(contact.x - before.x)
            sum.y += Double(contact.y - before.y)
            count += 1
        }
        guard count > 0 else {
            return
        }
        translate.x += sum.x / Double(count)
        translate.y += sum.y / Double(count)
    }

    private func meanPosition(_ scan: RawTouchScan) -> (x: Double, y: Double) {
        let n = Double(scan.contacts.count)
        return (
            scan.contacts.reduce(0.0) { $0 + Double($1.x) } / n,
            scan.contacts.reduce(0.0) { $0 + Double($1.y) } / n
        )
    }

    private func meanStrength(_ scan: RawTouchScan) -> Int {
        Int((Double(scan.contacts.reduce(0) { $0 + $1.strength }) / Double(scan.contacts.count)).rounded())
    }
}
