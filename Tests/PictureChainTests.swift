import CoreGraphics
import Foundation
import Testing
@testable import App

/// The steps between a screen and its pictures' vectors, each against values worked out by
/// hand from the rules of the processors the models were published with.
struct PictureChainTests {
    private func image(width: Int, height: Int, _ color: (Int, Int) -> (UInt8, UInt8, UInt8)) -> PixelImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for row in 0..<height {
            for column in 0..<width {
                let (red, green, blue) = color(column, row)
                bytes[(row * width + column) * 4] = red
                bytes[(row * width + column) * 4 + 1] = green
                bytes[(row * width + column) * 4 + 2] = blue
            }
        }
        return PixelImage(width: width, height: height, bytes: bytes)
    }

    @Test func resizingFollowsThePublishedArithmetic() {
        // Columns of black and white, made half as wide with a filter that reads every
        // source pixel: the first column weighs its three pixels 0.75, 0.75 and 0.25, the
        // others their four 0.25, 0.75, 0.75 and 0.25.
        let stripes = image(width: 512, height: 512) { column, _ in column.isMultiple(of: 2) ? (0, 0, 0) : (255, 255, 255) }
        let half = Resampling.triangle(stripes, x: 0, y: 0, width: 512, height: 512, to: 256)
        #expect(half.bytes[0] == 109)
        #expect(half.bytes[100 * 4] == 128 && half.bytes[(200 * 256 + 100) * 4 + 2] == 128)
        // A part of one color keeps it, and nothing outside the part is read.
        let patch = image(width: 600, height: 400) { column, row in (100..<300).contains(column) && (50..<250).contains(row) ? (200, 100, 50) : (0, 0, 0) }
        let cut = Resampling.triangle(patch, x: 100, y: 50, width: 200, height: 200, to: 256)
        #expect(stride(from: 0, to: cut.bytes.count, by: 4).allSatisfy { cut.bytes[$0] == 200 && cut.bytes[$0 + 1] == 100 && cut.bytes[$0 + 2] == 50 })
        // The finder's resize reads four pixels with Keys' weights −0.09375, 0.59375, 0.59375
        // and −0.09375 at half size, the edge pixel repeated: 0.59375 × 255 at the first column,
        // 127.5 to the even value after it.
        let cubic = Resampling.cubic(stripes, width: 256, height: 256)
        #expect(cubic.bytes[0] == 151 && cubic.bytes[4] == 128 && cubic.bytes[(200 * 256 + 100) * 4 + 2] == 128)
        #expect(Resampling.cubic(stripes, width: 512, height: 512).bytes == stripes.bytes)
        // Made larger, a step overshoots on both sides, and the overshoot is clipped to 0 and 255.
        let step = image(width: 4, height: 1) { column, _ in column < 2 ? (0, 0, 0) : (255, 255, 255) }
        let wide = Resampling.cubic(step, width: 8, height: 1)
        #expect(stride(from: 0, to: 32, by: 4).map { wide.bytes[$0] } == [0, 0, 0, 58, 197, 255, 255, 255])
        // A screen of another shape is made square: the image is stretched, not padded.
        let screen = image(width: 2880, height: 1800) { _, _ in (10, 20, 30) }
        let square = Resampling.cubic(screen, width: 800, height: 800)
        #expect(square.width == 800 && square.height == 800 && Array(square.bytes[0..<3]) == [10, 20, 30])
    }

    /// A frame is read where the system holds it: blue first, and with bytes after each row when the system keeps
    /// some. Resized, it gives the picture that the same pixels give red first with nothing between the rows.
    @Test func aFrameHeldBlueFirstResizesToTheSamePicture() throws {
        let width = 301, height = 173, bytesPerRow = 301 * 4 + 28
        func color(_ column: Int, _ row: Int) -> (UInt8, UInt8, UInt8) {
            (UInt8(truncatingIfNeeded: column &* 7 &+ row), UInt8(truncatingIfNeeded: row &* 13 ^ column), UInt8(truncatingIfNeeded: column &* row))
        }
        let redFirst = image(width: width, height: height, color)
        var held = [UInt8](repeating: 99, count: bytesPerRow * height)
        for row in 0..<height {
            for column in 0..<width {
                let (red, green, blue) = color(column, row)
                held.replaceSubrange((row * bytesPerRow + column * 4)..<(row * bytesPerRow + column * 4 + 4), with: [blue, green, red, 255])
            }
        }
        let provider = try #require(CGDataProvider(data: Data(held) as CFData))
        let frame = try PixelImage(try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )))
        #expect(frame.order == .blueFirst && frame.bytesPerRow == bytesPerRow)
        #expect(Resampling.cubic(frame, width: 80, height: 80).bytes == Resampling.cubic(redFirst, width: 80, height: 80).bytes)
        #expect(Resampling.cubic(frame, width: 400, height: 200).bytes == Resampling.cubic(redFirst, width: 400, height: 200).bytes)
        #expect(Resampling.triangle(frame, x: 0, y: 0, width: width, height: height, to: 64).bytes == Resampling.triangle(redFirst, x: 0, y: 0, width: width, height: height, to: 64).bytes)
        #expect(Resampling.triangle(frame, x: 40, y: 30, width: 50, height: 120, to: 64).bytes == Resampling.triangle(redFirst, x: 40, y: 30, width: 50, height: 120, to: 64).bytes)
        // An image whose pixels are not 8 bits a color in 32 bits is refused: there is no second way to read one.
        let gray = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage())
        #expect(throws: PixelImage.UnknownLayout.self) { try PixelImage(gray) }
    }

    @Test func theFinderKeepsQueriesThatArePicturesAsTheBoxAroundTheirCorners() {
        func scores(_ index: Int, _ logit: Float) -> [Float] {
            var row = [Float](repeating: -10, count: LayoutFinder.classNames.count)
            row[index] = logit
            return row
        }
        // The centre, then each corner's offset plus 0.5: corners from 0.3 to 0.7 across and 0.4 to 0.6 down, one of them
        // drawn in so that the box is the one around the four.
        let box: [Float] = [0.5, 0.5, 0.3, 0.4, 0.7, 0.45, 0.65, 0.6, 0.3, 0.6]
        let pictures = LayoutFinder.pictures(
            logits: [scores(14, 0), scores(3, -0.01), scores(22, 5), scores(9, 2)],
            boxes: [box, box, box, [0.25, 0.25, 0.4, 0.4, 0.6, 0.4, 0.6, 0.6, 0.4, 0.6]],
            screenWidth: 1000, screenHeight: 500
        )
        // An image at a probability of exactly one half is kept; a chart under it, and text, are not.
        #expect(pictures.count == 2)
        let first = pictures[0], second = pictures[1]
        #expect(abs(first.x - 300) < 0.01 && abs(first.y - 200) < 0.01 && abs(first.width - 400) < 0.01 && abs(first.height - 100) < 0.01)
        #expect(abs(second.x - 150) < 0.01 && abs(second.y - 75) < 0.01 && abs(second.width - 200) < 0.01 && abs(second.height - 100) < 0.01)
        #expect(LayoutFinder.pictureClasses.map { LayoutFinder.classNames[$0] } == ["chart", "footer_image", "header_image", "image"])
    }

    @Test func regionsAreWholePixelsInsideTheScreenTheLargestFirst() {
        let regions = RegionList.regions(from: [
            PixelBox(x: 100.4, y: 100.9, width: 200.5, height: 100.2), PixelBox(x: 10, y: 10, width: 20, height: 200),
            PixelBox(x: 100.1, y: 100.2, width: 200.9, height: 100.9), PixelBox(x: 2400, y: 1300, width: 400, height: 400),
        ], screenWidth: 2560, screenHeight: 1440)
        // The two boxes that are equal once their fractions are dropped count once; a side
        // under 32 pixels drops a box; a box is cut at the screen's edges.
        #expect(regions == [PixelRegion(x: 2400, y: 1300, width: 160, height: 140), PixelRegion(x: 100, y: 100, width: 200, height: 100)])
        // The cut for the encoder adds 5% on each side and stays inside the screen.
        #expect(RegionList.cut(for: regions[1], screenWidth: 2560, screenHeight: 1440) == PixelRegion(x: 90, y: 95, width: 220, height: 110))
        #expect(RegionList.cut(for: regions[0], screenWidth: 2560, screenHeight: 1440) == PixelRegion(x: 2392, y: 1293, width: 168, height: 147))
        let many = (0..<60).map { PixelBox(x: Double($0), y: 0, width: 100 + Double($0), height: 100) }
        #expect(RegionList.regions(from: many, screenWidth: 2560, screenHeight: 1440).count == 48)
    }

    @Test func storedVectorsKeepTheirOrderAndTheModelsProbability() {
        let model = PictureModel.standard
        // The model's probability is one half where scale times cosine equals the offset.
        #expect(abs(model.probability(cosine: 0.14855) - 0.5) < 0.005)
        #expect(model.probability(cosine: 0.09) < 0.01 && model.probability(cosine: 0.2) > 0.99)
        func unit(_ values: [Float]) -> [Float] {
            let length = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return values.map { $0 / length }
        }
        var index = PictureIndex(dimension: 4)
        index.append(pictureID: 1, vector: PictureIndex.stored(unit([1, 0, 0, 0])))
        index.append(pictureID: 2, vector: PictureIndex.stored(unit([1, 1, 0, 0])))
        index.append(pictureID: 3, vector: PictureIndex.stored(unit([0, 0, 1, 0])))
        index.append(pictureID: 4, vector: Data([1, 2, 3]))
        #expect(index.count == 3 && index.lastPictureID == 4)
        let nearest = index.nearest(to: unit([1, 0.1, 0, 0]), limit: 2)
        #expect(nearest.map(\.pictureID) == [1, 2])
        #expect(abs(nearest[0].cosine - 0.99504) < 0.0005)
        let box = CGRect(x: 0.25, y: 0.5, width: 0.125, height: 0.0625)
        let unpacked = FramePicture.unpacked(FramePicture.packed(box))
        #expect(abs(unpacked.minX - 0.25) < 0.0001 && abs(unpacked.height - 0.0625) < 0.0001)
    }

    /// A picture's pixels are the image's own values, top row first, in the order the image holds them, from an image and from a captured frame alike.
    @Test func pixelsAreReadFromAnImageUnchanged() throws {
        let draw: (CGContext) -> Void = { context in
            context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 20, width: 10, height: 10))
            context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: 30, y: 0, width: 10, height: 10))
        }
        let fromImage = try PixelImage(TestImages.screenImage(width: 40, height: 30, draw: draw))
        let fromFrame = try PixelImage(TestImages.pixelBuffer(width: 40, height: 30, draw: draw))
        for picture in [fromImage, fromFrame] {
            #expect(picture.width == 40 && picture.height == 30)
            func pixel(_ x: Int, _ y: Int) -> [UInt8] {
                let colors = Array(picture.bytes[(y * picture.bytesPerRow + x * 4)..<(y * picture.bytesPerRow + x * 4 + 3)])
                return picture.order == .redFirst ? colors : colors.reversed()
            }
            #expect(pixel(5, 5) == [255, 0, 0])
            #expect(pixel(35, 25) == [0, 0, 255])
            #expect(pixel(20, 15) == [255, 255, 255])
        }
    }
}
