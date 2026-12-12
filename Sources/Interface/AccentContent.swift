import AppKit

/// The colour of a symbol or a label drawn on a fill of the accent colour.
///
/// AppKit chooses the content of a tinted glass button from the tint, and of its controls
/// filled with the accent (a checkbox, a selected segment, a highlighted menu item) from the
/// fill: black where the relative luminance is above one half, white where it is not, the
/// same at rest and pressed and in the light and the dark appearance. What the app draws on
/// the accent itself, and a list's selection, on which AppKit keeps white, take their colour
/// by the same rule, so they match the controls beside them for the app's accent and for
/// every accent colour of System Settings.
enum AccentContent {
    /// The relative luminance of a tint above which AppKit draws black on it.
    static let darkContentLuminance = 0.5

    /// The colour of content on the accent colour of an appearance.
    static func color(in appearance: NSAppearance) -> NSColor {
        isDark(in: appearance) ? .black : .white
    }

    /// Whether content on the accent colour of an appearance is dark.
    static func isDark(in appearance: NSAppearance) -> Bool {
        var isDark = false
        appearance.performAsCurrentDrawingAppearance { isDark = self.isDark(on: .controlAccentColor) }
        return isDark
    }

    /// Whether content on a fill is dark. A colour without components counts as dark enough
    /// for white.
    static func isDark(on fill: NSColor) -> Bool {
        guard let luminance = relativeLuminance(of: fill) else { return false }
        return luminance > darkContentLuminance
    }

    /// The relative luminance of a colour, the Y of CIE XYZ with white at 1, of the colour as
    /// the current appearance gives it. A colour outside sRGB keeps its own luminance.
    static func relativeLuminance(of color: NSColor) -> Double? {
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let linear = color.cgColor.converted(to: space, intent: .defaultIntent, options: nil),
              let components = linear.components, components.count >= 3 else { return nil }
        return 0.2126 * Double(components[0]) + 0.7152 * Double(components[1]) + 0.0722 * Double(components[2])
    }
}
