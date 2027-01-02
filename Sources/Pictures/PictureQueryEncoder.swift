import CoreML
import Foundation
import OSLog

/// Runs the picture models' text encoder: turns the text of a search query into a unit
/// vector, in the space where `PictureEncoder` puts the pictures of screens.
///
/// It is apart from `PictureEncoder` so that a query never waits for a screen: the finder
/// and the image encoder hold that encoder for as long as a screen takes, which on a busy
/// Neural Engine was up to 2.4 s.
///
/// The model and its tokenizer are loaded on first use, or ahead of it by `prepare()`, and
/// released after a minute without any, and not while they are held.
actor PictureQueryEncoder {
    private struct Loaded {
        let encoder: MLModel
        let outputName: String
        let tokenizer: TextTokenizer
    }

    private static let idleInterval: Duration = .seconds(60)

    let model: PictureModel
    private let directory: URL
    private var loaded: Loaded?
    private var useCount = 0
    private var holds = 0
    /// Whether anything keeps the model loaded.
    var isHeld: Bool { holds > 0 }
    private let logger = Logger(subsystem: "Pictures", category: "PictureQueryEncoder")

    /// - Parameter directory: The folder of the installed models.
    init(model: PictureModel, directory: URL) {
        self.model = model
        self.directory = directory
    }

    /// Keeps what is loaded, and what is loaded later, until `letGo()`, however long it is
    /// not used. Loads nothing: `prepare()` does.
    func hold() {
        holds += 1
    }

    /// Loads the model now, so that the next query does not wait for it. Counts as a use.
    func prepare() throws {
        _ = try use()
    }

    /// Ends one `hold()`: the model is released a minute after its last use.
    func letGo() {
        holds = max(0, holds - 1)
        releaseWhenIdle()
    }

    /// The vector of a search query, to compare with the vectors of pictures.
    func vector(forQuery text: String) throws -> [Float] {
        let loaded = try use()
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
        return PictureEncoder.unitVector(values)
    }

    /// The loaded model, counted as used now.
    private func use() throws -> Loaded {
        let loaded = try load()
        releaseWhenIdle()
        return loaded
    }

    private func releaseWhenIdle() {
        useCount += 1
        let count = useCount
        Task {
            try? await Task.sleep(for: Self.idleInterval)
            if useCount == count, holds == 0 { self.loaded = nil }
        }
    }

    private func load() throws -> Loaded {
        if let loaded { return loaded }
        // The text encoder is fast and exact on the CPU, loads sooner there, and leaves
        // the Neural Engine to the work of recording.
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let encoder = try MLModel(contentsOf: PictureModel.textEncoderURL(in: directory), configuration: configuration)
        guard let outputName = encoder.modelDescription.outputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let loaded = Loaded(encoder: encoder, outputName: outputName, tokenizer: try TextTokenizer(contentsOf: PictureModel.tokenizerURL(in: directory)))
        self.loaded = loaded
        logger.info("Loaded the picture model for queries")
        return loaded
    }
}
