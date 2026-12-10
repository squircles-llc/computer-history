/// The samples of a track from `start` on, counted from the track's start: what is kept of a
/// track that is read a piece at a time.
nonisolated struct TrackSamples: Sendable, Equatable {
    private(set) var start: Int
    private(set) var samples: [Float]

    init(start: Int = 0, samples: [Float] = []) {
        self.start = start
        self.samples = samples
    }

    /// The position after the last sample held.
    var end: Int { start + samples.count }

    subscript(range: Range<Int>) -> ArraySlice<Float> {
        precondition(range.lowerBound >= start && range.upperBound <= end, "\(range) is not within \(start)..<\(end)")
        return samples[(range.lowerBound - start)..<(range.upperBound - start)]
    }

    mutating func append(_ more: [Float]) {
        samples.append(contentsOf: more)
    }

    /// Lets go of the samples before `position`.
    mutating func drop(before position: Int) {
        let count = min(max(0, position - start), samples.count)
        guard count > 0 else { return }
        samples.removeFirst(count)
        start += count
    }
}
