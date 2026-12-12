import Foundation

/// The recorded sound as playback reads it: one line of samples at `SoundTrack.sampleRate`
/// in which sample `n` is the moment `n / sampleRate` seconds after the reference date,
/// cut into blocks of `blockLength`.
nonisolated protocol PlaybackSource: Sendable {
    /// The sound of block `index`, `blockLength` samples, or `nil` when nothing in it may be
    /// heard: nothing was recorded then, or it cannot be read. When the task that asks is
    /// cancelled, the reading ends at once and what it returns is not used. A block may go on
    /// for `fadeLength` samples past its end, as its own making gives the next block's start,
    /// which the player crosses over from (`SoundPlayer`).
    func block(_ index: Int) async -> [Float]?
}

nonisolated enum PlaybackTime {
    /// 16.4 s: long enough that a file is opened seldom, short enough to be read at once.
    static let blockLength = 1 << 18
    /// How many samples a sound fades in over where it begins, and out over where it is let
    /// go of: 10 ms. Sound that begins or ends in the middle of a wave clicks; a linear ramp
    /// this long makes no click and is short enough that the sound starts and ends when the
    /// user asks.
    static let fadeLength = SoundTrack.sampleRate / 100

    static func sample(at date: Date) -> Double {
        date.timeIntervalSinceReferenceDate * Double(SoundTrack.sampleRate)
    }

    static func date(ofSample sample: Double) -> Date {
        Date(timeIntervalSinceReferenceDate: sample / Double(SoundTrack.sampleRate))
    }
}
