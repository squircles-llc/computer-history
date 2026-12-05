import Foundation

/// A color in OKLCH: perceptual lightness, chroma and hue. Colors with the same lightness
/// here look equally light, which plain RGB brightness does not guarantee.
nonisolated struct OKLCHColor: Equatable {
    /// Perceptual lightness, 0 (black) to 1 (white).
    var lightness: Double
    /// Colorfulness, 0 for gray; sRGB colors reach about 0.32.
    var chroma: Double
    /// Hue angle in radians.
    var hue: Double

    init(lightness: Double, chroma: Double, hue: Double) {
        self.lightness = lightness
        self.chroma = chroma
        self.hue = hue
    }

    /// Creates the color of gamma-encoded sRGB components in 0...1.
    init(red: Double, green: Double, blue: Double) {
        let r = Self.linear(red), g = Self.linear(green), b = Self.linear(blue)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        let a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let bAxis = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        lightness = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        chroma = (a * a + bAxis * bAxis).squareRoot()
        hue = atan2(bAxis, a)
    }

    /// Gamma-encoded sRGB components, each in 0...1. A color too colorful for sRGB at its
    /// lightness is brought into range by lowering its chroma, keeping lightness and hue.
    var sRGB: (red: Double, green: Double, blue: Double) {
        var candidate = self
        var components = candidate.unclampedLinearRGB
        // Halve toward the largest chroma that fits; 12 steps is finer than 8-bit color.
        if !Self.isInGamut(components) {
            var low = 0.0, high = chroma
            for _ in 0..<12 {
                candidate.chroma = (low + high) / 2
                if Self.isInGamut(candidate.unclampedLinearRGB) { low = candidate.chroma } else { high = candidate.chroma }
            }
            candidate.chroma = low
            components = candidate.unclampedLinearRGB
        }
        return (Self.encoded(components.0), Self.encoded(components.1), Self.encoded(components.2))
    }

    private var unclampedLinearRGB: (Double, Double, Double) {
        let a = chroma * cos(hue), b = chroma * sin(hue)
        let l = pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m = pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s = pow(lightness - 0.0894841775 * a - 1.2914855480 * b, 3)
        return (
            4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
        )
    }

    private static func isInGamut(_ components: (Double, Double, Double)) -> Bool {
        let range = -0.0001...1.0001
        return range.contains(components.0) && range.contains(components.1) && range.contains(components.2)
    }

    private static func linear(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    private static func encoded(_ value: Double) -> Double {
        let clamped = min(max(value, 0), 1)
        return clamped <= 0.0031308 ? clamped * 12.92 : 1.055 * pow(clamped, 1 / 2.4) - 0.055
    }
}
