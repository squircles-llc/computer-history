import CoreML
import CryptoKit
import Foundation
import OSLog

/// Runs the picture models for screens: finds the pictures on a screen, and turns them into
/// unit vectors, in the space where `PictureQueryEncoder` puts the text of queries.
///
/// The models take several hundred megabytes while loaded, so they are loaded on first use
/// and released after a minute without any.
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
        let finder: LayoutFinder
        let encoder: MLModel
        let inputName: String
        let outputName: String
    }

    /// The version of the code that makes the stored pictures of a frame with the models'
    /// files: reading the frame's pixels (`PixelImage`), the finder's input and output
    /// (`Resampling.cubic`, `LayoutFinder`), keeping boxes (`RegionList`), resizing the cuts
    /// (`Resampling.triangle`), hashing them and the vectors (here), and storing them (`PictureIndexer`,
    /// with `PictureModel.vectorRanges`). Raise it with any change there that changes a stored picture,
    /// its box or its vector: the pictures are kept under it (`Provenance`), and a new
    /// version makes them all again.
    static let processingVersion = 3

    private static let idleInterval: Duration = .seconds(60)

    let model: PictureModel
    private let directory: URL
    private var screenModels: ScreenModels?
    /// Whether Core ML's plan puts the whole image encoder on the Neural Engine, asked once.
    private var encoderPlacement: Task<Void, any Error>?
    private var screenUseCount = 0
    private let logger = Logger(subsystem: "Pictures", category: "PictureEncoder")

    /// - Parameter directory: The folder of the installed models.
    init(model: PictureModel, directory: URL) {
        self.model = model
        self.directory = directory
    }

    /// The whole screen and each picture found on it, the largest first.
    func cuts(of screen: PixelImage) async throws -> [Cut] {
        let models = try await loadScreenModels()
        let regions = RegionList.regions(from: try models.finder.pictures(in: screen), screenWidth: screen.width, screenHeight: screen.height)

        let whole = PixelRegion(x: 0, y: 0, width: screen.width, height: screen.height)
        let width = CGFloat(screen.width), height = CGFloat(screen.height)
        return ([(whole, whole)] + regions.map { ($0, RegionList.cut(for: $0, screenWidth: screen.width, screenHeight: screen.height)) }).map { region, part in
            let input = Resampling.triangle(screen, x: part.x, y: part.y, width: part.width, height: part.height, to: model.side)
            return Cut(
                box: CGRect(x: CGFloat(region.x) / width, y: CGFloat(region.y) / height, width: CGFloat(region.width) / width, height: CGFloat(region.height) / height),
                input: input, hash: Data(SHA256.hash(data: input.bytes).prefix(16))
            )
        }
    }

    /// One vector for each input, in one call to the model.
    func vectors(for inputs: [PixelImage]) async throws -> [[Float]] {
        guard !inputs.isEmpty else { return [] }
        let models = try await loadScreenModels()
        let batch = try MLArrayBatchProvider(array: inputs.map {
            try MLDictionaryFeatureProvider(dictionary: [models.inputName: MLFeatureValue(multiArray: Self.encoderInput($0))])
        })
        let results = try models.encoder.predictions(fromBatch: batch)
        return try (0..<results.count).map {
            guard let values = results.features(at: $0).featureValue(for: models.outputName)?.multiArrayValue else {
                throw CocoaError(.featureUnsupported)
            }
            return Self.unitVector(values)
        }
    }

    /// The pixels as the image encoder takes them: planes of red, green and blue, each
    /// value scaled from 0...255 to -1...1 in 32 bits and rounded to 16.
    private static func encoderInput(_ image: PixelImage) throws -> MLMultiArray {
        let planeSize = image.width * image.height
        let array = try MLMultiArray(shape: [1, 3, NSNumber(value: image.height), NSNumber(value: image.width)], dataType: .float16)
        array.withUnsafeMutableBufferPointer(ofType: Float16.self) { values, strides in
            precondition(strides == [3 * planeSize, planeSize, image.width, 1] && image.order == .redFirst && image.bytesPerRow == image.width * 4)
            image.bytes.withUnsafeBytes { bytes in
                for pixel in 0..<planeSize {
                    for channel in 0..<3 {
                        values[channel * planeSize + pixel] = Float16(Float(bytes[pixel * 4 + channel]) * (1 / 127.5) - 1)
                    }
                }
            }
        }
        return array
    }

    /// Copies a model's output out of its buffer and makes its length 1: the models end in
    /// that step, but their 16-bit arithmetic leaves the length a little off.
    nonisolated static func unitVector(_ array: MLMultiArray) -> [Float] {
        var vector = (0..<array.count).map { array[$0].floatValue }
        let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        if length > 0 { vector = vector.map { $0 / length } }
        return vector
    }

    private func loadScreenModels() async throws -> ScreenModels {
        screenUseCount += 1
        let count = screenUseCount
        Task {
            try? await Task.sleep(for: Self.idleInterval)
            if screenUseCount == count { screenModels = nil }
        }
        if let screenModels { return screenModels }
        let encoderURL = PictureModel.imageEncoderURL(in: directory)
        let placement = encoderPlacement ?? Task { try await Self.checkPlacement(ofEncoderAt: encoderURL) }
        encoderPlacement = placement
        try await placement.value
        // Another use may have loaded the models while this one waited.
        if let screenModels { return screenModels }
        let encoder = try MLModel(contentsOf: encoderURL, configuration: Self.encoderConfiguration)
        guard let inputName = encoder.modelDescription.inputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key,
              let outputName = encoder.modelDescription.outputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key
        else { throw CocoaError(.fileReadCorruptFile) }
        let loaded = ScreenModels(
            finder: try LayoutFinder(contentsOf: PictureModel.layoutFinderURL(in: directory)), encoder: encoder, inputName: inputName, outputName: outputName
        )
        screenModels = loaded
        logger.info("Loaded the picture models")
        return loaded
    }

    /// The image encoder runs on the Neural Engine and nowhere else: its 16-bit arithmetic
    /// gives some pictures wrong vectors on the CPU. On the GPU it is right, but slower and
    /// at many times the energy. No setting leaves the CPU out, so the encoder is used only
    /// when Core ML's plan puts every operation of it on the Neural Engine.
    private static var encoderConfiguration: MLModelConfiguration {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        return configuration
    }

    /// An image encoder that Core ML would not run on the Neural Engine alone.
    struct PlacementError: Error, CustomStringConvertible {
        /// The operations Core ML would run on another unit.
        let operations: [String]

        var description: String {
            "Core ML would run \(operations.count) operations of the image encoder off the Neural Engine: "
                + operations.prefix(5).joined(separator: ", ")
        }
    }

    /// Throws unless Core ML's plan for the encoder puts every operation on the Neural Engine.
    private static func checkPlacement(ofEncoderAt url: URL) async throws {
        let plan = try await MLComputePlan.load(contentsOf: url, configuration: encoderConfiguration)
        guard case .program(let program) = plan.modelStructure else { throw PlacementError(operations: ["the whole model"]) }
        var elsewhere: [String] = []
        for function in program.functions.values {
            for operation in function.block.operations {
                // A constant runs nowhere.
                guard let usage = plan.deviceUsage(for: operation) else { continue }
                if case .neuralEngine = usage.preferred { continue }
                elsewhere.append(operation.operatorName)
            }
        }
        guard elsewhere.isEmpty else { throw PlacementError(operations: elsewhere) }
    }
}
