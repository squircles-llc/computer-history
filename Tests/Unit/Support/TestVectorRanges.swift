@testable import App

extension VectorRanges {
    /// Ranges in which −1, 0 and 1 are read back exactly, and a dot product of such values
    /// with a query of them is computed exactly: steps of 1/64, from half a step below −1.
    static func exact(dimension: Int) -> VectorRanges {
        let lower: Float = -1 - 1.0 / 128
        return VectorRanges(lower: [Float](repeating: lower, count: dimension), upper: [Float](repeating: lower + 255.0 / 64, count: dimension))
    }
}
