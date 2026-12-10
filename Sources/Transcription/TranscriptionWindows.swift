import Accelerate

/// Cuts a track into the windows the transcription model reads, the way the model's publisher
/// cuts long audio (`split_audio_chunks_energy` in Cohere Transcribe's processor). A track
/// that fits one window is one window. A longer track is cut into windows of at most
/// `length` samples, each ending where the sound is quietest in the last `search` samples
/// before that length, measured in steps of `step` samples: so a cut falls in a pause.
///
/// No speech finder chooses what is read: a finder drops quiet and far-away speech along with
/// the silence, and the model writes nothing for sound without speech. Only a window whose
/// samples are all exactly zero is left out. That is a fact of the signal, not a guess: the
/// Mac's sound is all zeros while nothing plays, and a track is filled with zeros where its
/// source gave nothing.
nonisolated enum TranscriptionWindows {
    /// The longest window, 35 seconds: what the model's encoder takes at once.
    static let length = 35 * SoundTrack.sampleRate
    /// How far back from a window's longest end its cut is looked for: 5 seconds.
    static let search = 5 * SoundTrack.sampleRate
    /// The step in which the quietest place is looked for: 100 ms.
    static let step = SoundTrack.sampleRate / 10

    /// The windows of `samples` to read, in order, without those of digital silence.
    static func windows(of samples: [Float]) -> [Range<Int>] {
        cut(samples).filter { !isDigitalSilence(samples[$0]) }
    }

    /// Every window of `samples`, in order, end to end.
    static func cut(_ samples: [Float], length: Int = length, search: Int = search, step: Int = step) -> [Range<Int>] {
        guard samples.count > length else { return samples.isEmpty ? [] : [0..<samples.count] }
        var windows: [Range<Int>] = []
        var start = 0
        while start < samples.count {
            guard start + length < samples.count else {
                windows.append(start..<samples.count)
                break
            }
            let end = max(start + 1, quietest(in: samples, from: start + length - search, to: start + length, step: step))
            windows.append(start..<end)
            start = end
        }
        return windows
    }

    /// Whether every one of `samples` is exactly zero.
    static func isDigitalSilence(_ samples: ArraySlice<Float>) -> Bool {
        vDSP.maximumMagnitude(samples) == 0
    }

    /// The start of the quietest `step` samples stepped through `from..<to`; the middle when
    /// the range is no longer than one step.
    private static func quietest(in samples: [Float], from: Int, to: Int, step: Int) -> Int {
        guard to - from > step else { return (from + to) / 2 }
        var quietest = from
        var least = Float.infinity
        for offset in stride(from: 0, to: to - from - step, by: step) {
            let energy = vDSP.sumOfSquares(samples[(from + offset)..<(from + offset + step)])
            if energy < least {
                least = energy
                quietest = from + offset
            }
        }
        return quietest
    }
}
