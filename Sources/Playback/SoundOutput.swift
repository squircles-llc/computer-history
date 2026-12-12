import Foundation

/// Where played sound goes to be heard: mono samples at `SoundTrack.sampleRate`, in order.
/// The app gives the Mac's sound output; a test gives its own, so that it makes no sound.
nonisolated protocol SoundOutput: AnyObject, Sendable {
    func start() throws
    /// Stops the output at once; what waits is not heard. Stop it once what waits is heard,
    /// after a `flush`, so that the sound ends faded.
    func stop()
    /// Lets go of what waits, but for its first `PlaybackTime.fadeLength` samples, which are
    /// heard faded out to silence: sound cut in the middle of a wave would click. The output
    /// stays started, and its count of what is heard starts over after the fade.
    func flush()
    /// Has `samples` heard after everything given before.
    func enqueue(_ samples: [Float])
    /// How many of the samples given have not been heard yet.
    var waitingSampleCount: Int { get }
    /// How many of the samples given since the output was started or last flushed are heard
    /// at a time on the host's clock, in seconds as `CACurrentMediaTime` counts them. The
    /// count is the output's own, so it is the sound's place whatever the clocks of the
    /// Mac and of the device do; it has parts of a sample, never goes back and is never
    /// more than was given.
    func heardSampleCount(at hostTime: TimeInterval) -> Double
    /// What the output played since the last call, in pieces, each with the host time it was
    /// played at; for the recording of what this app plays (`SoundTrack.played`). An output
    /// that plays at no time on the host's clock gives none.
    func takePlayed() -> [PlayedSound]
}

/// Samples an output played, mono at `SoundTrack.sampleRate`, from a time on the host's clock
/// in its ticks (`mach_absolute_time`), as a device stamps what it hears.
nonisolated struct PlayedSound: Sendable, Equatable {
    let samples: [Float]
    let hostTime: UInt64
}

