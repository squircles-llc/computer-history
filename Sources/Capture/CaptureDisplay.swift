import CoreGraphics

/// A display that images are taken of, and the way to take one.
nonisolated struct CaptureDisplay: Sendable {
    let id: CGDirectDisplayID
    /// Pixels per point.
    let scale: Double
    /// The height of the menu bar in pixels; zero where it is hidden.
    let menuBarHeight: Int
    /// Takes one image of the display as it is now: 32 bits a pixel, in the display's own colors.
    let takeImage: @Sendable () async throws -> CGImage
}
