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
/// Like the scroll poster, it posts nothing for a gesture that began with
/// the pointer over one of RawTouch's own windows (`PointerWindowOwnership`,
/// the same check): a transform is judged once, at its first step, and the
/// answer holds until both of its streams have ended; smart zoom and page
/// swipes are judged as they happen.
///
/// Must only be used from the event thread.
public final class RawTouchGesturePoster: RawTouchGesturePosting {
    private let eventSink: (CGEvent) -> Void
    private let modifierFlags: () -> CGEventFlags
    private let now: () -> TimeInterval
    private let windowOwnership: PointerWindowOwnership

    /// The transform's zoom and rotate streams that have begun and not yet
    /// ended, and whether that transform is being suppressed.
    private var zoomOpen = false
    private var rotateOpen = false
    private var suppressingTransform = false

    public init(
        eventSink: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) },
        modifierFlags: @escaping () -> CGEventFlags = ModifierFlagsProvider.current,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        windowOwnership: PointerWindowOwnership = CGWindowPointerOwnership()
    ) {
        self.eventSink = eventSink
        self.modifierFlags = modifierFlags
        self.now = now
        self.windowOwnership = windowOwnership
    }

    private var timestamp: CGEventTimestamp {
        CGEventTimestamp((now() * 1_000_000_000).rounded())
    }

    public func post(_ step: RawTouchTransformStep) {
        if !zoomOpen, !rotateOpen {
            suppressingTransform = windowOwnership.pointerIsOverOwnWindow()
        }
        switch step {
        case .magnify(_, let phase): zoomOpen = phase != .ended
        case .rotate(_, let phase): rotateOpen = phase != .ended
        }
        guard !suppressingTransform else {
            return
        }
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
        guard !windowOwnership.pointerIsOverOwnWindow() else {
            return
        }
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
        guard !windowOwnership.pointerIsOverOwnWindow() else {
            return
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
