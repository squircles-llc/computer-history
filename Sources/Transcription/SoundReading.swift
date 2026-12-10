/// Cuts the two tracks of one sound into the windows the transcription model reads
/// (`TranscriptionWindows`), while the sound may still be being recorded, and cleans the
/// microphone's windows of the Mac's own sound (`EchoCancellation`).
///
/// It is given the tracks' samples in order from the start of the file, as they can be read,
/// and keeps only what the windows to come need. A window depends only on the samples up to
/// `TranscriptionWindows.length` past its start, and a step more for the microphone. The
/// microphone is cleaned up to there before the window is cut, with the delay found over the
/// tracks up to the same place. So a window is the same whether the file was read while it grew
/// or once it was complete, and however much of it there was when the window was cut.
nonisolated struct SoundReading {
    /// One window of a track: where it is, in samples from the sound's start, the samples to
    /// read, and the stretches of it that went through the echo canceller.
    struct Window: Sendable, Equatable {
        let track: SoundTrack
        let range: Range<Int>
        let samples: [Float]
        let cleaned: [Range<Int>]
    }

    /// Where the next window of each track starts.
    private(set) var next: [SoundTrack: Int] = [:]
    /// Whether the tracks given are all there is of them.
    private(set) var isComplete = false
    private var system = TrackSamples()
    private var microphone = TrackSamples()
    /// The delay found over the whole segments up to the next microphone window's reach.
    private var delay = EchoDelay()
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
    /// last of them that step settles; or the track ends within them.
    func hasWindow(of track: SoundTrack) -> Bool {
        let start = start(of: track)
        let reach = start + TranscriptionWindows.length + 1 + (track == .microphone ? EchoCancellation.step : 0)
        return start < available && (isComplete || available >= reach)
    }

    /// Adds the samples that follow on one track.
    mutating func append(_ samples: [Float], to track: SoundTrack) {
        switch track {
        case .system: system.append(samples)
        case .microphone: microphone.append(samples)
        }
        addSegments()
        dropSamples()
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
            try await cleaning.clean(
                to: end, microphone: microphone, system: system, delay: delay(through: min(start + length, available)),
                isEnd: isComplete && end == available, with: canceller
            )
            samples = cleaning.samples(start..<reach)
        }
        guard let count = TranscriptionWindows.next(in: samples, isComplete: isComplete) else { return nil }
        let range = start..<(start + count)
        let window: Window
        switch track {
        case .system:
            window = Window(track: track, range: range, samples: Array(samples.prefix(count)), cleaned: [])
        case .microphone:
            let taken = cleaning.take(range)
            window = Window(track: track, range: range, samples: taken.samples, cleaned: taken.cleaned)
        }
        next[track] = range.upperBound
        addSegments()
        dropSamples()
        return window
    }

    // MARK: Positions

    /// The samples given on both tracks; the two are as long as each other in a complete file.
    private var available: Int { min(system.end, microphone.end) }

    private func start(of track: SoundTrack) -> Int { next[track] ?? 0 }

    // MARK: Delay

    /// Adds to the delay's estimate the whole segments that end by the next microphone window's
    /// reach, and no further, so that the window's delay does not depend on how much more
    /// there was when it was cut.
    private mutating func addSegments() {
        let reach = min(start(of: .microphone) + TranscriptionWindows.length, available)
        while (delay.segmentCount + 1) * EchoDelay.span <= reach {
            let start = delay.segmentCount * EchoDelay.span
            let end = start + EchoDelay.span
            delay.addSegment(microphone: microphone[start..<end], reference: system[max(0, start - EchoDelay.longest)..<end])
        }
    }

    /// The delay found over the tracks up to `end`, from the whole segments and the rest.
    private func delay(through end: Int) -> Int? {
        let start = delay.segmentCount * EchoDelay.span
        guard start < end else { return delay.delay(partialMicrophone: [], partialReference: []) }
        return delay.delay(partialMicrophone: microphone[start..<end], partialReference: system[max(0, start - EchoDelay.longest)..<end])
    }

    /// Lets go of the samples that neither the next windows, the cleaning nor the delay's next
    /// segment need.
    private mutating func dropSamples() {
        let segment = delay.segmentCount * EchoDelay.span
        system.drop(before: min(start(of: .system), cleaning.position - EchoDelay.longest, segment - EchoDelay.longest))
        microphone.drop(before: min(cleaning.position, segment))
    }
}
