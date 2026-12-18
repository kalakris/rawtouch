// MIT License
// Copyright (c) 2026 RawTouch contributors

import Foundation

/// The gestures one pad makes, resolved from its configuration
/// (`RawTouchConfiguration.resolvedGestures`).
public struct RawTouchGestureSwitches: Equatable {
    public var scroll: Bool
    public var zoom: Bool
    public var rotate: Bool
    public var smartZoom: Bool
    /// The finger count whose swipe goes back or forward a page; nil: off.
    public var pageSwipeFingers: Int?

    public init(
        scroll: Bool = true, zoom: Bool = false, rotate: Bool = false, smartZoom: Bool = false,
        pageSwipeFingers: Int? = nil
    ) {
        self.scroll = scroll
        self.zoom = zoom
        self.rotate = rotate
        self.smartZoom = smartZoom
        self.pageSwipeFingers = pageSwipeFingers
    }
}

/// The numbers the multi-finger rules run on. Every one of them is to be
/// set from recorded traces; until then they are provisional.
public enum RawTouchGestureTuning {
    /// After a finger lifts, the fingers still down are ignored this long
    /// before they act as the lower finger count. Has to exceed how far
    /// apart fingers naturally lift.
    public static let settleTime: TimeInterval = 0.100
    /// How far, in millimetres on the pad, a phase's leading quantity has
    /// to grow before it commits to a gesture, per finger count. Zero when
    /// scroll is the only candidate (`GestureRecognizer.commitDistance`).
    public static let commitDistanceMM: [Int: Double] = [1: 1.5, 2: 1.5, 3: 3.0, 4: 3.0, 5: 3.0]
    /// A host-posted tap (smart zoom): no longer than this from the first
    /// finger landing to the last lifting...
    public static let tapMaximumDuration: TimeInterval = 0.180
    /// ...and no finger further than this from where it landed.
    /// Recorded two-finger taps on a TPS43 travel up to about 1.0 mm.
    public static let tapMaximumTravelMM = 1.5
    /// A two-finger tap followed by the next touch landing on the same pad
    /// within this long (release to landing) may be a double tap; the first
    /// tap's confirm is held this long when smart zoom is on. Recorded
    /// double taps land their second tap 94–119 ms after the first lifts.
    public static let doubleTapWindow: TimeInterval = 0.200
    /// Magnification per millimetre of change in the fingers' separation.
    /// A full pinch on an Apple trackpad sums to about -1.1.
    public static let magnificationPerMM = 0.03
}

/// A swipe's direction: the way the fingers moved, on the pad as mounted
/// (after its orientation), with y growing toward the user.
public enum RawTouchSwipeDirection: Equatable {
    case left
    case right
    case up
    case down
}

/// A transform phase so far, summed since it committed: what the
/// transform stepper turns into zoom and rotate steps.
public struct RawTouchTransformSample: Equatable {
    /// Change in the fingers' separation, mm.
    public var spreadMM: Double
    /// Their turn about the centre as arc length at their separation, mm,
    /// counterclockwise positive.
    public var twistMM: Double
    /// Their turn about the centre, degrees, counterclockwise positive.
    public var rotationDegrees: Double
    public var timestamp: TimeInterval

    public init(spreadMM: Double, twistMM: Double, rotationDegrees: Double, timestamp: TimeInterval) {
        self.spreadMM = spreadMM
        self.twistMM = twistMM
        self.rotationDegrees = rotationDegrees
        self.timestamp = timestamp
    }
}

/// Turns one source's scans into one gesture per phase (a stretch of the
/// touch with the same number of fingers down). One per source, fed after
/// the per-source bookkeeping.
///
/// Per scan, in this order:
///
/// 1. **The finger count.** Fewer fingers than the phase had: the gesture
///    finishes as a lift-off (a scroll may coast) and the fingers still
///    down are ignored for `RawTouchGestureTuning.settleTime`. More: the
///    gesture is cancelled, without momentum. Either way a new phase
///    begins, with nothing committed. The count comes before the context
///    check, so one finger of two lifting off a scroll is a lift-off even
///    though the finger left behind is in pointer context.
/// 2. **The settle time**, then **the context**: a scan without the
///    gesture-context flag cancels the phase's gesture, as a scroll layer
///    released mid-touch always has.
/// 3. **One decision per phase.** The phase's candidates (`candidates`)
///    each have a quantity, accumulated over the fingers present in
///    consecutive scans; the largest commits once it reaches the commit
///    distance, and the phase stays that gesture until its finger count
///    changes. A phase with scroll as its only candidate commits at once.
///
/// Scroll is fed to the scroll engine as a synthetic one-finger track: the
/// position is where the fingers' mean was when the phase's scroll opened,
/// moved by the running sum of their mean movement; the strength is their
/// mean strength. With one finger the track is the finger, so a
/// single-contact pad scrolls exactly as the engine always has. Where
/// scroll is a candidate the track opens at the phase's first scan, so the
/// engine's touch-down (and the poster's `mayBegin`) goes out as the
/// fingers land; if the phase becomes something else, the open scroll is
/// cancelled.
struct GestureRecognizer {
    /// What a pad's recognizer needs from its configuration and geometry.
    struct Settings: Equatable {
        var switches = RawTouchGestureSwitches()
        var countsPerMM = RawTouchCapabilities.Pad.fallbackCountsPerMM
        /// How many mirror operations (axis swap, each inversion) the pad's
        /// orientation applies: an odd count reverses a turn's sense.
        var mirrored = false
        var rotate90 = false
        var invertX = false
        var invertY = false

        init(switches: RawTouchGestureSwitches = .init(), pad: RawTouchCapabilities.Pad = .init()) {
            self.switches = switches
            countsPerMM = pad.effectiveCountsPerMM
            rotate90 = pad.rotate90
            invertX = pad.invertX
            invertY = pad.invertY
            mirrored = [pad.rotate90, pad.invertX, pad.invertY].filter { $0 }.count % 2 == 1
        }
    }

    enum Output: Equatable {
        /// The next scroll touch-down opens a phase that may still become a
        /// transform: the poster announces it with a scroll `mayBegin`, as
        /// a trackpad does when two fingers land.
        case scrollMayBegin
        /// A frame for the scroll engine.
        case scroll(RawTouchFrame)
        /// The phase committed to a transform, led by this stream at this
        /// commit distance (`TransformStepper`).
        case transformBegan(TransformStepper.Stream, commitDistanceMM: Double)
        /// The transform so far.
        case transform(RawTouchTransformSample)
        /// The transform phase ended.
        case transformEnded(TimeInterval)
        /// A page swipe, once per phase.
        case swipe(RawTouchSwipeDirection, TimeInterval)
    }

    enum Candidate: Equatable {
        case scroll
        case transform
        case swipe
    }

    /// Fingers down in the current phase.
    private(set) var fingers = 0
    /// The gesture this phase committed to, if it has.
    private(set) var gesture: Candidate?
    /// Whether the engine holds a touch-down from this phase.
    private var scrollOpen = false
    /// Until when the fingers still down after a lift are ignored; nil
    /// outside a settle time. Belongs to the touch: cleared when it ends.
    private var quietUntil: TimeInterval?
    /// The fingers' summed mean movement since the phase began, raw counts.
    private var translate = (x: 0.0, y: 0.0)
    private var spreadMM = 0.0
    private var twistMM = 0.0
    private var rotationDegrees = 0.0
    /// The sums when the phase committed to a transform: its samples count
    /// from there, so the commit distance is not replayed as one step.
    private var transformBase = (spreadMM: 0.0, twistMM: 0.0, rotationDegrees: 0.0)
    /// The scroll track's position at `translate` zero.
    private var trackOrigin = (x: 0.0, y: 0.0)
    /// The track position last sent to the engine.
    private var emittedTrack = (x: 0.0, y: 0.0)
    /// The previous scan's contacts, by id.
    private var previous: [UInt8: RawTouchContact] = [:]
    /// Whether the previous scan belongs to this phase's measurement: false
    /// on a phase's first scan, which is only its baseline.
    private var previousIsBaseline = false

    /// The candidates for `fingers` fingers with these switches. A finger
    /// count with none of its own falls back to scroll, if scroll is on, as
    /// the firmware routes a count without its own chain to the nearest
    /// lower one: three fingers with no swipe on scroll, as they do in
    /// Standard mode. Zoom and rotate are for exactly two fingers and never
    /// a fall-back.
    static func candidates(fingers: Int, switches: RawTouchGestureSwitches) -> [Candidate] {
        let own = ownCandidates(fingers: fingers, switches: switches)
        return own.isEmpty && switches.scroll ? [.scroll] : own
    }

    /// A finger count's own candidates: scroll for one (a dedicated gesture
    /// pad) or two; transform for two; a page swipe for the count it is set
    /// to.
    private static func ownCandidates(fingers: Int, switches: RawTouchGestureSwitches) -> [Candidate] {
        var result: [Candidate] = []
        if switches.scroll, fingers <= 2 {
            result.append(.scroll)
        }
        if fingers == 2, switches.zoom || switches.rotate {
            result.append(.transform)
        }
        if fingers == switches.pageSwipeFingers {
            result.append(.swipe)
        }
        return result
    }

    /// The commit distance for a phase: zero when scroll is its only
    /// candidate (every single-contact pad), else that of the phase's own
    /// finger count, whichever count its candidates came from.
    static func commitDistance(fingers: Int, candidates: [Candidate]) -> Double {
        candidates == [.scroll] ? 0 : RawTouchGestureTuning.commitDistanceMM[fingers] ?? .infinity
    }

    /// Takes one scan (on the source's device timeline) and returns what it
    /// makes, in order.
    mutating func take(_ scan: RawTouchScan, settings: Settings) -> [Output] {
        let n = scan.contacts.count
        var out: [Output] = []
        defer { previous = Dictionary(uniqueKeysWithValues: scan.contacts.map { ($0.id, $0) }) }

        if n < fingers {
            out += finish(scan)
            quietUntil = scan.timestamp + RawTouchGestureTuning.settleTime
        }
        if n > fingers {
            out += cancel(scan)
        }
        if n != fingers {
            fingers = n
            startPhase()
        }
        guard n > 0 else {
            quietUntil = nil
            return out
        }
        // After a lift nothing is recognized until the settle time has
        // passed, whatever lands or lifts meanwhile (a lifting finger
        // flickers in and out); only time clears it. A landing outside it
        // takes over at once.
        if let quietUntil, scan.timestamp < quietUntil {
            previousIsBaseline = false
            return out
        }
        guard scan.scrollMode else {
            // Context returning starts the phase afresh.
            out += cancel(scan)
            startPhase()
            return out
        }

        accumulate(scan, settings: settings)
        switch gesture {
        case nil:
            let candidates = Self.candidates(fingers: n, switches: settings.switches)
            if candidates.contains(.scroll), !scrollOpen {
                if candidates.contains(.transform) {
                    out.append(.scrollMayBegin)
                }
                let position = meanPosition(scan)
                trackOrigin = (position.x - translate.x, position.y - translate.y)
                scrollOpen = true
                out.append(.scroll(emitTrack(scan)))
            }
            let quantities = candidates.map { quantity($0, settings: settings) }
            if let best = quantities.indices.max(by: { quantities[$0] < quantities[$1] }),
                quantities[best] >= Self.commitDistance(fingers: n, candidates: candidates)
            {
                out += begin(
                    candidates[best], scan, settings: settings,
                    commitDistanceMM: Self.commitDistance(fingers: n, candidates: candidates))
            }
        case .scroll:
            out.append(.scroll(emitTrack(scan)))
        case .transform:
            out.append(.transform(sample(scan)))
        case .swipe:
            break
        }
        return out
    }

    /// Nothing committed, nothing summed.
    private mutating func startPhase() {
        gesture = nil
        scrollOpen = false
        translate = (0, 0)
        spreadMM = 0
        twistMM = 0
        rotationDegrees = 0
        transformBase = (0, 0, 0)
        previousIsBaseline = false
    }

    /// The phase commits to `candidate`.
    private mutating func begin(
        _ candidate: Candidate, _ scan: RawTouchScan, settings: Settings, commitDistanceMM: Double
    ) -> [Output] {
        gesture = candidate
        switch candidate {
        case .scroll:
            // The track carries on from where it opened: the distance it
            // took to commit is not replayed as one jump.
            trackOrigin = (emittedTrack.x - translate.x, emittedTrack.y - translate.y)
            return []
        case .transform:
            let leader: TransformStepper.Stream = abs(spreadMM) >= abs(twistMM) ? .zoom : .rotate
            transformBase = (spreadMM, twistMM, rotationDegrees)
            return closeScroll(scan) + [
                .transformBegan(leader, commitDistanceMM: commitDistanceMM), .transform(sample(scan)),
            ]
        case .swipe:
            return closeScroll(scan) + [.swipe(direction(settings: settings), scan.timestamp)]
        }
    }

    /// A finger lifted: the phase's gesture ends as a lift-off.
    private mutating func finish(_ scan: RawTouchScan) -> [Output] {
        switch gesture {
        case .transform:
            return [.transformEnded(scan.timestamp)]
        case .scroll, .swipe, nil:
            guard scrollOpen else {
                return []
            }
            return [.scroll(scan.frame(touched: false, scrollMode: scan.scrollMode))]
        }
    }

    /// A finger landed, or context was lost: the phase's gesture ends
    /// without momentum.
    private mutating func cancel(_ scan: RawTouchScan) -> [Output] {
        switch gesture {
        case .transform:
            return [.transformEnded(scan.timestamp)]
        case .scroll, .swipe, nil:
            return closeScroll(scan)
        }
    }

    /// Ends an open scroll without momentum: the engine's
    /// touched-but-not-scroll path (a touch that never moved a point posts
    /// as `cancelled`).
    private mutating func closeScroll(_ scan: RawTouchScan) -> [Output] {
        guard scrollOpen else {
            return []
        }
        scrollOpen = false
        var frame = trackFrame(scan)
        frame.scrollMode = false
        return [.scroll(frame)]
    }

    /// The track frame for this scan, remembered as the last one sent.
    private mutating func emitTrack(_ scan: RawTouchScan) -> RawTouchFrame {
        emittedTrack = (trackOrigin.x + translate.x, trackOrigin.y + translate.y)
        return trackFrame(scan)
    }

    private func trackFrame(_ scan: RawTouchScan) -> RawTouchFrame {
        let track = (x: trackOrigin.x + translate.x, y: trackOrigin.y + translate.y)
        let strength =
            scan.contacts.isEmpty
            ? 0
            : Int((Double(scan.contacts.reduce(0) { $0 + $1.strength }) / Double(scan.contacts.count)).rounded())
        return scan.frame(
            touched: true, scrollMode: true, x: Int(track.x.rounded()), y: Int(track.y.rounded()), z: strength)
    }

    private func quantity(_ candidate: Candidate, settings: Settings) -> Double {
        switch candidate {
        case .scroll, .swipe:
            return (translate.x * translate.x + translate.y * translate.y).squareRoot() / settings.countsPerMM
        case .transform:
            return max(abs(spreadMM), abs(twistMM))
        }
    }

    private func sample(_ scan: RawTouchScan) -> RawTouchTransformSample {
        RawTouchTransformSample(
            spreadMM: spreadMM - transformBase.spreadMM, twistMM: twistMM - transformBase.twistMM,
            rotationDegrees: rotationDegrees - transformBase.rotationDegrees, timestamp: scan.timestamp)
    }

    /// The larger axis of the movement so far, on the pad as mounted.
    private func direction(settings: Settings) -> RawTouchSwipeDirection {
        var (x, y) = settings.rotate90 ? (translate.y, translate.x) : (translate.x, translate.y)
        if settings.invertX {
            x = -x
        }
        if settings.invertY {
            y = -y
        }
        if abs(x) >= abs(y) {
            return x >= 0 ? .right : .left
        }
        return y >= 0 ? .down : .up
    }

    /// Adds this scan's movement of the fingers present in it and the
    /// previous scan: their mean movement to `translate`; with two or more,
    /// the change in their separation to the spread, and their mean turn
    /// about their centre to the twist (as arc length at that separation)
    /// and rotation.
    ///
    /// Movement is counted only between consecutive scans of this phase
    /// with the same fingers down: a phase's first scan, and any scan whose
    /// set of fingers changed, is only a baseline. (On a landing scan only
    /// the finger already down has a previous position, so counting it
    /// would give translation a head start spread and twist cannot have.)
    private mutating func accumulate(_ scan: RawTouchScan, settings: Settings) {
        defer { previousIsBaseline = true }
        guard previousIsBaseline, Set(previous.keys) == Set(scan.contacts.map(\.id)) else {
            return
        }
        let pairs = scan.contacts.compactMap { contact in previous[contact.id].map { (now: contact, before: $0) } }
        guard !pairs.isEmpty else {
            return
        }
        let count = Double(pairs.count)
        let now = (
            x: pairs.reduce(0.0) { $0 + Double($1.now.x) } / count,
            y: pairs.reduce(0.0) { $0 + Double($1.now.y) } / count
        )
        let before = (
            x: pairs.reduce(0.0) { $0 + Double($1.before.x) } / count,
            y: pairs.reduce(0.0) { $0 + Double($1.before.y) } / count
        )
        translate.x += now.x - before.x
        translate.y += now.y - before.y
        guard pairs.count >= 2 else {
            return
        }
        var distanceNow = 0.0
        var distanceBefore = 0.0
        var turn = 0.0
        for pair in pairs {
            let a = (x: Double(pair.now.x) - now.x, y: Double(pair.now.y) - now.y)
            let b = (x: Double(pair.before.x) - before.x, y: Double(pair.before.y) - before.y)
            distanceNow += (a.x * a.x + a.y * a.y).squareRoot()
            distanceBefore += (b.x * b.x + b.y * b.y).squareRoot()
            turn += remainder(atan2(a.y, a.x) - atan2(b.y, b.x), 2 * .pi)
        }
        distanceNow /= count
        distanceBefore /= count
        turn /= count
        // Raw y grows away from the pad's top edge, so a positive raw turn
        // is clockwise as seen; each mirror in the mounting reverses it.
        let counterclockwise = settings.mirrored ? turn : -turn
        // Measured on how far the fingers moved relative to each other:
        // their separation (twice the mean distance from the centre) rather
        // than the radius, so a pinch with one finger still is as large as
        // the other finger's movement and does not tie with scroll.
        spreadMM += 2 * (distanceNow - distanceBefore) / settings.countsPerMM
        twistMM += counterclockwise * 2 * distanceNow / settings.countsPerMM
        rotationDegrees += counterclockwise * 180 / .pi
    }

    private func meanPosition(_ scan: RawTouchScan) -> (x: Double, y: Double) {
        let n = Double(scan.contacts.count)
        return (
            scan.contacts.reduce(0.0) { $0 + Double($1.x) } / n,
            scan.contacts.reduce(0.0) { $0 + Double($1.y) } / n
        )
    }
}
