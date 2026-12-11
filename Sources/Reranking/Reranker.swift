import CoreML
import Foundation
import OSLog

/// Judges search results with the reranking model: for each entry of text, the probability
/// that it answers the query, and from those the order a search's results end in
/// (`RerankedOrder`).
///
/// It works only while the model is installed; without it `rerank(_:query:in:)` gives
/// `nil` and the first stage's order stands. The model's file holds one function for each
/// length of input (`RerankerModel.inputLengths`), sharing the weights, and a pair runs on
/// the function with the shortest input that holds it, on the processor and the Neural
/// Engine. The tokenizer and the functions take about 1.3 GB while loaded. They are loaded
/// when a search first needs them, and released a minute after the last search that used them.
actor Reranker {
    private let model: RerankerModel
    private var directory: URL?
    private var tokenizer: RerankerTokenizer?
    /// The prompt's tokens before and after a pair's, and the token that fills an input out.
    private var prompt: (prefix: [Int32], suffix: [Int32], padding: Int32)?
    /// The functions loaded, by the length of their input.
    private var functions: [Int: MLModel] = [:]
    private var useCount = 0
    private static let idleInterval: Duration = .seconds(60)
    private let logger = Logger(subsystem: "Search", category: "Reranker")
    private static let signposter = OSSignposter(subsystem: "Search", category: .pointsOfInterest)

    init(model: RerankerModel) {
        self.model = model
    }

    /// Starts using the model installed in `directory`, or stops when it is `nil`.
    func setModel(directory: URL?) {
        self.directory = directory
        release()
    }

    /// Whether the model is installed, so that a search can say it is not final yet.
    var isAvailable: Bool { directory != nil }

    /// Loads the tokenizer and every function, so that the search that follows does not
    /// wait for them. The first load on a Mac compiles each function for the Neural Engine,
    /// which takes a minute or more; later loads take about a second.
    func prepare() {
        guard directory != nil else { return }
        do {
            try load()
        } catch {
            logger.error("Could not load the reranking model: \(error.localizedDescription)")
        }
    }

    /// The results of a search in the order the model gives them (`RerankedOrder`), or
    /// `nil` when the model is not installed or could not be loaded.
    /// - Throws: `CancellationError` when the task is cancelled, which a newer query does;
    ///   the model stops between two pairs.
    func rerank(_ results: [SearchResult], query: String, in library: Library) async throws -> [SearchResult]? {
        guard directory != nil else { return nil }
        let signpost = Self.signposter.beginInterval("Rerank")
        defer { Self.signposter.endInterval("Rerank", signpost) }
        let entries = RerankedOrder.judgedEntries(of: results)
        let texts = Dictionary(uniqueKeysWithValues: try await library.entryTexts(identifiers: entries).map { ($0.id, $0.words) })
        try Task.checkCancellation()
        do {
            try load()
        } catch {
            logger.error("Could not load the reranking model: \(error.localizedDescription)")
            return nil
        }
        var probabilities: [Int64: Float] = [:]
        for entry in entries {
            guard let text = texts[entry] else { continue }
            try Task.checkCancellation()
            probabilities[entry] = try probability(query: query, document: text)
        }
        return RerankedOrder.order(results, probabilities: probabilities)
    }

    /// The probability that `document` answers `query`, as the model's publisher scores it:
    /// the prompt cut at the model's longest input, and the model's log-odds of "yes"
    /// against "no" at its last token.
    func probability(query: String, document: String) throws -> Float {
        let tokens = try tokens(query: query, document: document)
        guard let length = model.inputLengths.sorted().first(where: { $0 >= tokens.count }), let prompt else {
            throw CocoaError(.featureUnsupported)
        }
        let function = try function(forLength: length)
        let shape = [1, NSNumber(value: length)]
        let identifiers = try MLMultiArray(shape: shape, dataType: .int32)
        let last = try MLMultiArray(shape: shape, dataType: .float16)
        identifiers.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, _ in
            buffer.update(repeating: prompt.padding)
            for (index, token) in tokens.enumerated() { buffer[index] = token }
        }
        last.withUnsafeMutableBufferPointer(ofType: Float16.self) { buffer, _ in
            buffer.update(repeating: 0)
            buffer[tokens.count - 1] = 1
        }
        let output = try function.prediction(from: MLDictionaryFeatureProvider(dictionary: ["ids": identifiers, "last": last]))
        guard let score = output.featureValue(for: "score")?.multiArrayValue, score.count > 0 else { throw CocoaError(.featureUnsupported) }
        let logOdds = score[0].floatValue
        return 1 / (1 + exp(-logOdds))
    }

    /// The tokens of the prompt for one pair. The part between the prefix and the suffix is
    /// cut from its end so that the whole fits the longest input, as the publisher cuts it.
    func tokens(query: String, document: String) throws -> [Int32] {
        try load(functions: false)
        guard let tokenizer, let prompt, let longest = model.inputLengths.max() else { throw CocoaError(.featureUnsupported) }
        let body = tokenizer.encode(RerankerModel.body(query: query, document: document))
        return prompt.prefix + body.prefix(longest - prompt.prefix.count - prompt.suffix.count) + prompt.suffix
    }

    /// Loads the tokenizer and, unless asked not to, every function. Counts as a use.
    private func load(functions loadsFunctions: Bool = true) throws {
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        useCount += 1
        scheduleRelease(after: useCount)
        if tokenizer == nil {
            let tokenizer = try RerankerTokenizer(contentsOf: RerankerModel.tokenizerURL(in: directory))
            guard let padding = tokenizer.specialToken(RerankerModel.paddingToken) else { throw CocoaError(.fileReadCorruptFile) }
            prompt = (
                tokenizer.encode(RerankerModel.promptPrefix, specialTokens: true), tokenizer.encode(RerankerModel.promptSuffix, specialTokens: true),
                padding
            )
            self.tokenizer = tokenizer
        }
        guard loadsFunctions else { return }
        for length in model.inputLengths { _ = try function(forLength: length) }
    }

    /// The function for inputs of `length` tokens, loaded when it is not. This holds the
    /// actor while it loads, so that a second caller waits for the same load.
    private func function(forLength length: Int) throws -> MLModel {
        if let function = functions[length] { return function }
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        let configuration = MLModelConfiguration()
        // The Neural Engine and the processor: the GPU is not offered, as for the embedding
        // model (`Lessons.md`, "Tests and tools").
        configuration.computeUnits = .cpuAndNeuralEngine
        configuration.functionName = RerankerModel.functionName(forLength: length)
        let started = ContinuousClock.now
        let function = try MLModel(contentsOf: RerankerModel.compiledModelURL(in: directory), configuration: configuration)
        guard function.modelDescription.inputDescriptionsByName["ids"]?.multiArrayConstraint?.shape.last?.intValue == length,
              function.modelDescription.outputDescriptionsByName["score"] != nil
        else { throw CocoaError(.fileReadCorruptFile) }
        functions[length] = function
        logger.info("Loaded the reranking model for \(length) tokens in \(ContinuousClock.now - started)")
        return function
    }

    private func release() {
        functions = [:]
        tokenizer = nil
        prompt = nil
    }

    /// Releases the model unless it has been used again by the time the interval is over.
    private func scheduleRelease(after count: Int) {
        Task {
            try? await Task.sleep(for: Self.idleInterval)
            if useCount == count, tokenizer != nil {
                release()
                logger.info("Released the reranking model")
            }
        }
    }
}
