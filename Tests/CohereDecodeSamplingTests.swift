import Foundation
import XCTest

@testable import App

/// The parts this app added to the Cohere decode loop: the log-probabilities and the draws at
/// a temperature.
final class CohereDecodeSamplingTests: XCTestCase {

    func testLogSumExpMatchesTheDirectSum() {
        var scratch: [Float] = []
        let logits: [Float] = [0.5, -1.25, 3.0, 2.0]
        let direct = log(logits.map { exp(Double($0)) }.reduce(0, +))
        XCTAssertEqual(Double(CoherePipeline.logSumExp(logits, scratch: &scratch)), direct, accuracy: 1e-5)
    }

    func testLogSumExpDoesNotOverflowOnLargeLogits() {
        var scratch: [Float] = []
        let value = CoherePipeline.logSumExp([1_000, 1_000], scratch: &scratch)
        XCTAssertEqual(value, 1_000 + log(2), accuracy: 1e-3)
    }

    func testLogProbabilitiesSumToOne() {
        var scratch: [Float] = []
        let logits: [Float] = [4, -2, 0.5, 1, 1]
        let normalizer = CoherePipeline.logSumExp(logits, scratch: &scratch)
        let total = logits.map { exp($0 - normalizer) }.reduce(0, +)
        XCTAssertEqual(total, 1, accuracy: 1e-5)
    }

    func testSamplingFollowsTheDistribution() {
        var scratch: [Float] = []
        var generator = CoherePipeline.SeededGenerator(seed: 7)
        // softmax([log 1, log 3]) = [0.25, 0.75] at temperature 1.
        let logits: [Float] = [0, log(3)]
        var counts = [0, 0]
        for _ in 0..<20_000 {
            counts[CoherePipeline.sample(logits, temperature: 1, scratch: &scratch, using: &generator)] += 1
        }
        XCTAssertEqual(Double(counts[1]) / 20_000, 0.75, accuracy: 0.02)
    }

    func testALowTemperatureSharpensTheDistribution() {
        var scratch: [Float] = []
        var generator = CoherePipeline.SeededGenerator(seed: 7)
        // softmax([0, log 3] / 0.2) = [1, 243] / 244.
        let logits: [Float] = [0, log(3)]
        var first = 0
        for _ in 0..<20_000
        where CoherePipeline.sample(logits, temperature: 0.2, scratch: &scratch, using: &generator) == 0 {
            first += 1
        }
        XCTAssertEqual(Double(first) / 20_000, 1.0 / 244, accuracy: 0.004)
    }

    func testTheSameSeedDrawsTheSameTokens() {
        let logits: [Float] = [0.1, 0.2, 0.3, 0.4, 0.5]
        func draws(seed: UInt64) -> [Int] {
            var scratch: [Float] = []
            var generator = CoherePipeline.SeededGenerator(seed: seed)
            return (0..<50).map { _ in
                CoherePipeline.sample(logits, temperature: 1, scratch: &scratch, using: &generator)
            }
        }
        XCTAssertEqual(draws(seed: 42), draws(seed: 42))
        XCTAssertNotEqual(draws(seed: 42), draws(seed: 43))
    }

    func testTheResultAveragesItsTokenLogProbs() {
        let result = CoherePipeline.TranscriptionResult(
            text: "a", tokenIds: [10], encoderSeconds: 0, decoderSeconds: 0, totalSeconds: 0, cappedWindows: 0,
            tokenLogProbs: [-0.5, -1.5], noSpeechProbability: 0.25)
        XCTAssertEqual(result.averageLogProb ?? 0, -1, accuracy: 1e-6)
        let empty = CoherePipeline.TranscriptionResult(
            text: "", tokenIds: [], encoderSeconds: 0, decoderSeconds: 0, totalSeconds: 0, cappedWindows: 0)
        XCTAssertNil(empty.averageLogProb)
    }
}
