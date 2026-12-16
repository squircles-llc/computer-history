import CoreML
import CoreVideo
import Foundation

/// PP-DocLayoutV4, a detector of the parts of a page, as the finder of pictures on a screen. Of its classes, the four that
/// are pictures are kept: chart, footer_image, header_image and image.
///
/// The model takes the screen made square at 800 × 800 (`Resampling.cubic`), its values divided by 255, and gives 300
/// queries, each with a score for every class and a box. The steps around the model are its published processor's.
///
/// It is converted in two parts. The first, in 16 bits on the Neural Engine, does all the work for each place on the
/// screen: the backbone, the hybrid encoder, the first scores and boxes of every place, and the values the decoder
/// samples. The second, in 32 bits on the CPU, chooses the 300 queries and runs the decoder. On the Neural Engine, or
/// on the CPU in 16 bits, the second part moves some boxes; on the GPU the model holds about 450 MB while it runs.
/// The first part writes its results, about 50 MB, into buffers in shared memory that the second part reads: the
/// same buffers each time, so that nothing is copied between the two, and both parts hold about 180 MB in all, the Neural Engine's memory included.
nonisolated struct LayoutFinder {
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

    private let features: MLModel
    private let boxes: MLModel
    /// The first part's outputs, written in place.
    private let handOver: MLPredictionOptions

    init(features featuresURL: URL, boxes boxesURL: URL) throws {
        let neuralEngine = MLModelConfiguration()
        neuralEngine.computeUnits = .cpuAndNeuralEngine
        features = try MLModel(contentsOf: featuresURL, configuration: neuralEngine)
        let cpu = MLModelConfiguration()
        cpu.computeUnits = .cpuOnly
        boxes = try MLModel(contentsOf: boxesURL, configuration: cpu)
        handOver = MLPredictionOptions()
        handOver.outputBackings = try features.modelDescription.outputDescriptionsByName.mapValues { try Self.sharedArray($0) }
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

    /// The pictures on a screen, in its pixels.
    func pictures(in screen: PixelImage) throws -> [PixelBox] {
        let input = try Self.input(Resampling.cubic(screen, width: Self.side, height: Self.side))
        let maps = try features.prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["pixel_values": MLFeatureValue(multiArray: input)]), options: handOver
        )
        let output = try boxes.prediction(from: maps)
        guard let logits = output.featureValue(for: "logits")?.multiArrayValue, let boxes = output.featureValue(for: "boxes")?.multiArrayValue else {
            throw CocoaError(.featureUnsupported)
        }
        return Self.pictures(logits: try Self.rows(of: logits), boxes: try Self.rows(of: boxes), screenWidth: screen.width, screenHeight: screen.height)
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

    /// An output of shape 1 × queries × values as one row of values for each query, whatever the output's strides.
    private static func rows(of array: MLMultiArray) throws -> [[Float]] {
        guard array.shape.count == 3 else { throw CocoaError(.featureUnsupported) }
        let count = array.shape[1].intValue, length = array.shape[2].intValue
        let rowStride = array.strides[1].intValue, valueStride = array.strides[2].intValue
        func read<Scalar: MLShapedArrayScalar>(_ type: Scalar.Type, _ value: (Scalar) -> Float) -> [[Float]] {
            array.withUnsafeBufferPointer(ofType: type) { values in
                (0..<count).map { row in (0..<length).map { value(values[row * rowStride + $0 * valueStride]) } }
            }
        }
        switch array.dataType {
        case .float16: return read(Float16.self) { Float($0) }
        case .float32: return read(Float.self) { $0 }
        default: throw CocoaError(.featureUnsupported)
        }
    }
}
