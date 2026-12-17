// MIT License
// Copyright (c) 2026 RawTouch contributors

import Foundation
import RawTouchCore

/// A `RawTouchGesturePosting` that records what it was asked to post.
public final class RecordingGesturePoster: RawTouchGesturePosting {
    public enum Posted: Equatable {
        case step(RawTouchTransformStep)
        case smartZoom
        case navigationSwipe(RawTouchSwipeDirection)
    }

    public private(set) var posted: [Posted] = []

    public init() {}

    public func post(_ step: RawTouchTransformStep) {
        posted.append(.step(step))
    }

    public func postSmartZoom() {
        posted.append(.smartZoom)
    }

    public func postNavigationSwipe(_ direction: RawTouchSwipeDirection) {
        posted.append(.navigationSwipe(direction))
    }
}
