import CoreML
import CryptoKit
import Foundation
import OSLog
import Synchronization

/// Runs the picture models for screens: finds the pictures on a screen, and turns them into
/// unit vectors, in the space where `PictureQueryEncoder` puts the text of queries.
///
/// The finder and the image encoder each take about 180 MB while loaded, so only one of them
/// is loaded at a time: using one releases the other. A model is loaded on first use and released
/// soon after the last, so it stays for one reading of a batch of frames, not from one batch to the next.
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

    /// The finder: the pictures on a screen.
    typealias Find = (PixelImage) throws -> [PixelBox]
    /// The image encoder: one vector for each input.
    typealias Encode = ([PixelImage]) throws -> [[Float]]

    /// The model loaded now. Only this actor makes predictions or releases it.
    private enum Loaded {
        case finder(Find)
        case encoder(Encode)
    }

    /// The placement verdict belongs to the model files. A failed prediction, on the
    /// other hand, calls for a fresh instance of the models.
    nonisolated struct Loader: Sendable {
        let checkPlacement: @Sendable (URL) async throws -> Void
        let renewFiles: @Sendable (URL) throws -> Void
        let loadFinder: @Sendable (URL) throws -> Find
        let loadEncoder: @Sendable (URL) throws -> Encode

        static let coreML = Loader(checkPlacement: PictureEncoder.checkPlacement(ofEncoderAt:), renewFiles: PictureEncoder.renewFiles(at:), loadFinder: PictureEncoder.loadFinder(in:), loadEncoder: PictureEncoder.loadEncoder(in:))
    }

    /// The version of the code that makes the stored pictures of a frame with the models'
    /// files: reading the frame's pixels (`PixelImage`), the finder's input and output
    /// (`Resampling.cubic`, `LayoutFinder`), keeping boxes (`RegionList`), resizing the cuts
    /// (`Resampling.triangle`), hashing them and the vectors (here), and storing them (`PictureIndexer`,
    /// with `PictureModel.vectorRanges`). Raise it with any change there that changes a stored picture,
    /// its box or its vector: the pictures are kept under it (`Provenance`), and a new
    /// version makes them all again.
    static let processingVersion = 5

    private static let idleInterval: Duration = .seconds(5)

    let model: PictureModel
    private let directory: URL
    private var loaded: Loaded?
    private let loader: Loader
    /// Share the check, and keep the plan's verdict even when it rules the encoder out.
    private var encoderPlacement: Task<Void, any Error>?
    private var hasRenewedFiles = false
    /// A rejected placement lasts for this installation. Capture and search need to
    /// see it without waiting on an actor that may be making a prediction.
    private nonisolated let rejected = Atomic(false)
    nonisolated var isSupported: Bool { !rejected.load(ordering: .relaxed) }
    private var useCount = 0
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
        let find = try await finder()
        do {
            return RegionList.regions(from: try find(screen), screenWidth: screen.width, screenHeight: screen.height)
        } catch {
            loaded = nil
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
        let encode = try await imageEncoder()
        do {
            return try encode(inputs)
        } catch {
            loaded = nil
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

    private func finder() async throws -> Find {
        try await use { if case .finder(let find) = $0 { find } else { nil } } load: { .finder(try $0.loadFinder($1)) }
    }

    private func imageEncoder() async throws -> Encode {
        try await use { if case .encoder(let encode) = $0 { encode } else { nil } } load: { .encoder(try $0.loadEncoder($1)) }
    }

    /// The model `pick` finds among the loaded ones, loaded by `load` in place of the other when it is not.
    private func use<Model>(_ pick: (Loaded) -> Model?, load: (Loader, URL) throws -> Loaded) async throws -> Model {
        useCount += 1
        let count = useCount
        Task {
            try? await Task.sleep(for: Self.idleInterval)
            if useCount == count { loaded = nil }
        }
        if let loaded, let model = pick(loaded) { return model }
        try await ensurePlacement()
        // Another use may have loaded it while this one waited.
        if let loaded, let model = pick(loaded) { return model }
        loaded = nil
        let model = try load(loader, directory)
        loaded = model
        logger.info("Loaded a picture model")
        guard let picked = pick(model) else { preconditionFailure() }
        return picked
    }

    private static func loadFinder(in directory: URL) throws -> Find {
        try LayoutFinder(features: PictureModel.layoutFeaturesURL(in: directory), boxes: PictureModel.layoutBoxesURL(in: directory)).pictures(in:)
    }

    private static func loadEncoder(in directory: URL) throws -> Encode {
        let encoder = try MLModel(contentsOf: PictureModel.imageEncoderURL(in: directory), configuration: encoderConfiguration)
        guard let inputName = encoder.modelDescription.inputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key,
              let outputName = encoder.modelDescription.outputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key
        else { throw CocoaError(.fileReadCorruptFile) }
        return { inputs in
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
        let placement = encoderPlacement ?? Task { try await checkPlacement() }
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

    /// When the plan cannot be loaded, the encoder's files are renewed, once, and the plan is loaded again.
    ///
    /// For a plan, Core ML keeps a copy of the model's weights in the app's caches. macOS removes that copy
    /// when the disk is nearly full, and Core ML then fails to load the plan every time: it neither notices
    /// that the copy is gone nor makes it again. Loading a model has no such fault.
    private func checkPlacement() async throws {
        let url = PictureModel.imageEncoderURL(in: directory)
        do {
            try await loader.checkPlacement(url)
        } catch {
            if error is PlacementError || Task.isCancelled || hasRenewedFiles { throw error }
            hasRenewedFiles = true
            logger.error("Could not load the plan of the image encoder, whose files are renewed: \(error.localizedDescription)")
            try loader.renewFiles(url)
            try await loader.checkPlacement(url)
        }
    }

    /// Puts a copy of a compiled model in its place. Core ML knows a model by its files on disk and not by
    /// what they hold, so it makes everything it keeps for the model again.
    static func renewFiles(at url: URL) throws {
        let manager = FileManager.default
        let model = url.resolvingSymlinksInPath()
        let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: model, create: true)
        defer { try? manager.removeItem(at: folder) }
        let copy = folder.appending(path: model.lastPathComponent, directoryHint: .isDirectory)
        try manager.copyItem(at: model, to: copy)
        _ = try manager.replaceItemAt(model, withItemAt: copy)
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
