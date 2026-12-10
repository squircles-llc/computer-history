import CoreML
import Foundation
import OSLog

/// Runs the embedding model: text in, a unit vector out.
///
/// The model and its tokenizer take a few hundred megabytes while loaded, so they are
/// loaded on first use, or ahead of it by `prepare()`, and released after a minute without
/// any.
///
/// Each embedder runs one prediction at a time, on the compute units it was made with. Work
/// that must not wait behind other work has an embedder of its own: a search's query does not
/// queue behind the entries being indexed.
actor TextEmbedder {
    private struct Loaded {
        let model: MLModel
        let tokenizer: TextTokenizer
        let sequenceLength: Int
        let outputName: String
        /// Inputs the model declares besides the tokens and their mask, fed with zeros.
        let fillers: [String: MLMultiArray]
    }

    /// The version of the code that makes a stored vector from an entry with the model's
    /// files: what of an entry is the title and what the text (`EntryText`), the prefix
    /// with the title (`EmbeddingModel.passagePrefix(title:)`) and the cut of a long title,
    /// the tokenizer (`TextTokenizer`), the tokens around and the windows of a long text
    /// here, the normalization here, and the rounding to bytes in `VectorStore`. Raise it
    /// with any change there that changes a stored vector: the vectors are kept under it
    /// (`Provenance`), and a new version makes them all again.
    static let processingVersion = 3

    private static let idleInterval: Duration = .seconds(60)

    private let directory: URL
    private let functionName: String?
    private let computeUnits: MLComputeUnits
    private var loaded: Loaded?
    private var useCount = 0
    private let logger = Logger(subsystem: "Embedding", category: "TextEmbedder")

    /// - Parameters:
    ///   - directory: The folder of an installed model.
    ///   - computeUnits: Where the model runs. The model gives the right vectors on every unit.
    init(directory: URL, functionName: String?, computeUnits: MLComputeUnits) {
        self.directory = directory
        self.functionName = functionName
        self.computeUnits = computeUnits
    }

    /// Loads the model now, so that the next `embed` does not wait for it. Counts as a use.
    func prepare() throws {
        _ = try use()
    }

    /// The vector of a query. A query longer than the model reads at once is read as far as
    /// it reads.
    func embed(query text: String) throws -> [Float] {
        let loaded = try use()
        return try vector(of: Array(loaded.tokenizer.encode(EmbeddingModel.queryPrefix + text).prefix(loaded.sequenceLength - 2)), in: loaded)
    }

    /// The vectors of a text to be found, under its title: one when the model reads it at
    /// once, and otherwise one for each window of the model's length, each window starting
    /// half a window after the one before (the text split into overlapping windows and
    /// scored by its best, as in Dai and Callan, "Deeper Text Understanding for IR with
    /// Contextual Neural Language Modeling", SIGIR 2019). No part of the text goes unread.
    /// Every window begins with the same prefix, which holds the title, and is as wide as
    /// what the prefix leaves of the model's length.
    /// - Parameter title: The title of the document the text was read in; `nil` for none.
    func embed(passage text: String, title: String?) throws -> [[Float]] {
        let loaded = try use()
        let prefixText = EmbeddingModel.passagePrefix(title: title.map { Self.cut($0, toTokens: EmbeddingModel.titleTokenLimit, by: loaded.tokenizer) })
        let whole = loaded.tokenizer.encode(prefixText + text)
        if whole.count <= loaded.sequenceLength - 2 { return [try vector(of: whole, in: loaded)] }
        let prefix = loaded.tokenizer.encode(prefixText)
        let tokens = loaded.tokenizer.encode(text)
        let width = loaded.sequenceLength - 2 - prefix.count
        var vectors: [[Float]] = []
        var start = 0
        while true {
            vectors.append(try vector(of: prefix + tokens[start..<min(start + width, tokens.count)], in: loaded))
            if start + width >= tokens.count { return vectors }
            start += max(1, width / 2)
        }
    }

    /// A beginning of `text`, in whole characters, that has at most `limit` tokens. It is
    /// found by halving, which gives the longest such beginning when a longer beginning
    /// never has fewer tokens, and one that fits in any case.
    static func cut(_ text: String, toTokens limit: Int, by tokenizer: TextTokenizer) -> String {
        guard tokenizer.encode(text).count > limit else { return text }
        var (fits, tooLong) = (0, text.count)
        while tooLong - fits > 1 {
            let middle = (fits + tooLong) / 2
            if tokenizer.encode(String(text.prefix(middle))).count <= limit { fits = middle } else { tooLong = middle }
        }
        return String(text.prefix(fits))
    }

    private func use() throws -> Loaded {
        let loaded = try load()
        useCount += 1
        scheduleRelease(after: useCount)
        return loaded
    }

    /// The vector of tokens that fit the model, without the tokens that mark the sequence's
    /// beginning and end.
    private func vector(of content: [Int32], in loaded: Loaded) throws -> [Float] {
        let length = loaded.sequenceLength
        let tokens = [TextTokenizer.beginningToken] + content + [TextTokenizer.endToken]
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
        configuration.computeUnits = computeUnits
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
