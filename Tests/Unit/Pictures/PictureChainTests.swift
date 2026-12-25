import CoreGraphics
import CoreML
import CoreVideo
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

    /// A large part cut from the copy of a quarter is the part cut from the screen, to within what the rounding between
    /// that cut's two passes and the blocks at its edges change, also where the screen or the part ends inside a block.
    @Test func aLargePartIsCutFromTheCopyOfAQuarterAsFromTheScreen() throws {
        let screen = image(width: 1031, height: 643) { column, row in
            (UInt8(column * 255 / 1031), UInt8(row * 255 / 643), UInt8((column / 40 + row / 40) % 2 * 200))
        }
        let quarter = QuarterScreen(screen)
        for part in [PixelRegion(x: 0, y: 0, width: 1031, height: 643), PixelRegion(x: 131, y: 57, width: 899, height: 583)] {
            #expect(QuarterScreen.serves(part, side: 64))
            let direct = Resampling.triangle(screen, x: part.x, y: part.y, width: part.width, height: part.height, to: 64).bytes
            let copied = quarter.triangle(part, to: 64).bytes
            let differences = zip(direct, copied).map { abs(Int($0) - Int($1)) }
            #expect(differences.max()! <= 12)
            #expect(Double(differences.reduce(0, +)) / Double(differences.count) < 1)
        }
        // A frame held blue first, with bytes after each row, gives the same cut.
        let rowLength = 1031 * 4 + 20
        var held = Data(repeating: 99, count: rowLength * 643)
        for row in 0..<643 {
            for column in 0..<1031 {
                let from = (row * 1031 + column) * 4, to = row * rowLength + column * 4
                (held[to], held[to + 1], held[to + 2]) = (screen.bytes[from + 2], screen.bytes[from + 1], screen.bytes[from])
            }
        }
        let whole = PixelRegion(x: 0, y: 0, width: 1031, height: 643)
        let frame = try frame(width: 1031, height: 643, bytesPerRow: rowLength, bytes: held)
        #expect(frame.order == .blueFirst && frame.bytesPerRow > 1031 * 4)
        #expect(QuarterScreen(frame).triangle(whole, to: 64).bytes == quarter.triangle(whole, to: 64).bytes)
        // A part of one color keeps it.
        let gray = image(width: 1030, height: 640) { _, _ in (200, 100, 50) }
        let cut = QuarterScreen(gray).triangle(PixelRegion(x: 5, y: 3, width: 1025, height: 637), to: 64)
        #expect(stride(from: 0, to: cut.bytes.count, by: 4).allSatisfy { Array(cut.bytes[$0..<$0 + 4]) == [200, 100, 50, 255] })
        #expect(!QuarterScreen.serves(PixelRegion(x: 0, y: 0, width: 511, height: 640), side: 64))
    }

    /// The decoder's queries are the 300 places with the best score for any class, the first and the last class too; of equal ones, the earlier.
    @Test func theDecoderBeginsAtThePlacesWithTheBestScores() throws {
        let scores = try MLMultiArray(shape: [1, 13_125, 25], dataType: .float16)
        scores.withUnsafeMutableBufferPointer(ofType: Float16.self) { values, strides in
            for index in values.indices { values[index] = -8 }
            for query in 0..<298 { values[(13_000 - query * 40) * strides[1] + query % 25] = Float16(300 - query) / 100 }
        }
        let best = try LayoutDecoder.bestPlaces(scores)
        #expect(best.prefix(298) == (0..<298).map { 13_000 - $0 * 40 }[...])
        #expect(best.suffix(2) == [0, 1])
        scores.withUnsafeMutableBufferPointer(ofType: Float16.self) { values, _ in for index in values.indices { values[index] = .nan } }
        #expect(throws: CocoaError.self) { try LayoutDecoder.bestPlaces(scores) }
    }

    /// The decoder with made-up weights and inputs gives what the publisher's own code gives with them (transformers 5.27.1 in PyTorch).
    @Test func theDecoderFollowsThePublishedArithmetic() throws {
        /// 2,003 values from −1 to 1 over and over, from a place that the name decides.
        func values(_ name: String) -> [Float] {
            let seed = name.utf8.reduce(0) { $0 + Int($1) } * 31 % 2003
            return (0..<2003).map { Float(Double(($0 * 7919 + seed) % 2003) / 1001 - 1) }
        }
        func linear(_ name: String, _ inputs: Int, _ outputs: Int) -> [(String, [Int])] { [(name + ".weight", [outputs, inputs]), (name + ".bias", [outputs])] }
        func norm(_ name: String) -> [(String, [Int])] { [(name + ".weight", [256]), (name + ".bias", [256])] }
        var tensors = linear("query_pos_head.layers.0", 10, 512) + linear("query_pos_head.layers.1", 512, 256) + linear("class_embed.5", 256, 25)
        for index in 0..<6 {
            let layer = "layers.\(index)."
            for name in ["q_proj", "k_proj", "v_proj", "out_proj"] { tensors += linear(layer + "self_attn." + name, 256, 256) }
            tensors += linear(layer + "encoder_attn.sampling_offsets", 256, 192) + linear(layer + "encoder_attn.attention_weights", 256, 96)
            tensors += linear(layer + "encoder_attn.output_proj", 256, 256) + linear(layer + "fc1", 256, 1024) + linear(layer + "fc2", 1024, 256)
            tensors += norm(layer + "self_attn_layer_norm") + norm(layer + "encoder_attn_layer_norm") + norm(layer + "final_layer_norm")
            tensors += linear("bbox_embed.\(index).layers.0", 256, 256) + linear("bbox_embed.\(index).layers.1", 256, 256) + linear("bbox_embed.\(index).layers.2", 256, 10)
        }
        var header: [String: [String: Any]] = [:], body = Data()
        for (name, shape) in tensors {
            let period = values(name).map { $0 * 0.06 }.withUnsafeBytes { Data($0) }
            let byteCount = shape.reduce(4, *), start = body.count
            for _ in 0..<byteCount / period.count { body.append(period) }
            body.append(period.prefix(byteCount % period.count))
            header[name] = ["dtype": "F32", "shape": shape, "data_offsets": [start, body.count]]
        }
        var json = try JSONSerialization.data(withJSONObject: header)
        json.append(Data(repeating: UInt8(ascii: " "), count: (8 - json.count % 8) % 8))
        let url = FileManager.default.temporaryDirectory.appending(path: "LayoutDecoder-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try (withUnsafeBytes(of: UInt64(json.count)) { Data($0) } + json + body).write(to: url)

        func map(_ name: String, _ width: Int) throws -> MLMultiArray {
            let array = try MLMultiArray(shape: [1, 13_125, NSNumber(value: width)], dataType: .float16)
            let period = values(name).map { Float16($0) }
            array.withUnsafeMutableBufferPointer(ofType: Float16.self) { target, _ in
                for start in stride(from: 0, to: target.count, by: period.count) {
                    _ = UnsafeMutableBufferPointer(rebasing: target[start..<min(start + period.count, target.count)]).update(from: period)
                }
            }
            return array
        }
        let scores = try MLMultiArray(shape: [1, 13_125, 25], dataType: .float16)
        scores.withUnsafeMutableBufferPointer(ofType: Float16.self) { values, _ in
            values.update(repeating: -8)
            for query in 0..<300 { values[(13_000 - query * 40) * 25 + query % 25] = Float16(Float(300 - query) / 100) }
        }
        var maps: [String: Any] = ["m0": try map("m0", 256), "m1": scores, "m2": try map("m2", 10)]
        for index in 3..<9 { maps["m\(index)"] = try map("m\(index)", 256) }
        let output = try LayoutDecoder(weights: ModelWeights(contentsOf: url)).run(on: MLDictionaryFeatureProvider(dictionary: maps))
        #expect(output.logits.count == 300 && output.boxes.count == 300)
        let expected: [(query: Int, logits: [Float], box: [Float])] = [
            (0, [0.1243, 0.00806, -0.08645, -0.14513], [0.52239, 0.5224, 0.5768, 0.64757, 0.56768, 0.44352, 0.32518, 0.28007, 0.26616, 0.26175]),
            (1, [0.12455, 0.01022, -0.08599, -0.14629], [0.31723, 0.31725, 0.81064, 0.85233, 0.80491, 0.71468, 0.60217, 0.55009, 0.53265, 0.52692]),
            (150, [0.12434, 0.00847, -0.0864, -0.14558], [0.43339, 0.43336, 0.48795, 0.56233, 0.47872, 0.35797, 0.25201, 0.21391, 0.65234, 0.64718]),
            (299, [0.12406, 0.00687, -0.08629, -0.14369], [0.55728, 0.55736, 0.61078, 0.679, 0.60191, 0.47856, 0.35679, 0.30934, 0.2946, 0.2898]),
        ]
        for (query, logits, box) in expected {
            #expect(zip(output.logits[query], logits).allSatisfy { abs($0 - $1) < 0.0001 }, "\(output.logits[query])")
            #expect(zip(output.boxes[query], box).allSatisfy { abs($0 - $1) < 0.0001 }, "\(output.boxes[query])")
        }
    }

    @Test func weightsAreReadFromTheirPlacesInTheFile() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "ModelWeights-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        func write(_ header: String) throws {
            let header = header.padding(toLength: (header.utf8.count + 7) / 8 * 8, withPad: " ", startingAt: 0)
            var file = withUnsafeBytes(of: UInt64(header.utf8.count)) { Data($0) }
            file.append(Data(header.utf8))
            for value in [Float(1), 2, 3, 4, 5, 6, 7] { withUnsafeBytes(of: value) { file.append(contentsOf: $0) } }
            try file.write(to: url)
        }
        try write(#"{"a":{"dtype":"F32","shape":[2,3],"data_offsets":[0,24]},"b":{"dtype":"F32","shape":[1],"data_offsets":[24,28]},"long":{"dtype":"F32","shape":[2],"data_offsets":[24,32]}}"#)
        let weights = try ModelWeights(contentsOf: url)
        #expect(Array(UnsafeBufferPointer(start: try weights.values("a", shape: [2, 3]), count: 6)) == [1, 2, 3, 4, 5, 6])
        #expect(try weights.values("b", shape: [1]).pointee == 7)
        // Another shape, a tensor that is not there, and one past the end of the file.
        #expect(throws: CocoaError.self) { try weights.values("a", shape: [3, 2]) }
        #expect(throws: CocoaError.self) { try weights.values("c", shape: [1]) }
        #expect(throws: CocoaError.self) { try weights.values("long", shape: [2]) }
        try Data(repeating: 255, count: 40).write(to: url)
        #expect(throws: CocoaError.self) { try ModelWeights(contentsOf: url) }
    }

    /// A frame as the system holds it, of pixels given blue first, with bytes after each row.
    private func frame(width: Int, height: Int, bytesPerRow: Int, bytes: Data) throws -> PixelImage {
        try bytes.withUnsafeBytes { bytes in
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferBytesPerRowAlignmentKey: 64] as CFDictionary, &made)
            nonisolated(unsafe) let buffer = try #require(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)), rowLength = CVPixelBufferGetBytesPerRow(buffer)
            memset(base, 99, rowLength * height)
            for row in 0..<height { memcpy(base + row * rowLength, bytes.baseAddress! + row * bytesPerRow, width * 4) }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return try PixelImage(CVReadOnlyPixelBuffer(unsafeBuffer: buffer))
        }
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
        let frame = try frame(width: width, height: height, bytesPerRow: bytesPerRow, bytes: Data(held))
        #expect(frame.order == .blueFirst && frame.bytesPerRow > width * 4)
        #expect(Resampling.cubic(frame, width: 80, height: 80).bytes == Resampling.cubic(redFirst, width: 80, height: 80).bytes)
        #expect(Resampling.cubic(frame, width: 400, height: 200).bytes == Resampling.cubic(redFirst, width: 400, height: 200).bytes)
        #expect(Resampling.triangle(frame, x: 0, y: 0, width: width, height: height, to: 64).bytes == Resampling.triangle(redFirst, x: 0, y: 0, width: width, height: height, to: 64).bytes)
        #expect(Resampling.triangle(frame, x: 40, y: 30, width: 50, height: 120, to: 64).bytes == Resampling.triangle(redFirst, x: 40, y: 30, width: 50, height: 120, to: 64).bytes)
        // A frame in another layout is refused: there is no second way to read one.
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &made)
        nonisolated(unsafe) let video = try #require(made)
        #expect(throws: PixelImage.UnknownLayout.self) { try PixelImage(CVReadOnlyPixelBuffer(unsafeBuffer: video)) }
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
        let box = CGRect(x: 0.25, y: 0.5, width: 0.125, height: 0.0625)
        let unpacked = FramePicture.unpacked(FramePicture.packed(box))
        #expect(abs(unpacked.minX - 0.25) < 0.0001 && abs(unpacked.height - 0.0625) < 0.0001)
    }

    /// A picture's pixels are the frame's own, top row first, read where the system holds them, also once nothing else holds the frame.
    @Test func pixelsAreReadFromAFrameInPlace() throws {
        let draw: (CGContext) -> Void = { context in
            context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 20, width: 10, height: 10))
            context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: 30, y: 0, width: 10, height: 10))
        }
        let picture = try PixelImage(TestImages.pixelBuffer(width: 40, height: 30, draw: draw))
        #expect(picture.width == 40 && picture.height == 30)
        func pixel(_ x: Int, _ y: Int) -> [UInt8] {
            Array(picture.bytes[(y * picture.bytesPerRow + x * 4)..<(y * picture.bytesPerRow + x * 4 + 3)]).reversed()
        }
        #expect(pixel(5, 5) == [255, 0, 0])
        #expect(pixel(35, 25) == [0, 0, 255])
        #expect(pixel(20, 15) == [255, 255, 255])
    }
}
