/// The samples of one source, lined up by time at `SoundTrack.sampleRate`. Samples that come
/// after a gap follow silence; samples that overlap what is there already are dropped. So a
/// track keeps its place in time whatever its source does. The timeline also keeps where
/// samples came, so that the silence put in a gap is never taken for silence that was heard.
nonisolated struct SoundTimeline {
    /// The position, counted in samples from the recorder's start, of the first sample held.
    private(set) var start: Int
    private var samples: [Float] = []
    /// Where samples came from the source, in order and apart from each other.
    private var heard: [Range<Int>] = []

    init(start: Int) {
        self.start = start
    }

    /// The position just after the last sample held.
    var end: Int { start + samples.count }

    /// The first sample that came from the source, beyond any padding.
    var firstHeard: Int? { heard.first?.lowerBound }

    /// Places samples that began at `position`.
    mutating func place(_ new: [Float], at position: Int) {
        var new = ArraySlice(new)
        var position = position
        if position < end {
            new = new.dropFirst(end - position)
            position = end
        }
        guard !new.isEmpty else { return }
        if position > end { samples.append(contentsOf: repeatElement(0, count: position - end)) }
        samples.append(contentsOf: new)
        let placed = position..<(position + new.count)
        if let last = heard.last, last.upperBound == placed.lowerBound {
            heard[heard.count - 1] = last.lowerBound..<placed.upperBound
        } else {
            heard.append(placed)
        }
    }

    /// Removes and returns the samples before `position`, with silence where none came, and
    /// the stretches of them that came from the source, in positions.
    mutating func take(upTo position: Int) -> (samples: [Float], heard: [Range<Int>]) {
        let count = max(position - start, 0)
        var taken = Array(samples.prefix(count))
        if taken.count < count { taken.append(contentsOf: repeatElement(0, count: count - taken.count)) }
        let takenHeard = heard.compactMap { range -> Range<Int>? in
            let clamped = range.clamped(to: start..<max(position, start))
            return clamped.isEmpty ? nil : clamped
        }
        samples.removeFirst(min(count, samples.count))
        start += count
        drop(before: start)
        return (taken, takenHeard)
    }

    /// Drops the samples before `position`, for a stretch that is not recorded.
    mutating func skip(to position: Int) {
        guard position > start else { return }
        samples.removeFirst(min(position - start, samples.count))
        start = position
        drop(before: start)
    }

    private mutating func drop(before position: Int) {
        heard = heard.compactMap { range in
            range.upperBound <= position ? nil : max(range.lowerBound, position)..<range.upperBound
        }
    }
}
