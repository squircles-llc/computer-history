import Foundation

/// A box a finder returned, with corners in 32-bit numbers as the finder models give them.
nonisolated struct Detection: Sendable {
    var x1: Float
    var y1: Float
    var x2: Float
    var y2: Float
    var confidence: Float
    var classIndex: Int

    var box: PixelBox { PixelBox(x: Double(x1), y: Double(y1), width: Double(x2 - x1), height: Double(y2 - y1)) }
}
