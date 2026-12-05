import Foundation
import Testing
@testable import App

@Suite struct OKLCHColorTests {
    @Test func knownColorsConvertCorrectly() {
        // Reference values from the OKLab definition.
        let white = OKLCHColor(red: 1, green: 1, blue: 1)
        #expect(abs(white.lightness - 1) < 0.001 && white.chroma < 0.001)
        let red = OKLCHColor(red: 1, green: 0, blue: 0)
        #expect(abs(red.lightness - 0.628) < 0.001 && abs(red.chroma - 0.2577) < 0.001)
        let blue = OKLCHColor(red: 0, green: 0, blue: 1)
        #expect(abs(blue.lightness - 0.452) < 0.001 && abs(blue.chroma - 0.3132) < 0.001)
    }

    @Test func roundTripPreservesColorsInGamut() {
        for (r, g, b) in [(0.2, 0.5, 0.9), (0.9, 0.3, 0.1), (0.5, 0.5, 0.5), (0.05, 0.8, 0.4)] {
            let components = OKLCHColor(red: r, green: g, blue: b).sRGB
            #expect(abs(components.red - r) < 0.002 && abs(components.green - g) < 0.002 && abs(components.blue - b) < 0.002)
        }
    }

    /// Setting one lightness gives every color that lightness, with its hue kept, even
    /// when the color has to lose chroma to fit in sRGB.
    @Test func settingLightnessEqualizesColorsAndKeepsHue() {
        let inputs = [(1.0, 0.0, 0.0), (0.0, 0.0, 1.0), (1.0, 0.9, 0.0), (0.1, 0.12, 0.2), (0.95, 0.95, 0.98), (0.0, 0.6, 0.2)]
        for (r, g, b) in inputs {
            let original = OKLCHColor(red: r, green: g, blue: b)
            var adjusted = original
            adjusted.lightness = 0.7
            let components = adjusted.sRGB
            let result = OKLCHColor(red: components.red, green: components.green, blue: components.blue)
            #expect(abs(result.lightness - 0.7) < 0.005, "lightness of (\(r), \(g), \(b)) became \(result.lightness)")
            if original.chroma > 0.05 {
                #expect(abs(cos(result.hue) - cos(original.hue)) < 0.03 && abs(sin(result.hue) - sin(original.hue)) < 0.03)
            }
        }
    }
}
