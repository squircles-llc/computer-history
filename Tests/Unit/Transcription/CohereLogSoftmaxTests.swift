import XCTest

@testable import App

/// `CohereWordAligner.logSoftmaxRows` normalizes its own copy in place: the array a caller still
/// holds keeps its values, and rows past the frames that are asked for are dropped.
final class CohereLogSoftmaxTests: XCTestCase {

    func testASharedInputKeepsItsValuesAndPaddingRowsAreDropped() {
        let logits: [Float] = [1000, 999, 998, -1000, -1000, -1000, 7, 8, 9]
        let normalized = CohereWordAligner.logSoftmaxRows(logits, frames: 2, vocabSize: 3)
        XCTAssertEqual(logits, [1000, 999, 998, -1000, -1000, -1000, 7, 8, 9])
        XCTAssertEqual(normalized.count, 6)
        XCTAssertEqual(normalized[0] - normalized[2], 2, accuracy: 1e-6)
        for value in normalized[3...] { XCTAssertEqual(value, -log(Float(3)), accuracy: 1e-6) }
    }

    func testEachRowSumsToOne() {
        let normalized = CohereWordAligner.logSoftmaxRows([1, 2, 3, 0, 0, 0], frames: 2, vocabSize: 3)
        for row in 0..<2 {
            XCTAssertEqual(normalized[(row * 3)..<(row * 3 + 3)].reduce(0) { $0 + exp($1) }, 1, accuracy: 1e-6)
        }
    }

    func testNoFramesGiveNothing() {
        XCTAssertTrue(CohereWordAligner.logSoftmaxRows([1, 2, 3], frames: 0, vocabSize: 3).isEmpty)
    }
}
