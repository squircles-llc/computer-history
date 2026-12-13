import AppKit
import Testing
@testable import App

@MainActor @Suite struct TheaterCeilingTests {
    private let screen = CGRect(x: 320, y: 288, width: 1920, height: 1080)
    private let bounds = CGRect(x: 0, y: 0, width: 2560, height: 1440)

    /// Check the closed form against direct integration at a point off the centerline.
    @Test func aPatchContributesBothCosinesAndTheInverseSquareOfDistance() {
        let z = 0.2
        let x = 0.3
        let width = 16.0 / 9.0
        let n = 512
        var sum = 0.0
        for row in 0..<n {
            let q = 0.01 + (Double(row) + 0.5) / Double(n)
            for column in 0..<n {
                let dx = width * ((Double(column) + 0.5) / Double(n) - 0.5) - x
                let squared = dx * dx + z * z + q * q
                sum += z * q / (squared * squared)
            }
        }
        let measured = sum * width / (.pi * Double(n * n))
        let factor = TheaterCeiling.Transport.viewFactor(
            z: z, left: -width / 2 - x, right: width / 2 - x, top: 0.01, bottom: 1.01
        )
        #expect(abs(measured - factor) < 0.000003)
    }

    private func image(width: Int = 256, space: CFString = CGColorSpace.sRGB, _ paint: (CGContext) -> Void) -> CGImage {
        let context = CGContext(data: nil, width: width, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: space)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        paint(context)
        return context.makeImage()!
    }

    /// The first texture row in the bitmap is the far edge of the ceiling.
    private func light(_ image: CGImage, column: Int, depth: Int, channel: Int = 0) throws -> Float {
        let data = try #require(image.dataProvider?.data)
        return withExtendedLifetime(data) {
            let pixels = UnsafeRawPointer(CFDataGetBytePtr(data)!).assumingMemoryBound(to: Float.self)
            return pixels[((image.height - depth - 1) * image.width + column) * 4 + channel]
        }
    }

    @Test func theCeilingStartsDarkBrightensAndReceivesLightEvenFromTheLowerScreen() throws {
        let transfer = TheaterCeiling.Transport(grid: .init(screen: screen, bounds: bounds))
        let white = try #require(transfer.image(image {
            $0.setFillColor(gray: 1, alpha: 1)
            $0.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        }))
        let x = white.width / 2
        let crest = try light(white, column: x, depth: 16)
        #expect(try light(white, column: x, depth: 0) == 0)
        #expect(try light(white, column: x, depth: 1) < crest)
        #expect(abs(crest - 0.03227) < 0.0001)
        #expect(try light(white, column: x, depth: 80) < crest)
        #expect(try light(white, column: 0, depth: 16) < crest / 10)
        let lower = try #require(transfer.image(image {
            $0.setFillColor(gray: 1, alpha: 1)
            $0.fill(CGRect(x: 0, y: 0, width: 256, height: 128))
        }))
        let near = try light(lower, column: x, depth: 2)
        let far = try light(lower, column: x, depth: 80)
        #expect(near >= 0 && near < crest / 100)
        #expect(far > 0 && far > near)
    }

    @Test func theColorsKeepTheirSidesAndMixInLinearLight() throws {
        let transfer = TheaterCeiling.Transport(grid: .init(screen: screen, bounds: bounds))
        let split = try #require(transfer.image(image {
            $0.setFillColor(NSColor.red.cgColor)
            $0.fill(CGRect(x: 0, y: 0, width: 128, height: 256))
            $0.setFillColor(NSColor.blue.cgColor)
            $0.fill(CGRect(x: 128, y: 0, width: 128, height: 256))
        }))
        let x = split.width / 2
        for column in [x - 16, x + 16] {
            let red = try light(split, column: column, depth: 16)
            let blue = try light(split, column: column, depth: 16, channel: 2)
            #expect(column < x ? red > blue : blue > red)
        }
        let striped = try #require(transfer.image(image {
            $0.setFillColor(gray: 1, alpha: 1)
            for x in stride(from: 0, to: 256, by: 2) { $0.fill(CGRect(x: x, y: 0, width: 1, height: 256)) }
        }))
        let half = try light(striped, column: x, depth: 16)
        #expect(abs(half - 0.03227 / 2) < 0.0001)
    }

    @Test func fineRulesDoNotAllLightOrDarkenTheCeilingAtOnce() throws {
        let transfer = TheaterCeiling.Transport(grid: .init(screen: screen, bounds: bounds))
        for width in [5120, 5121] {
            let field = try #require(transfer.image(image(width: width) {
                $0.setFillColor(gray: 1, alpha: 1)
                for x in stride(from: 0, to: width, by: 2) { $0.fill(CGRect(x: x, y: 0, width: 1, height: 256)) }
            }))
            let level = try light(field, column: field.width / 2, depth: 16)
            #expect(abs(level / 0.03227 - 0.5) < 0.05)
        }
    }

    @Test func aWideGamutPictureKeepsItsColorOutsideTheSRGBTriangle() throws {
        let transfer = TheaterCeiling.Transport(grid: .init(screen: screen, bounds: bounds))
        let red = try #require(transfer.image(image(space: CGColorSpace.displayP3) {
            $0.setFillColor(NSColor(displayP3Red: 1, green: 0, blue: 0, alpha: 1).cgColor)
            $0.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        }))
        let x = red.width / 2
        #expect(try light(red, column: x, depth: 16) > 0.038)
        #expect(try light(red, column: x, depth: 16, channel: 1) < 0)
    }

    @Test func aGridChangePlacesTheNewFieldWithItsOwnGeometry() async throws {
        let ceiling = TheaterCeiling()
        ceiling.show(image { _ in }, blending: nil, mix: 0, dimming: 0)
        ceiling.layout(screen: screen, bounds: bounds)
        await ceiling.settled()
        let oldBounds = ceiling.layer.bounds
        let field = try #require(ceiling.layer.contents)
        ceiling.layout(screen: screen.insetBy(dx: 0.00001, dy: 0), bounds: bounds)
        await ceiling.settled()
        #expect((ceiling.layer.contents as AnyObject?) === (field as AnyObject))
        ceiling.layout(screen: screen.insetBy(dx: 300, dy: 0), bounds: bounds)
        #expect(ceiling.layer.bounds == oldBounds)
        await ceiling.settled()
        #expect(ceiling.layer.bounds != oldBounds)
        #expect((ceiling.layer.contents as AnyObject?) !== (field as AnyObject))
    }

    @Test func aPauseReusesItsTwoFieldsAndClearingItCancelsPendingLight() async throws {
        let ceiling = TheaterCeiling()
        let first = image { _ in }
        let second = image { _ in }
        ceiling.show(first, blending: second, mix: 0.1, dimming: 0.4)
        ceiling.layout(screen: screen, bounds: bounds)
        await ceiling.settled()
        let overlay = try #require(ceiling.layer.sublayers?.first)
        let field = try #require(overlay.contents)
        #expect(ceiling.layer.position.y > screen.maxY)
        #expect(ceiling.layer.transform.m24 < 0)
        ceiling.show(first, blending: second, mix: 0.6, dimming: 0.5)
        await ceiling.settled()
        #expect((overlay.contents as AnyObject?) === (field as AnyObject))
        #expect(overlay.opacity == 0.6 && ceiling.layer.opacity == 0.5)
        ceiling.show(second, blending: first, mix: 0.2, dimming: 0.4)
        ceiling.show(nil, blending: nil, mix: 0, dimming: 0)
        await ceiling.settled()
        #expect(ceiling.layer.contents == nil && overlay.contents == nil)
    }
}
