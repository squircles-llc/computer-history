import CoreGraphics
import Foundation
import Testing
@testable import App

/// The steps between a screen and its pictures' vectors, each against values worked out by
/// hand from the rules of the libraries the models were published with.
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

    @Test func aScreenIsScaledToFitTheFindersInputAndBoxesComeBack() {
        let same = Letterbox(screenWidth: 2560, screenHeight: 1440)
        #expect(same.scaledWidth == 1024 && same.scaledHeight == 576 && same.left == 0 && same.top == 0)
        // 16:10 is narrower than the input: bars of gray stand left and right.
        let narrow = Letterbox(screenWidth: 1920, screenHeight: 1200)
        #expect(narrow.scaledWidth == 922 && narrow.scaledHeight == 576 && narrow.left == 51 && narrow.top == 0)
        let input = narrow.input(for: image(width: 1920, height: 1200) { _, _ in (10, 20, 30) })
        #expect(input.width == 1024 && input.height == 576)
        #expect(Array(input.bytes[0..<3]) == [114, 114, 114])
        #expect(Array(input.bytes[(51 * 4)..<(51 * 4 + 3)]) == [10, 20, 30])
        #expect(Array(input.bytes[((51 + 921) * 4)..<((51 + 921) * 4 + 3)]) == [10, 20, 30])
        #expect(Array(input.bytes[((51 + 922) * 4)..<((51 + 922) * 4 + 3)]) == [114, 114, 114])
        let box = narrow.toScreen(Detection(x1: 51, y1: 0, x2: 51 + 461, y2: 288, confidence: 1, classIndex: 0))
        #expect(box.x1 == 0 && box.y1 == 0 && abs(box.x2 - 960) < 0.01 && abs(box.y2 - 600) < 0.01)
        // A box that reaches into a bar is cut at the screen's edge.
        #expect(narrow.toScreen(Detection(x1: 0, y1: 0, x2: 2000, y2: 576, confidence: 1, classIndex: 0)).x2 == 1920)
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
        // The finders' resize does not average: at half size it lands between two pixels.
        let plain = Resampling.linear(stripes, width: 256, height: 256)
        #expect(plain.bytes[0] == 128 && plain.bytes[100 * 4] == 128)
        #expect(Resampling.linear(stripes, width: 512, height: 512).bytes == stripes.bytes)
        // Half size by the mean of two by two.
        #expect(stripes.halved().bytes[0] == 128 && stripes.halved().width == 256)
    }

    @Test func overlappingBoxesGiveWayToTheMoreConfident() {
        let boxes = [
            Detection(x1: 0, y1: 0, x2: 100, y2: 100, confidence: 0.6, classIndex: 0),
            Detection(x1: 2, y1: 2, x2: 100, y2: 100, confidence: 0.9, classIndex: 0),
            Detection(x1: 0, y1: 0, x2: 100, y2: 100, confidence: 0.5, classIndex: 1),
            Detection(x1: 300, y1: 300, x2: 400, y2: 400, confidence: 0.4, classIndex: 0),
        ]
        #expect(OverlapRemoval.keep(boxes, threshold: 0.5, byClass: false).map(\.confidence) == [0.9, 0.4])
        // By class, a box only gives way to one of its own class.
        #expect(OverlapRemoval.keep(boxes, threshold: 0.5, byClass: true).map(\.confidence) == [0.9, 0.5, 0.4])
    }

    @Test func boxesOfFlatColorAndOfOddSizeAreNotPictures() {
        // A screen of one gray, with a square of many colors and a square of one color.
        let screen = image(width: 2560, height: 1440) { column, row in
            (200..<600).contains(column) && (200..<600).contains(row) ? (UInt8(column % 256), UInt8(row % 256), UInt8((column + row) % 256)) : (240, 240, 240)
        }
        let colorful = PixelBox(x: 200, y: 200, width: 400, height: 400)
        let flat = PixelBox(x: 1000, y: 200, width: 400, height: 400)
        let small = PixelBox(x: 200, y: 200, width: 400, height: 50)
        let large = PixelBox(x: 0, y: 0, width: 2560, height: 1440)
        let thin = PixelBox(x: 200, y: 200, width: 400, height: 90)
        #expect(SizeAndColorFilter.coarseColorCount(of: colorful, in: screen) >= 24)
        #expect(SizeAndColorFilter.coarseColorCount(of: flat, in: screen) == 1)
        #expect(SizeAndColorFilter.keep([flat, small, thin, colorful, large], in: screen) == [colorful])
        // Of two boxes that are almost the same, the larger stays.
        let almost = PixelBox(x: 205, y: 205, width: 390, height: 390)
        #expect(SizeAndColorFilter.keep([almost, colorful], in: screen) == [colorful])
    }

    @Test func regionsAreWholePixelsInsideTheScreenTheLargestFirst() {
        let regions = RegionList.join([
            [PixelBox(x: 100.4, y: 100.9, width: 200.5, height: 100.2), PixelBox(x: 10, y: 10, width: 20, height: 200)],
            [PixelBox(x: 100.1, y: 100.2, width: 200.9, height: 100.9), PixelBox(x: 2400, y: 1300, width: 400, height: 400)],
        ], screenWidth: 2560, screenHeight: 1440)
        // The two boxes that are equal once their fractions are dropped count once; a side
        // under 32 pixels drops a box; a box is cut at the screen's edges.
        #expect(regions == [PixelRegion(x: 2400, y: 1300, width: 160, height: 140), PixelRegion(x: 100, y: 100, width: 200, height: 100)])
        // The cut for the encoder adds 5% on each side and stays inside the screen.
        #expect(RegionList.cut(for: regions[1], screenWidth: 2560, screenHeight: 1440) == PixelRegion(x: 90, y: 95, width: 220, height: 110))
        #expect(RegionList.cut(for: regions[0], screenWidth: 2560, screenHeight: 1440) == PixelRegion(x: 2392, y: 1293, width: 168, height: 147))
        let many = (0..<60).map { PixelBox(x: Double($0), y: 0, width: 100 + Double($0), height: 100) }
        #expect(RegionList.join([many], screenWidth: 2560, screenHeight: 1440).count == 48)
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

    /// A picture's pixels are the image's own values, top row first, from an image and from a captured frame alike.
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
            func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(picture.bytes[(y * 40 + x) * 4..<(y * 40 + x) * 4 + 3]) }
            #expect(pixel(5, 5) == [255, 0, 0])
            #expect(pixel(35, 25) == [0, 0, 255])
            #expect(pixel(20, 15) == [255, 255, 255])
        }
    }
}
