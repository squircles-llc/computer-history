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

    /// A picture whose left half is one gray and whose right half is another.
    private func picture(left: CGFloat, right: CGFloat) -> CGImage {
        let context = CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(gray: left, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 64))
        context.setFillColor(gray: right, alpha: 1)
        context.fill(CGRect(x: 32, y: 0, width: 32, height: 64))
        return context.makeImage()!
    }

    /// A screen of 1600 × 1000 points and a control on it near the bottom, in the middle.
    private let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)
    private let control = CGRect(x: 700, y: 40, width: 200, height: 30)

    /// The tone a control that was light takes over a brightness.
    private func isLightAfter(_ brightness: Double?) -> Bool {
        var tone = BackdropTone()
        tone.adapt(toBrightness: 1)
        tone.adapt(toBrightness: brightness)
        return tone.isLight
    }

    /// A light picture shown smaller than the screen ends above the control; what is behind
    /// the control is the black around the picture.
    @Test func aControlPastTheEndOfALightPictureIsOverTheGround() throws {
        let white = picture(top: 1, bottom: 1)
        let pictureFrame = CGRect(x: 400, y: 250, width: 800, height: 500)
        let brightness = try #require(BackdropTone.brightness(behind: control, of: white, drawnIn: pictureFrame, onGround: 0))
        #expect(brightness == 0)
        #expect(!isLightAfter(brightness))
        // With no picture at all there is only the ground.
        #expect(BackdropTone.brightness(behind: control, of: nil, drawnIn: screen, onGround: 0) == 0)
    }

    @Test func aControlOverAPictureTakesThePartOfThePictureBehindIt() throws {
        // The picture fills the screen; its bottom quarter is behind the control.
        let lightThere = try #require(BackdropTone.brightness(behind: control, of: picture(top: 0, bottom: 1), drawnIn: screen, onGround: 0))
        #expect(lightThere > 0.95)
        #expect(isLightAfter(lightThere))
        let darkThere = try #require(BackdropTone.brightness(behind: control, of: picture(top: 1, bottom: 0), drawnIn: screen, onGround: 0))
        #expect(darkThere < 0.05)
        #expect(!isLightAfter(darkThere))
        // A picture drawn in a part of the screen is read where it is drawn: its dark
        // bottom quarter lies above the control, which is over its light top.
        let shifted = CGRect(x: 0, y: -2000, width: 1600, height: 2400)
        #expect(try #require(BackdropTone.brightness(behind: control, of: picture(top: 1, bottom: 0), drawnIn: shifted, onGround: 0)) > 0.95)
    }

    @Test func aControlHalfOverLightAndHalfOverDarkIsInBetweenAndKeepsItsSide() throws {
        // Half of the control over each half of one picture.
        let halves = try #require(BackdropTone.brightness(behind: control, of: picture(left: 1, right: 0), drawnIn: screen, onGround: 0))
        #expect(abs(halves - 0.5) < 0.05)
        // Half of the control over a white picture and half past its end, over the ground.
        let white = picture(top: 1, bottom: 1)
        let endsUnderTheControl = CGRect(x: 0, y: 0, width: 800, height: 1000)
        let mixed = try #require(BackdropTone.brightness(behind: control, of: white, drawnIn: endsUnderTheControl, onGround: 0))
        #expect(abs(mixed - 0.5) < 0.01)
        // A quarter of it over the picture.
        let quarter = try #require(BackdropTone.brightness(
            behind: control, of: white, drawnIn: CGRect(x: 0, y: 0, width: 750, height: 1000), onGround: 0
        ))
        #expect(abs(quarter - 0.25) < 0.01)
        for brightness in [halves, mixed] {
            #expect(isLightAfter(brightness))
            var dark = BackdropTone()
            dark.adapt(toBrightness: brightness)
            #expect(!dark.isLight)
        }
    }
}
