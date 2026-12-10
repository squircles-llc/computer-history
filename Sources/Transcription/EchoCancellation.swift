import Accelerate

/// Takes out of a sound's microphone track what the microphone heard of the Mac's own sound,
/// so that a transcript of the microphone does not repeat what the speakers played. It works
/// on the stored tracks when the sound is transcribed: the Mac's sound is the reference.
///
/// The microphone hears the speakers later than the Mac played them, by the output device's
/// buffering and the air. That delay is found over the recording (`EchoDelay`), and the
/// reference is moved later by it less `margin`, so that the echo starts within the canceller's
/// reach. Where the Mac played nothing, the microphone is kept as it is, so that what was
/// said there is transcribed exactly as heard, and the canceller costs nothing while the Mac
/// is silent, which is most of the time: it runs only over the stretches in which the moved
/// reference holds sound, each to `tail` past its last sound, each a run of its own.
///
/// The track is cleaned from its start, a piece at a time, while the sound may still be being
/// recorded: a run goes on from one piece to the next with its memory, as one run over the
/// whole stretch does. The delay is given with each piece, for the samples from there on: a
/// delay found anew as more of the recording is known moves the reference from there, and the
/// run goes on through the change, as it goes on through any change of the echo's path.
///
/// The sound of an excluded app is not in the Mac's track, so its echo stays.
nonisolated struct EchoCancellation: Sendable {
    /// How much less than the delay found the reference is moved: 50 ms, so that the start of
    /// the echo's path stays inside what the canceller sees at once.
    static let margin = SoundTrack.sampleRate / 20
    /// How long the canceller runs on after the reference's last sound: 0.5 s, for the room's
    /// echo of it to die away.
    static let tail = SoundTrack.sampleRate / 2
    /// The step in which the reference is looked at for sound, from the track's start: the
    /// canceller's own step. Given whole steps, the canceller settles its output as far as its
    /// input goes.
    static let step = DTLNEchoCanceller.blockShift

    /// The microphone's samples cleaned so far and not yet taken.
    private var cleaned = TrackSamples()
    /// The stretches that went through the canceller and end after the first sample not yet
    /// taken; the last ends at `position` while its run goes on.
    private var stretches: [Range<Int>] = []
    /// The run over the stretch the cleaning is in, if it is in one.
    private var run: (any EchoCancellerRun)?
    /// Where the stretch the cleaning is in ends, unless the reference holds sound again by then.
    private var reach = 0

    init() {}

    /// The position up to which the track is cleaned.
    var position: Int { cleaned.end }

    /// Cleans the microphone from `position` to `end`, a whole number of steps from the start
    /// unless the track ends there (`isEnd`), against `system` moved by `delay`. With no delay
    /// to use, as when the Mac or the microphone was silent so far, the samples are kept as they
    /// are. `microphone` must hold the samples from `position` to `end`, and `system` from
    /// `EchoDelay.longest` before `position`.
    mutating func clean(
        to end: Int, microphone: TrackSamples, system: TrackSamples, delay: Int?, isEnd: Bool, with canceller: any EchoCanceller
    ) async throws {
        precondition(isEnd || end % Self.step == 0)
        let start = position
        if start < end {
            let reference = delay.map { Self.moved(system, later: max(0, $0 - Self.margin), over: start..<end) }
                ?? [Float](repeating: 0, count: end - start)
            // Where the samples given to the run and not yet run start.
            var pending: Int?
            for first in stride(from: start, to: end, by: Self.step) {
                let last = min(first + Self.step, end)
                if vDSP.maximumMagnitude(reference[(first - start)..<(last - start)]) > 0 {
                    // Sound in the reference: a stretch begins, or goes on if this joins it.
                    if run != nil, first > reach {
                        try await runPending(&pending, to: first, microphone: microphone, reference: reference, from: start)
                        finishRun()
                    }
                    if run == nil {
                        run = canceller.run()
                        stretches.append(first..<first)
                    }
                    if pending == nil { pending = first }
                    reach = last + Self.tail
                } else if run != nil, first < reach {
                    // The stretch's tail: the run goes on, to the tail's end.
                    if pending == nil { pending = first }
                    if reach < last {
                        try await runPending(&pending, to: reach, microphone: microphone, reference: reference, from: start)
                        finishRun()
                        cleaned.append(Array(microphone[reach..<last]))
                    }
                } else {
                    if run != nil {
                        try await runPending(&pending, to: first, microphone: microphone, reference: reference, from: start)
                        finishRun()
                    }
                    cleaned.append(Array(microphone[first..<last]))
                }
            }
            try await runPending(&pending, to: end, microphone: microphone, reference: reference, from: start)
            if run != nil, let last = stretches.last { stretches[stretches.count - 1] = last.lowerBound..<end }
        }
        if isEnd { finishRun() }
    }

    /// The cleaned samples of `range`, which must be cleaned and not yet taken.
    func samples(_ range: Range<Int>) -> ArraySlice<Float> {
        cleaned[range]
    }

    /// Takes the cleaned samples of `range`, which starts at the first sample not yet taken,
    /// and the stretches of it that went through the canceller.
    mutating func take(_ range: Range<Int>) -> (samples: [Float], cleaned: [Range<Int>]) {
        precondition(range.lowerBound == cleaned.start)
        let samples = Array(cleaned[range])
        let within = stretches.filter { $0.overlaps(range) }.map { $0.clamped(to: range) }
        cleaned.drop(before: range.upperBound)
        let open = run == nil ? nil : stretches.last
        stretches.removeAll { $0.upperBound <= range.upperBound && $0 != open }
        return (samples, within)
    }

    /// Gives the run the samples from `pending` to `point`, in one piece, as one run over the
    /// stretch takes them.
    private mutating func runPending(
        _ pending: inout Int?, to point: Int, microphone: TrackSamples, reference: [Float], from start: Int
    ) async throws {
        guard let first = pending, first < point, var current = run else { return }
        let output = try await current.process(microphone[first..<point], reference: reference[(first - start)..<(point - start)])
        run = current
        cleaned.append(output)
        pending = nil
    }

    /// Ends the run over the stretch the cleaning is in: the rest of its output is that of a
    /// run over the stretch alone.
    private mutating func finishRun() {
        guard var current = run else { return }
        cleaned.append(current.finish())
        if let last = stretches.last { stretches[stretches.count - 1] = last.lowerBound..<cleaned.end }
        run = nil
    }

    /// The samples of `samples` over `range`, each taken from `shift` samples before it, with
    /// silence where that is before the track's start.
    static func moved(_ samples: TrackSamples, later shift: Int, over range: Range<Int>) -> [Float] {
        var result = [Float](repeating: 0, count: range.count)
        let first = max(range.lowerBound, shift)
        if first < range.upperBound {
            result.replaceSubrange((first - range.lowerBound)..<range.count, with: samples[(first - shift)..<(range.upperBound - shift)])
        }
        return result
    }
}
