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
/// emitted. Each stream begins the first time it is emitted, and both end
/// together when the phase ends (`end()`). One per transform phase.
///
/// Unpaced, a step is a scan; paced, a display tick.
struct TransformStepper {
    let zoom: Bool
    let rotate: Bool
    private var last = RawTouchTransformSample(spreadMM: 0, twistMM: 0, rotationDegrees: 0, timestamp: 0)
    private var zoomBegan = false
    private var rotateBegan = false

    init(zoom: Bool, rotate: Bool) {
        self.zoom = zoom
        self.rotate = rotate
    }

    /// The step from the previous sample (the phase's start, at first) to
    /// `sample`; nil when nothing moved or the larger half is switched off.
    mutating func step(to sample: RawTouchTransformSample) -> RawTouchTransformStep? {
        let spread = sample.spreadMM - last.spreadMM
        let twist = sample.twistMM - last.twistMM
        let degrees = sample.rotationDegrees - last.rotationDegrees
        last = sample
        guard spread != 0 || twist != 0 else {
            return nil
        }
        if abs(spread) >= abs(twist) {
            guard zoom else {
                return nil
            }
            defer { zoomBegan = true }
            return .magnify(spread * RawTouchGestureTuning.magnificationPerMM, zoomBegan ? .changed : .began)
        }
        guard rotate else {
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
