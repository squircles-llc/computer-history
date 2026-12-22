import Foundation

/// Maps between dates and positions along the timeline.
///
/// The timeline is uniform: a position is the time in seconds since the timeline's start,
/// so a pause in recording is as long on the timeline as it was on the clock. A pause
/// in screen recording has no picture, but sounds, events and other recordings in it
/// still have a place on the timeline. Only stretches with no recording are skipped.
nonisolated struct TimelineLayout {
    /// A stretch in which windows of one app were in front, drawn as one bar.
    struct Span {
        let bundleID: String
        let appName: String
        let start: Date
        fileprivate(set) var end: Date
        /// Offset of `start` from the beginning of the layout.
        let offset: TimeInterval
        /// How many spans before this one begin at the same offset: a window in front for no
        /// time begins where the next one does.
        fileprivate(set) var ordinal = 0

        var duration: TimeInterval { end.timeIntervalSince(start) }
        /// What tells the span from the others in the layout, the same in a later layout of
        /// the same recordings.
        var id: ID { ID(offset: offset, ordinal: ordinal) }

        struct ID: Hashable {
            var offset: TimeInterval
            var ordinal: Int
        }
    }

    /// A shorter interruption hides the picture without breaking a bar.
    static let gapThreshold: TimeInterval = 240

    private(set) var spans: [Span] = []
    /// The pauses that cut the bars. Other recordings can still lie inside them.
    private(set) var screenGaps: [ClosedRange<TimeInterval>] = []
    /// The stretches with no recording long enough for a jump across them.
    private(set) var gaps: [ClosedRange<TimeInterval>] = []
    /// An empty stretch shorter than the threshold can still separate recordings.
    private var emptyStretches: [ClosedRange<TimeInterval>] = []
    /// A span excludes its end. An event has one instant and includes it.
    private var exclusiveEnds: [Date] = []
    /// A display may still have pictures where no front window survived.
    private var pictures: [UInt32: [Library.TimelineFrame]] = [:]
    private var interruptions: [ClosedRange<Date>] = []
    /// The cover follows the screen, independently of where navigation stops.
    private var pictureBreaks: [ClosedRange<Date>] = []
    private var finalPictures: Set<TimeInterval> = []
    private var waitingForPicture = false
    /// At a limit of the timeline there need not be a recording on the far side.
    private var recordedStart = false
    private var recordedEnd = false
    /// Short stretches without screen recording, in the order of their start.
    private(set) var unrecorded: [SpanRecord] = []
    /// The first recorded moment, where the timeline begins.
    private(set) var start = Date()
    private(set) var duration: TimeInterval = 0

    var end: Date { start.addingTimeInterval(duration) }
    /// A timeline consisting entirely of a pause still has a scale and room for markers.
    var isEmpty: Bool { duration == 0 && spans.isEmpty && screenGaps.isEmpty }
    /// When the final bar or gap alone grew, how far the drawing already reaches.
    private(set) var extendedFrom: Date?

    /// The rows that still ran at the end of the last read. While these alone continue,
    /// only the last bar or gap can grow, until a short pause becomes a gap.
    private var continuing: Set<Int64> = []
    private var nextGap = Date.distantFuture
    private var screenPauseContinues = false
    private var revision: Int?
    private(set) var pictureRevision = 0

    init() {}

    /// - Parameters:
    ///   - windows: The stretches during which a window was in front, in chronological order.
    ///   - unrecorded: The spans during which the screen was not recorded although a
    ///     window stayed in front (`ActivityController.isUnrecorded`): the Mac or its displays
    ///     asleep, recording paused, the app not running, the screen not available. One still
    ///     open runs up to `now`.
    ///   - recorded: The other recordings in order, with overlapping intervals merged.
    ///     A span runs up to its end, an event has equal bounds.
    ///   - frames: Frames inside screen pauses, in time order, also included in `recorded`.
    ///   - now: The end of the timeline. A window still in front runs up to it.
    init(
        windows: [FrontWindowRecord], unrecorded: [SpanRecord] = [],
        recorded: [ClosedRange<Date>] = [], frames: [Library.TimelineFrame] = [], now: Date
    ) {
        self.init(windows: windows, unrecorded: unrecorded, since: recorded.first?.lowerBound, now: now) { _ in
            (recorded, frames)
        }
        indexPictureBreaks { edge in frames.first { $0.date >= edge }?.date }
    }

    /// Find where the screen is missing before reading any other records. This limits
    /// the library read even when the timeline covers weeks of continuous recording.
    private init(
        windows: [FrontWindowRecord], unrecorded: [SpanRecord], since earliest: Date?, now: Date,
        recordings: ([ClosedRange<Date>]) throws -> (recorded: [ClosedRange<Date>], frames: [Library.TimelineFrame])
    ) rethrows {
        let firstWindow = windows.first?.startDate ?? now
        var pauses: [ClosedRange<Date>] = []
        if let earliest, earliest < firstWindow || (windows.isEmpty && earliest == now) {
            pauses.append(earliest...firstWindow)
        }
        for window in windows where window.endDate == nil { continuing.insert(window.id) }
        screenPauseContinues = windows.isEmpty
        if let end = windows.last?.endDate {
            if end + Self.gapThreshold > now {
                nextGap = end + Self.gapThreshold
            } else {
                screenPauseContinues = true
            }
        }
        for span in unrecorded where span.endDate == nil { continuing.insert(span.id) }
        interruptions = Self.merged(unrecorded.compactMap { span in
            let end = span.endDate ?? .distantFuture
            return span.startDate < end ? span.startDate...end : nil
        })
        // The reason can change while the screen stays unrecorded. The whole stretch decides
        // whether it is a pause, not how long each reason held.
        for interruption in interruptions {
            let lower = max(firstWindow, interruption.lowerBound)
            let upper = min(interruption.upperBound, now)
            if upper.timeIntervalSince(lower) >= Self.gapThreshold {
                pauses.append(lower...upper)
                if interruption.upperBound > now { screenPauseContinues = true }
                // At the next tick the bar resumes after this pause.
                if interruption.upperBound == now { nextGap = now }
            } else if interruption.upperBound == .distantFuture {
                nextGap = min(nextGap, lower + Self.gapThreshold)
            }
        }
        var bars: [(window: FrontWindowRecord, end: Date)] = []
        var index = 0
        while index < windows.count {
            let first = windows[index]
            var end = first.endDate ?? now
            // Absorb following windows of the same app that continue without a gap.
            var next = index + 1
            while next < windows.count, windows[next].bundleID == first.bundleID,
                  windows[next].startDate.timeIntervalSince(end) < Self.gapThreshold {
                end = max(end, windows[next].endDate ?? now)
                next += 1
            }
            // The bar runs until the next app takes over, unless nothing was in front for long.
            let following = next < windows.count ? windows[next].startDate : now
            let isFollowedByGap = following.timeIntervalSince(end) >= Self.gapThreshold
            // A jump across the gap must land on the last moment the window was in front.
            end = max(isFollowedByGap ? end : following, first.startDate)
            bars.append((first, end))
            if isFollowedByGap { pauses.append(end...following) }
            index = next
        }
        let merged = Self.merged(pauses)
        let moments = try recordings(merged)
        start = min(moments.recorded.first?.lowerBound ?? firstWindow, firstWindow)
        duration = max(now.timeIntervalSince(start), 0)
        for pause in merged where pause.upperBound > start || (windows.isEmpty && !moments.recorded.isEmpty) {
            screenGaps.append(offset(for: pause.lowerBound)...offset(for: pause.upperBound))
        }
        indexCoverage(in: screenGaps, recorded: moments.recorded, frames: moments.frames)
        func add(_ window: FrontWindowRecord, from lower: TimeInterval, to upper: TimeInterval) {
            var span = Span(
                bundleID: window.bundleID, appName: window.appName,
                start: start + lower, end: start + upper, offset: lower
            )
            if let last = spans.last, last.offset == span.offset { span.ordinal = last.ordinal + 1 }
            spans.append(span)
        }
        // The bars describe windows on the screen. Other recordings never extend them.
        var firstGap = 0
        for (window, end) in bars {
            var lower = window.startDate.timeIntervalSince(start)
            let upper = end.timeIntervalSince(start)
            while firstGap < screenGaps.count, screenGaps[firstGap].upperBound <= lower { firstGap += 1 }
            for gap in screenGaps[firstGap...] {
                if gap.lowerBound >= upper { break }
                if gap.lowerBound > lower { add(window, from: lower, to: gap.lowerBound) }
                lower = max(lower, gap.upperBound)
            }
            if lower < upper || (window.startDate == end && lower == upper) {
                add(window, from: lower, to: upper)
            }
        }
        self.unrecorded = unrecorded.filter { span in
            let lower = offset(for: span.startDate)
            let upper = offset(for: span.endDate ?? now)
            return Self.isDeleted(span) || !screenGaps.contains { $0.lowerBound <= lower && upper <= $0.upperBound }
        }.sorted { $0.startDate < $1.startDate }
    }

    /// Pauses that touch or overlap are one pause.
    private static func merged(_ pauses: [ClosedRange<Date>]) -> [ClosedRange<Date>] {
        var result: [ClosedRange<Date>] = []
        for pause in pauses.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, pause.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, pause.upperBound)
            } else {
                result.append(pause)
            }
        }
        return result
    }

    /// Subtract the ordered union of recordings from each screen pause. A point
    /// splits an empty stretch in two, with its own instant reachable from both sides.
    private mutating func indexCoverage(
        in pauses: [ClosedRange<TimeInterval>], recorded: [ClosedRange<Date>], frames: [Library.TimelineFrame], extending: Bool = false
    ) {
        for frame in frames where pictures[frame.displayID]?.last?.date != frame.date {
            pictures[frame.displayID, default: []].append(frame)
        }
        var index = 0
        for pause in pauses {
            var cursor = pause.lowerBound
            let lower = clockDate(at: cursor)
            let upper = clockDate(at: pause.upperBound)
            var endsWithSpan = false
            while index < recorded.count, recorded[index].upperBound < lower { index += 1 }
            if extending {
                // Continue the last empty stretch through the tick, unless a point
                // occupied its far end. A span ending at the tick excludes the tick.
                if let last = emptyStretches.last, last.upperBound == cursor, !recordedEnd {
                    cursor = last.lowerBound
                    emptyStretches.removeLast()
                    if gaps.last == last { gaps.removeLast() }
                } else {
                    endsWithSpan = !recordedEnd
                }
            } else if cursor > 0 {
                // A frame at a window's end still shows that window. Without
                // it, a new recording starting here owns the exact instant.
                let startsHere = index < recorded.count && recorded[index].lowerBound == lower
                if !startsHere || picture(at: lower, in: pause) != nil { exclusiveEnds.append(lower) }
            } else {
                recordedStart = recorded.first?.lowerBound == lower
            }
            while index < recorded.count {
                let range = recorded[index]
                if range.lowerBound > upper { break }
                if range.upperBound > lower || range.lowerBound == lower {
                    let next = offset(for: range.lowerBound)
                    if cursor < next {
                        addEmptyStretch(cursor...next, in: pause, afterSpan: endsWithSpan)
                    }
                    cursor = max(cursor, offset(for: range.upperBound))
                    endsWithSpan = range.upperBound > range.lowerBound
                }
                if range.upperBound > upper { break }
                index += 1
            }
            if cursor < pause.upperBound {
                addEmptyStretch(cursor...pause.upperBound, in: pause, afterSpan: endsWithSpan)
            }
            if pause.upperBound == duration {
                // The library adds a point at the limit for a span that continues.
                recordedEnd = recorded.last?.lowerBound == upper
            }
        }
    }

    private mutating func addEmptyStretch(
        _ stretch: ClosedRange<TimeInterval>, in pause: ClosedRange<TimeInterval>, afterSpan: Bool
    ) {
        // Every frame stamp is in the sweep. Between two successive stops a
        // held picture covers the whole interval or none of it. Avoid an empty
        // stretch for every pair of frames in a continuous run.
        let length = stretch.upperBound - stretch.lowerBound
        if length < Self.gapThreshold, !pictures.isEmpty,
           picture(at: clockDate(at: stretch.lowerBound + length / 2), in: pause) != nil { return }
        if afterSpan { exclusiveEnds.append(clockDate(at: stretch.lowerBound)) }
        emptyStretches.append(stretch)
        if length >= Self.gapThreshold { gaps.append(stretch) }
    }

    /// A write during an open pause can arrive late. Keep the earlier index and
    /// reread from just before the write, as if that were the preceding tick.
    private mutating func trimCoverage(to date: Date) {
        let cut = offset(for: date)
        let crossing = interior(of: emptyStretches, at: cut)
        while let last = emptyStretches.last, last.upperBound > cut { emptyStretches.removeLast() }
        if let crossing { emptyStretches.append(crossing.lowerBound...cut) }
        while let last = gaps.last, last.upperBound > cut { gaps.removeLast() }
        while let last = exclusiveEnds.last, last > date { exclusiveEnds.removeLast() }
        recordedEnd = crossing == nil && exclusiveEnds.last != date
        if exclusiveEnds.last == date { exclusiveEnds.removeLast() }
        for display in pictures.keys {
            while let last = pictures[display]?.last, last.date > date { pictures[display]?.removeLast() }
        }
    }

    /// Read the timeline in one turn of the library. While the same windows and
    /// screen pauses continue, only a pause at the live end can gain recordings.
    static func load(
        from library: isolated Library, since start: Date, through now: Date,
        extending previous: Self?, includeRecordedMoments: Bool = true
    ) throws -> Self {
        let revision = library.timelineRevision
        if includeRecordedMoments, var layout = previous, !layout.isEmpty, now >= layout.end, now < layout.nextGap {
            let changed = layout.revision.flatMap { library.earliestRecordingChange(since: $0) }
            let readFrom = min(layout.end, changed.map(Library.lastMoment(before:)) ?? layout.end)
            let last = layout.screenGaps.last
            let fixedThrough = layout.screenPauseContinues ? last?.lowerBound : last?.upperBound
            // The initial read also covered the time before the first recording.
            // A new earlier start or a change in a past pause needs a fresh layout.
            if !layout.waitingForPicture || changed == nil,
               readFrom >= layout.clockDate(at: fixedThrough ?? 0),
               try library.timelineContinues(from: readFrom, to: now, with: layout.continuing) {
                layout.revision = revision
                layout.pictureRevision = library.pictureRevision
                layout.extendedFrom = layout.end
                if layout.screenPauseContinues, let last {
                    let moments = try library.recordedMoments(in: [readFrom...now])
                    if readFrom < layout.end { layout.trimCoverage(to: readFrom) }
                    let lower = layout.offset(for: readFrom)
                    layout.duration = now.timeIntervalSince(layout.start)
                    layout.screenGaps[layout.screenGaps.count - 1] = last.lowerBound...layout.duration
                    layout.indexCoverage(in: [lower...layout.duration], recorded: moments.recorded, frames: moments.frames, extending: true)
                } else {
                    layout.duration = now.timeIntervalSince(layout.start)
                    if !layout.spans.isEmpty { layout.spans[layout.spans.count - 1].end = now }
                }
                return layout
            }
        }
        var layout = try TimelineLayout(
            windows: library.frontWindows(from: start, to: now),
            unrecorded: library.spans(from: start, to: now, kinds: ActivityController.unrecordedKinds).filter(ActivityController.isUnrecorded),
            since: start, now: now
        ) { pauses in
            try library.recordedMoments(in: pauses, includeActivity: includeRecordedMoments)
        }
        if includeRecordedMoments {
            try layout.indexPictureBreaks { try library.firstFrameDate(onOrAfter: $0) }
        }
        layout.revision = revision
        layout.pictureRevision = library.pictureRevision
        return layout
    }

    func offset(for date: Date) -> TimeInterval {
        min(max(date.timeIntervalSince(start), 0), duration)
    }

    /// Places a recorded moment back on the ruler. The last instant before a
    /// pause belongs to its edge, including when the edge is between two ticks.
    func offset(ofMoment date: Date) -> TimeInterval {
        guard let index = lastIndex(of: exclusiveEnds, where: { Library.lastMoment(before: $0) <= date }) else {
            return offset(for: date)
        }
        let edge = exclusiveEnds[index]
        return offset(for: Library.lastMoment(before: edge) == date ? edge : date)
    }

    /// The exact time on the ruler, including the boundaries of a pause.
    func clockDate(at offset: TimeInterval) -> Date {
        start.addingTimeInterval(min(max(offset, 0), duration))
    }

    /// The moment shown at a position. The start of a pause is the exclusive end
    /// of the recording to its left. Select its last instant, keeping the ruler and
    /// any frame stamped at that boundary in place. The other edge is inclusive.
    func date(at offset: TimeInterval) -> Date {
        let date = clockDate(at: offset)
        let time = date.timeIntervalSince1970
        guard let index = lastIndex(of: exclusiveEnds, where: { $0.timeIntervalSince1970 <= time }) else { return date }
        let end = exclusiveEnds[index]
        return end.timeIntervalSince1970 == time ? Library.lastMoment(before: end) : date
    }

    /// Keep the live edge's half-second tolerance, except when that would
    /// hide a recording inside a screen break.
    func isAtNow(_ offset: TimeInterval) -> Bool {
        guard offset >= duration - 0.5 else { return false }
        if clockDate(at: offset) >= end { return true }
        return screenPause(containing: offset) == nil || !hasRecording(at: offset)
    }

    /// Use the same stored clock precision as the gap test. A zoom round trip
    /// can put a lone event a fraction of a clock unit past a gap boundary.
    func playbackLimit(from offset: TimeInterval) -> Date {
        let date = clockDate(at: offset)
        guard gap(containing: offset) == nil else { return date }
        let previous = lastIndex(of: gaps, where: {
            clockDate(at: $0.lowerBound).timeIntervalSince1970 < date.timeIntervalSince1970
        })
        let next = (previous ?? -1) + 1
        return next < gaps.count ? clockDate(at: gaps[next].lowerBound) : end
    }

    /// The gap that `offset` lies strictly inside, if any.
    func gap(containing offset: TimeInterval) -> ClosedRange<TimeInterval>? {
        interior(of: gaps, at: offset)
    }

    /// A break starts with the first missing picture, regardless of its cause.
    /// The final frame can be stamped at the exact start. A closed interruption
    /// can also precede the first new frame. Two indexed seeks per interruption
    /// find those boundaries without loading pictures through an unchanged scene.
    private mutating func indexPictureBreaks(firstFrame: (Date) throws -> Date?) rethrows {
        var breaks = screenGaps.map {
            clockDate(at: $0.lowerBound)...(screenPauseContinues && $0.upperBound == duration ? .distantFuture : clockDate(at: $0.upperBound))
        }
        for interval in interruptions {
            let start = interval.lowerBound
            if try firstFrame(start)?.timeIntervalSince1970 == start.timeIntervalSince1970 {
                finalPictures.insert(start.timeIntervalSince1970)
            }
            var end = interval.upperBound
            if end != .distantFuture {
                if let next = try firstFrame(end) {
                    end = next
                } else {
                    waitingForPicture = true
                    end = .distantFuture
                }
            }
            breaks.append(start...end)
        }
        pictureBreaks = Self.merged(breaks)
    }

    /// The full screen break to describe, even across changes of reason and
    /// intermediate stops. An exact picture still belongs to its own instant.
    func pictureGap(containing offset: TimeInterval) -> ClosedRange<TimeInterval>? {
        guard offset >= 0, offset <= duration else { return nil }
        let time = clockDate(at: offset).timeIntervalSince1970
        guard let index = lastIndex(of: pictureBreaks, where: { $0.lowerBound.timeIntervalSince1970 <= time }) else { return nil }
        let gap = pictureBreaks[index]
        guard time < gap.upperBound.timeIntervalSince1970, !finalPictures.contains(time),
              detachedFrame(at: offset) == nil else { return nil }
        if time == gap.lowerBound.timeIntervalSince1970, date(at: offset) < clockDate(at: offset) { return nil }
        return self.offset(for: gap.lowerBound)...self.offset(for: gap.upperBound)
    }

    /// The screen breaks the playhead can be in next: the one at a moment or the last
    /// before it, the one after, and from inside a break the one before as well.
    func pictureGaps(nearest offset: TimeInterval) -> [ClosedRange<TimeInterval>] {
        let time = clockDate(at: min(max(offset, 0), duration)).timeIntervalSince1970
        let index = lastIndex(of: pictureBreaks, where: { $0.lowerBound.timeIntervalSince1970 <= time })
        var indices = [index, (index ?? -1) + 1].compactMap(\.self)
        if let index, time < pictureBreaks[index].upperBound.timeIntervalSince1970 { indices.append(index - 1) }
        return indices.filter(pictureBreaks.indices.contains).map {
            self.offset(for: pictureBreaks[$0].lowerBound)...self.offset(for: pictureBreaks[$0].upperBound)
        }
    }

    /// Only a picture of this run can show. The final timestamp of the
    /// previous run and the first one after a break each have their own frame.
    func recording(at date: Date) -> ClosedRange<Date> {
        let time = date.timeIntervalSince1970
        if finalPictures.contains(time) { return date...date }
        let prior = lastIndex(of: pictureBreaks, where: { $0.upperBound.timeIntervalSince1970 <= time })
        let lower = prior.map { pictureBreaks[$0].upperBound } ?? .distantPast
        let next = (prior ?? -1) + 1
        let upper = next < pictureBreaks.count ? pictureBreaks[next].lowerBound : .distantFuture
        return lower...upper
    }

    func canShow(_ frame: FrameReference, at date: Date) -> Bool {
        if let picture = detachedFrame(at: offset(for: date)) { return picture.id == frame.id }
        let run = recording(at: date)
        let time = frame.date.timeIntervalSince1970
        return run.lowerBound.timeIntervalSince1970 <= time && time <= run.upperBound.timeIntervalSince1970
    }

    func crossesInterruption(from first: Date, to second: Date) -> Bool {
        let lower = min(first, second).timeIntervalSince1970
        let upper = max(first, second).timeIntervalSince1970
        guard lower < upper,
              let index = lastIndex(of: pictureBreaks, where: { $0.lowerBound.timeIntervalSince1970 < upper })
        else { return false }
        let gap = pictureBreaks[index]
        if lower >= gap.upperBound.timeIntervalSince1970 { return false }
        if gap.lowerBound.timeIntervalSince1970 < lower, let prior = detachedFrame(at: offset(for: first)) {
            return prior.id != detachedFrame(at: offset(for: second))?.id
        }
        return true
    }

    /// The pause covering the picture. Without a frame on the outside of the
    /// timeline, the pause covers that edge too.
    func screenGap(containing offset: TimeInterval) -> ClosedRange<TimeInterval>? {
        guard let pause = screenPause(containing: offset), picture(at: clockDate(at: offset), in: pause) == nil else { return nil }
        return pause
    }

    /// Pick the latest picture that covers the moment, even if another display
    /// was active the last time a window was in front.
    func detachedFrame(at offset: TimeInterval) -> Library.TimelineFrame? {
        guard !pictures.isEmpty, let pause = screenPause(containing: offset) else { return nil }
        return picture(at: clockDate(at: offset), in: pause)
    }

    /// Two frames of one display keep the earlier picture visible between them
    /// unless recording stopped or the break reached the usual pause threshold.
    /// A lone still shows only at its own instant.
    private func picture(at date: Date, in pause: ClosedRange<TimeInterval>) -> Library.TimelineFrame? {
        let time = date.timeIntervalSince1970
        var best: Library.TimelineFrame?
        for frames in pictures.values {
            guard let i = lastIndex(of: frames, where: { $0.date.timeIntervalSince1970 <= time }) else { continue }
            let frame = frames[i]
            if frame.date.timeIntervalSince1970 != time {
                guard i + 1 < frames.count, frame.date >= clockDate(at: pause.lowerBound) else { continue }
                let next = frames[i + 1].date
                guard next <= clockDate(at: pause.upperBound), next.timeIntervalSince(frame.date) < Self.gapThreshold else { continue }
                // The final and first pictures of the windows on either side
                // belong to those windows, not to a run between them.
                if pause.lowerBound > 0, frame.date == clockDate(at: pause.lowerBound) { continue }
                if next == clockDate(at: pause.upperBound), pause.upperBound != duration || !screenPauseContinues { continue }
                if let j = lastIndex(of: interruptions, where: { $0.lowerBound < next }),
                   interruptions[j].upperBound > frame.date { continue }
            }
            if let best, (frame.date, frame.id) <= (best.date, best.id) { continue }
            best = frame
        }
        return best
    }

    private func screenPause(containing offset: TimeInterval) -> ClosedRange<TimeInterval>? {
        guard offset >= 0, offset <= duration, !screenGaps.isEmpty else { return nil }
        let date = clockDate(at: offset)
        let time = date.timeIntervalSince1970
        guard let index = lastIndex(of: screenGaps, where: { clockDate(at: $0.lowerBound).timeIntervalSince1970 <= time })
        else { return nil }
        let pause = screenGaps[index]
        if time == clockDate(at: pause.lowerBound).timeIntervalSince1970 {
            return self.date(at: offset) == date ? pause : nil
        }
        if screenPauseContinues, pause.upperBound == duration { return pause }
        return time < clockDate(at: pause.upperBound).timeIntervalSince1970 ? pause : nil
    }

    /// The part of the screen pause with nothing recorded, even when too short to skip.
    func emptyStretch(containing offset: TimeInterval) -> ClosedRange<TimeInterval>? {
        if offset == 0, !recordedStart, emptyStretches.first?.lowerBound == 0 { return emptyStretches.first }
        if offset == duration, screenPauseContinues, !recordedEnd, emptyStretches.last?.upperBound == duration {
            return emptyStretches.last
        }
        guard let stretch = interior(of: emptyStretches, at: offset), detachedFrame(at: offset) == nil else { return nil }
        return stretch
    }

    func hasRecording(at offset: TimeInterval) -> Bool {
        guard !isEmpty, offset >= 0, offset <= duration else { return false }
        if offset == 0, screenGaps.first?.lowerBound == 0 { return recordedStart }
        if offset == duration, screenPauseContinues { return recordedEnd }
        return emptyStretch(containing: offset) == nil
    }

    private func interior(of gaps: [ClosedRange<TimeInterval>], at offset: TimeInterval) -> ClosedRange<TimeInterval>? {
        guard let index = lastIndex(of: gaps, where: { $0.lowerBound < offset }), offset < gaps[index].upperBound
        else { return nil }
        // Scaling a position to points and back can move it a fraction of a clock
        // unit. The instant represented by an edge still belongs to the recording.
        let gap = gaps[index]
        let time = clockDate(at: offset).timeIntervalSince1970
        return time > clockDate(at: gap.lowerBound).timeIntervalSince1970 && time < clockDate(at: gap.upperBound).timeIntervalSince1970 ? gap : nil
    }

    /// Whether a span says that what was recorded then was deleted.
    static func isDeleted(_ span: SpanRecord) -> Bool {
        span.identifier == ActivityRecorder.logIdentifier
            && (try? JSONDecoder().decode([String: String].self, from: Data(span.value.utf8)))?["reason"] == ActivityRecorder.deletedReason
    }

    /// Reasons for a short interruption. A break that already cuts the bars
    /// has only the cover's own caption, and that its recordings were deleted.
    func unrecorded(at date: Date, pictureAt pictureDate: Date?) -> [SpanRecord] {
        let offset = date.timeIntervalSince(start)
        guard date < end else { return [] }
        let isInGap = screenGaps.contains { $0.contains(offset) }
        return unrecorded.prefix { $0.startDate.timeIntervalSince1970 <= date.timeIntervalSince1970 }
            .filter { $0.holds(date, pictureAt: pictureDate) && (!isInGap || Self.isDeleted($0)) }
    }

    /// The recorded moment nearest to `offset`: the offset itself, or the nearer edge of
    /// the gap it lies in.
    func nearestRecordedOffset(to offset: TimeInterval) -> TimeInterval {
        guard let gap = gap(containing: offset) else { return offset }
        return offset - gap.lowerBound <= gap.upperBound - offset ? gap.lowerBound : gap.upperBound
    }

    /// Where a movement from one offset to another ends when gaps are skipped: a movement
    /// that lands inside a gap continues to the gap's far side.
    func skippingGaps(from origin: TimeInterval, to destination: TimeInterval) -> TimeInterval {
        guard let gap = gap(containing: destination), destination != origin else { return destination }
        return destination > origin ? gap.upperBound : gap.lowerBound
    }

    /// Index of the last element satisfying a predicate that holds for a prefix of the elements.
    private func lastIndex<Element>(of elements: [Element], where predicate: (Element) -> Bool) -> Int? {
        var low = 0
        var high = elements.count
        while low < high {
            let middle = (low + high) / 2
            if predicate(elements[middle]) { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? low - 1 : nil
    }
}
