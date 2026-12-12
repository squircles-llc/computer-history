/// Cuts one sound into the windows the transcription model reads (`TranscriptionWindows`),
/// while the sound may still be being recorded. A sound of the microphones is also cleaned of
/// the Mac's own sound (`EchoCancellation`) against what the Mac played over the same time,
/// every track of it added together (the reference), so that a microphone window comes both as
/// it was heard and cleaned: which of the two is transcribed is decided by what the
/// microphone's transcript holds (`EchoInTranscript`).
///
/// It is given the sound's samples in order from the start of its file, as they can be read,
/// and for the microphones the reference over the same positions, and keeps only what the
/// windows to come need. A window depends only on the samples up to
/// `TranscriptionWindows.length` past its start, and a step more for the microphones. The
/// microphones are cleaned up to there before the window is cut, with the delay found over the
/// `TranscriptionWindows.length` of sound that ends there. So a window is the same whether the
/// file was read while it grew or once it was complete, and however much of it there was when
/// the window was cut.
nonisolated struct SoundReading {
    /// One window: where it is, in samples from the sound's start, and its samples as they
    /// were recorded; for the microphones, also as they came out of the echo canceller.
    struct Window: Sendable, Equatable {
        let range: Range<Int>
        let samples: [Float]
        /// The microphones' samples with the Mac's sound taken out, and the stretches of them
        /// that went through the canceller; `nil` when none did, as when the Mac played
        /// nothing over the window.
        let cleaned: Cleaned?
        /// For a microphone window, what this app played over its time and the
        /// `EchoDelay.longest` before it, when the microphone may have heard it; `nil` when the
        /// app played nothing then.
        var played: [Float]? = nil
    }

    /// A microphone window's samples as they came out of the echo canceller.
    struct Cleaned: Sendable, Equatable {
        let samples: [Float]
        let stretches: [Range<Int>]
    }

    /// Whether the sound is the microphones', which is cleaned against the reference.
    let isMicrophone: Bool
    /// Where the next window starts.
    private(set) var next = 0
    /// Whether the samples given are all there is of the sound.
    private(set) var isComplete = false
    private var samples = TrackSamples()
    private var reference = TrackSamples()
    private var playback = TrackSamples()
    private var cleaning = EchoCancellation()

    init(isMicrophone: Bool) {
        self.isMicrophone = isMicrophone
    }

    /// The position the samples to give next start at.
    var end: Int { samples.end }

    /// Whether every window has been taken.
    var isFinished: Bool { isComplete && next >= available }

    /// Whether the samples given settle the next window: there is one, and the samples go on
    /// past its longest end, by a step more for the microphones, whose cleaning of the last of
    /// them that step settles; or the sound ends within them.
    var hasWindow: Bool {
        let reach = next + TranscriptionWindows.length + 1 + (isMicrophone ? EchoCancellation.settlingLength + EchoCancellation.step : 0)
        return next < available && (isComplete || available >= reach)
    }

    /// The end of the stretch the next window may hold, the longest it can be: what the Mac
    /// played up to there is to be transcribed before the window is (`EchoInTranscript`).
    var nextReach: Int { min(next + TranscriptionWindows.length, available) }

    /// The first microphone samples may come with the preceding references as far back
    /// as the longest echo, so even the first words can be tested for a repeat.
    mutating func append(_ more: [Float], reference played: [Float] = [], playback own: [Float] = []) {
        if isMicrophone {
            let history = played.count - more.count
            precondition(history >= 0 && (history == 0 || samples.end == 0))
            precondition(own.isEmpty || own.count == played.count)
            if history > 0 {
                reference = TrackSamples(start: -history)
                playback = TrackSamples(start: -history)
            }
            reference.append(played)
            playback.append(own.isEmpty ? [Float](repeating: 0, count: played.count) : own)
        }
        samples.append(more)
    }

    /// Notes that the sound ends with the samples given.
    mutating func complete() {
        isComplete = true
    }

    /// Takes the next window, or returns `nil` when the samples given do not settle it (`hasWindow`).
    mutating func nextWindow(with canceller: any EchoCanceller) async throws -> Window? {
        guard hasWindow else { return nil }
        let start = next
        let length = TranscriptionWindows.length
        // The samples that settle the window's end.
        let reach = min(start + length + 1, available)
        if isMicrophone {
            // Cleaned to past them by as much as the cleaning trails, to the end of a step, or
            // to the track's end.
            let settled = reach + EchoCancellation.settlingLength
            let steps = (settled + EchoCancellation.step - 1) / EchoCancellation.step * EchoCancellation.step
            let end = isComplete ? min(steps, available) : steps
            let heard = min(start + length, available)
            let recent = max(reference.start, heard - length - EchoDelay.longest)..<heard
            let first = max(samples.start, recent.lowerBound)
            let microphone = [Float](repeating: 0, count: first - recent.lowerBound) + samples[first..<heard]
            let references = [reference, playback].map { source in
                EchoReference(samples: source, delay: EchoDelay.delay(of: microphone[...], behind: source[recent]))
            }
            try await cleaning.clean(
                to: end, microphone: samples, references: references,
                isEnd: isComplete && end == available, with: canceller
            )
        }
        let window = samples[start..<reach]
        guard let count = TranscriptionWindows.next(in: window, isComplete: isComplete) else { return nil }
        let range = start..<(start + count)
        var cleaned: Cleaned?
        if isMicrophone {
            let taken = cleaning.take(range)
            if !taken.cleaned.isEmpty { cleaned = Cleaned(samples: taken.samples, stretches: taken.cleaned) }
        }
        var played: [Float]?
        if isMicrophone {
            let heard = playback[max(playback.start, start - EchoDelay.longest)..<range.upperBound]
            if heard.contains(where: { $0 != 0 }) { played = Array(heard) }
        }
        next = range.upperBound
        dropSamples()
        return Window(range: range, samples: Array(window.prefix(count)), cleaned: cleaned, played: played)
    }

    // MARK: Positions

    private var available: Int { samples.end }

    /// Lets go of the samples that neither the next windows, the cleaning nor the delay of the
    /// next window need: the delay looks at the `TranscriptionWindows.length` of sound before
    /// that window's longest end, or before the sound's end when it comes first.
    private mutating func dropSamples() {
        guard isMicrophone else { return samples.drop(before: next) }
        let recent = next - TranscriptionWindows.length - EchoDelay.longest
        playback.drop(before: min(cleaning.position - EchoDelay.longest, recent))
        reference.drop(before: min(cleaning.position - EchoDelay.longest, recent))
        samples.drop(before: min(cleaning.position, recent))
    }
}
