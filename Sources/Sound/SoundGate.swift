import Accelerate

/// Decides, one second at a time, whether sound is being recorded. A recording begins with
/// the first second that holds sound on any track, and ends after `silentSecondsToEnd`
/// seconds in a row without. Silence costs no disk, and a pause in speech does not cut a
/// recording in two.
///
/// A microphone always hears something: the room, the fan, its own noise, at a level that
/// depends on the device and its gain. So sound is not a fixed level but a rise above the
/// track's noise floor. The floor is the quietest 32 ms frame of the last minute, the way
/// minimum statistics tracks noise (Martin, 2001): speech has pauses between syllables and
/// words, noise is there in all of them. A second holds sound when its loudest frame stands
/// `riseAboveFloor` above the floor, and above `silenceLevel`, below which a track is
/// silent whatever its floor: the Mac's sound while nothing plays is all zeros.
nonisolated struct SoundGate {
    /// Samples in a frame: 32 ms at `SoundTrack.sampleRate`.
    static let frameLength = 512
    /// How far above the noise floor a frame must rise to be sound: 15 dB, as a ratio of levels.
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

    /// Decides about one second of each track.
    mutating func decide(_ tracks: [SoundTrack: [Float]]) -> Decision {
        var isSound = false
        for (track, samples) in tracks {
            let levels = Self.frameLevels(of: samples)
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

    /// The level of each whole frame of `samples`, as its root mean square.
    static func frameLevels(of samples: [Float]) -> [Float] {
        stride(from: 0, to: samples.count - frameLength + 1, by: frameLength).map {
            vDSP.rootMeanSquare(samples[$0..<($0 + frameLength)])
        }
    }

    /// Whether `samples` are silence throughout: nothing reached `silenceLevel`.
    static func isSilent(_ samples: [Float]) -> Bool {
        vDSP.maximumMagnitude(samples) <= silenceLevel
    }
}
