// MIT License
// Copyright (c) 2026 RawTouch contributors

import CoreGraphics
import Foundation

/// Posts the gestures that are not scroll as type-29 gesture events at the
/// session event tap, where the scroll poster posts too: zoom and rotate
/// steps with their phases, smart zoom, and a discrete navigation swipe.
///
/// The event shapes come from LinearMouse's GestureKit (zoom, zoom
/// toggle, navigation swipe) and WebKit's CoreGraphics SPI mirror
/// (rotation, field 114). None of them has been checked against what apps
/// on this macOS accept; the directions in particular (rotation sense,
/// which swipe mask is back) are unverified.
///
/// Must only be used from the event thread.
public final class RawTouchGesturePoster: RawTouchGesturePosting {
    private let eventSink: (CGEvent) -> Void
    private let modifierFlags: () -> CGEventFlags
    private let now: () -> TimeInterval

    public init(
        eventSink: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) },
        modifierFlags: @escaping () -> CGEventFlags = ModifierFlagsProvider.current,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.eventSink = eventSink
        self.modifierFlags = modifierFlags
        self.now = now
    }

    private var timestamp: CGEventTimestamp {
        CGEventTimestamp((now() * 1_000_000_000).rounded())
    }

    public func post(_ step: RawTouchTransformStep) {
        let event: CGEvent?
        switch step {
        case .magnify(let delta, let phase):
            event = makeZoomGestureEvent(
                phase: CGSGesturePhase(phase), magnification: delta, flags: modifierFlags(), timestamp: timestamp)
        case .rotate(let degrees, let phase):
            event = makeRotationGestureEvent(
                phase: CGSGesturePhase(phase), degrees: degrees, flags: modifierFlags(), timestamp: timestamp)
        }
        if let event {
            eventSink(event)
        }
    }

    public func postSmartZoom() {
        if let event = makeZoomToggleGestureEvent(flags: modifierFlags(), timestamp: timestamp) {
            eventSink(event)
        }
    }

    /// Fingers moving right go back a page (mask `swipeLeft`, as LinearMouse
    /// posts for a back button), left go forward; a vertical swipe has no
    /// page to turn and posts nothing.
    public func postNavigationSwipe(_ direction: RawTouchSwipeDirection) {
        let mask: IOHIDSwipeMask
        switch direction {
        case .right: mask = .swipeLeft
        case .left: mask = .swipeRight
        case .up, .down: return
        }
        for event in makeNavigationSwipeGestureEvents(mask, flags: modifierFlags(), timestamp: timestamp) {
            eventSink(event)
        }
    }
}

extension CGSGesturePhase {
    init(_ phase: RawTouchGesturePhase) {
        switch phase {
        case .began: self = .began
        case .changed: self = .changed
        case .ended: self = .ended
        }
    }
}
