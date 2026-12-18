// MIT License
// Copyright (c) 2026 RawTouch contributors

import Foundation

/// The phase of one zoom or rotate stream.
public enum RawTouchGesturePhase: Equatable {
    case began
    case changed
    case ended
}

/// One posted step of a transform.
public enum RawTouchTransformStep: Equatable {
    /// A magnification change (dimensionless; a full pinch sums to about -1).
    case magnify(Double, RawTouchGesturePhase)
    /// A rotation change, degrees, counterclockwise positive.
    case rotate(Double, RawTouchGesturePhase)
}

/// Turns successive transform samples into zoom and rotate steps: each
/// step goes to whichever of the two changed more since the last (spread
/// against twist, both in millimetres), so the two alternate and are never
/// posted in the same instant. A half that is switched off is simply not
/// emitted.
///
/// A stream has to earn its place: it begins only once its own quantity
/// since the commit (the sample's spread, or twist) has reached the commit
/// distance; the stream whose quantity caused the commit has done so
/// already. Steps that fall to a stream before then are dropped, not saved
/// up, so a stream starts small — and a pinch whose fingers shift a little
/// as they lift posts no rotation at all. Each stream begins the first time
/// it is emitted, and both end together when the phase ends (`end()`). One
/// per transform phase.
///
/// Unpaced, a step is a scan; paced, a display tick.
struct TransformStepper {
    /// The stream whose quantity committed the phase.
    enum Stream: Equatable {
        case zoom
        case rotate
    }

    let zoom: Bool
    let rotate: Bool
    /// The commit distance the other stream has to reach, mm.
    let commitDistanceMM: Double
    private var last = RawTouchTransformSample(spreadMM: 0, twistMM: 0, rotationDegrees: 0, timestamp: 0)
    private var zoomEarned: Bool
    private var rotateEarned: Bool
    private var zoomBegan = false
    private var rotateBegan = false

    init(zoom: Bool, rotate: Bool, committedBy: Stream = .zoom, commitDistanceMM: Double = 0) {
        self.zoom = zoom
        self.rotate = rotate
        self.commitDistanceMM = commitDistanceMM
        zoomEarned = committedBy == .zoom
        rotateEarned = committedBy == .rotate
    }

    /// The step from the previous sample (the phase's start, at first) to
    /// `sample`; nil when nothing moved or the larger half is switched off.
    mutating func step(to sample: RawTouchTransformSample) -> RawTouchTransformStep? {
        let spread = sample.spreadMM - last.spreadMM
        let twist = sample.twistMM - last.twistMM
        let degrees = sample.rotationDegrees - last.rotationDegrees
        last = sample
        zoomEarned = zoomEarned || abs(sample.spreadMM) >= commitDistanceMM
        rotateEarned = rotateEarned || abs(sample.twistMM) >= commitDistanceMM
        guard spread != 0 || twist != 0 else {
            return nil
        }
        if abs(spread) >= abs(twist) {
            guard zoom, zoomEarned else {
                return nil
            }
            defer { zoomBegan = true }
            return .magnify(spread * RawTouchGestureTuning.magnificationPerMM, zoomBegan ? .changed : .began)
        }
        guard rotate, rotateEarned else {
            return nil
        }
        defer { rotateBegan = true }
        return .rotate(degrees, rotateBegan ? .changed : .began)
    }

    /// The phase ended: every stream that began ends.
    func end() -> [RawTouchTransformStep] {
        (zoomBegan ? [.magnify(0, .ended)] : []) + (rotateBegan ? [.rotate(0, .ended)] : [])
    }
}

/// Where the pipeline posts the gestures that are not scroll. The app's
/// is `RawTouchGesturePoster`; tests capture.
public protocol RawTouchGesturePosting: AnyObject {
    func post(_ step: RawTouchTransformStep)
    func postSmartZoom()
    func postNavigationSwipe(_ direction: RawTouchSwipeDirection)
}

/// Display pacing for a transform, in the scroll resampler's two regimes
/// (`FrameResampler`): its samples (one per scan) are read back at each
/// display tick, `latency` behind it — the gesture's latency, the same
/// measured value scroll adopts — interpolated between the two samples
/// around that time, or, past the newest, extrapolated from it with the
/// same recency-weighted velocity fit and never further than the same
/// horizon. So every tick of a moving transform posts a step, however the
/// pad's scan rate beats against the display's.
///
/// There is no carry: an extrapolation the next sample does not bear out is
/// given back on the next tick, and the final flush lands on the newest
/// sample exactly, so a gesture's total zoom and rotation are the samples'
/// own. What a tick returns goes to the stepper.
struct TransformResampler {
    var latency: TimeInterval = 0
    private var samples: [RawTouchTransformSample] = []
    private var lastEmitted: RawTouchTransformSample?

    /// How much history is kept behind the newest sample: the scroll
    /// resampler's.
    static let retention = FrameResampler.retentionWindow

    var isTracking: Bool {
        !samples.isEmpty
    }

    mutating func ingest(_ sample: RawTouchTransformSample) {
        samples.append(sample)
        let cutoff = sample.timestamp - Self.retention
        while samples.count > 2, samples[1].timestamp <= cutoff {
            samples.removeFirst()
        }
    }

    /// The sample for the tick at `outputTime`, or nil when it is before the
    /// first sample or unchanged since the last tick.
    mutating func tick(at outputTime: TimeInterval) -> RawTouchTransformSample? {
        let target = outputTime - latency
        guard let first = samples.first, target >= first.timestamp else {
            return nil
        }
        let newest = samples[samples.count - 1]
        var value = newest
        if target > newest.timestamp {
            let horizon = min(target - newest.timestamp, FrameResampler.nominalSamplePeriod)
            func extrapolated(_ quantity: (RawTouchTransformSample) -> Double) -> Double {
                let slope = WeightedVelocityFit.slope(through: samples.map { (quantity($0), $0.timestamp) }) ?? 0
                return quantity(newest) + slope * horizon
            }
            value = RawTouchTransformSample(
                spreadMM: extrapolated(\.spreadMM), twistMM: extrapolated(\.twistMM),
                rotationDegrees: extrapolated(\.rotationDegrees), timestamp: target)
        } else if let after = samples.firstIndex(where: { $0.timestamp > target }) {
            let a = samples[after - 1]
            let b = samples[after]
            let f = (target - a.timestamp) / (b.timestamp - a.timestamp)
            value = RawTouchTransformSample(
                spreadMM: a.spreadMM + (b.spreadMM - a.spreadMM) * f,
                twistMM: a.twistMM + (b.twistMM - a.twistMM) * f,
                rotationDegrees: a.rotationDegrees + (b.rotationDegrees - a.rotationDegrees) * f,
                timestamp: target)
        }
        return emit(value)
    }

    /// The newest sample, if the ticks have not shown it yet; then empty.
    mutating func flush() -> RawTouchTransformSample? {
        defer { samples.removeAll() }
        guard let newest = samples.last else {
            return nil
        }
        return emit(newest)
    }

    private mutating func emit(_ value: RawTouchTransformSample) -> RawTouchTransformSample? {
        if let lastEmitted, lastEmitted.spreadMM == value.spreadMM, lastEmitted.twistMM == value.twistMM,
            lastEmitted.rotationDegrees == value.rotationDegrees
        {
            return nil
        }
        lastEmitted = value
        return value
    }
}
