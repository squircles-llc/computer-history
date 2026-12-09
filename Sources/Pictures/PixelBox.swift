import Foundation

/// A rectangle in pixels of the screen. The origin is the top-left corner.
nonisolated struct PixelBox: Hashable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var area: Double { width * height }

    /// The share of the two boxes' joined area that both cover.
    func intersectionOverUnion(_ other: PixelBox) -> Double {
        let overlapWidth = max(0, min(x + width, other.x + other.width) - max(x, other.x))
        let overlapHeight = max(0, min(y + height, other.y + other.height) - max(y, other.y))
        let overlap = overlapWidth * overlapHeight
        return overlap / (area + other.area - overlap)
    }

    /// To the nearest whole number, a half to the even one.
    static func roundedHalfToEven(_ value: Double) -> Int {
        Int(value.rounded(.toNearestOrEven))
    }
}
