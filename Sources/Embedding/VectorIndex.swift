import Accelerate
import Foundation

/// Every stored vector in one block of memory, searched by comparing the query with all of
/// them. That is exact, and at this size faster than any approximate index would be worth:
/// a million vectors take a few milliseconds.
nonisolated struct VectorIndex: Sendable {
    private let dimension: Int
    private var passageIDs: [Int64] = []
    private var storage: [Int8] = []
    /// The highest row identifier loaded, from which loading continues.
    private(set) var lastRowID: Int64 = 0

    var count: Int { passageIDs.count }

    init(dimension: Int = EmbeddingModel.dimension) {
        self.dimension = dimension
    }

    /// A unit vector as stored: each component times 127, rounded to a signed byte. Search
    /// quality is the same as with the full floating-point values at a quarter of the size.
    static func quantized(_ vector: [Float]) -> Data {
        Data(vector.map { UInt8(bitPattern: Int8(max(-127, min(127, ($0 * 127).rounded())))) })
    }

    mutating func append(_ embedding: StoredEmbedding) {
        lastRowID = max(lastRowID, embedding.rowID)
        guard embedding.vector.count == dimension else { return }
        passageIDs.append(embedding.passageID)
        embedding.vector.withUnsafeBytes { storage.append(contentsOf: $0.bindMemory(to: Int8.self)) }
    }

    /// The passages closest to `query`, best first, each with its similarity.
    /// - Parameters:
    ///   - minimumScore: Vectors less similar than this never count as related.
    ///   - margin: How far below the best match a vector may be and still count.
    func nearest(to query: [Float], minimumScore: Float, margin: Float, limit: Int) -> [RelatedPassage] {
        guard query.count == dimension, !passageIDs.isEmpty else { return [] }
        var best: [Int64: Float] = [:]
        let blockRowCount = 2048
        var block = [Float](repeating: 0, count: blockRowCount * dimension)
        var scores = [Float](repeating: 0, count: blockRowCount)
        var scale: Float = 1 / 127
        storage.withUnsafeBufferPointer { storage in
            for start in stride(from: 0, to: passageIDs.count, by: blockRowCount) {
                let rowCount = min(blockRowCount, passageIDs.count - start)
                vDSP_vflt8(storage.baseAddress! + start * dimension, 1, &block, 1, vDSP_Length(rowCount * dimension))
                vDSP_mmul(block, 1, query, 1, &scores, 1, vDSP_Length(rowCount), 1, vDSP_Length(dimension))
                vDSP_vsmul(scores, 1, &scale, &scores, 1, vDSP_Length(rowCount))
                for row in 0..<rowCount where scores[row] >= minimumScore {
                    let passageID = passageIDs[start + row]
                    if scores[row] > best[passageID] ?? -1 { best[passageID] = scores[row] }
                }
            }
        }
        guard let top = best.values.max() else { return [] }
        return best.filter { $0.value >= top - margin }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key > $1.key }
            .prefix(limit).map { RelatedPassage(passageID: $0.key, score: $0.value) }
    }
}
