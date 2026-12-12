import CoreGraphics
import CoreVideo
import Testing
@testable import App

/// Regions of a frame packed into atlases, copied into their pictures, and lines read there placed back.
struct RegionAtlasTests {
    @Test func regionsArePackedApartInShelvesTallestFirst() throws {
        let regions = [CGRect(x: 10, y: 10, width: 300, height: 40), CGRect(x: 500, y: 900, width: 600, height: 200), CGRect(x: 0, y: 2000, width: 1800, height: 100)]
        let atlases = RegionAtlas.atlases(of: regions)
        let atlas = try #require(atlases.first)
        #expect(atlases.count == 1)
        #expect(atlas.placements.map(\.index) == [1, 2, 0])
        // The tallest starts the first shelf; the next does not fit beside it and starts the
        // second; the last fits beside the first, the first shelf with room.
        #expect(atlas.placements[0].origin == .zero)
        #expect(atlas.placements[1].origin == CGPoint(x: 0, y: 200 + RegionAtlas.gutter))
        #expect(atlas.placements[2].origin == CGPoint(x: 600 + RegionAtlas.gutter, y: 0))
        for (first, second) in zip(atlas.placements, atlas.placements.dropFirst()) {
            let a = CGRect(origin: first.origin, size: first.region.size), b = CGRect(origin: second.origin, size: second.region.size)
            #expect(!a.insetBy(dx: -Double(RegionAtlas.gutter) / 2 + 1, dy: -Double(RegionAtlas.gutter) / 2 + 1).intersects(b))
        }
        #expect(atlas.pixelWidth <= RegionAtlas.sideLimit && atlas.pixelHeight <= RegionAtlas.sideLimit)
    }

    @Test func regionsThatDoNotFitGoToAnotherAtlas() {
        let regions = (0..<6).map { CGRect(x: 0, y: $0 * 900, width: 2000, height: 800) }
        let atlases = RegionAtlas.atlases(of: regions)
        #expect(atlases.count == 3)
        #expect(Set(atlases.flatMap { $0.placements.map(\.index) }) == Set(0..<6))
    }

    @Test func aRegionLargerThanAnAtlasIsInNone() {
        #expect(RegionAtlas.atlases(of: [CGRect(x: 0, y: 0, width: 3000, height: 100)]).isEmpty)
    }

    /// Regions are copied on even pixels, so that 4:2:0 color is copied whole.
    @Test func regionsAreGrownToEvenPixels() throws {
        let atlas = try #require(RegionAtlas.atlases(of: [CGRect(x: 11, y: 7, width: 20, height: 9)]).first)
        #expect(atlas.placements[0].region == CGRect(x: 10, y: 6, width: 22, height: 10))
    }

    /// A region that would be longer than an atlas on even pixels is in none, so its part is read in tiles.
    @Test func aRegionLongerThanAnAtlasOnEvenPixelsIsInNone() {
        #expect(RegionAtlas.atlases(of: [CGRect(x: 1, y: 0, width: 2048, height: 100)]).isEmpty)
    }

    @Test(arguments: [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange])
    func thePictureHoldsEachRegionsPixels(format: OSType) throws {
        let width = 640, height = 480
        let frame = TestPixels.buffer(width: width, height: height, format: format, value: 0)
        // Each pixel's first byte says where it is.
        let rowBytes = TestPixels.layout(of: frame).bytesPerRow, bytesPerSample = format == kCVPixelFormatType_32BGRA ? 4 : 1
        TestPixels.withBytes(of: frame) { bytes in
            for y in 0..<height { for x in 0..<width { bytes[y * rowBytes + x * bytesPerSample] = UInt8((x + 3 * y) % 251) } }
        }
        let regions = [CGRect(x: 100, y: 50, width: 40, height: 20), CGRect(x: 300, y: 200, width: 60, height: 30)]
        let atlas = try #require(RegionAtlas.atlases(of: regions).first)
        if format != kCVPixelFormatType_32BGRA {
            // Each chroma sample's two bytes say where it is too.
            let chromaRowBytes = TestPixels.layout(of: frame, plane: 1).bytesPerRow
            TestPixels.withBytes(of: frame, plane: 1) { bytes in
                for y in 0..<height / 2 { for x in 0..<width / 2 { bytes[y * chromaRowBytes + 2 * x] = UInt8(x % 200); bytes[y * chromaRowBytes + 2 * x + 1] = UInt8(y % 200) } }
            }
        }
        CVBufferSetAttachment(frame, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        let picture = try #require(atlas.picture(of: frame))
        #expect(CVBufferCopyAttachment(picture, kCVImageBufferYCbCrMatrixKey, nil) as? String == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
        #expect(CVPixelBufferGetPixelFormatType(picture) == format)
        #expect(CVPixelBufferGetWidth(picture) == atlas.pixelWidth && CVPixelBufferGetHeight(picture) == atlas.pixelHeight)
        let pictureRowBytes = TestPixels.layout(of: picture).bytesPerRow
        TestPixels.withBytes(of: picture) { bytes in
            func value(_ x: Int, _ y: Int) -> UInt8 { bytes[y * pictureRowBytes + x * bytesPerSample] }
            for placement in atlas.placements {
                for dy in 0..<Int(placement.region.height) {
                    for dx in 0..<Int(placement.region.width) {
                        let x = Int(placement.region.minX) + dx, y = Int(placement.region.minY) + dy
                        #expect(value(Int(placement.origin.x) + dx, Int(placement.origin.y) + dy) == UInt8((x + 3 * y) % 251))
                    }
                }
            }
        }
        guard format != kCVPixelFormatType_32BGRA else { return }
        let chromaRowBytes = TestPixels.layout(of: picture, plane: 1).bytesPerRow
        TestPixels.withBytes(of: picture, plane: 1) { bytes in
            for placement in atlas.placements {
                for dy in 0..<Int(placement.region.height) / 2 {
                    for dx in 0..<Int(placement.region.width) / 2 {
                        let x = Int(placement.region.minX) / 2 + dx, y = Int(placement.region.minY) / 2 + dy
                        let at = (Int(placement.origin.y) / 2 + dy) * chromaRowBytes + (Int(placement.origin.x) / 2 + dx) * 2
                        #expect(bytes[at] == UInt8(x % 200) && bytes[at + 1] == UInt8(y % 200))
                    }
                }
            }
        }
    }

    /// Around each region is its own background, so that a dark page is not read beside white:
    /// the gutter between two regions is half the one's and half the other's, in every byte.
    @Test(arguments: [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    func theGutterIsTheRegionsBackground(format: OSType) throws {
        let width = 1000, height = 600
        let frame = TestPixels.buffer(width: width, height: height, format: format, value: 0)
        let dark: [UInt8] = [30, 31, 32, 255], light: [UInt8] = [220, 221, 222, 255]
        let darkColor: [UInt8] = [100, 140], lightColor: [UInt8] = [150, 110]
        // The right half of the frame is a light page; a light line stands on the dark half.
        func isLight(_ x: Int, _ y: Int) -> Bool { x >= 600 || (y >= 120 && y < 130 && x >= 120 && x < 300) }
        let isBGRA = format == kCVPixelFormatType_32BGRA
        let rowBytes = TestPixels.layout(of: frame).bytesPerRow
        TestPixels.withBytes(of: frame) { bytes in
            for y in 0..<height { for x in 0..<width {
                if isBGRA { for byte in 0..<4 { bytes[y * rowBytes + x * 4 + byte] = (isLight(x, y) ? light : dark)[byte] } }
                else { bytes[y * rowBytes + x] = (isLight(x, y) ? light : dark)[0] }
            } }
        }
        if !isBGRA {
            let chromaRowBytes = TestPixels.layout(of: frame, plane: 1).bytesPerRow
            TestPixels.withBytes(of: frame, plane: 1) { bytes in
                for y in 0..<height / 2 { for x in 0..<width / 2 { for byte in 0..<2 { bytes[y * chromaRowBytes + x * 2 + byte] = (isLight(x * 2, y * 2) ? lightColor : darkColor)[byte] } } }
            }
        }
        let regions = [CGRect(x: 100, y: 100, width: 300, height: 60), CGRect(x: 640, y: 340, width: 200, height: 60)]
        let atlas = try #require(RegionAtlas.atlases(of: regions).first)
        let first = try #require(atlas.placements.first { $0.index == 0 }), second = try #require(atlas.placements.first { $0.index == 1 })
        #expect(first.origin == .zero && second.origin == CGPoint(x: 300 + RegionAtlas.gutter, y: 0))
        let picture = try #require(atlas.picture(of: frame))
        let pictureRowBytes = TestPixels.layout(of: picture).bytesPerRow
        // Just beside the first region, and just before the second.
        let besideFirst = Int(first.region.width) + 10, beforeSecond = Int(second.origin.x) - 10
        TestPixels.withBytes(of: picture) { bytes in
            for (x, expected) in [(besideFirst, dark), (beforeSecond, light)] {
                for byte in 0..<(isBGRA ? 4 : 1) { #expect(bytes[30 * pictureRowBytes + x * (isBGRA ? 4 : 1) + byte] == expected[byte]) }
            }
        }
        guard !isBGRA else { return }
        let chromaRowBytes = TestPixels.layout(of: picture, plane: 1).bytesPerRow
        TestPixels.withBytes(of: picture, plane: 1) { bytes in
            for (x, expected) in [(besideFirst / 2, darkColor), (beforeSecond / 2, lightColor)] {
                for byte in 0..<2 { #expect(bytes[15 * chromaRowBytes + x * 2 + byte] == expected[byte]) }
            }
        }
    }

    /// A frame of odd size keeps color for each pixel left at its edge in a sample of its own.
    @Test func anOddFrameIsCopiedWithItsLastColorSample() throws {
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let frame = TestPixels.buffer(width: 641, height: 481, format: format, value: 0)
        let chroma = TestPixels.layout(of: frame, plane: 1)
        TestPixels.withBytes(of: frame, plane: 1) { $0[(chroma.rows - 1) * chroma.bytesPerRow + 320 * 2] = 77 }
        let atlas = try #require(RegionAtlas.atlases(of: [CGRect(x: 600, y: 440, width: 41, height: 41)]).first)
        #expect(atlas.placements[0].region == CGRect(x: 600, y: 440, width: 42, height: 42))
        let picture = try #require(atlas.picture(of: frame))
        let layout = TestPixels.layout(of: picture, plane: 1)
        TestPixels.withBytes(of: picture, plane: 1) { #expect($0[(240 - 220) * layout.bytesPerRow + (320 - 300) * 2] == 77) }
    }

    @Test func aBoxReadInTheAtlasIsPlacedInTheFrame() throws {
        let regions = [CGRect(x: 1000, y: 600, width: 400, height: 100), CGRect(x: 200, y: 2000, width: 300, height: 60)]
        let atlas = try #require(RegionAtlas.atlases(of: regions).first)
        let frameWidth = 5120, frameHeight = 2880
        for placement in atlas.placements {
            // A line 10 pixels into the region and 20 pixels high.
            let inAtlas = CGRect(x: placement.origin.x + 10, y: placement.origin.y + 10, width: 100, height: 20)
            let unit = CGRect(x: inAtlas.minX / Double(atlas.pixelWidth), y: inAtlas.minY / Double(atlas.pixelHeight), width: inAtlas.width / Double(atlas.pixelWidth), height: inAtlas.height / Double(atlas.pixelHeight))
            let found = try #require(atlas.placements(of: unit).first)
            #expect(atlas.placements(of: unit) == [placement])
            let box = atlas.frameBox(of: unit, in: found, frameWidth: frameWidth, frameHeight: frameHeight)
            let expected = CGRect(x: placement.region.minX + 10, y: placement.region.minY + 10, width: 100, height: 20)
            #expect(abs(box.minX * Double(frameWidth) - expected.minX) < 0.01 && abs(box.minY * Double(frameHeight) - expected.minY) < 0.01)
            #expect(abs(box.width * Double(frameWidth) - expected.width) < 0.01 && abs(box.height * Double(frameHeight) - expected.height) < 0.01)
        }
        // A box in the gutter belongs to no region.
        let first = atlas.placements[0]
        let gutter = CGRect(x: (first.origin.x + first.region.width + 10) / Double(atlas.pixelWidth), y: first.origin.y / Double(atlas.pixelHeight), width: 20 / Double(atlas.pixelWidth), height: 20 / Double(atlas.pixelHeight))
        #expect(atlas.placements(of: gutter).isEmpty)
        // A box across a gutter lies in both regions beside it.
        let second = atlas.placements[1]
        let across = CGRect(x: (first.origin.x + 10) / Double(atlas.pixelWidth), y: first.origin.y / Double(atlas.pixelHeight), width: (second.origin.x + 20 - first.origin.x) / Double(atlas.pixelWidth), height: 20 / Double(atlas.pixelHeight))
        #expect(atlas.placements(of: across).count == 2)
        // A box that runs into the gutter is placed within its region.
        let over = CGRect(x: (first.origin.x + 10) / Double(atlas.pixelWidth), y: first.origin.y / Double(atlas.pixelHeight), width: (first.region.width + 40) / Double(atlas.pixelWidth), height: 20 / Double(atlas.pixelHeight))
        #expect(atlas.frameBox(of: over, in: first, frameWidth: frameWidth, frameHeight: frameHeight).maxX * Double(frameWidth) <= first.region.maxX + 0.01)
    }
}
