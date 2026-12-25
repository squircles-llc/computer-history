/// The sealed chunks whose movies could not be decoded for work on their stored frames, such as
/// reading their text or looking for their pictures. One record serves all such work
/// (`Library.chunkDecoding`), so that what one indexer decodes vouches for the decoder to the other.
///
/// A failure can pass: the file may be busy, the decoder not available for a while, or the disk
/// away. So the frames of such a chunk go on waiting, and the chunk is tried again by a later
/// pass once a pause has passed. A failure counts against the movie only when another chunk was
/// decoded to its end since the movie's attempt before: then the decoder works, as a save shows
/// that the disk works. While no chunk can be decoded, however long, no frame is given up; a lone
/// damaged movie waits until another chunk is decoded. Its frames are given up when
/// `MeasuringAttempts` takes the movie, by the failures that count, for one that cannot be read,
/// so a damaged movie among movies that are decoded is tried a few times and not for ever. A file
/// that is read and does not hold a frame, or is empty or gone, is a final answer, not a failure.
/// The next launch starts afresh.
nonisolated struct ChunkDecodingFailures {
    private struct Failure {
        var attempts = MeasuringAttempts()
        var lastAttempt: ContinuousClock.Instant
        var retryDate: ContinuousClock.Instant
    }

    /// By the chunk's relative path: a chunk written again is another file, and starts afresh.
    private var chunks: [String: Failure] = [:]
    /// When a chunk was last decoded to the last frame asked for.
    private var lastDecoded: ContinuousClock.Instant?

    /// Whether the chunk at `relativePath` failed and is not tried again yet: its frames wait.
    func isPaused(_ relativePath: String, at now: ContinuousClock.Instant) -> Bool {
        chunks[relativePath].map { now < $0.retryDate } ?? false
    }

    /// The chunk at `relativePath` could not be decoded. It is not tried again for `pause`.
    /// - Returns: Whether its frames are given up: the movie is taken for one that cannot be read.
    mutating func failed(
        _ relativePath: String, _ error: any Error, at now: ContinuousClock.Instant, lastSaved: ContinuousClock.Instant?, pause: Duration
    ) -> Bool {
        let earlier = chunks[relativePath]
        var failure = earlier ?? Failure(lastAttempt: now, retryDate: now)
        // Without an attempt before, any chunk decoded in this run vouches for the decoder.
        let decoderWorks = lastDecoded.map { decoded in earlier.map { $0.lastAttempt < decoded } ?? true } ?? false
        let isGivenUp = decoderWorks && failure.attempts.failed(error, at: now, lastSaved: lastSaved, pause: pause)
        failure.lastAttempt = now
        failure.retryDate = now + pause
        chunks[relativePath] = isGivenUp ? nil : failure
        return isGivenUp
    }

    /// The chunk at `relativePath` was read to the last frame asked for: decoded, or found to hold
    /// none, which says nothing about the decoder.
    mutating func succeeded(_ relativePath: String, decoded: Bool, at now: ContinuousClock.Instant) {
        chunks[relativePath] = nil
        if decoded { lastDecoded = now }
    }
}
