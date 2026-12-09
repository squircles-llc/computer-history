import CoreML
import CoreVideo
import CryptoKit
import Foundation
import OSLog

/// Runs the picture models: finds the pictures on a screen, and turns pictures and query
/// text into unit vectors of one space.
///
/// The models take several hundred megabytes while loaded, so they are loaded on first use
/// and released after a minute without any. The models for screens and the model for
/// queries are loaded apart: recording needs only the first, a search only the second.
actor PictureEncoder {
    /// A part of a screen ready for the image encoder.
    nonisolated struct Cut: Sendable {
        /// The picture as a unit rectangle of the screen, top-left origin. The whole screen
        /// is the first cut of every screen.
        let box: CGRect
        /// The pixels the encoder takes: the part made square at the encoder's size.
        let input: PixelImage
        /// Tells equal inputs apart from others, so that a picture that stays on screen is
        /// encoded once.
        let hash: Data
    }

    private struct ScreenModels {
        let segmenter: RawDetector
        let layoutDetector: RawDetector
        let encoder: MLModel
        let inputName: String
        let outputName: String
    }

    private struct QueryModel {
        let encoder: MLModel
        let outputName: String
        let tokenizer: TextTokenizer
    }

    private static let idleInterval: Duration = .seconds(60)

    let model: PictureModel
    private let directory: URL
    private var screenModels: ScreenModels?
    private var queryModel: QueryModel?
    private var screenUseCount = 0
    private var queryUseCount = 0
    private let logger = Logger(subsystem: "Pictures", category: "PictureEncoder")

    /// - Parameter directory: The folder of the installed models.
    init(model: PictureModel, directory: URL) {
        self.model = model
        self.directory = directory
    }

    /// A screen this large is made half size first, each pixel the mean of two by two: the
    /// finders give other boxes when a screen of this size is resized to their input with
    /// plain interpolation.
    static func needsHalving(width: Int, height: Int) -> Bool {
        width >= 5120 || height >= 2880
    }

    /// The whole screen and each picture found on it, the largest first.
    func cuts(of fullScreen: PixelImage) throws -> [Cut] {
        let models = try loadScreenModels()
        let screen = Self.needsHalving(width: fullScreen.width, height: fullScreen.height) ? fullScreen.halved() : fullScreen
        // One input serves both finders.
        let letterbox = Letterbox(screenWidth: screen.width, screenHeight: screen.height)
        let input = letterbox.input(for: screen).makePixelBuffer()
        let segments = SegmentFinder.boxes(from: try models.segmenter.predict(input), detector: models.segmenter, letterbox: letterbox)
        let colorful = SizeAndColorFilter.keep(segments.map(\.box), in: screen)
        let pictures = LayoutFinder.boxes(from: try models.layoutDetector.predict(input), detector: models.layoutDetector, letterbox: letterbox)
        let regions = RegionList.join([colorful, pictures.map(\.box)], screenWidth: screen.width, screenHeight: screen.height)

        let whole = PixelRegion(x: 0, y: 0, width: screen.width, height: screen.height)
        let width = CGFloat(screen.width), height = CGFloat(screen.height)
        return ([(whole, whole)] + regions.map { ($0, RegionList.cut(for: $0, screenWidth: screen.width, screenHeight: screen.height)) }).map { region, part in
            let input = Resampling.triangle(screen, x: part.x, y: part.y, width: part.width, height: part.height, to: model.side)
            return Cut(
                box: CGRect(x: CGFloat(region.x) / width, y: CGFloat(region.y) / height, width: CGFloat(region.width) / width, height: CGFloat(region.height) / height),
                input: input, hash: Data(SHA256.hash(data: Data(input.bytes)).prefix(16))
            )
        }
    }

    /// One vector for each input, in one call to the model.
    func vectors(for inputs: [PixelImage]) throws -> [[Float]] {
        guard !inputs.isEmpty else { return [] }
        let models = try loadScreenModels()
        let batch = try MLArrayBatchProvider(array: inputs.map {
            try MLDictionaryFeatureProvider(dictionary: [models.inputName: MLFeatureValue(pixelBuffer: $0.makePixelBuffer())])
        })
        let results = try models.encoder.predictions(fromBatch: batch)
        return try (0..<results.count).map {
            guard let values = results.features(at: $0).featureValue(for: models.outputName)?.multiArrayValue else {
                throw CocoaError(.featureUnsupported)
            }
            return Self.unitVector(values)
        }
    }

    /// The vector of a search query, to compare with the vectors of pictures.
    func vector(forQuery text: String) throws -> [Float] {
        let loaded = try loadQueryModel()
        // The model was trained on lower-case text. Its tokenizer file does not say so.
        let tokens = loaded.tokenizer.encode(text.lowercased()).prefix(model.sequenceLength - 1) + [TextTokenizer.endToken]
        let identifiers = try MLMultiArray(shape: [1, NSNumber(value: model.sequenceLength)], dataType: .int32)
        identifiers.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, _ in
            buffer.update(repeating: TextTokenizer.paddingToken)
            for (index, token) in tokens.enumerated() { buffer[index] = token }
        }
        // The model takes no mask: it reads its output at the last position, padding included.
        let output = try loaded.encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input_ids": identifiers]))
        guard let values = output.featureValue(for: loaded.outputName)?.multiArrayValue else { throw CocoaError(.featureUnsupported) }
        return Self.unitVector(values)
    }

    /// Copies a model's output out of its buffer and makes its length 1: the models end in
    /// that step, but their 16-bit arithmetic leaves the length a little off.
    private static func unitVector(_ array: MLMultiArray) -> [Float] {
        var vector = (0..<array.count).map { array[$0].floatValue }
        let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        if length > 0 { vector = vector.map { $0 / length } }
        return vector
    }

    private func loadScreenModels() throws -> ScreenModels {
        screenUseCount += 1
        let count = screenUseCount
        Task {
            try? await Task.sleep(for: Self.idleInterval)
            if screenUseCount == count { screenModels = nil }
        }
        if let screenModels { return screenModels }
        // Never the CPU alone for the image encoder: with 16-bit arithmetic there, its
        // vectors come out wrong. The Neural Engine and the GPU give the right ones.
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let encoder = try MLModel(contentsOf: PictureModel.imageEncoderURL(in: directory), configuration: configuration)
        guard let inputName = encoder.modelDescription.inputDescriptionsByName.first(where: { $0.value.type == .image })?.key,
              let outputName = encoder.modelDescription.outputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key
        else { throw CocoaError(.fileReadCorruptFile) }
        let loaded = ScreenModels(
            segmenter: try RawDetector(contentsOf: PictureModel.segmentFinderURL(in: directory), classCount: 1, configuration: configuration),
            layoutDetector: try RawDetector(
                contentsOf: PictureModel.layoutFinderURL(in: directory), classCount: LayoutFinder.classNames.count, configuration: configuration
            ),
            encoder: encoder, inputName: inputName, outputName: outputName
        )
        screenModels = loaded
        logger.info("Loaded the picture models")
        return loaded
    }

    private func loadQueryModel() throws -> QueryModel {
        queryUseCount += 1
        let count = queryUseCount
        Task {
            try? await Task.sleep(for: Self.idleInterval)
            if queryUseCount == count { queryModel = nil }
        }
        if let queryModel { return queryModel }
        // The text encoder is fast and exact on the CPU, loads sooner there, and leaves
        // the Neural Engine to the work of recording.
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let encoder = try MLModel(contentsOf: PictureModel.textEncoderURL(in: directory), configuration: configuration)
        guard let outputName = encoder.modelDescription.outputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let loaded = QueryModel(
            encoder: encoder, outputName: outputName, tokenizer: try TextTokenizer(contentsOf: PictureModel.tokenizerURL(in: directory))
        )
        queryModel = loaded
        logger.info("Loaded the picture model for queries")
        return loaded
    }
}
