// MIT License
// Copyright (c) 2026 RawTouch contributors

import CoreGraphics
import Foundation
import RawTouchCore

/// Replays a recorded capture (`bench/captures/*.csv`) through the real
/// `TouchScrollPipeline` and poster, deterministically, and returns
/// everything the pipeline did as text: each posted event with its fields,
/// each tap confirm, gesture summary and activity change, in order, stamped
/// with the simulated host clock.
///
/// Unlike `CaptureTrace`, which keeps only touched runs for the bench's
/// delivery models, this feeds every row of every pad in file order —
/// releases, pointer-context rows and flag changes included — each arriving
/// at its recorded host time and carrying its recorded device timestamp
/// and sequence number. Display ticks run on a fixed 120 Hz grid while the
/// pipeline's display link is live, and timers fire at their due time, so
/// the stale-touch watchdog and the momentum timer behave as they would
/// live. Nothing is posted.
///
/// The output is the regression gate for single-contact behaviour: the
/// goldens in `bench/captures/goldens/` pin what a one-finger stream is
/// turned into, so any change to it shows up as a differing line.
public enum CaptureReplay {
    /// The two ways the app can schedule a gesture.
    public enum Pacing: String, CaseIterable {
        /// Display sync on: frames resampled onto 120 Hz ticks.
        case paced
        /// Display sync off: frames reach the engine as they arrive and the
        /// coast runs on the momentum timer.
        case unpaced
    }

    /// The display density the replay pins, points per millimetre.
    public static let pointsPerMM = DisplayGeometry.fallbackPointsPerMM
    /// The simulated display: 120 Hz, its grid offset from the clock's zero.
    public static let displayPeriod = 1.0 / 120.0
    public static let displayPhase = 0.003
    /// Host time of the capture's first row.
    static let startTime: TimeInterval = CaptureRows.startTime

    /// A capture's rows as the scans they were: consecutive rows of one
    /// pad that share a sequence number and device timestamp are one scan,
    /// a row with flags bit 0 clear is its contact's release (the contact
    /// is not down in that scan), and a scan whose rows are all releases is
    /// the touch's end. A single-contact capture has one row per scan.
    /// Each scan arrives at its first row's host time, relative to the
    /// file's first row (plus `startTime`); its flags are its first row's.
    public static func loadScans(path: String) throws -> [RawTouchScan] {
        try CaptureRows.load(path: path).map { group in
            let first = group[0]
            let flags = first.flags
            return RawTouchScan(
                padID: first.pad,
                contacts: group.filter { $0.flags & RawTouchFrame.Flag.touched != 0 }.map {
                    RawTouchContact(id: $0.contact, x: $0.x, y: $0.y, strength: $0.z)
                },
                scrollMode: flags & RawTouchFrame.Flag.scrollMode != 0,
                leaseHeld: flags & RawTouchFrame.Flag.leaseHeld != 0,
                splitLink: first.splitLink,
                seq: first.seq,
                deviceTimestampTicks: first.ticks,
                timestamp: first.arrival
            )
        }
    }

    /// The keyboard the captures came from: a Go60 with both pads, the host
    /// lease and tap confirm, every pad parking its scroll taps.
    public static var capabilities: RawTouchCapabilities {
        let flags =
            RawTouchCapabilities.PadFlag.rotate90 | RawTouchCapabilities.PadFlag.invertY
            | RawTouchCapabilities.PadFlag.parksScrollTaps
        return RawTouchCapabilities(
            reportBytes: featureReportBytes(
                padsPresent: 0x03,
                capabilityBits: RawTouchCapabilities.Capability.hostLease | RawTouchCapabilities.Capability.tapConfirm,
                deviceID: [1, 2, 3, 4, 5, 6, 7, 8],
                slots: [FeatureReportSlot(flags: flags), FeatureReportSlot(flags: flags)]
            ))!
    }

    /// Replays `scans` (from `loadScans`) through a pipeline with the
    /// shipped default configuration — acceleration on, the latency
    /// measured — and returns one line per thing it did.
    /// `logsGestures` posts zoom, rotate, smart zoom and page swipes through
    /// a real `RawTouchGesturePoster` into the same log; `exactTickGrid`
    /// delivers every display tick (see the loop).
    public static func run(
        scans: [RawTouchScan],
        pacing: Pacing,
        configuration: RawTouchConfiguration = .init(),
        capabilities: RawTouchCapabilities = CaptureReplay.capabilities,
        deviceKey: String? = nil,
        gesturePoster: RawTouchGesturePosting? = nil,
        logsGestures: Bool = false,
        exactTickGrid: Bool = false,
        feed: ((TouchScrollPipeline, RawTouchScan) -> Void)? = nil
    ) -> [String] {
        let clock = SimulatedTimerScheduler()
        let ticker = ManualDisplayTicker()
        var log: [String] = []
        func record(_ line: String) {
            log.append("\(format(clock.now)) \(line)")
        }

        let poster = RawTouchScrollPoster(
            eventSink: { record(describe($0)) },
            modifierFlags: { [] },
            now: { clock.now },
            windowOwnership: FakePointerWindowOwnership()
        )
        var configuration = configuration
        configuration.resampling.enabled = pacing == .paced
        let pipeline = TouchScrollPipeline(
            configuration: configuration,
            poster: poster,
            gesturePoster: gesturePoster
                ?? (logsGestures
                    ? RawTouchGesturePoster(
                        eventSink: { record(describe($0)) }, modifierFlags: { [] }, now: { clock.now },
                        windowOwnership: FakePointerWindowOwnership())
                    : nil),
            scheduler: clock,
            displayTicker: ticker,
            now: { clock.now },
            pointsPerMM: { pointsPerMM }
        )
        pipeline.configure(capabilities: capabilities, deviceKey: deviceKey, systemPrefersNatural: false)
        pipeline.onTapConfirm = { record("tapConfirm \($0)") }
        pipeline.onGestureSummary = { record("summary \($0)") }
        pipeline.onActivityChange = { record("activity \($0)") }

        let feed = feed ?? { $0.handle(wireScan: $1) }
        var index = 0
        var lastTick = -Double.infinity
        // Generous: the longest coast decays in well under this.
        let end = (scans.last?.timestamp ?? 0) + 30
        while true {
            let nextFrame = index < scans.count ? scans[index].timestamp : nil
            let nextTimer = clock.nextDue
            // The default schedule skips a tick that falls due at the same
            // instant as a timer that fires first (the pacer's watchdog is
            // armed on a tick, so it lands on the grid): an artifact of this
            // loop that the goldens were recorded with and keep.
            // `exactTickGrid` delivers every grid tick, as a display does.
            let nextTick: TimeInterval? =
                ticker.isTicking
                ? (exactTickGrid
                    ? nextGridTime(after: lastTick, notBefore: clock.now)
                    : nextGridTime(after: max(clock.now, lastTick)))
                : nil
            // Ties: the scan first, then a timer, then the vsync.
            let candidates: [(time: TimeInterval, kind: Int)] = [
                nextFrame.map { ($0, 0) }, nextTimer.map { ($0, 1) }, nextTick.map { ($0, 2) },
            ].compactMap { $0 }
            guard let next = candidates.min(by: { ($0.time, $0.kind) < ($1.time, $1.kind) }), next.time <= end else {
                break
            }
            clock.now = max(clock.now, next.time)
            switch next.kind {
            case 0:
                feed(pipeline, scans[index])
                index += 1
            case 1:
                clock.fireNext()
            default:
                lastTick = next.time
                ticker.tick(at: next.time)
            }
        }
        return log
    }

    /// The first display-grid time after `previous` and no earlier than
    /// `now`.
    private static func nextGridTime(after previous: TimeInterval, notBefore now: TimeInterval) -> TimeInterval {
        let t = nextGridTime(after: previous)
        return t >= now - 1e-9 ? t : nextGridTime(after: now - 1e-9)
    }

    /// The first display-grid time strictly after `time`.
    private static func nextGridTime(after time: TimeInterval) -> TimeInterval {
        let k = ((time - displayPhase) / displayPeriod).rounded(.down) + 1
        var t = displayPhase + k * displayPeriod
        if t <= time {
            t += displayPeriod
        }
        return t
    }

    private static func format(_ time: TimeInterval) -> String {
        String(format: "%.6f", time)
    }

    /// One posted event as text: every field the poster writes.
    public static func describe(_ event: CGEvent) -> String {
        if event.type == .scrollWheel {
            let view = ScrollWheelEventView(event)
            return
                "scroll ts=\(event.timestamp) phase=\(view.scrollPhase?.rawValue ?? 0) "
                + "momentum=\(view.momentumPhase.rawValue) continuous=\(view.continuous) "
                + "dy=\(view.deltaYFixedPt) dyPt=\(view.deltaYPt) dyLine=\(view.deltaY) "
                + "dx=\(view.deltaXFixedPt) dxPt=\(view.deltaXPt) dxLine=\(view.deltaX) "
                + "synthetic=\(event.isRawTouchSyntheticEvent) flags=\(event.flags.rawValue)"
        }
        // Gesture events: the fields their kind carries. Other kinds print
        // every field they set, until they are given a line of their own.
        let hidType = event.getIntegerValueField(CGEventField(rawValue: 110)!)
        func integer(_ raw: UInt32) -> Int64 { event.getIntegerValueField(CGEventField(rawValue: raw)!) }
        func double(_ raw: UInt32) -> Double { event.getDoubleValueField(CGEventField(rawValue: raw)!) }
        let head =
            "gesture type=\(event.type.rawValue) hid=\(hidType) ts=\(event.timestamp) flags=\(event.flags.rawValue)"
        switch hidType {
        case 6:
            return head + " phase=\(integer(132)) bits=\(integer(135)) x=\(double(118)) y=\(double(119))"
        case 61, 62:
            return head + " series=\(integer(117))"
        case 8:
            return head + " phase=\(integer(132)) zoom=\(double(113))"
        case 5:
            return head + " phase=\(integer(132)) rotation=\(double(114))"
        case 16:
            return head + " phase=\(integer(132)) swipe=\(integer(115))"
        case 22:
            return head
        default:
            var fields: [String] = []
            for raw in UInt32(111)..<UInt32(170) where integer(raw) != 0 || double(raw) != 0 {
                fields.append("f\(raw)=\(integer(raw))/\(double(raw))")
            }
            return head + " " + fields.joined(separator: " ")
        }
    }
}

/// A `TimerScheduling` on a simulated clock: each timer is due `interval`
/// after the `now` it was scheduled at, and `fireNext()` runs the earliest
/// (the oldest first on a tie), rescheduling a repeating one.
public final class SimulatedTimerScheduler: TimerScheduling {
    public final class Timer: ScheduledTimer {
        let interval: TimeInterval
        let repeats: Bool
        let handler: () -> Void
        let order: Int
        var due: TimeInterval
        var invalidated = false

        init(due: TimeInterval, interval: TimeInterval, repeats: Bool, order: Int, handler: @escaping () -> Void) {
            self.due = due
            self.interval = interval
            self.repeats = repeats
            self.order = order
            self.handler = handler
        }

        public func invalidate() {
            invalidated = true
        }
    }

    static let resolution: TimeInterval = 1e-6

    public var now: TimeInterval = 0
    private var timers: [Timer] = []
    private var created = 0

    public init() {}

    public func scheduleTimer(
        interval: TimeInterval,
        repeats: Bool,
        handler: @escaping () -> Void
    ) -> ScheduledTimer? {
        created += 1
        // A real run loop's timers have a resolution; an interval that would
        // not move the clock (a deadline re-armed for a remainder that
        // rounds to nothing) is due a microsecond later instead of now, or
        // it would fire forever without time passing.
        let timer = Timer(
            due: now + max(interval, Self.resolution), interval: interval, repeats: repeats, order: created,
            handler: handler)
        timers.append(timer)
        return timer
    }

    private var earliest: Timer? {
        timers.removeAll { $0.invalidated }
        return timers.min { ($0.due, $0.order) < ($1.due, $1.order) }
    }

    /// When the next live timer is due, if any.
    public var nextDue: TimeInterval? {
        earliest?.due
    }

    /// Fires the earliest live timer.
    public func fireNext() {
        guard let timer = earliest else {
            return
        }
        if timer.repeats {
            timer.due += timer.interval
        } else {
            timer.invalidated = true
        }
        timer.handler()
    }
}
