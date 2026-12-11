import Foundation
import Testing
@testable import App

struct TextEmbedderTests {
    private let prefix: [Int32] = [900, 901, 902]

    private func text(_ count: Int) -> [Int32] {
        (0..<count).map { Int32($0) }
    }

    @Test func aTextTheModelReadsAtOnceIsOneRowAsItIsWrittenWhole() {
        // Prefix and text written as one string can give other tokens where they meet.
        let whole: [Int32] = [900, 901, 777, 1, 2, 3]
        #expect(TextEmbedder.rows(prefix: prefix, text: text(4), whole: whole, capacity: 6) == [whole])
    }

    @Test func aLongerTextIsReadInWindowsThatOverlapByHalfAndReachItsEnd() {
        let text = text(11)
        // The prefix leaves four tokens of a capacity of seven.
        #expect(TextEmbedder.rows(prefix: prefix, text: text, whole: prefix + text, capacity: 7) == [
            prefix + [0, 1, 2, 3], prefix + [2, 3, 4, 5], prefix + [4, 5, 6, 7], prefix + [6, 7, 8, 9], prefix + [8, 9, 10],
        ])
        let five = self.text(5)
        #expect(TextEmbedder.rows(prefix: prefix, text: five, whole: prefix + five, capacity: 7) == [
            prefix + [0, 1, 2, 3], prefix + [2, 3, 4],
        ])
    }

    @Test func aWindowThatEndsAtTheTextsEndIsTheLast() {
        let text = text(8)
        #expect(TextEmbedder.rows(prefix: prefix, text: text, whole: prefix + text, capacity: 7) == [
            prefix + [0, 1, 2, 3], prefix + [2, 3, 4, 5], prefix + [4, 5, 6, 7],
        ])
    }

    @Test func theModelsInputLengthsNameItsFunctions() {
        #expect(EmbeddingModel.functionName(forLength: 64) == "length64")
        #expect(EmbeddingModel.standard.inputLengths == [64, 128, 256, 512])
    }
}
