/// Cuts the two tracks of one sound into the windows the transcription model reads
/// (`TranscriptionWindows`), while the sound may still be being recorded, and cleans the
/// microphone of the Mac's own sound (`EchoCancellation`), so that a microphone window comes
/// both as it was heard and cleaned: which of the two is transcribed is decided by what the
/// microphone's transcript holds (`EchoInTranscript`).
///
/// It is given the tracks' samples in order from the start of the file, as they can be read,
/// and keeps only what the windows to come need. A window depends only on the samples up to
/// `TranscriptionWindows.length` past its start, and a step more for the microphone. The
/// microphone is cleaned up to there before the window is cut, with the delay found over the
/// `TranscriptionWindows.length` of sound that ends there. So a window is the same whether the
/// file was read while it grew or once it was complete, and however much of it there was when
/// the window was cut. A microphone window is given only once the Mac's track has been given to
/// past where the microphone window could hear it, so that the Mac's words over its time are
/// known when it is transcribed.
nonisolated struct SoundReading {
    /// One window of a track: where it is, in samples from the sound's start, and its samples
    /// as they were recorded; for the microphone, also as they came out of the echo canceller.
    struct Window: Sendable, Equatable {
        let track: SoundTrack
        let range: Range<Int>
        let samples: [Float]
        /// The microphone's samples with the Mac's sound taken out, and the stretches of them
        /// that went through the canceller; `nil` when none did, as when the Mac played
        /// nothing over the window.
        let cleaned: Cleaned?
    }

    /// A microphone window's samples as they came out of the echo canceller.
    struct Cleaned: Sendable, Equatable {
        let samples: [Float]
        let stretches: [Range<Int>]
    }

    /// Where the next window of each track starts.
    private(set) var next: [SoundTrack: Int] = [:]
    /// Whether the tracks given are all there is of them.
    private(set) var isComplete = false
    private var system = TrackSamples()
    private var microphone = TrackSamples()
    private var cleaning = EchoCancellation()

    init() {}

    /// The position the samples to give next start at, on each track.
    func end(of track: SoundTrack) -> Int {
        track == .system ? system.end : microphone.end
    }

    /// Whether every window of both tracks has been taken.
    var isFinished: Bool {
        isComplete && SoundTrack.allCases.allSatisfy { start(of: $0) >= available }
    }

    /// The track whose next window the samples given settle, the one that starts first when
    /// both do; `nil` when neither does.
    var trackWithWindow: SoundTrack? {
        SoundTrack.allCases.filter(hasWindow).min { start(of: $0) < start(of: $1) }
    }

    /// Whether the samples given settle the next window of `track`: it has one, and the samples
    /// go on past its longest end, by a step more for the microphone, whose cleaning of the
    /// last of them that step settles; or the track ends within them. For the microphone, the
    /// Mac's track must also have been given to past where the window could hear it.
    func hasWindow(of track: SoundTrack) -> Bool {
        let start = start(of: track)
        let reach = start + TranscriptionWindows.length + 1 + (track == .microphone ? EchoCancellation.step : 0)
        guard start < available && (isComplete || available >= reach) else { return false }
        return track == .system || self.start(of: .system) >= min(start + TranscriptionWindows.length + EchoDelay.longest, available)
    }

    /// Adds the samples that follow on one track.
    mutating func append(_ samples: [Float], to track: SoundTrack) {
        switch track {
        case .system: system.append(samples)
        case .microphone: microphone.append(samples)
        }
    }

    /// Notes that the tracks end with the samples given.
    mutating func complete() {
        isComplete = true
    }

    /// Takes the next window of `track`, or returns `nil` when the samples given do not settle
    /// it (`hasWindow(of:)`).
    mutating func nextWindow(of track: SoundTrack, with canceller: any EchoCanceller) async throws -> Window? {
        guard hasWindow(of: track) else { return nil }
        let start = start(of: track)
        let length = TranscriptionWindows.length
        // The samples that settle the window's end.
        let reach = min(start + length + 1, available)
        let samples: ArraySlice<Float>
        switch track {
        case .system:
            samples = system[start..<reach]
        case .microphone:
            // Cleaned to the end of the step that holds the last of them, or the track's end.
            let steps = (reach + EchoCancellation.step - 1) / EchoCancellation.step * EchoCancellation.step
            let end = isComplete ? min(steps, available) : steps
            let heard = min(start + length, available)
            let recent = max(0, heard - length)..<heard
            try await cleaning.clean(
                to: end, microphone: microphone, system: system,
                delay: EchoDelay.delay(of: microphone[recent], behind: system[recent]),
                isEnd: isComplete && end == available, with: canceller
            )
            samples = microphone[start..<reach]
        }
        guard let count = TranscriptionWindows.next(in: samples, isComplete: isComplete) else { return nil }
        let range = start..<(start + count)
        let window: Window
        switch track {
        case .system:
            window = Window(track: track, range: range, samples: Array(samples.prefix(count)), cleaned: nil)
        case .microphone:
            let taken = cleaning.take(range)
            window = Window(
                track: track, range: range, samples: Array(samples.prefix(count)),
                cleaned: taken.cleaned.isEmpty ? nil : Cleaned(samples: taken.samples, stretches: taken.cleaned)
            )
        }
        next[track] = range.upperBound
        dropSamples()
        return window
    }

    // MARK: Positions

    /// The samples given on both tracks; the two are as long as each other in a complete file.
    private var available: Int { min(system.end, microphone.end) }

    private func start(of track: SoundTrack) -> Int { next[track] ?? 0 }

    /// Lets go of the samples that neither the next windows, the cleaning nor the delay of the
    /// next microphone window need: the delay looks at the `TranscriptionWindows.length` of
    /// sound before that window's longest end, or before the track's end when it comes first.
    private mutating func dropSamples() {
        let recent = start(of: .microphone) - TranscriptionWindows.length
        system.drop(before: min(start(of: .system), cleaning.position - EchoDelay.longest, recent))
        microphone.drop(before: min(cleaning.position, recent))
    }
}
