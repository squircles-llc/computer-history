/// The sealed chunks whose movies could not be decoded for work on their stored frames, such as
/// reading their text or looking for their pictures.
///
/// A failure can pass: the file may be busy, the decoder not available for the moment, or
/// the disk away. So the frames of such a chunk go on waiting, and the chunk is tried again
/// by a later pass once a pause has passed. Its frames are given up only when
/// `MeasuringAttempts` takes the movie for one that cannot be read, so a damaged movie is
/// tried a few times and not for ever. A file that is read and does not hold a frame is a
/// final answer, not a failure. The next launch starts afresh.
nonisolated struct ChunkDecodingFailures {
    private struct Failure {
        var attempts = MeasuringAttempts()
        var retryDate: ContinuousClock.Instant
    }

    /// By the chunk's relative path: a chunk written again is another file, and starts afresh.
    private var chunks: [String: Failure] = [:]

    /// Whether the chunk at `relativePath` failed and is not tried again yet: its frames wait.
    func isPaused(_ relativePath: String, at now: ContinuousClock.Instant) -> Bool {
        chunks[relativePath].map { now < $0.retryDate } ?? false
    }

    /// The chunk at `relativePath` could not be decoded. It is not tried again for `pause`.
    /// - Returns: Whether its frames are given up: the movie is taken for one that cannot be read.
    mutating func failed(
        _ relativePath: String, _ error: any Error, at now: ContinuousClock.Instant, lastSaved: ContinuousClock.Instant?, pause: Duration
    ) -> Bool {
        var failure = chunks[relativePath] ?? Failure(retryDate: now)
        let isGivenUp = failure.attempts.failed(error, at: now, lastSaved: lastSaved, pause: pause)
        failure.retryDate = now + pause
        chunks[relativePath] = isGivenUp ? nil : failure
        return isGivenUp
    }

    /// The chunk at `relativePath` was decoded to the last frame asked for.
    mutating func succeeded(_ relativePath: String) {
        chunks[relativePath] = nil
    }
}
