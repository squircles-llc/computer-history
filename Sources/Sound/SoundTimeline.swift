/// The samples of one source, lined up by time at `SoundTrack.sampleRate`. Samples that come
/// after a gap follow silence; samples that overlap what is there already are dropped. So a
/// track keeps its place in time whatever its source does.
nonisolated struct SoundTimeline {
    /// The position, counted in samples from the recorder's start, of the first sample held.
    private(set) var start: Int
    private var samples: [Float] = []

    init(start: Int) {
        self.start = start
    }

    /// The position just after the last sample held.
    var end: Int { start + samples.count }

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
    }

    /// Removes and returns the samples before `position`, with silence where none came.
    mutating func take(upTo position: Int) -> [Float] {
        let count = max(position - start, 0)
        var taken = Array(samples.prefix(count))
        if taken.count < count { taken.append(contentsOf: repeatElement(0, count: count - taken.count)) }
        samples.removeFirst(min(count, samples.count))
        start += count
        return taken
    }

    /// Drops the samples before `position`, for a stretch that is not recorded.
    mutating func skip(to position: Int) {
        guard position > start else { return }
        samples.removeFirst(min(position - start, samples.count))
        start = position
    }
}
