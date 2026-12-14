import AppKit

/// Whether what is under something drawn by the app is light or dark, and so which
/// appearance, light with dark content or dark with light content, suits what is drawn
/// there. The brightness is the one the window server measures (`BackdropBrightness`).
///
/// A tone keeps its side while the brightness is middling, so it does not flicker when
/// what is under it changes quickly, as it does while scrubbing.
nonisolated struct BackdropTone {
    /// The brightness above which a dark tone turns light, and below which a light one
    /// turns dark.
    private static let lightThreshold = 0.62
    private static let darkThreshold = 0.42

    private(set) var isLight = false

    var appearanceName: NSAppearance.Name { isLight ? .aqua : .darkAqua }

    /// Changes sides if the brightness, from 0 to 1, is clearly the other one.
    mutating func adapt(toBrightness brightness: Double) {
        if brightness > Self.lightThreshold {
            isLight = true
        } else if brightness < Self.darkThreshold {
            isLight = false
        }
    }
}
