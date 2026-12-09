import Foundation

/// A region of the screen in whole pixels.
nonisolated struct PixelRegion: Hashable, Sendable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int
}
