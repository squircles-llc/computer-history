import CoreML
import Foundation
import OSLog

/// Runs the embedding model: text in, a unit vector out.
///
/// The model's file holds one function for each length of input (`EmbeddingModel.inputLengths`),
/// and the functions share the model's weights. A text is run by the function with the
/// shortest input that holds it. The tokenizer and the functions take a few hundred megabytes
/// while loaded, so each is loaded on first use, or ahead of it by `prepareForQueries()`, and
/// all are released after a minute without any use.
///
/// Each embedder runs one prediction at a time, on the compute units it was made with. Work
/// that must not wait behind other work has an embedder of its own: a search's query does not
/// queue behind the entries being indexed.
actor TextEmbedder {
    /// One of the model's functions, loaded: it reads inputs of one length.
    private struct Function {
        let model: MLModel
        let outputName: String
        /// Inputs the function declares besides the tokens and their mask, fed with zeros.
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
    /// The lengths of input the model's file has a function for, the shortest first.
    private let inputLengths: [Int]
    private let computeUnits: MLComputeUnits
    private var tokenizer: TextTokenizer?
    /// The functions in use, by the length of their input.
    private var functions: [Int: Function] = [:]
    private var useCount = 0
    private let logger = Logger(subsystem: "Embedding", category: "TextEmbedder")

    /// - Parameters:
    ///   - directory: The folder of an installed model.
    ///   - inputLengths: The lengths of input, in tokens, that the model's file has a function for.
    ///   - computeUnits: Where the model runs. The model gives the right vectors on every unit.
    init(directory: URL, inputLengths: [Int], computeUnits: MLComputeUnits) {
        precondition(!inputLengths.isEmpty)
        self.directory = directory
        self.inputLengths = inputLengths.sorted()
        self.computeUnits = computeUnits
    }

    /// The most tokens of text the model reads at once: its longest input, less the two
    /// tokens that mark the beginning and the end.
    private var capacity: Int { inputLengths[inputLengths.count - 1] - 2 }

    /// Loads the tokenizer and the function that a query runs now, so that the next query
    /// does not wait for them. Counts as a use.
    func prepareForQueries() throws {
        _ = try use()
        _ = try function(forLength: inputLengths[0])
    }

    /// The vector of a query. A query longer than the model reads at once is read as far as
    /// it reads.
    func embed(query text: String) throws -> [Float] {
        let tokenizer = try use()
        return try vector(of: Array(tokenizer.encode(EmbeddingModel.queryPrefix + text).prefix(capacity)))
    }

    /// The vectors of a text to be found, under its title: one for each row of
    /// `rows(prefix:text:whole:capacity:)`.
    /// - Parameter title: The title of the document the text was read in; `nil` for none.
    func embed(passage text: String, title: String?) throws -> [[Float]] {
        let tokenizer = try use()
        let prefixText = EmbeddingModel.passagePrefix(title: title.map { Self.cut($0, toTokens: EmbeddingModel.titleTokenLimit, by: tokenizer) })
        let rows = Self.rows(
            prefix: tokenizer.encode(prefixText), text: tokenizer.encode(text), whole: tokenizer.encode(prefixText + text), capacity: capacity
        )
        return try rows.map { try vector(of: $0) }
    }

    /// The rows of tokens the model reads for a text under a prefix: one when the model
    /// reads prefix and text at once, and otherwise one for each window of the text, each
    /// window starting half a window after the one before (the text split into overlapping
    /// windows and scored by its best, as in Dai and Callan, "Deeper Text Understanding for
    /// IR with Contextual Neural Language Modeling", SIGIR 2019). No part of the text goes
    /// unread. Every window begins with the prefix and is as wide as what the prefix leaves
    /// of the capacity.
    /// - Parameters:
    ///   - prefix: The tokens of the prefix alone.
    ///   - text: The tokens of the text alone.
    ///   - whole: The tokens of prefix and text written as one string.
    ///   - capacity: The most tokens a row may have; more than the prefix has.
    static func rows(prefix: [Int32], text: [Int32], whole: [Int32], capacity: Int) -> [[Int32]] {
        if whole.count <= capacity { return [whole] }
        let width = capacity - prefix.count
        precondition(width > 0)
        var rows: [[Int32]] = []
        var start = 0
        while true {
            rows.append(prefix + text[start..<min(start + width, text.count)])
            if start + width >= text.count { return rows }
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

    /// The tokenizer, loaded when it is not. Counts as a use of the model.
    private func use() throws -> TextTokenizer {
        useCount += 1
        scheduleRelease(after: useCount)
        if let tokenizer { return tokenizer }
        let tokenizer = try TextTokenizer(contentsOf: EmbeddingModel.tokenizerURL(in: directory))
        self.tokenizer = tokenizer
        return tokenizer
    }

    /// The vector of tokens that fit the model, without the tokens that mark the sequence's
    /// beginning and end. The tokens are run by the function with the shortest input that
    /// holds them: the model's work grows with the length of its input, whatever part of
    /// it the tokens fill.
    private func vector(of content: [Int32]) throws -> [Float] {
        let tokens = [TextTokenizer.beginningToken] + content + [TextTokenizer.endToken]
        guard let length = inputLengths.first(where: { $0 >= tokens.count }) else { throw CocoaError(.featureUnsupported) }
        let function = try function(forLength: length)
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
        var inputs: [String: MLMultiArray] = function.fillers
        inputs["input_ids"] = identifiers
        inputs["attention_mask"] = mask
        let output = try function.model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
        guard let values = output.featureValue(for: function.outputName)?.multiArrayValue else {
            throw CocoaError(.featureUnsupported)
        }
        // Copied out of the model's buffer at once: outputs are backed by system surfaces
        // that must not be kept, and the result is normalized here whatever the model does.
        var vector = (0..<values.count).map { values[$0].floatValue }
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        if norm > 0 { vector = vector.map { $0 / norm } }
        return vector
    }

    /// The model's function for inputs of `length` tokens, loaded when it is not. This holds
    /// the actor for as long as it takes (some seconds the first time a function is used on
    /// this Mac), so that a second caller waits for the same load instead of starting another.
    private func function(forLength length: Int) throws -> Function {
        if let function = functions[length] { return function }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        configuration.functionName = EmbeddingModel.functionName(forLength: length)
        let model = try MLModel(contentsOf: EmbeddingModel.compiledModelURL(in: directory), configuration: configuration)
        let inputs = model.modelDescription.inputDescriptionsByName
        guard inputs["input_ids"]?.multiArrayConstraint?.shape.last?.intValue == length,
              let outputName = model.modelDescription.outputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key
        else { throw CocoaError(.fileReadCorruptFile) }
        var fillers: [String: MLMultiArray] = [:]
        for (name, description) in inputs where name != "input_ids" && name != "attention_mask" {
            guard let constraint = description.multiArrayConstraint else { continue }
            let filler = try MLMultiArray(shape: constraint.shape, dataType: constraint.dataType)
            memset(filler.dataPointer, 0, filler.count * constraint.dataType.byteCount)
            fillers[name] = filler
        }
        let function = Function(model: model, outputName: outputName, fillers: fillers)
        functions[length] = function
        logger.info("Loaded the embedding model for \(length) tokens")
        return function
    }

    /// Releases the model unless it has been used again by the time the interval is over.
    private func scheduleRelease(after count: Int) {
        Task {
            try? await Task.sleep(for: Self.idleInterval)
            if useCount == count {
                functions = [:]
                tokenizer = nil
            }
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
