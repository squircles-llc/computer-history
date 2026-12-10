import CoreML
import Foundation
import OSLog

/// Runs the embedding model: text in, a unit vector out.
///
/// The model and its tokenizer take a few hundred megabytes while loaded, so they are
/// loaded on first use and released after a minute without any.
actor TextEmbedder {
    enum Purpose: Sendable {
        case query, passage
    }

    private struct Loaded {
        let model: MLModel
        let tokenizer: TextTokenizer
        let sequenceLength: Int
        let outputName: String
        /// Inputs the model declares besides the tokens and their mask, fed with zeros.
        let fillers: [String: MLMultiArray]
    }

    /// The version of the code that makes a stored vector from a passage with the model's
    /// files: the prefix (`EmbeddingModel.passagePrefix`), the tokenizer (`TextTokenizer`),
    /// the tokens around and the length cut here, the normalization here, and the rounding to
    /// bytes in `VectorStore`. Raise it with any change there that changes a stored vector:
    /// the vectors are kept under it (`Provenance`), and a new version makes them all again.
    static let processingVersion = 1

    private static let idleInterval: Duration = .seconds(60)

    private let directory: URL
    private let functionName: String?
    private var loaded: Loaded?
    private var useCount = 0
    private let logger = Logger(subsystem: "Embedding", category: "TextEmbedder")

    /// - Parameter directory: The folder of an installed model.
    init(directory: URL, functionName: String?) {
        self.directory = directory
        self.functionName = functionName
    }

    func embed(_ text: String, as purpose: Purpose) throws -> [Float] {
        let loaded = try load()
        useCount += 1
        scheduleRelease(after: useCount)

        let prefix = purpose == .query ? EmbeddingModel.queryPrefix : EmbeddingModel.passagePrefix
        let length = loaded.sequenceLength
        let tokens = [TextTokenizer.beginningToken]
            + loaded.tokenizer.encode(prefix + text).prefix(length - 2) + [TextTokenizer.endToken]
        let shape = [1, NSNumber(value: length)]
        let identifiers = try MLMultiArray(shape: shape, dataType: .int32)
        let mask = try MLMultiArray(shape: shape, dataType: .int32)
        identifiers.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, _ in
            buffer.update(repeating: TextTokenizer.paddingToken)
            for (index, token) in tokens.enumerated() { buffer[index] = token }
        }
        mask.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, _ in
            for index in 0..<length { buffer[index] = index < tokens.count ? 1 : 0 }
        }
        var inputs: [String: MLMultiArray] = loaded.fillers
        inputs["input_ids"] = identifiers
        inputs["attention_mask"] = mask
        let output = try loaded.model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
        guard let values = output.featureValue(for: loaded.outputName)?.multiArrayValue else {
            throw CocoaError(.featureUnsupported)
        }
        // Copied out of the model's buffer at once: outputs are backed by system surfaces
        // that must not be kept, and the result is normalized here whatever the model does.
        var vector = (0..<values.count).map { values[$0].floatValue }
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        if norm > 0 { vector = vector.map { $0 / norm } }
        return vector
    }

    /// Loads the model and tokenizer. This holds the actor for as long as it takes (some
    /// seconds the first time a model is used on this Mac), so that a second caller waits
    /// for the same load instead of starting another.
    private func load() throws -> Loaded {
        if let loaded { return loaded }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        if let functionName { configuration.functionName = functionName }
        let model = try MLModel(contentsOf: EmbeddingModel.compiledModelURL(in: directory), configuration: configuration)
        let tokenizer = try TextTokenizer(contentsOf: EmbeddingModel.tokenizerURL(in: directory))
        let inputs = model.modelDescription.inputDescriptionsByName
        guard let shape = inputs["input_ids"]?.multiArrayConstraint?.shape, let length = shape.last?.intValue, length > 2,
              let outputName = model.modelDescription.outputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key
        else { throw CocoaError(.fileReadCorruptFile) }
        var fillers: [String: MLMultiArray] = [:]
        for (name, description) in inputs where name != "input_ids" && name != "attention_mask" {
            guard let constraint = description.multiArrayConstraint else { continue }
            let filler = try MLMultiArray(shape: constraint.shape, dataType: constraint.dataType)
            memset(filler.dataPointer, 0, filler.count * constraint.dataType.byteCount)
            fillers[name] = filler
        }
        let loaded = Loaded(model: model, tokenizer: tokenizer, sequenceLength: length, outputName: outputName, fillers: fillers)
        self.loaded = loaded
        logger.info("Loaded the embedding model")
        return loaded
    }

    /// Releases the model unless it has been used again by the time the interval is over.
    private func scheduleRelease(after count: Int) {
        Task {
            try? await Task.sleep(for: Self.idleInterval)
            if useCount == count { loaded = nil }
        }
    }
}

private nonisolated extension MLMultiArrayDataType {
    var byteCount: Int {
        switch self {
        case .double: 8
        case .float16: 2
        default: 4
        }
    }
}
