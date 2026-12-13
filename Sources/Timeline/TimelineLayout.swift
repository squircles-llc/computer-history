import Foundation

/// Maps between dates and positions along the timeline.
///
/// The timeline is uniform: a position is the time in seconds since the timeline's start,
/// so a pause in recording is as long on the timeline as it was on the clock. Pauses are
/// listed as `gaps`, which scrolling jumps across. A stretch without recording too short to
/// be a gap is joined to the frames around it, and kept in `unrecorded` so that the picture
/// shown there can say that it is older than the moment.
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

    /// A stretch without recording shorter than this is not a gap: the bar runs through
    /// it, and the picture shown there is the last one recorded before it.
    static let gapThreshold: TimeInterval = 240

    private(set) var spans: [Span] = []
    /// The stretches with no recording, as offsets, in order. The last one may end at `duration`.
    private(set) var gaps: [ClosedRange<TimeInterval>] = []
    /// The stretches in which the screen was not recorded that are not wholly inside a gap,
    /// in the order of their start.
    private(set) var unrecorded: [SpanRecord] = []
    /// The first recorded moment, where the timeline begins.
    private(set) var start = Date()
    private(set) var duration: TimeInterval = 0

    var end: Date { start.addingTimeInterval(duration) }
    /// A timeline consisting entirely of a pause still has a scale and room for markers.
    var isEmpty: Bool { duration == 0 && spans.isEmpty }
    /// When the final bar or gap alone grew, how far the drawing already reaches.
    private(set) var extendedFrom: Date?

    /// The rows that still ran at the end of the last read. While these alone continue,
    /// only the last bar or gap can grow, until a short pause becomes a gap.
    private var continuing: Set<Int64> = []
    private var nextGap = Date.distantFuture

    init() {}

    /// - Parameters:
    ///   - windows: The stretches during which a window was in front, in chronological order.
    ///   - unrecorded: The spans during which the screen was not recorded although a
    ///     window stayed in front (`ActivityController.isUnrecorded`): the Mac or its displays
    ///     asleep, recording paused, the app not running, the screen not available. One still
    ///     open runs up to `now`.
    ///   - now: The end of the timeline. A window still in front runs up to it.
    init(windows: [FrontWindowRecord], unrecorded: [SpanRecord] = [], now: Date) {
        start = windows.first?.startDate ?? now
        duration = max(now.timeIntervalSince(start), 0)
        for window in windows where window.endDate == nil { continuing.insert(window.id) }
        if let end = windows.last?.endDate, end + Self.gapThreshold > now {
            nextGap = end + Self.gapThreshold
        }
        for span in unrecorded where span.endDate == nil {
            continuing.insert(span.id)
            let gap = max(start, span.startDate) + Self.gapThreshold
            if gap > now { nextGap = min(nextGap, gap) }
        }
        var bars: [Span] = []
        func range(of span: SpanRecord) -> ClosedRange<TimeInterval> {
            let lower = offset(for: span.startDate)
            return lower...max(offset(for: span.endDate ?? now), lower)
        }
        var pauses: [ClosedRange<TimeInterval>] = unrecorded.map(range(of:)).filter {
            $0.upperBound - $0.lowerBound >= Self.gapThreshold
        }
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
            bars.append(Span(
                bundleID: first.bundleID, appName: first.appName, start: first.startDate, end: end,
                offset: first.startDate.timeIntervalSince(start)
            ))
            if isFollowedByGap {
                pauses.append(end.timeIntervalSince(start)...following.timeIntervalSince(start))
            }
            index = next
        }
        // Pauses that touch or overlap are one gap.
        for pause in pauses.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = gaps.last, pause.lowerBound <= last.upperBound {
                gaps[gaps.count - 1] = last.lowerBound...max(last.upperBound, pause.upperBound)
            } else {
                gaps.append(pause)
            }
        }
        func add(_ span: Span) {
            var span = span
            if let last = spans.last, last.offset == span.offset { span.ordinal = last.ordinal + 1 }
            spans.append(span)
        }
        // A bar shows only where there was recording: gaps are cut out of it.
        for bar in bars {
            var lower = bar.offset
            let upper = bar.offset + bar.duration
            for gap in gaps where gap.upperBound > lower && gap.lowerBound < upper {
                if gap.lowerBound > lower { add(bar.cut(from: lower, to: gap.lowerBound, layoutStart: start)) }
                lower = max(lower, gap.upperBound)
            }
            if lower < upper || (bar.duration == 0 && lower == bar.offset) {
                add(bar.cut(from: lower, to: upper, layoutStart: start))
            }
        }
        let gaps = gaps
        self.unrecorded = unrecorded.filter { span in
            let range = range(of: span)
            return !gaps.contains { $0.lowerBound <= range.lowerBound && range.upperBound <= $0.upperBound }
        }.sorted { $0.startDate < $1.startDate }
    }

    /// Reads the timeline in one turn of the library. While the overlay is open the
    /// time index need only tell what ran since the last read. A change to the front
    /// window or a pause needs the same layout as opening the overlay anew.
    static func load(from library: isolated Library, since start: Date, through now: Date, extending previous: Self?) throws -> Self {
        if var layout = previous, now >= layout.end, now < layout.nextGap,
           try library.timelineContinues(from: layout.end, to: now, with: layout.continuing) {
            layout.extendedFrom = layout.end
            if layout.isEmpty {
                layout.start = now
            } else if let last = layout.gaps.last, last.upperBound == layout.duration {
                layout.gaps[layout.gaps.count - 1] = last.lowerBound...now.timeIntervalSince(layout.start)
            } else if !layout.spans.isEmpty {
                layout.spans[layout.spans.count - 1].end = now
            }
            layout.duration = now.timeIntervalSince(layout.start)
            return layout
        }
        return try TimelineLayout(
            windows: library.frontWindows(from: start, to: now),
            unrecorded: library.spans(from: start, to: now, kinds: ActivityController.unrecordedKinds).filter(ActivityController.isUnrecorded),
            now: now
        )
    }

    func offset(for date: Date) -> TimeInterval {
        min(max(date.timeIntervalSince(start), 0), duration)
    }

    /// Places a recorded moment back on the ruler. The last instant before a
    /// pause belongs to its edge, including when the edge is between two ticks.
    func offset(ofMoment date: Date) -> TimeInterval {
        guard let index = lastIndex(of: gaps, where: { Library.lastMoment(before: clockDate(at: $0.lowerBound)) <= date })
        else { return offset(for: date) }
        let edge = gaps[index].lowerBound
        return Library.lastMoment(before: clockDate(at: edge)) == date ? edge : offset(for: date)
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
        guard time > start.timeIntervalSince1970,
              let index = lastIndex(of: gaps, where: { clockDate(at: $0.lowerBound).timeIntervalSince1970 <= time }) else { return date }
        let end = clockDate(at: gaps[index].lowerBound)
        return end.timeIntervalSince1970 == time ? Library.lastMoment(before: end) : date
    }

    /// The gap that `offset` lies strictly inside, if any.
    func gap(containing offset: TimeInterval) -> ClosedRange<TimeInterval>? {
        guard let index = lastIndex(of: gaps, where: { $0.lowerBound < offset }), offset < gaps[index].upperBound
        else { return nil }
        // Scaling a position to points and back can move it a fraction of a clock
        // unit. The instant represented by an edge still belongs to the recording.
        let gap = gaps[index]
        let time = clockDate(at: offset).timeIntervalSince1970
        return time > clockDate(at: gap.lowerBound).timeIntervalSince1970 && time < clockDate(at: gap.upperBound).timeIntervalSince1970 ? gap : nil
    }

    /// The stretches without recording that a moment lies in, where the timeline joins them to
    /// the frames around them: the picture shown at the moment is the last one taken before
    /// it. A stretch holds its start and not its end, where recording was on again. Empty in a
    /// gap and at its edges, where the gap's own picture says that nothing was recorded.
    func unrecorded(at date: Date) -> [SpanRecord] {
        let offset = date.timeIntervalSince(start)
        guard !gaps.contains(where: { $0.contains(offset) }) else { return [] }
        return unrecorded.prefix { $0.startDate <= date }.filter { date < ($0.endDate ?? start.addingTimeInterval(duration)) }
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

private nonisolated extension TimelineLayout.Span {
    /// The part of the bar between two offsets.
    func cut(from lower: TimeInterval, to upper: TimeInterval, layoutStart: Date) -> TimelineLayout.Span {
        TimelineLayout.Span(
            bundleID: bundleID, appName: appName, start: layoutStart.addingTimeInterval(lower),
            end: layoutStart.addingTimeInterval(upper), offset: lower
        )
    }
}
