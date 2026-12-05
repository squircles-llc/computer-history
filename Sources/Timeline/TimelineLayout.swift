import Foundation

/// Maps between dates and positions along the timeline.
///
/// The timeline is uniform: a position is the time in seconds since the timeline's start,
/// so a pause in recording is as long on the timeline as it was on the clock. Pauses are
/// listed as `gaps`, which scrolling jumps across.
nonisolated struct TimelineLayout {
    /// A run of consecutive segments of the same app, drawn as one bar.
    struct Span {
        let bundleID: String
        let appName: String
        let start: Date
        let end: Date
        /// Offset of `start` from the beginning of the layout.
        let offset: TimeInterval

        var duration: TimeInterval { end.timeIntervalSince(start) }
    }

    /// A pause in recording longer than this is a gap. The same interval ends a segment
    /// while recording.
    private static let gapThreshold = CapturePipeline.segmentContinuationInterval
    /// A segment that ends at a gap is drawn this much past its last frame.
    private static let tail: TimeInterval = 2

    private(set) var spans: [Span] = []
    /// The stretches with no recording, as offsets, in order. The last one may end at `duration`.
    private(set) var gaps: [ClosedRange<TimeInterval>] = []
    /// The first recorded moment, where the timeline begins.
    private(set) var start = Date()
    private(set) var duration: TimeInterval = 0

    init() {}

    /// - Parameters:
    ///   - segments: Segments in chronological order.
    ///   - now: The end of the timeline. Recording that reaches close to it is extended up to it.
    init(segments: [SegmentRecord], now: Date) {
        start = segments.first?.startDate ?? now
        duration = max(now.timeIntervalSince(start), 0)
        var index = 0
        while index < segments.count {
            let first = segments[index]
            var end = first.endDate
            // Absorb following segments of the same app that continue without a gap.
            var next = index + 1
            while next < segments.count, segments[next].bundleID == first.bundleID,
                  segments[next].startDate.timeIntervalSince(end) < Self.gapThreshold {
                end = max(end, segments[next].endDate)
                next += 1
            }
            // The bar runs until the next app takes over, unless recording paused in between.
            let following = next < segments.count ? segments[next].startDate : now
            let isFollowedByGap = following.timeIntervalSince(end) >= Self.gapThreshold
            end = isFollowedByGap ? min(end + Self.tail, following) : following
            let span = Span(
                bundleID: first.bundleID, appName: first.appName, start: first.startDate, end: max(end, first.startDate),
                offset: first.startDate.timeIntervalSince(start)
            )
            spans.append(span)
            if isFollowedByGap {
                gaps.append((span.offset + span.duration)...following.timeIntervalSince(start))
            }
            index = next
        }
    }

    func offset(for date: Date) -> TimeInterval {
        min(max(date.timeIntervalSince(start), 0), duration)
    }

    func date(at offset: TimeInterval) -> Date {
        start.addingTimeInterval(min(max(offset, 0), duration))
    }

    /// The gap that `offset` lies strictly inside, if any.
    func gap(containing offset: TimeInterval) -> ClosedRange<TimeInterval>? {
        guard let index = lastIndex(of: gaps, where: { $0.lowerBound < offset }), offset < gaps[index].upperBound
        else { return nil }
        return gaps[index]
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
