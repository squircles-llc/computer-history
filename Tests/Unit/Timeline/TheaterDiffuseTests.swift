import AppKit
import simd
import Testing
@testable import App

@MainActor @Suite struct TheaterDiffuseTests {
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
        let factor = TheaterDiffuse.Transport.viewFactor(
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

    /// The first texture row in the bitmap is the far edge of each surface.
    private func light(_ image: CGImage, column: Int, depth: Int, channel: Int = 0) throws -> Float {
        let data = try #require(image.dataProvider?.data)
        return withExtendedLifetime(data) {
            let pixels = UnsafeRawPointer(CFDataGetBytePtr(data)!).assumingMemoryBound(to: Float.self)
            return pixels[((image.height - depth - 1) * image.width + column) * 4 + channel]
        }
    }

    // Full white at a depth of 1/20 of the screen height, in linear light.
    private let ceilingWhite: Float = 0.03814
    private let floorWhite: Float = 0.03102

    @Test func theRoomGainsMoreLightFromDarkPicturesWithoutReversingBrightness() throws {
        let transfer = TheaterDiffuse.Transport(grid: .init(screen: screen, bounds: bounds))
        var previous = TheaterDiffuse.Transport.roomLight(.zero)
        for value in 0...255 {
            let input = Float(value) / 255
            let output = TheaterDiffuse.Transport.roomLight(SIMD3(repeating: input))
            #expect(value == 0 ? output.ceiling.x == 0 : output.ceiling.x > previous.ceiling.x)
            #expect(value == 0 ? output.floor.x == 0 : output.floor.x > previous.floor.x)
            previous = output
        }
        for value in [0.0, 0.1, 0.9, 1.0] {
            let fields = try #require(transfer.image(image(space: CGColorSpace.linearSRGB) { context in
                context.setFillColor(CGColor(colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!,
                                             components: [value, value, value, 1])!)
                context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
            }))
            for (field, white) in [(fields.floor, floorWhite), (fields.ceiling, ceilingWhite)] {
                let actual = try light(field, column: field.width / 2, depth: 16)
                if value == 0 {
                    #expect(actual == 0)
                } else {
                    let gain = actual / (Float(value) * white / 1.16)
                    if value < 0.5 {
                        #expect(gain > 4, "Gain \(gain) at \(value)")
                    } else {
                        #expect((1.05...1.35).contains(gain), "Gain \(gain) at \(value)")
                    }
                }
            }
        }
    }

    @Test func saturatedColorsBrightenWithoutClippingOrChangingHue() {
        let white = TheaterDiffuse.Transport.roomLight(SIMD3(repeating: 1))
        for color in [SIMD3<Float>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1), SIMD3(0.2, 0.1, 1)] {
            var previous = TheaterDiffuse.Transport.roomLight(.zero)
            for value in 1...255 {
                let result = TheaterDiffuse.Transport.roomLight(color * (Float(value) / 255))
                for (light, prior, limit) in [(result.floor, previous.floor, white.floor),
                                               (result.ceiling, previous.ceiling, white.ceiling)] {
                    let peak = light.max()
                    #expect(peak > prior.max())
                    #expect(peak <= limit.x)
                    #expect(simd_length(light - peak * color) < 0.00001)
                }
                previous = result
            }
        }
    }

    @Test func aCharcoalScreenLightsTheFloorWithoutLiftingTheCeiling() throws {
        let transfer = TheaterDiffuse.Transport(grid: .init(screen: screen, bounds: bounds))
        let gray = try #require(transfer.image(image { context in
            let value: CGFloat = 15 / 255
            context.setFillColor(CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         components: [value, value, value, 1])!)
            context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        }))
        let ceiling = try light(gray.ceiling, column: gray.ceiling.width / 2, depth: 16)
        let floor = try light(gray.floor, column: gray.floor.width / 2, depth: 16)
        #expect((0.048...0.053).contains(ceiling / ceilingWhite))
        #expect((0.22...0.32).contains(floor / floorWhite))
    }

    private func whiteRectangle(_ rect: CGRect, transfer: TheaterDiffuse.Transport) throws -> TheaterDiffuse.Fields {
        try #require(transfer.image(image {
            $0.setFillColor(gray: 1, alpha: 1)
            $0.fill(rect)
        }))
    }

    @Test func aNarrowLightStaysUnderItsSourceAndKeepsItsEnergyAcrossTheFloor() throws {
        let transfer = TheaterDiffuse.Transport(grid: .init(screen: screen, bounds: bounds))
        let field = try whiteRectangle(CGRect(x: 112, y: 0, width: 32, height: 256), transfer: transfer).floor
        let depth = 80
        let data = try #require(field.dataProvider?.data)
        let row = withExtendedLifetime(data) {
            let pixels = UnsafeRawPointer(CFDataGetBytePtr(data)!).assumingMemoryBound(to: Float.self)
            return (0..<field.width).map { pixels[((field.height - depth - 1) * field.width + $0) * 4] }
        }
        let center = field.width / 2
        #expect((0.2...0.4).contains(row[center + 8] / row[center]))
        // Integrating the view factor over the whole real line cancels
        // the lateral scale. Allow for light beyond the sampled floor.
        let z = Double(depth) / Double(TheaterDiffuse.Grid.depthSamples)
        let plane = transfer.grid.floor
        let q = plane.clearance
        let factor = z / 2 * (1 / hypot(z, q) - 1 / hypot(z, q + 1))
        let expected = 8 * 1.16 * factor * plane.reflectance(at: z)
        #expect(abs(Double(row.reduce(0, +)) / expected - 1) < 0.01)
    }

    @Test func bothEndsOfAStripReachTheFullWidthOfEachSurface() throws {
        for width in [48, 96, 768, 1920] {
            var picture = screen
            picture.size.width = CGFloat(width)
            picture.origin.x = bounds.midX - picture.width / 2
            let grid = TheaterDiffuse.Grid(screen: picture, bounds: bounds)
            let transfer = TheaterDiffuse.Transport(grid: grid)
            let sourceWidth = grid.columns * 4
            let fields = try #require(transfer.image(image(width: sourceWidth) { context in
                context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 4, height: 256))
                context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
                context.fill(CGRect(x: sourceWidth - 4, y: 0, width: 4, height: 256))
            }))
            for (field, plane) in [(fields.ceiling, grid.ceiling), (fields.floor, grid.floor)] {
                // A single column at each end. Check zero distance, the
                // overlapping neighborhood and both limits of the row.
                let left = (field.width - grid.columns) / 2
                let right = field.width - 1 - left
                let step = grid.step / plane.lateralScale
                let depth = 80
                let z = Double(depth) / Double(TheaterDiffuse.Grid.depthSamples)
                for (source, channel) in [(left, 0), (right, 2)] {
                    for x in [0, left, field.width / 2, right, field.width - 1] {
                        let center = Double(x - source) * step
                        let factor = TheaterDiffuse.Transport.viewFactor(
                            z: z, left: center - step / 2, right: center + step / 2,
                            top: plane.clearance, bottom: plane.clearance + 1
                        )
                        let expected = factor * plane.reflectance(at: z) * 1.16
                        let measured = try light(field, column: x, depth: depth, channel: channel)
                        #expect(abs(Double(measured) / expected - 1) < 0.0001)
                    }
                }
            }
        }
    }

    @Test func whiteAreasContributeOnlyTheirOwnLightEvenWhenAPatchStraddlesTheBoundary() throws {
        let transfer = TheaterDiffuse.Transport(grid: .init(screen: screen, bounds: bounds))
        let white = try whiteRectangle(CGRect(x: 0, y: 0, width: 256, height: 256), transfer: transfer)
        for split in [3, 128, 253] {
            let lower = try whiteRectangle(CGRect(x: 0, y: 0, width: 256, height: split), transfer: transfer)
            let upper = try whiteRectangle(CGRect(x: 0, y: split, width: 256, height: 256 - split), transfer: transfer)
            for (a, b, full) in [(lower.floor, upper.floor, white.floor), (lower.ceiling, upper.ceiling, white.ceiling)] {
                let x = full.width / 2
                for depth in [4, 16, 80] {
                    let total = try light(a, column: x, depth: depth) + light(b, column: x, depth: depth)
                    let expected = try light(full, column: x, depth: depth)
                    #expect(abs(total - expected) < 0.00001)
                }
            }
        }
    }

    @Test func aMovingWhitePixelContributesOneSixteenthOfItsPatch() throws {
        // One source pixel per sample. The two patches sit equally far
        // from the middle of the floor, on either side of the centerline.
        let transfer = TheaterDiffuse.Transport(grid: .init(screen: screen, bounds: bounds))
        func center(_ rect: CGRect) throws -> Float {
            let field = try whiteRectangle(rect, transfer: transfer).floor
            let left = try light(field, column: field.width / 2 - 1, depth: 4)
            return try left + light(field, column: field.width / 2, depth: 4)
        }
        let patch = try center(CGRect(x: 124, y: 0, width: 4, height: 4))
        #expect(patch > 0)
        for x in 126...129 {
            let dot = try center(CGRect(x: x, y: 1, width: 1, height: 1))
            #expect(abs(dot / patch - 1.0 / 16) < 0.00001)
        }
    }

    @Test func bothSurfacesStartDarkAndReceiveLightFromTheWholeScreen() throws {
        let transfer = TheaterDiffuse.Transport(grid: .init(screen: screen, bounds: bounds))
        let white = try #require(transfer.image(image {
            $0.setFillColor(gray: 1, alpha: 1)
            $0.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        }))
        for (field, expected) in [(white.ceiling, ceilingWhite), (white.floor, floorWhite)] {
            let x = field.width / 2
            let level = try light(field, column: x, depth: 16)
            let trough = try light(field, column: x, depth: 15)
            let crest = try light(field, column: x, depth: 18)
            #expect(crest > trough * 1.4)
            #expect(crest < trough * 2)
            #expect(try light(field, column: x, depth: 0) == 0)
            #expect(try light(field, column: x, depth: 1) < crest)
            #expect(abs(level - expected) < 0.0001)
            let spill = try light(field, column: x, depth: 80)
            #expect(spill < trough)
            #expect(spill > level * 0.3)
            #expect(try light(field, column: 0, depth: 16) < crest / 10)
        }
    }

    @Test func lightFromTheOppositeHalfSpreadsTowardTheViewerAndPastTheSidesOfThePicture() throws {
        let transfer = TheaterDiffuse.Transport(grid: .init(screen: screen, bounds: bounds))
        let lower = try #require(transfer.image(image {
            $0.setFillColor(gray: 1, alpha: 1)
            $0.fill(CGRect(x: 0, y: 0, width: 256, height: 128))
        }))
        let upper = try #require(transfer.image(image {
            $0.setFillColor(gray: 1, alpha: 1)
            $0.fill(CGRect(x: 0, y: 128, width: 256, height: 128))
        }))
        // Compare the share of light from the far half at each depth.
        // Adjacent ribs have different reflectance even on a white screen.
        for (field, other) in [(lower.ceiling, upper.ceiling), (upper.floor, lower.floor)] {
            let x = field.width / 2
            let outside = x + transfer.grid.columns / 2 + 8
            let near = try light(field, column: x, depth: 2)
            let far = try light(field, column: x, depth: 80)
            let side = try light(field, column: outside, depth: 80)
            let nearTotal = try near + light(other, column: x, depth: 2)
            let farTotal = try far + light(other, column: x, depth: 80)
            #expect(near >= 0 && near < nearTotal * 0.02)
            #expect(far > farTotal * 0.15)
            #expect(side > near && side < far)
        }
    }

    @Test func theColorsKeepTheirSidesAndMixInLinearLight() throws {
        let transfer = TheaterDiffuse.Transport(grid: .init(screen: screen, bounds: bounds))
        let split = try #require(transfer.image(image {
            $0.setFillColor(NSColor.red.cgColor)
            $0.fill(CGRect(x: 0, y: 0, width: 128, height: 256))
            $0.setFillColor(NSColor.blue.cgColor)
            $0.fill(CGRect(x: 128, y: 0, width: 128, height: 256))
        }))
        for field in [split.ceiling, split.floor] {
            let x = field.width / 2
            for column in [x - 16, x + 16] {
                let red = try light(field, column: column, depth: 16)
                let blue = try light(field, column: column, depth: 16, channel: 2)
                #expect(column < x ? red > blue : blue > red)
            }
        }
        let striped = try #require(transfer.image(image {
            $0.setFillColor(gray: 1, alpha: 1)
            for x in stride(from: 0, to: 256, by: 2) { $0.fill(CGRect(x: x, y: 0, width: 1, height: 256)) }
        }))
        for (field, white) in [(striped.ceiling, ceilingWhite), (striped.floor, floorWhite)] {
            let level = try light(field, column: field.width / 2, depth: 16)
            let energy = level / white
            #expect(abs(energy - 0.5) < 0.003, "Energy \(energy)")
        }
    }

    @Test func fineRulesDoNotAllLightOrDarkenEitherSurfaceAtOnce() throws {
        let transfer = TheaterDiffuse.Transport(grid: .init(screen: screen, bounds: bounds))
        for width in [5120, 5121] {
            let fields = try #require(transfer.image(image(width: width) {
                $0.setFillColor(gray: 1, alpha: 1)
                for x in stride(from: 0, to: width, by: 2) { $0.fill(CGRect(x: x, y: 0, width: 1, height: 256)) }
            }))
            for (field, white) in [(fields.ceiling, ceilingWhite), (fields.floor, floorWhite)] {
                let level = try light(field, column: field.width / 2, depth: 16)
                let energy = level / white
                #expect(abs(energy - 0.5) < 0.05, "Energy \(energy)")
            }
        }
    }

    @Test func aWideGamutPictureKeepsItsColorOutsideTheSRGBTriangle() throws {
        let transfer = TheaterDiffuse.Transport(grid: .init(screen: screen, bounds: bounds))
        let red = try #require(transfer.image(image(space: CGColorSpace.displayP3) {
            $0.setFillColor(NSColor(displayP3Red: 1, green: 0, blue: 0, alpha: 1).cgColor)
            $0.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        }))
        for (field, white) in [(red.ceiling, ceilingWhite), (red.floor, floorWhite)] {
            let x = field.width / 2
            #expect(try light(field, column: x, depth: 16) > white * 1.18)
            #expect(try light(field, column: x, depth: 16, channel: 1) < 0)
        }
    }

    @Test func theSurfacesProjectInOppositeDirectionsFromTheirWallJoints() async {
        let diffuse = TheaterDiffuse()
        diffuse.show(image { _ in }, blending: nil, mix: 0, dimming: 0)
        diffuse.layout(screen: screen, bounds: bounds)
        await diffuse.settled()
        let grid = TheaterDiffuse.Grid(screen: screen, bounds: bounds)
        for (layer, plane) in [(diffuse.ceiling.layer, grid.ceiling), (diffuse.floor.layer, grid.floor)] {
            let direction: CGFloat = plane.isFloor ? -1 : 1
            let joint = plane.isFloor ? screen.minY - 6 : screen.maxY + screen.height * 0.01
            let step = layer.bounds.height / CGFloat(plane.rows)
            #expect(layer.position.x == screen.midX)
            #expect(abs(layer.position.y + direction * step / 2 - joint) < 0.001)
            #expect(layer.transform.m22 == direction)
            #expect(layer.transform.m24 < 0)
        }
    }

    @Test func aGridChangePlacesTheNewFieldsWithTheirOwnGeometry() async throws {
        let diffuse = TheaterDiffuse()
        diffuse.show(image { _ in }, blending: nil, mix: 0, dimming: 0)
        diffuse.layout(screen: screen, bounds: bounds)
        await diffuse.settled()
        let layers = [diffuse.ceiling.layer, diffuse.floor.layer]
        let oldBounds = layers.map { $0.bounds }
        let fields = try layers.map { layer in try #require(layer.contents) as AnyObject }
        diffuse.layout(screen: screen.insetBy(dx: 0.00001, dy: 0), bounds: bounds)
        await diffuse.settled()
        for (layer, field) in zip(layers, fields) {
            #expect((layer.contents as AnyObject?) === field)
        }
        diffuse.layout(screen: screen.insetBy(dx: 300, dy: 0), bounds: bounds)
        #expect(layers.map { $0.bounds } == oldBounds)
        await diffuse.settled()
        for index in layers.indices {
            #expect(layers[index].bounds != oldBounds[index])
            #expect((layers[index].contents as AnyObject?) !== fields[index])
        }
    }

    @Test func theWallJointsFollowThePictureImmediatelyOnExit() async throws {
        let diffuse = TheaterDiffuse()
        diffuse.show(image { _ in }, blending: nil, mix: 0, dimming: 0)
        diffuse.layout(screen: screen, bounds: bounds)
        await diffuse.settled()
        let previous = try #require(diffuse.floor.layer.contents) as AnyObject
        diffuse.layout(screen: bounds, bounds: bounds, exiting: true)
        #expect(diffuse.floor.layer.position.y < bounds.minY)
        #expect(diffuse.ceiling.layer.position.y > bounds.maxY)
        await diffuse.settled()
        #expect((diffuse.floor.layer.contents as AnyObject?) === previous)
    }

    @Test func lightingSettlesOnTheLastPictureInABurst() async throws {
        let diffuse = TheaterDiffuse()
        diffuse.layout(screen: screen, bounds: bounds)
        let white = image { context in
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        }
        let black = image { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        }
        for picture in [white, black, white, black] {
            diffuse.show(picture, blending: nil, mix: 0, dimming: 0)
        }
        await diffuse.settled()
        for surface in [diffuse.floor, diffuse.ceiling] {
            let result = try #require(surface.layer.contents) as! CGImage
            #expect(try light(result, column: result.width / 2, depth: 16) == 0)
        }
    }

    @Test func aPauseReusesBothSurfacesAndClearingItCancelsPendingLight() async throws {
        let diffuse = TheaterDiffuse()
        let first = image { _ in }
        let second = image { _ in }
        diffuse.show(first, blending: second, mix: 0.1, dimming: 0.4)
        diffuse.layout(screen: screen, bounds: bounds)
        await diffuse.settled()
        let surfaces = [diffuse.ceiling, diffuse.floor]
        let layers = surfaces.flatMap { [$0.layer, $0.overlay] }
        let fields = try layers.map { layer in try #require(layer.contents) as AnyObject }
        diffuse.show(first, blending: second, mix: 0.6, dimming: 0.5)
        await diffuse.settled()
        for (layer, field) in zip(layers, fields) {
            #expect((layer.contents as AnyObject?) === field)
        }
        for surface in surfaces {
            #expect(surface.overlay.opacity == 0.6 && surface.layer.opacity == 0.5)
        }
        diffuse.show(second, blending: first, mix: 0.2, dimming: 0.4)
        diffuse.show(nil, blending: nil, mix: 0, dimming: 0)
        await diffuse.settled()
        for layer in layers {
            #expect(layer.contents == nil)
        }
    }
}
