import Accelerate
import Foundation

/// Every stored picture vector in one block of memory, searched by comparing the query
/// with all of them. That is exact.
nonisolated struct PictureIndex: Sendable {
    private let dimension: Int
    private var pictureIDs: [Int64] = []
    private var storage: [Float] = []
    /// The highest picture identifier loaded, from which loading continues.
    private(set) var lastPictureID: Int64 = 0

    var count: Int { pictureIDs.count }

    init(dimension: Int) {
        self.dimension = dimension
    }

    /// A unit vector as stored: 16-bit floats, little-endian. At this precision a cosine
    /// moves by less than 0.0001, which the model's probability does not notice; one byte
    /// a number moves it by up to 0.01, which changes the probability by up to 0.2.
    static func stored(_ vector: [Float]) -> Data {
        vector.map { Float16($0).bitPattern.littleEndian }.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    mutating func append(pictureID: Int64, vector: Data) {
        lastPictureID = max(lastPictureID, pictureID)
        guard vector.count == dimension * 2 else { return }
        pictureIDs.append(pictureID)
        vector.withUnsafeBytes { bytes in
            for index in 0..<dimension {
                storage.append(Float(Float16(bitPattern: UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 2, as: UInt16.self)))))
            }
        }
    }

    /// The pictures most like `query`, best first, each with the cosine of the two vectors.
    func nearest(to query: [Float], limit: Int, among allowed: IdentifierSet? = nil) -> [(pictureID: Int64, cosine: Float)] {
        guard query.count == dimension, !pictureIDs.isEmpty else { return [] }
        var scores = [Float](repeating: 0, count: pictureIDs.count)
        vDSP_mmul(storage, 1, query, 1, &scores, 1, vDSP_Length(pictureIDs.count), 1, vDSP_Length(dimension))
        return scores.indices.filter { allowed?.contains(pictureIDs[$0]) != false }.sorted { scores[$0] != scores[$1] ? scores[$0] > scores[$1] : pictureIDs[$0] > pictureIDs[$1] }
            .prefix(limit).map { (pictureIDs[$0], scores[$0]) }
    }
}
