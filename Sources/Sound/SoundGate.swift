import Accelerate

/// Decides, one second at a time, whether sound is being recorded. A recording begins with
/// the first second that holds sound on any track, and ends after `silentSecondsToEnd`
/// seconds in a row without. Silence costs no disk, and a pause in speech does not cut a
/// recording in two.
///
/// A microphone always hears something: the room, the fan, its own noise, at a level that
/// depends on the device and its gain. So sound is not a fixed level but a rise above the
/// track's noise floor. This is the app's own rule, after the idea of minimum statistics
/// (Martin, 2001: noise is what remains in the quietest moments, since speech has pauses),
/// not that method, which tracks a smoothed spectrum band by band to subtract noise. Here the
/// floor is the quietest whole-band 32 ms frame of the last `floorSeconds`: a frame short
/// enough to fall between syllables and words, and a span long enough that a minute of steady
/// talk or music does not lift the floor to itself, while a new device's floor is followed
/// within a minute. A second holds sound when its loudest frame stands `riseAboveFloor` above
/// the floor, and above `silenceLevel`, below which a track is silent whatever its floor: the
/// Mac's sound while nothing plays is all zeros.
///
/// Only frames whose every sample came from a source count. A second in which a microphone
/// started or stopped has stretches where nothing came, held as zeros; such a frame is not a
/// measurement of the room, and a floor of zero would take any room noise for sound.
nonisolated struct SoundGate {
    /// Samples in a frame: 32 ms at `SoundTrack.sampleRate`.
    static let frameLength = 512
    /// How far above the noise floor a frame must rise to be sound: 15 dB, as a ratio of levels.
    /// Room noise varies by a few decibels from frame to frame; a voice across the room stands
    /// well above it.
    static let riseAboveFloor: Float = 5.62
    /// The level below which a frame is silence: −80 dBFS.
    static let silenceLevel: Float = 0.0001
    /// How many seconds the floor is taken over.
    static let floorSeconds = 60
    static let silentSecondsToEnd = 30

    enum Decision: Equatable {
        /// Nothing is recorded, and this second is not either.
        case skip
        /// A recording begins with this second.
        case begin
        /// This second belongs to the recording.
        case keep
        /// This second is the last of the recording.
        case end
    }

    private(set) var isRecording = false
    private var silentSeconds = 0
    /// The quietest frame of each of the last seconds, newest last, by track.
    private var quietest: [SoundTrack: [Float]] = [:]

    /// Decides about one second of each track. `heard` gives, for each track, the stretches of
    /// the second, in samples from its start, that came from a source; a track that is not in
    /// it was heard throughout.
    mutating func decide(_ tracks: [SoundTrack: [Float]], heard: [SoundTrack: [Range<Int>]] = [:]) -> Decision {
        var isSound = false
        for (track, samples) in tracks {
            let levels = Self.frameLevels(of: samples, within: heard[track] ?? [0..<samples.count])
            guard let loudest = levels.max(), let quietestNow = levels.min() else { continue }
            var history = quietest[track, default: []]
            history.append(quietestNow)
            if history.count > Self.floorSeconds { history.removeFirst(history.count - Self.floorSeconds) }
            quietest[track] = history
            let floor = history.min() ?? 0
            if loudest > max(floor * Self.riseAboveFloor, Self.silenceLevel) { isSound = true }
        }
        guard isRecording else {
            guard isSound else { return .skip }
            isRecording = true
            silentSeconds = 0
            return .begin
        }
        silentSeconds = isSound ? 0 : silentSeconds + 1
        guard silentSeconds >= Self.silentSecondsToEnd else { return .keep }
        isRecording = false
        return .end
    }

    /// Forgets the recording in progress, when it was ended for another reason. The noise
    /// floors stay.
    mutating func reset() {
        isRecording = false
        silentSeconds = 0
    }

    /// The level of each whole frame of `samples` that lies inside one of `within`, as its root
    /// mean square.
    static func frameLevels(of samples: [Float], within heard: [Range<Int>]) -> [Float] {
        stride(from: 0, to: samples.count - frameLength + 1, by: frameLength).compactMap { start in
            let frame = start..<(start + frameLength)
            guard heard.contains(where: { $0.lowerBound <= frame.lowerBound && $0.upperBound >= frame.upperBound }) else { return nil }
            return vDSP.rootMeanSquare(samples[frame])
        }
    }
}
