import CoreGraphics

/// A display that images are taken of, and the way to take one.
nonisolated struct CaptureDisplay: Sendable {
    let id: CGDirectDisplayID
    /// Pixels per point.
    let scale: Double
    /// The height of the menu bar in pixels; zero where it is hidden.
    let menuBarHeight: Int
    /// Takes one image of the display as it is now, in the display's own colors.
    let takeImage: @Sendable () async throws -> ScreenImage
    /// Takes one image for the live picture at "Now": the screen as it is, excluded apps
    /// included, apart from the queue of the recording's images. It is never recorded.
    /// `nil` where the display has no live picture.
    var takeLiveImage: (@Sendable () async throws -> ScreenImage)?
}
