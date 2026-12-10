import AppKit
import Testing
@testable import App

@Suite struct BackdropToneTests {
    /// A picture whose top part is one gray and whose bottom quarter is another.
    private func picture(top: CGFloat, bottom: CGFloat) -> CGImage {
        let context = CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(gray: top, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        context.setFillColor(gray: bottom, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 16))
        return context.makeImage()!
    }

    private let bottomQuarter = CGRect(x: 0, y: 0, width: 1, height: 0.25)

    @Test func brightnessIsMeasuredInTheRegionOnly() throws {
        let image = picture(top: 0, bottom: 1)
        #expect(try #require(BackdropTone.brightness(of: image, in: bottomQuarter)) > 0.95)
        #expect(try #require(BackdropTone.brightness(of: image, in: CGRect(x: 0.5, y: 0.5, width: 0.25, height: 0.25))) < 0.05)
    }

    @Test func aToneTurnsLightOverBrightPicturesAndKeepsItsSideInBetween() {
        var tone = BackdropTone()
        #expect(!tone.isLight)
        tone.adapt(toBrightness: BackdropTone.brightness(of: picture(top: 0, bottom: 0.9), in: bottomQuarter))
        #expect(tone.isLight)
        tone.adapt(toBrightness: BackdropTone.brightness(of: picture(top: 0, bottom: 0.5), in: bottomQuarter))
        #expect(tone.isLight)
        tone.adapt(toBrightness: BackdropTone.brightness(of: picture(top: 1, bottom: 0.1), in: bottomQuarter))
        #expect(!tone.isLight)
        tone.adapt(toBrightness: BackdropTone.brightness(of: picture(top: 1, bottom: 0.5), in: bottomQuarter))
        #expect(!tone.isLight)
    }
}
