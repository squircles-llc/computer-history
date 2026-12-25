import CoreML
import CoreVideo
import Foundation
import Synchronization

/// PP-DocLayoutV4, a detector of the parts of a page, as the finder of pictures on a screen. Of its classes, the four that
/// are pictures are kept: chart, footer_image, header_image and image.
///
/// The model takes the screen made square at 800 × 800 (`Resampling.cubic`), its values divided by 255, and gives 300
/// queries, each with a score for every class and a box. The steps around the model are its published processor's.
///
/// It runs in two parts. The first, a Core ML model in 16 bits on the Neural Engine, does all the work for each place on
/// the screen: the backbone, the hybrid encoder, the first scores and boxes of every place, and the values the decoder
/// samples. The second, in 32 bits on the processor, chooses the 300 queries and runs the decoder (`LayoutDecoder`). On the
/// Neural Engine, or on the processor in 16 bits, the second part moves some boxes; on the GPU the model holds about 450 MB while it runs.
///
/// Several screens can be looked at together, each at a seat of its own: the buffers in shared memory that the first part writes its
/// results into, about 48 MB, and the second reads them from, and the second's own memory. A seat is made when none is free.
///
/// Unchecked: `MLModel` is not marked as sendable, and only its asynchronous prediction, which Core ML lets overlap, is called here.
nonisolated final class LayoutFinder: @unchecked Sendable {
    /// The model's classes in the order of its scores.
    static let classNames = [
        "abstract", "algorithm", "aside_text", "chart", "content", "display_formula", "doc_title", "figure_title", "footer",
        "footer_image", "footnote", "formula_number", "header", "header_image", "image", "inline_formula", "number",
        "paragraph_title", "reference", "reference_content", "seal", "table", "text", "vertical_text", "vision_footnote",
    ]
    static let pictureClasses = [3, 9, 13, 14]
    /// The published threshold of a detection: the processor's default and the `draw_threshold` of the model's `inference.yml`.
    static let threshold: Float = 0.5
    /// The side of the square input.
    static let side = 800

    /// What the finder takes of a screen: the picture made square, and the size of the screen itself.
    struct Input: Sendable {
        let picture: PixelImage
        let screenWidth: Int
        let screenHeight: Int

        init(_ screen: PixelImage) {
            picture = Resampling.cubic(screen, width: LayoutFinder.side, height: LayoutFinder.side)
            screenWidth = screen.width
            screenHeight = screen.height
        }
    }

    /// The memory of one screen in work. Unchecked: a seat is out of `free` while a screen is looked at with it, so one call at a time has it.
    private struct Seat: @unchecked Sendable {
        /// The first part's outputs, written in place.
        let handOver: MLPredictionOptions
        let decoder: LayoutDecoder
    }

    private let features: MLModel
    private let weights: ModelWeights
    private let free = Mutex<[Seat]>([])

    init(features featuresURL: URL, decoder weightsURL: URL) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        features = try MLModel(contentsOf: featuresURL, configuration: configuration)
        weights = try ModelWeights(contentsOf: weightsURL)
        // Files that do not fit are found here, not at the first screen.
        let seat = try makeSeat()
        free.withLock { $0.append(seat) }
    }

    private func makeSeat() throws -> Seat {
        let handOver = MLPredictionOptions()
        handOver.outputBackings = try features.modelDescription.outputDescriptionsByName.mapValues { try Self.sharedArray($0) }
        return Seat(handOver: handOver, decoder: try LayoutDecoder(weights: weights))
    }

    /// A 16-bit array in a buffer the Neural Engine and the CPU both use as it is: rows of the last dimension's length.
    private static func sharedArray(_ description: MLFeatureDescription) throws -> MLMultiArray {
        guard let shape = description.multiArrayConstraint?.shape, let length = shape.last?.intValue else { throw CocoaError(.featureUnsupported) }
        let rows = shape.dropLast().reduce(1) { $0 * $1.intValue }
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, length, rows, kCVPixelFormatType_OneComponent16Half, attributes, &buffer) == kCVReturnSuccess, let buffer else {
            throw CocoaError(.featureUnsupported)
        }
        return MLMultiArray(pixelBuffer: buffer, shape: shape)
    }

    /// The pictures on a screen, in its pixels. Calls can overlap.
    @concurrent func pictures(in screen: Input) async throws -> [PixelBox] {
        let seat = try free.withLock { $0.popLast() } ?? makeSeat()
        defer { free.withLock { $0.append(seat) } }
        let input = try MLDictionaryFeatureProvider(dictionary: ["pixel_values": MLFeatureValue(multiArray: try Self.input(screen.picture))])
        // The asynchronous call is the one that Core ML lets overlap with others on one model.
        let maps = try await features.prediction(from: input, options: seat.handOver)
        let output = try seat.decoder.run(on: maps)
        return Self.pictures(logits: output.logits, boxes: output.boxes, screenWidth: screen.screenWidth, screenHeight: screen.screenHeight)
    }

    /// The boxes of the queries whose score for a picture class reaches the threshold, once for each query, in screen pixels.
    ///
    /// A query's box is ten numbers: the centre, then the offsets of the four corners, each shifted by 0.5, as shares of the
    /// input's sides. The box kept is the one around the four corners.
    static func pictures(logits: [[Float]], boxes: [[Float]], screenWidth: Int, screenHeight: Int) -> [PixelBox] {
        let width = Double(screenWidth), height = Double(screenHeight)
        return zip(logits, boxes).compactMap { scores, box in
            guard pictureClasses.contains(where: { 1 / (1 + exp(-scores[$0])) >= threshold }) else { return nil }
            let xs = stride(from: 2, to: 10, by: 2).map { Double(box[0] + box[$0] - 0.5) }
            let ys = stride(from: 3, to: 10, by: 2).map { Double(box[1] + box[$0] - 0.5) }
            let left = xs.min()!, top = ys.min()!
            return PixelBox(x: left * width, y: top * height, width: (xs.max()! - left) * width, height: (ys.max()! - top) * height)
        }
    }

    /// The pixels as the model takes them: planes of red, green and blue, each value divided by 255, in 16 bits.
    private static func input(_ image: PixelImage) throws -> MLMultiArray {
        let planeSize = image.width * image.height
        let array = try MLMultiArray(shape: [1, 3, NSNumber(value: image.height), NSNumber(value: image.width)], dataType: .float16)
        array.withUnsafeMutableBufferPointer(ofType: Float16.self) { values, strides in
            precondition(strides == [3 * planeSize, planeSize, image.width, 1] && image.order == .redFirst && image.bytesPerRow == image.width * 4)
            image.bytes.withUnsafeBytes { bytes in
                for pixel in 0..<planeSize {
                    for channel in 0..<3 {
                        values[channel * planeSize + pixel] = Float16(Float(bytes[pixel * 4 + channel]) / 255)
                    }
                }
            }
        }
        return array
    }
}
