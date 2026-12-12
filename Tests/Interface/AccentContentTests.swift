import AppKit
import Testing
@testable import App

/// The rule of AppKit's tinted glass, measured on macOS 27.3: black content on a tint whose
/// relative luminance is above one half, white on any other.
@MainActor @Suite struct AccentContentTests {
    private func sRGB(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }

    private func displayP3(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> NSColor {
        NSColor(displayP3Red: red, green: green, blue: blue, alpha: 1)
    }

    /// The accent colours of System Settings, as `controlAccentColor` gives them in the light
    /// and the dark appearance. Only the yellow has dark content, as AppKit draws it.
    @Test(arguments: [
        ("red, light", 0.878, 0.220, 0.243, false), ("red, dark", 1.000, 0.322, 0.341, false),
        ("orange", 0.969, 0.510, 0.106, false),
        ("yellow, light", 1.000, 0.780, 0.149, true), ("yellow, dark", 1.000, 0.776, 0.000, true),
        ("green", 0.384, 0.729, 0.275, false), ("blue", 0.000, 0.478, 1.000, false),
        ("purple, light", 0.584, 0.239, 0.588, false), ("purple, dark", 0.647, 0.314, 0.655, false),
        ("pink", 0.969, 0.310, 0.620, false), ("graphite", 0.549, 0.549, 0.549, false),
    ]) func theSystemsAccents(name: String, red: Double, green: Double, blue: Double, isDark: Bool) {
        #expect(AccentContent.isDark(on: sRGB(red, green, blue)) == isDark, "\(name)")
    }

    /// The app's amber has dark content in each of its values, with room to spare.
    @Test func theAppsAmber() throws {
        for color in [displayP3(0.99, 0.685, 0.145), displayP3(1.00, 0.68, 0.17), sRGB(1, 0.69, 0)] {
            let luminance = try #require(AccentContent.relativeLuminance(of: color))
            #expect(luminance > 0.515 && luminance < 0.53, "\(color) has luminance \(luminance)")
            #expect(AccentContent.isDark(on: color))
        }
    }

    /// The colour set itself, in both appearances: what the app is built with.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua]) func theColourSetHasDarkContent(appearance: NSAppearance.Name) throws {
        let appearance = try #require(NSAppearance(named: appearance))
        let accent = try #require(NSColor(named: "AccentColor"))
        var luminance: Double?
        appearance.performAsCurrentDrawingAppearance { luminance = AccentContent.relativeLuminance(of: accent) }
        #expect(try #require(luminance) > 0.515)
    }

    /// The turn is at one half: the two ambers nearest to it that
    /// AppKit was seen to draw differently, and two grays.
    @Test func theTurnIsAtOneHalf() {
        #expect(AccentContent.isDark(on: displayP3(0.9848, 0.6668, 0.1372)))
        #expect(!AccentContent.isDark(on: displayP3(0.9845, 0.6659, 0.1368)))
        #expect(AccentContent.isDark(on: displayP3(0.740, 0.740, 0.740)))
        #expect(!AccentContent.isDark(on: displayP3(0.735, 0.735, 0.735)))
    }

    @Test func aColourOutsideSRGBKeepsItsLuminance() throws {
        let wide = try #require(AccentContent.relativeLuminance(of: displayP3(1, 0, 0)))
        let narrow = try #require(AccentContent.relativeLuminance(of: sRGB(1, 0, 0)))
        #expect(wide > narrow + 0.01)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua]) func theContentColourFollowsTheAccentOfTheAppearance(name: NSAppearance.Name) throws {
        let appearance = try #require(NSAppearance(named: name))
        let white = try #require(AccentContent.color(in: appearance).usingColorSpace(.genericGamma22Gray)).whiteComponent
        #expect(white == (AccentContent.isDark(in: appearance) ? 0 : 1))
    }
}
