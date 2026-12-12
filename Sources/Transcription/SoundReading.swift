/// Cuts the Mac's and the microphone's tracks of one sound into the windows the transcription
/// model reads (`TranscriptionWindows`), while the sound may still be being recorded, and cleans
/// the microphone of the Mac's own sound and of what this app played (`EchoCancellation`), so
/// that a microphone window comes both as it was heard and cleaned: which of the two is
/// transcribed is decided by what the microphone's transcript holds (`EchoInTranscript`).
///
/// It is given the tracks' samples in order from the start of the file, as they can be read,
/// and keeps only what the windows to come need. A window depends only on the samples up to
/// `TranscriptionWindows.length` past its start, and a step more for the microphone. The
/// microphone is cleaned up to there before the window is cut, with each reference's delay
/// found over the `TranscriptionWindows.length` of sound that ends there. So a window is the
/// same whether the file was read while it grew or once it was complete, and however much of it
/// there was when the window was cut. A microphone window is given only once the Mac's track
/// has been given to past where the microphone window could hear it, so that the Mac's words
/// over its time are known when it is transcribed.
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

    /// Where the next window of each track starts.
    private(set) var next: [SoundTrack: Int] = [:]
    /// Whether the tracks given are all there is of them.
    private(set) var isComplete = false
    private var tracks: [SoundTrack: TrackSamples] = [:]
    private var cleaning = EchoCancellation()

    init() {}

    /// The position the samples to give next start at, on each track.
    func end(of track: SoundTrack) -> Int {
        tracks[track]?.end ?? 0
    }

    /// Whether every window of the tracks transcribed has been taken.
    var isFinished: Bool {
        isComplete && SoundTrack.transcribed.allSatisfy { start(of: $0) >= available }
    }

    /// The track whose next window the samples given settle, the one that starts first when
    /// both do; `nil` when neither does.
    var trackWithWindow: SoundTrack? {
        SoundTrack.transcribed.filter(hasWindow).min { start(of: $0) < start(of: $1) }
    }

    /// Whether the samples given settle the next window of `track`: it has one, and the samples
    /// go on past its longest end, for the microphone by as much more as its cleaning trails
    /// what it is given, to a whole step; or the track ends within them. For the microphone, the
    /// Mac's track must also have been given to past where the window could hear it.
    func hasWindow(of track: SoundTrack) -> Bool {
        guard track != .played else { return false }
        let start = start(of: track)
        let reach = start + TranscriptionWindows.length + 1
            + (track == .microphone ? EchoCancellation.settlingLength + EchoCancellation.step : 0)
        guard start < available && (isComplete || available >= reach) else { return false }
        return track == .system || self.start(of: .system) >= min(start + TranscriptionWindows.length + EchoDelay.longest, available)
    }

    /// Adds the samples that follow on one track. Every track is given, as far as each other:
    /// a file without a track of what this app played gives silence for it.
    mutating func append(_ samples: [Float], to track: SoundTrack) {
        tracks[track, default: TrackSamples()].append(samples)
    }

    /// Notes that the tracks end with the samples given. They end together in the file; a
    /// track may decode up to a packet longer than another, and the shortest of those
    /// transcribed is where the recording ends. A reference that ends before it, as a track
    /// decoded with less padding does, goes on in silence.
    mutating func complete() {
        isComplete = true
        let length = SoundTrack.transcribed.map(end(of:)).min() ?? 0
        for reference in Self.references where end(of: reference) < length {
            append([Float](repeating: 0, count: length - end(of: reference)), to: reference)
        }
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
        let microphone = tracks[.microphone] ?? TrackSamples()
        switch track {
        case .microphone:
            // Cleaned to past them by as much as the cleaning trails, to the end of a step, or
            // to the track's end.
            let settled = reach + EchoCancellation.settlingLength
            let steps = (settled + EchoCancellation.step - 1) / EchoCancellation.step * EchoCancellation.step
            let end = isComplete ? min(steps, available) : steps
            let heard = min(start + length, available)
            let recent = max(0, heard - length)..<heard
            let references = Self.references.map { reference in
                let samples = tracks[reference] ?? TrackSamples()
                return EchoReference(samples: samples, delay: EchoDelay.delay(of: microphone[recent], behind: samples[recent]))
            }
            try await cleaning.clean(
                to: end, microphone: microphone, references: references, isEnd: isComplete && end == available, with: canceller
            )
            samples = microphone[start..<reach]
        default:
            samples = (tracks[track] ?? TrackSamples())[start..<reach]
        }
        guard let count = TranscriptionWindows.next(in: samples, isComplete: isComplete) else { return nil }
        let range = start..<(start + count)
        let window: Window
        switch track {
        case .microphone:
            let taken = cleaning.take(range)
            let playedRange = max(range.lowerBound - EchoDelay.longest, tracks[.played]?.start ?? 0)..<range.upperBound
            let played = tracks[.played].map { Array($0[playedRange]) }
            window = Window(
                track: track, range: range, samples: Array(samples.prefix(count)),
                cleaned: taken.cleaned.isEmpty ? nil : Cleaned(samples: taken.samples, stretches: taken.cleaned),
                played: played.flatMap { $0.contains { $0 != 0 } ? $0 : nil }
            )
        default:
            window = Window(track: track, range: range, samples: Array(samples.prefix(count)), cleaned: nil)
        }
        next[track] = range.upperBound
        dropSamples()
        return window
    }

    // MARK: Positions

    /// What the microphone may have heard through the speakers: the Mac's sound and what this
    /// app played, each with a delay of its own, since each comes out of the speakers by its own
    /// way through the Mac.
    static let references: [SoundTrack] = [.system, .played]

    /// The samples given on every track; they are as long as each other in a complete file.
    private var available: Int { SoundTrack.allCases.map(end(of:)).min() ?? 0 }

    private func start(of track: SoundTrack) -> Int { next[track] ?? 0 }

    /// Lets go of the samples that neither the next windows, the cleaning nor the delay of the
    /// next microphone window need: the delay looks at the `TranscriptionWindows.length` of
    /// sound before that window's longest end, or before the track's end when it comes first.
    private mutating func dropSamples() {
        let recent = start(of: .microphone) - TranscriptionWindows.length
        let referenceNeeded = min(cleaning.position - EchoDelay.longest, recent)
        let system = min(start(of: .system), referenceNeeded)
        let played = min(referenceNeeded, start(of: .microphone) - EchoDelay.longest)
        let microphone = min(cleaning.position, recent)
        tracks[.system]?.drop(before: system)
        tracks[.played]?.drop(before: played)
        tracks[.microphone]?.drop(before: microphone)
    }
}
