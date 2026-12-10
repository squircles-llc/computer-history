import Foundation

/// A rectangle in pixels of the screen. The origin is the top-left corner.
nonisolated struct PixelBox: Hashable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    /// To the nearest whole number, a half to the even one.
    static func roundedHalfToEven(_ value: Double) -> Int {
        Int(value.rounded(.toNearestOrEven))
    }
}
