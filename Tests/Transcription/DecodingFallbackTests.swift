import Testing
@testable import App

/// When a window is decoded again, and which decoding is kept.
struct DecodingFallbackTests {
    private static let sentence = "The meeting is moved to Thursday at ten, in the small room on the second floor."
    private static let loop = [String](repeating: "Numbers,", count: 60).joined(separator: " ")

    /// Decodes with the texts and log-probabilities given, one for each temperature asked for,
    /// and returns the text kept with the temperatures asked for.
    private func run(_ decodings: [(text: String, averageLogProbability: Float)]) async -> (kept: String, temperatures: [Float]) {
        var temperatures: [Float] = []
        let kept = await DecodingFallback.transcript(in: []) { _, temperature in
            let decoding = decodings[min(temperatures.count, decodings.count - 1)]
            temperatures.append(temperature)
            return Transcript(text: decoding.text, words: [], averageLogProbability: decoding.averageLogProbability)
        }
        return (kept.text, temperatures)
    }

    @Test func aFullTokenCacheSplitsAtAPauseAndKeepsTheOriginalWordTimes() async {
        let rate = SoundTrack.sampleRate
        var samples = [Float](repeating: 1, count: 33 * rate)
        let pause = 15 * rate
        samples.replaceSubrange(pause..<(pause + rate / 10), with: repeatElement(0, count: rate / 10))
        var lengths: [Int] = []
        let kept = await DecodingFallback.transcript(in: samples) { chunk, temperature in
            lengths.append(chunk.count / rate)
            if chunk.count == samples.count {
                return Transcript(text: "First.", words: [], reachedTokenLimit: true)
            }
            let word = chunk.count == pause ? "First" : "Last"
            return Transcript(text: word + ".", words: [.init(text: word, start: 1, end: 2)])
        }
        #expect(lengths == [33, 15, 18])
        #expect(kept.text == "First. Last.")
        #expect(kept.words.map(\.start) == [1, 16])
        #expect(kept.words.map(\.end) == [2, 17])
        #expect(!kept.reachedTokenLimit)
    }

    @Test(arguments: [["We meet", "tomorrow.", "We meet tomorrow."], ["明天", "见。", "明天见。"], ["また", "明日。", "また明日。"]])
    func aCutInTheMiddleOfASentenceDoesNotBreakIt(parts: [String]) async {
        let rate = SoundTrack.sampleRate
        let samples = [Float](repeating: 1, count: 30 * rate)
        let kept = await DecodingFallback.transcript(in: samples) { chunk, _ in
            if chunk.count == samples.count { return Transcript(text: parts[0], words: [], reachedTokenLimit: true) }
            return Transcript(text: chunk.count == 10 * rate ? parts[0] : parts[1], words: [])
        }
        #expect(kept.text == parts[2])
        #expect(kept.sentences.map(\.text) == [parts[2]])
    }

    @Test func emptyPiecesResumeTemperatureRetriesWithoutSplittingAgain() async {
        let samples = [Float](repeating: 1, count: 30 * SoundTrack.sampleRate)
        var temperatures: [Float] = []
        var pieces = 0
        let kept = await DecodingFallback.transcript(in: samples) { chunk, temperature in
            if chunk.count < samples.count {
                pieces += 1
                return Transcript(text: "", words: [])
            }
            temperatures.append(temperature)
            if temperature < 0.4 { return Transcript(text: Self.loop, words: [], reachedTokenLimit: true) }
            return Transcript(text: "Numbers.", words: [])
        }
        #expect(kept.text == "Numbers.")
        #expect(temperatures == [0, 0.2, 0.4])
        #expect(pieces == 2)
    }

    @Test func anEarlierCompleteReadingCanWinAfterACapAndAnEmptySplit() async {
        let samples = [Float](repeating: 1, count: 30 * SoundTrack.sampleRate)
        let complete = Transcript(text: Self.sentence, words: [], averageLogProbability: -1.3)
        let kept = await DecodingFallback.transcript(in: samples) { chunk, temperature in
            if chunk.count < samples.count { return Transcript(text: "", words: []) }
            if temperature == 0 { return complete }
            return Transcript(text: "First", words: [], reachedTokenLimit: true)
        }
        #expect(kept == complete)
    }

    @Test func aShortWindowAtTheTokenLimitTriesAnotherTemperature() async {
        let samples = [Float](repeating: 1, count: 20 * SoundTrack.sampleRate)
        var temperatures: [Float] = []
        let kept = await DecodingFallback.transcript(in: samples) { chunk, temperature in
            #expect(chunk.count == samples.count)
            temperatures.append(temperature)
            if temperature == 0 { return Transcript(text: "First", words: [], reachedTokenLimit: true) }
            return Transcript(text: "First and last.", words: [])
        }
        #expect(temperatures == [0, 0.2])
        #expect(kept.text == "First and last.")
    }

    @Test func anIncompleteReadingStaysWhenEveryShortAttemptHitsTheLimit() async {
        let samples = [Float](repeating: 1, count: 20 * SoundTrack.sampleRate)
        var attempts = 0
        let first = Transcript(text: "First.", words: [], reachedTokenLimit: true)
        let kept = await DecodingFallback.transcript(in: samples) { _, _ in
            attempts += 1
            return first
        }
        #expect(attempts == DecodingFallback.temperatures.count)
        #expect(kept == first)
    }

    @Test func theCompressionRatioIsPythonsZlibOnTheTextsBytes() {
        // len(b) / len(zlib.compress(b)) in Python 3 for each text.
        #expect(DecodingFallback.compressionRatio(of: "") == 0)
        #expect(abs(DecodingFallback.compressionRatio(of: "hello hello hello hello hello hello") - 35.0 / 17.0) < 1e-9)
        #expect(DecodingFallback.compressionRatio(of: Self.sentence) < 1.2)
        #expect(DecodingFallback.compressionRatio(of: Self.loop) > 10)
    }

    @Test func aSureDecodingOfOrdinaryTextIsKeptAtOnce() async {
        let (kept, temperatures) = await run([(Self.sentence, -0.2)])
        #expect(kept == Self.sentence)
        #expect(temperatures == [0])
    }

    @Test func nothingSaidIsKeptAtOnce() async {
        let (kept, temperatures) = await run([("", -0.01)])
        #expect(kept == "")
        #expect(temperatures == [0])
    }

    @Test func aLoopIsDecodedAgainUntilADecodingPasses() async {
        let (kept, temperatures) = await run([(Self.loop, -0.15), (Self.loop, -0.2), ("Numbers, numbers.", -0.3)])
        #expect(kept == "Numbers, numbers.")
        #expect(temperatures == [0, 0.2, 0.4])
    }

    @Test func anUnsureDecodingIsDecodedAgain() async {
        let (kept, temperatures) = await run([(Self.sentence, -1.4), (Self.sentence, -0.6)])
        #expect(kept == Self.sentence)
        #expect(temperatures == [0, 0.2])
    }

    @Test func theSurestDecodingIsKeptWhenEveryOneCompressesTooWell() async {
        let texts = (0..<6).map { "\(Self.loop) \($0)" }
        let sureness: [Float] = [-0.3, -0.2, -0.1, -0.1, -0.4, -0.5]
        let (kept, temperatures) = await run(zip(texts, sureness).map { ($0, $1) })
        // The first of the two surest.
        #expect(kept == texts[2])
        #expect(temperatures == DecodingFallback.temperatures)
    }

    @Test func aDecodingThatDoesNotCompressTooWellIsKeptBeforeASurerLoop() async {
        let decodings: [(String, Float)] = [
            (Self.loop, -0.1), (Self.sentence, -1.6), (Self.loop, -0.2), ("Numbers.", -1.2), (Self.loop, -0.2), (Self.loop, -0.3),
        ]
        let (kept, temperatures) = await run(decodings)
        #expect(kept == "Numbers.")
        #expect(temperatures == DecodingFallback.temperatures)
    }
}
