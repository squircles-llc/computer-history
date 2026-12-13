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
        #expect(kept.text == "First.\nLast.")
        #expect(kept.words.map(\.start) == [1, 16])
        #expect(kept.words.map(\.end) == [2, 17])
        #expect(!kept.reachedTokenLimit)
    }

    @Test func aShorterReadingThatFindsNoWordsKeepsTheFirstReading() async {
        let samples = [Float](repeating: 1, count: 30 * SoundTrack.sampleRate)
        let first = Transcript(text: "First.", words: [], reachedTokenLimit: true)
        let kept = await DecodingFallback.transcript(in: samples) { chunk, _ in
            chunk.count == samples.count ? first : Transcript(text: "", words: [])
        }
        #expect(kept == first)
    }

    @Test func aShortWindowAtTheTokenLimitCannotSplitAgain() async {
        let samples = [Float](repeating: 1, count: 20 * SoundTrack.sampleRate)
        var lengths: [Int] = []
        let first = Transcript(text: "First.", words: [], reachedTokenLimit: true)
        let kept = await DecodingFallback.transcript(in: samples) { chunk, _ in
            lengths.append(chunk.count)
            return first
        }
        #expect(lengths == [samples.count])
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
