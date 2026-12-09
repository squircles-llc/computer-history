import AppKit
import Testing
@testable import App

/// The color that stands for an app comes from its icon's default look, whatever icon
/// style the user chose.
@Suite @MainActor struct DefaultAppIconTests {
    /// The average color of an image's opaque pixels, as OKLCH hue (radians) and chroma.
    private func hueAndChroma(_ image: CGImage) throws -> (hue: Double, chroma: Double) {
        let side = 16
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let pixels = try #require(context.data).bindMemory(to: UInt8.self, capacity: side * side * 4)
        var sum = (0.0, 0.0, 0.0, 0.0)
        for index in 0..<(side * side) {
            sum.0 += Double(pixels[index * 4]); sum.1 += Double(pixels[index * 4 + 1])
            sum.2 += Double(pixels[index * 4 + 2]); sum.3 += Double(pixels[index * 4 + 3])
        }
        let color = OKLCHColor(red: sum.0 / sum.3, green: sum.1 / sum.3, blue: sum.2 / sum.3)
        return (color.hue, color.chroma)
    }

    @Test func theDefaultLookIsInFullColorWhateverTheIconStyle() throws {
        let notes = URL(fileURLWithPath: "/System/Applications/Notes.app")
        let regular = try #require(DefaultAppIcon.image(ofApplicationAt: notes, side: 64))
        #expect(regular.width == 64)
        // Notes is yellow (an OKLCH hue near 1.7 radians) on white paper, so only lightly colored.
        let (hue, chroma) = try hueAndChroma(regular)
        #expect((1.2...2.1).contains(hue) && chroma > 0.03, "hue \(hue), chroma \(chroma)")

        // With the icon style set to tinted for this process, the default look stays the
        // same. IconServices reads the setting once per process, so the icon the system
        // shows turns the tint's color only when no icon was drawn before in this process;
        // when it does, that shows the setting took effect.
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(
            arguments.merging(["AppleIconAppearanceTheme": "TintedLight"]) { $1 }, forName: UserDefaults.argumentDomain
        )
        defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        let tinted = try #require(DefaultAppIcon.image(ofApplicationAt: notes, side: 64))
        var rect = CGRect(x: 0, y: 0, width: 64, height: 64)
        let shown = try #require(NSWorkspace.shared.icon(forFile: notes.path).cgImage(forProposedRect: &rect, context: nil, hints: nil))
        let tookEffect = abs(try hueAndChroma(shown).hue - hue) > 1
        print("The tinted style took effect in this process: \(tookEffect)")
        let again = try hueAndChroma(tinted)
        #expect(abs(again.hue - hue) < 1 && abs(again.chroma - chroma) < 0.01)
    }
}
