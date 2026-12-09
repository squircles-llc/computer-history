import CoreGraphics
import CoreVideo
import Foundation

/// One captured image of a display.
nonisolated struct CaptureSample: Sendable {
    let pixelBuffer: CVReadOnlyPixelBuffer
    let displayID: CGDirectDisplayID
    let date: Date
    /// Pixels per point of the display.
    var scale: Double? = nil
}
