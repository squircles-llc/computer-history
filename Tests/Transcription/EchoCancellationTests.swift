import Foundation
import Testing
@testable import App

/// Cleaning the microphone track of the Mac's own sound: the delay, the stretches the
/// canceller runs over, the same result whether a track is cleaned at once or as it grows, and
/// the test of whether a transcript repeats the Mac.
struct EchoCancellationTests {
    /// A canceller whose output shows what it was given and that its run keeps its memory: each
    /// output sample is the microphone's less half the reference's, plus how many samples the
    /// run had been given before it, in millionths. Like the real canceller, its output trails
    /// what it was given by its settling length, to a whole step, until the run finishes.
    struct MarkingCanceller: EchoCanceller {
        let identifier = "marking"
        let settlingLength = 384

        struct Run: EchoCancellerRun {
            var given = 0
            var produced = 0
            /// Output made for samples given and not yet settled.
            var unsettled: [Float] = []

            mutating func process(_ microphone: ArraySlice<Float>, reference: ArraySlice<Float>) async throws -> [Float] {
                unsettled += zip(microphone, reference).enumerated().map { index, pair in
                    pair.0 - pair.1 / 2 + Float(given + index) / 1_000_000
                }
                given += microphone.count
                let settled = max(given - 384, 0) / EchoCancellation.step * EchoCancellation.step
                let output = Array(unsettled.prefix(max(settled - produced, 0)))
                unsettled.removeFirst(output.count)
                produced += output.count
                return output
            }

            mutating func finish() -> [Float] {
                defer {
                    produced = given
                    unsettled = []
                }
                return unsettled
            }
        }

        func run() -> any EchoCancellerRun { Run() }
    }

    /// Noise that is the same for each seed.
    static func noise(count: Int, seed: UInt64) -> [Float] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Int64(bitPattern: state >> 11) % 2_000_001 - 1_000_000) / 2_000_000
        }
    }

    @Test func theDelayIsFoundOverTheStretchGiven() {
        let rate = SoundTrack.sampleRate
        // Longer than a segment, so that the last segment overlaps the one before.
        let count = 20 * rate
        let reference = Self.noise(count: count, seed: 1)
        let other = Self.noise(count: count, seed: 2)
        for delay in [0, 1_234, EchoDelay.longest - 100] {
            let microphone = (0..<count).map { ($0 >= delay ? reference[$0 - delay] / 2 : 0) + other[$0] / 10 }
            #expect(EchoDelay.delay(of: microphone[...], behind: reference[...]) == delay)
            // Shorter than a segment, padded with silence.
            #expect(EchoDelay.delay(of: microphone.prefix(5 * rate), behind: reference.prefix(5 * rate)) == delay)
        }
        // Nothing to find in silence.
        #expect(EchoDelay.delay(of: reference[...], behind: [Float](repeating: 0, count: count)[...]) == nil)
    }

    @Test func aTranscriptRepeatsTheMacWhenItHoldsHalfItsWords() {
        let played = ["The quick brown fox jumps.", "Over the lazy dog."]
        // All the words, among others and with other punctuation.
        #expect(EchoInTranscript.isRepeated(played, in: "Hmm, the quick brown fox, jumps over the lazy dog! Yes."))
        // Half of them or more, in order.
        #expect(EchoInTranscript.isRepeated(played, in: "quick brown fox over the"))
        #expect(!EchoInTranscript.isRepeated(played, in: "quick fox over the"))
        // Fewer than half, or out of order.
        #expect(!EchoInTranscript.isRepeated(played, in: "the quick dog"))
        #expect(!EchoInTranscript.isRepeated(played, in: "dog lazy the over jumps fox brown quick"))
        // Too few words to tell from chance.
        #expect(!EchoInTranscript.isRepeated(["Hello there."], in: "Hello there."))
        // Nothing played, nothing repeated.
        #expect(!EchoInTranscript.isRepeated([], in: "The quick brown fox."))
        // Text without spaces is compared character by character.
        #expect(EchoInTranscript.words(of: "我们走吧。Don't stop") == ["我", "们", "走", "吧", "don't", "stop"])
    }

    /// The microphone is the reference 300 ms later, with sound in the reference from 1 s to
    /// 3 s and from 5 s to 6 s.
    private func signals() -> (microphone: [Float], system: [Float]) {
        let rate = SoundTrack.sampleRate
        let count = 8 * rate
        let noise = Self.noise(count: count, seed: 3)
        let system = (0..<count).map { ($0 >= rate && $0 < 3 * rate) || ($0 >= 5 * rate && $0 < 6 * rate) ? noise[$0] : 0 }
        let delay = 3 * rate / 10
        let microphone = (0..<count).map { ($0 >= delay ? system[$0 - delay] : 0) + 0.01 }
        return (microphone, system)
    }

    @Test func theCancellerRunsOnlyWhereTheMovedReferenceHoldsSound() async throws {
        let rate = SoundTrack.sampleRate
        let (microphone, system) = signals()
        var cleaning = EchoCancellation()
        let shift = 3 * rate / 10 - EchoCancellation.margin
        try await cleaning.clean(
            to: microphone.count, microphone: TrackSamples(samples: microphone), references: [EchoReference(samples: TrackSamples(samples: system), delay: 3 * rate / 10)], isEnd: true, with: MarkingCanceller()
        )
        let (cleaned, stretches) = cleaning.take(0..<microphone.count)
        // Each stretch starts with the step of the moved reference's first sound and ends
        // `tail` after the end of the step of its last.
        let step = EchoCancellation.step
        let first = (rate + shift) / step * step
        let last = ((3 * rate + shift - 1) / step + 1) * step + EchoCancellation.tail
        #expect(stretches.first == first..<last)
        #expect(stretches.count == 2)
        // Outside the stretches the microphone is as it was; inside it is the run's output.
        #expect(cleaned[0..<first] == microphone[0..<first])
        #expect(cleaned[last...].prefix(rate) == microphone[last...].prefix(rate))
        let inside = first + 100
        #expect(abs(cleaned[inside] - (microphone[inside] - system[inside - shift] / 2 + 100 / 1_000_000)) < 1e-6)
    }

    @Test func aTrackCleanedInPiecesIsCleanedAsAtOnce() async throws {
        let (microphone, system) = signals()
        let delay = 4_800
        var whole = EchoCancellation()
        try await whole.clean(
            to: microphone.count, microphone: TrackSamples(samples: microphone), references: [EchoReference(samples: TrackSamples(samples: system), delay: delay)], isEnd: true, with: MarkingCanceller()
        )
        let expected = whole.take(0..<microphone.count)
        // In pieces that end inside stretches and in their tails, each taken as soon as it is
        // cleaned: the run goes on from piece to piece.
        var pieces = EchoCancellation()
        var output: [Float] = []
        var stretches: [Range<Int>] = []
        let ends = [128 * 150, 128 * 200, 128 * 420, 128 * 701, microphone.count]
        for end in ends {
            try await pieces.clean(
                to: end, microphone: TrackSamples(samples: microphone), references: [EchoReference(samples: TrackSamples(samples: system), delay: delay)],
                isEnd: end == microphone.count, with: MarkingCanceller()
            )
            // While a run goes on, what is cleaned trails what was given, by at most the
            // canceller's settling length.
            #expect(pieces.position == end && pieces.cleanedEnd > end - 384 - EchoCancellation.step && pieces.cleanedEnd <= end)
            let taken = pieces.take(output.count..<pieces.cleanedEnd)
            output += taken.samples
            stretches += taken.cleaned
        }
        #expect(output == expected.samples)
        // A stretch taken in parts is given in parts.
        #expect(stretches.reduce(0) { $0 + $1.count } == expected.cleaned.reduce(0) { $0 + $1.count })
    }

    @Test func theMicrophoneHeardAReferenceOnlyWhenItHoldsItsEcho() {
        let rate = SoundTrack.sampleRate
        let count = 24 * rate
        // Sound that rises and falls, as speech and music do, for both.
        func bursts(_ samples: [Float], period: Int) -> [Float] {
            samples.enumerated().map { index, sample in sample * Float(pow(abs(sin(Double(index) / Double(period))), 4)) }
        }
        let reference = bursts(Self.noise(count: count, seed: 6), period: rate / 3)
        let own = bursts(Self.noise(count: count, seed: 7), period: rate / 2)
        let delay = 4_800
        // Through speakers: the echo, at a tenth of the level of the microphone's own sound.
        let echoed = (0..<count).map { ($0 >= delay ? reference[$0 - delay] / 20 : 0) + own[$0] / 2 }
        #expect(EchoCoherence.heardDelay(echoed[...], reference: reference[...]) == delay)
        // Through headphones: only the microphone's own sound.
        #expect(EchoCoherence.heardDelay(own[...], reference: reference[...]) == nil)
        // Two steady tones of their own, each with noise of its own: not an echo.
        func tone(_ frequency: Double, seed: UInt64) -> [Float] {
            zip(0..<count, Self.noise(count: count, seed: seed)).map { Float(0.1 * sin(2 * Double.pi * frequency * Double($0) / Double(rate))) + $1 / 50 }
        }
        #expect(EchoCoherence.heardDelay(tone(440, seed: 8)[...], reference: tone(690, seed: 9)[...]) == nil)
        // Sound of their own that starts and stops in both at once, as two people who take
        // turns, in silence: not an echo, however short the stretches they share.
        for length in [rate / 4, rate] {
            let gate = (0..<count).map { $0 % (3 * rate) < length ? Float(1) : 0 }
            let first = zip(Self.noise(count: count, seed: 10), gate).map(*)
            let second = zip(Self.noise(count: count, seed: 11), gate).map(*)
            #expect(EchoCoherence.heardDelay(first[...], reference: second[...]) == nil)
        }
        // An echo only at the stretch's end is heard.
        let late = (0..<count).map { own[$0] / 2 + ($0 >= count - 3 * rate ? reference[$0 - delay] / 4 : 0) }
        #expect(EchoCoherence.heardDelay(late[...], reference: reference[...]) == delay)
        // Too short to be tested: not heard, even when the microphone holds the reference itself.
        let short = BlockFFT.length * (EchoCoherence.leastSegments - 1)
        #expect(EchoCoherence.heardDelay(reference.prefix(short), reference: reference.prefix(short)) == nil)
    }

    @Test func aReferenceThatEndsFirstGoesOnInSilence() async throws {
        // A file whose track of what this app played decoded 100 samples shorter than the
        // others: every sample of the tracks transcribed is still read.
        let count = 10 * SoundTrack.sampleRate
        let speech = Self.noise(count: count, seed: 5)
        var reading = SoundReading()
        reading.append(speech, to: .system)
        reading.append(speech.reversed(), to: .microphone)
        reading.append([Float](repeating: 0, count: count - 100), to: .played)
        reading.complete()
        var ends: [SoundTrack: Int] = [:]
        while let track = reading.trackWithWindow {
            let window = try #require(try await reading.nextWindow(of: track, with: MarkingCanceller()))
            ends[track] = window.range.upperBound
        }
        #expect(reading.isFinished)
        #expect(ends == [.system: count, .microphone: count])
    }

    @Test func aSoundReadAsItGrowsHasTheWindowsOfTheCompleteSound() async throws {
        let rate = SoundTrack.sampleRate
        let count = 100 * rate
        let speech = Self.noise(count: count, seed: 4)
        // The Mac plays in bursts, and the microphone hears them 200 ms later, with speech of
        // its own whose level rises and falls, so that the windows are cut in its pauses.
        let system = (0..<count).map { ($0 / rate) % 7 < 3 ? speech[$0] : 0 }
        let microphone = (0..<count).map { index in
            (index >= rate / 5 ? system[index - rate / 5] : 0) + speech[(index * 7) % count] * Float(abs(sin(Double(index) / Double(rate))))
        }

        func windows(inPiecesOf piece: Int) async throws -> [SoundReading.Window] {
            var reading = SoundReading()
            var given = 0
            var windows: [SoundReading.Window] = []
            while true {
                if let track = reading.trackWithWindow {
                    windows.append(try #require(try await reading.nextWindow(of: track, with: MarkingCanceller())))
                } else if given < count {
                    let end = min(given + piece, count)
                    reading.append(Array(system[given..<end]), to: .system)
                    reading.append(Array(microphone[given..<end]), to: .microphone)
                    reading.append([Float](repeating: 0, count: end - given), to: .played)
                    given = end
                } else if !reading.isComplete {
                    reading.complete()
                } else {
                    break
                }
            }
            #expect(reading.isFinished)
            return windows
        }
        let complete = try await windows(inPiecesOf: count)
        let growing = try await windows(inPiecesOf: 10 * rate)
        #expect(growing == complete)
        // Each track is cut into windows of at most 35 s, end to end, to the end.
        for track in SoundTrack.transcribed {
            let ranges = complete.filter { $0.track == track }.map(\.range)
            #expect(ranges.count >= 3)
            #expect(ranges.first?.lowerBound == 0 && ranges.last?.upperBound == count)
            #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
            #expect(ranges.allSatisfy { $0.count <= TranscriptionWindows.length })
        }
        // A microphone window comes as heard, and cleaned where the canceller ran over it.
        #expect(complete.contains { $0.track == .microphone && $0.cleaned != nil })
        #expect(complete.allSatisfy { $0.track == .microphone || $0.cleaned == nil })
        for window in complete where window.track == .microphone {
            #expect(window.samples[...] == microphone[window.range])
            #expect(window.cleaned.map { $0.samples.count == window.range.count } ?? true)
        }
        // A microphone window is given only after the Mac's track past where it could hear it.
        for (index, window) in complete.enumerated() where window.track == .microphone {
            let systemDone = complete[..<index].filter { $0.track == .system }.map(\.range.upperBound).max() ?? 0
            #expect(systemDone >= min(window.range.lowerBound + TranscriptionWindows.length + EchoDelay.longest, count))
        }
    }
}
