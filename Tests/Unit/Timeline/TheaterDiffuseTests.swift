import AppKit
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
    private let ceilingWhite: Float = 0.03288
    private let floorWhite: Float = 0.02654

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
            let half = try light(field, column: field.width / 2, depth: 16)
            #expect(abs(half - white / 2) < 0.0001)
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
                #expect(abs(level / white - 0.5) < 0.05)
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
