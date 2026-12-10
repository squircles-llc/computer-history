/// Decides where in the recorded sound each frame of playback is taken from, so that the
/// sound follows the timeline: while the user moves the timeline, the sound passes as the
/// playhead passes over it; while the timeline rests, the sound goes on at its own speed.
///
/// The playhead comes in steps (a scroll event, a point of the scroll view), so the sound
/// does not jump to each step: its place is brought to the playhead's by critically damped
/// smoothing (Lowe, "Critically Damped Ease-In/Ease-Out Smoothing", Game Programming Gems 4,
/// 2004), which reaches a target without overshoot and takes on its speed.
nonisolated struct PlayheadFollower {
    /// What the next stretch of output is made from.
    enum Step: Equatable {
        /// A frame of the sound at `position`, read forward (1) or backward (−1).
        case frame(position: Int, direction: Int)
        /// Nothing: the sound stands still, passes too fast or too slowly to be heard as
        /// sound, or has reached the end of what may be played.
        case silence
    }

    /// The speeds at which sound is played, as multiples of its own speed: the range of
    /// the system's own time and pitch units (`AVAudioUnitTimePitch`, 1/32 to 32).
    static let rates: ClosedRange<Double> = (1.0 / 32)...32
    /// About how long the sound takes to reach the playhead, in seconds.
    static let smoothingTime = 0.1

    let sampleRate: Double
    /// The place in the sound that is played next, in samples.
    private(set) var position: Double
    /// How fast the place moves while it follows the playhead, in samples per second.
    private var velocity = 0.0
    /// The playhead's place while the user moves it.
    private var target: Double?
    /// The place at which playing at the sound's own speed stops: the end of the
    /// recording that the playhead is in.
    var limit: Double

    init(sampleRate: Int, position: Double, limit: Double) {
        self.sampleRate = Double(sampleRate)
        self.position = position
        self.limit = limit
    }

    /// The user moved the playhead to `target` by scrolling or dragging.
    mutating func scrub(to target: Double) {
        self.target = target
    }

    /// The playhead went to `position` at once.
    mutating func seek(to position: Double) {
        self.position = position
        velocity = 0
        target = nil
    }

    /// The user stopped moving the playhead: the sound goes on from where it is.
    mutating func rest() {
        target = nil
        velocity = 0
    }

    /// Whether the sound follows the user's movement now.
    var isScrubbing: Bool { target != nil }

    /// How fast the sound passes now, as a multiple of its own speed; negative backward.
    var rate: Double {
        target != nil ? velocity / sampleRate : position < limit ? 1 : 0
    }

    /// The step for the next `count` samples of output.
    /// - Parameter continuation: Where the frame after the last one played starts when the
    ///   sound goes on unchanged, which playing at its own speed keeps to.
    mutating func step(count: Int, continuation: Int?) -> Step {
        guard let target else {
            guard position < limit else { return .silence }
            if let continuation, abs(Double(continuation) - position) <= Double(count) { position = Double(continuation) }
            defer { position += Double(count) }
            return .frame(position: Int(position.rounded()), direction: 1)
        }
        // One step of the smoothing, as published: an approximation of the exponential
        // that is exact enough for steps much shorter than the smoothing time.
        let interval = Double(count) / sampleRate
        let omega = 2 / Self.smoothingTime
        let x = omega * interval
        let decay = 1 / (1 + x + 0.48 * x * x + 0.235 * x * x * x)
        let change = position - target
        let temporary = (velocity + omega * change) * interval
        velocity = (velocity - omega * temporary) * decay
        let place = position
        position = target + (change + temporary) * decay
        guard Self.rates.contains(abs(velocity) / sampleRate) else { return .silence }
        return .frame(position: Int(place.rounded()), direction: velocity < 0 ? -1 : 1)
    }
}
