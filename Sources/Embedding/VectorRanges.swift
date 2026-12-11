import Foundation

/// The range of each dimension of a kind of vector, by which a vector is stored in a byte
/// a component: FAISS's 8-bit scalar quantizer (`ScalarQuantizer` with `QT_8bit` and the
/// range `RS_minmax`; Douze et al., "The Faiss library", 2024). A component is coded as
/// `floor(255 × (x − lower) / (upper − lower))`, kept within 0 to 255, and read back as the
/// middle of its step, `lower + (code + 0.5) / 255 × (upper − lower)`.
///
/// The ranges are trained once, on many vectors of the kind, as FAISS trains the quantizer,
/// and kept with the code; a store records the ranges its rows were coded with
/// (`VectorStore`).
nonisolated struct VectorRanges: Codable, Equatable, Sendable {
    /// The least value of each dimension in the vectors trained on.
    let lower: [Float]
    /// The greatest value of each dimension in the vectors trained on.
    let upper: [Float]

    var dimension: Int { lower.count }

    init(lower: [Float], upper: [Float]) {
        precondition(lower.count == upper.count && zip(lower, upper).allSatisfy { $0 < $1 })
        self.lower = lower
        self.upper = upper
    }

    /// Ranges read from a JSON file of the app's resources, `{"lower": […], "upper": […]}`.
    init(resource name: String) {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json"),
            let data = try? Data(contentsOf: url), let ranges = try? JSONDecoder().decode(VectorRanges.self, from: data)
        else { preconditionFailure("The app's resources have no ranges named \(name).") }
        self = ranges
    }

    /// A vector as stored: one byte a component.
    func coded(_ vector: [Float]) -> Data {
        precondition(vector.count == dimension)
        return Data((0..<dimension).map { index in
            let place = 255 * (vector[index] - lower[index]) / (upper[index] - lower[index])
            return UInt8(max(0, min(255, place.rounded(.down))))
        })
    }

    /// What the dot product of `query` with a stored vector is made of: the vector's codes
    /// times `weights`, plus `offset`. It is the dot product with the vector read back.
    func scoring(_ query: [Float]) -> (weights: [Float], offset: Float) {
        var weights = [Float](repeating: 0, count: dimension)
        var offset: Float = 0
        for index in 0..<dimension {
            let step = (upper[index] - lower[index]) / 255
            weights[index] = query[index] * step
            offset += query[index] * (lower[index] + step / 2)
        }
        return (weights, offset)
    }
}
