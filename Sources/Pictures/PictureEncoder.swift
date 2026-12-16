import CoreML
import CryptoKit
import Foundation
import OSLog
import Synchronization

/// Runs the picture models for screens: finds the pictures on a screen, and turns them into
/// unit vectors, in the space where `PictureQueryEncoder` puts the text of queries.
///
/// The models take several hundred megabytes while loaded and a tenth of a second to load, so
/// they are loaded on first use and released soon after the last: they stay for one pass over
/// a chunk, not from one chunk to the next.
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

    /// The loaded models. Only this actor makes predictions or releases them.
    nonisolated struct ScreenModels {
        let find: (PixelImage) throws -> [PixelBox]
        let encode: ([PixelImage]) throws -> [[Float]]
    }

    /// The placement verdict belongs to the model files. A failed prediction, on the
    /// other hand, calls for a fresh instance of the models.
    nonisolated struct Loader: Sendable {
        let checkPlacement: @Sendable (URL) async throws -> Void
        let load: @Sendable (URL) throws -> ScreenModels

        static let coreML = Loader(checkPlacement: PictureEncoder.checkPlacement(ofEncoderAt:), load: PictureEncoder.loadModels(in:))
    }

    /// The version of the code that makes the stored pictures of a frame with the models'
    /// files: reading the frame's pixels (`PixelImage`), the finder's input and output
    /// (`Resampling.cubic`, `LayoutFinder`), keeping boxes (`RegionList`), resizing the cuts
    /// (`Resampling.triangle`), hashing them and the vectors (here), and storing them (`PictureIndexer`,
    /// with `PictureModel.vectorRanges`). Raise it with any change there that changes a stored picture,
    /// its box or its vector: the pictures are kept under it (`Provenance`), and a new
    /// version makes them all again.
    static let processingVersion = 4

    private static let idleInterval: Duration = .seconds(5)

    let model: PictureModel
    private let directory: URL
    private var screenModels: ScreenModels?
    private let loader: Loader
    /// Share the check, and keep the plan's verdict even when it rules the encoder out.
    private var encoderPlacement: Task<Void, any Error>?
    /// A rejected placement lasts for this installation. Capture and search need to
    /// see it without waiting on an actor that may be making a prediction.
    private nonisolated let rejected = Atomic(false)
    nonisolated var isSupported: Bool { !rejected.load(ordering: .relaxed) }
    private var screenUseCount = 0
    private let logger = Logger(subsystem: "Pictures", category: "PictureEncoder")

    /// - Parameters:
    ///   - directory: The folder of the installed models.
    ///   - loader: Checks placement and opens the models.
    init(model: PictureModel, directory: URL, loader: Loader) {
        self.model = model
        self.directory = directory
        self.loader = loader
    }

    /// The whole screen and each picture found on it, the largest first.
    func cuts(of screen: PixelImage) async throws -> [Cut] {
        cuts(of: screen, in: try await regions(of: screen))
    }

    /// The regions of the pictures on a screen, from the finder.
    func regions(of screen: PixelImage) async throws -> [PixelRegion] {
        let models = try await loadScreenModels()
        do {
            return RegionList.regions(from: try models.find(screen), screenWidth: screen.width, screenHeight: screen.height)
        } catch {
            screenModels = nil
            throw error
        }
    }

    /// The whole screen and the given regions of it, ready for the image encoder. No model is run.
    nonisolated func cuts(of screen: PixelImage, in regions: [PixelRegion]) -> [Cut] {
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
        do {
            return try models.encode(inputs)
        } catch {
            screenModels = nil
            throw error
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
        try await ensurePlacement()
        // Another use may have loaded the models while this one waited.
        if let screenModels { return screenModels }
        let loaded = try loader.load(directory)
        screenModels = loaded
        logger.info("Loaded the picture models")
        return loaded
    }

    private static func loadModels(in directory: URL) throws -> ScreenModels {
        let encoder = try MLModel(contentsOf: PictureModel.imageEncoderURL(in: directory), configuration: encoderConfiguration)
        guard let inputName = encoder.modelDescription.inputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key,
              let outputName = encoder.modelDescription.outputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key
        else { throw CocoaError(.fileReadCorruptFile) }
        let finder = try LayoutFinder(features: PictureModel.layoutFeaturesURL(in: directory), boxes: PictureModel.layoutBoxesURL(in: directory))
        return ScreenModels(find: finder.pictures(in:)) { inputs in
            let batch = try MLArrayBatchProvider(array: inputs.map {
                try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: encoderInput($0))])
            })
            let results = try encoder.predictions(fromBatch: batch)
            guard results.count == inputs.count else { throw CocoaError(.featureUnsupported) }
            return try (0..<results.count).map {
                guard let values = results.features(at: $0).featureValue(for: outputName)?.multiArrayValue else {
                    throw CocoaError(.featureUnsupported)
                }
                return unitVector(values)
            }
        }
    }

    /// A plan can fail to load while the system is busy. A late waiter on that failure
    /// must not forget a newer attempt that another caller has already begun.
    func ensurePlacement() async throws {
        let placement = encoderPlacement ?? Task { try await loader.checkPlacement(PictureModel.imageEncoderURL(in: directory)) }
        encoderPlacement = placement
        do {
            try await placement.value
        } catch {
            if error is PlacementError {
                rejected.store(true, ordering: .relaxed)
            } else if encoderPlacement == placement {
                encoderPlacement = nil
            }
            throw error
        }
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
    struct PlacementError: LocalizedError {
        /// The operations Core ML would run on another unit.
        let operations: [String]

        var errorDescription: String? {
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
