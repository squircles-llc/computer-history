import CoreML
import Foundation
import OSLog

/// What became of texts given to the embedding model together.
nonisolated struct EmbeddedBatch: Sendable {
    /// The vectors of each text that was finished, by its place among those given.
    var vectors: [Int: [[Float]]]
    /// What ended the work before the others were finished, unless it was asked to stop.
    var failure: (any Error)?
}

/// Runs the embedding model: text in, a unit vector out.
///
/// The model's file holds one function for each length of input (`EmbeddingModel.inputLengths`),
/// and the functions share the model's weights in the file, but not in memory: each one loaded
/// holds the weights again (measured on the Neural Engine: about 0.2 GB for one, 0.7 GB for
/// all four). So one function is loaded at a time, on first use or ahead of it by
/// `prepareForQueries()`, and a text of another length replaces it, which takes about as long
/// as running tens of texts. Many texts are therefore given together
/// (`embed(passages:shouldStop:)`) and run in the order of their lengths. The tokenizer and the
/// function are released after a minute without any use, and not while they are held.
///
/// A text is run by the function with the shortest input that holds it.
///
/// Each embedder runs one prediction at a time, on the compute units it was made with. Work
/// that must not wait behind other work has an embedder of its own: a search's query does not
/// queue behind the entries being indexed.
actor TextEmbedder {
    private let turns = BatchTurns()
    /// How many times a function was loaded, for a test to say what a batch costs.
    private(set) var loadCount = 0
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
    /// The function in use and the length of its input.
    private var loaded: (length: Int, function: Function)?
    private var useCount = 0
    /// How many holders keep the model loaded however long it is not used.
    private var holds = 0
    /// Whether anything keeps the model loaded.
    var isHeld: Bool { holds > 0 }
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

    /// Keeps what is loaded, and what is loaded later, until `letGo()`, however long it is
    /// not used. Loads nothing: `prepareForQueries()` does.
    func hold() {
        holds += 1
    }

    /// Loads the tokenizer and the function that a query runs now, so that the next query
    /// does not wait for them. Counts as a use.
    func prepareForQueries() throws {
        _ = try use()
        _ = try function(forLength: inputLengths[0])
    }

    /// Ends one `hold()`: the model is released a minute after its last use, as when it was
    /// never held.
    func letGo() {
        holds = max(0, holds - 1)
        scheduleRelease(after: useCount)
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
        try rows(passage: text, title: title).map { try vector(of: $0) }
    }

    /// The vectors of many texts to be found, as `embed(passage:title:)` gives each, by the
    /// text's place in `passages`. All the rows of tokens are run in the order of the function
    /// they need, from the one loaded, so each function is loaded once at most.
    ///
    /// A batch that `goesFirst` is made before the others, which stop at their next row until it
    /// has ended (`BatchTurns`). `shouldStop`, a cancelled task or a failure ends the work, and the
    /// texts whose every row was run by then are in the result.
    func embed(passages: [EntryText], goesFirst: Bool = false, shouldStop: @Sendable () -> Bool) async -> EmbeddedBatch {
        let batch = turns.begin(goesFirst: goesFirst)
        defer { turns.end(batch) }
        var work: [(passage: Int, row: Int, tokens: [Int32], length: Int)] = []
        var vectors: [[[Float]?]] = []
        var failure: (any Error)?
        do {
            for (index, passage) in passages.enumerated() {
                await Task.yield()
                await turns.turn(of: batch)
                if Task.isCancelled || shouldStop() { return EmbeddedBatch(vectors: [:]) }
                let rows = try rows(passage: passage.content, title: passage.title)
                vectors.append(Array(repeating: nil, count: rows.count))
                for (row, tokens) in rows.enumerated() { work.append((index, row, tokens, try inputLength(for: tokens))) }
            }
            let first = loaded?.length
            work.sort { ($0.length == first ? 0 : $0.length, $0.passage, $0.row) < ($1.length == first ? 0 : $1.length, $1.passage, $1.row) }
            for item in work {
                await Task.yield()
                await turns.turn(of: batch)
                if Task.isCancelled || shouldStop() { break }
                _ = try use()
                vectors[item.passage][item.row] = try vector(of: item.tokens)
            }
        } catch {
            failure = error
        }
        var complete: [Int: [[Float]]] = [:]
        for (index, rows) in vectors.enumerated() {
            let made = rows.compactMap(\.self)
            if made.count == rows.count { complete[index] = made }
        }
        return EmbeddedBatch(vectors: complete, failure: failure)
    }

    /// The rows of tokens the model reads for a text under its title.
    private func rows(passage text: String, title: String?) throws -> [[Int32]] {
        let tokenizer = try use()
        let prefixText = EmbeddingModel.passagePrefix(title: title.map { Self.cut($0, toTokens: EmbeddingModel.titleTokenLimit, by: tokenizer) })
        return Self.rows(
            prefix: tokenizer.encode(prefixText), text: tokenizer.encode(text), whole: tokenizer.encode(prefixText + text), capacity: capacity
        )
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
        let length = try inputLength(for: content)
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

    /// The shortest input that holds the tokens and the two that mark their beginning and end.
    private func inputLength(for content: [Int32]) throws -> Int {
        guard let length = inputLengths.first(where: { $0 >= content.count + 2 }) else { throw CocoaError(.featureUnsupported) }
        return length
    }

    /// The model's function for inputs of `length` tokens, loaded when it is not, in place of
    /// the one that is: that one is let go of first, so that two are never held. This holds
    /// the actor for as long as it takes (some seconds the first time a function is used on
    /// this Mac), so that a second caller waits for the same load instead of starting another.
    private func function(forLength length: Int) throws -> Function {
        if let loaded, loaded.length == length { return loaded.function }
        loaded = nil
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        configuration.functionName = EmbeddingModel.functionName(forLength: length)
        loadCount += 1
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
        loaded = (length, function)
        logger.info("Loaded the embedding model for \(length) tokens")
        return function
    }

    /// Releases the model unless it has been used again by the time the interval is over.
    private func scheduleRelease(after count: Int) {
        Task {
            try? await Task.sleep(for: Self.idleInterval)
            if useCount == count, holds == 0 {
                loaded = nil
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
