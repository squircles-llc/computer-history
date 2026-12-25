import CoreAI
import Foundation
import OSLog

/// Judges search results with the reranking model: for each entry of text, the probability
/// that it answers the query, and from those the order a search's results end in
/// (`RerankedOrder`).
///
/// It works only while the model is installed; without it `rerank(_:query:in:)` gives
/// `nil` and the first stage's order stands. The model's file holds one function for each
/// length of input (`RerankerModel.inputLengths`), and a pair runs on the function with the
/// shortest input that holds it, on the Neural Engine. The model runs through Core AI, whose
/// functions share the weights in memory too: the tokenizer and all the functions take about
/// 1.4 GB while loaded, about what one length takes alone. They are loaded when a search first
/// needs them, and released a minute after the last search that used them.
actor Reranker {
    private let model: RerankerModel
    private var directory: URL?
    private var tokenizer: RerankerTokenizer?
    /// The prompt's tokens before and after a pair's, and the token that fills an input out.
    private var prompt: (prefix: [Int32], suffix: [Int32], padding: Int32)?
    /// The opening of the model's file, specialized for this Mac, kept while loaded so that
    /// searches that start meanwhile wait for the same opening.
    private var opening: Task<AIModel, any Error>?
    /// The functions loaded, by the length of their input.
    private var functions: [Int: InferenceFunction] = [:]
    /// The first opening of a newly installed model, which specializes it for this Mac. It runs
    /// in the background as soon as the model is set; later openings take a moment.
    private var specialization: Task<Void, Never>?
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
        specialization = directory.map { directory in
            Task(priority: .utility) {
                let started = ContinuousClock.now
                do {
                    _ = try await AIModel(contentsOf: RerankerModel.modelURL(in: directory), options: Self.specializationOptions)
                    logger.info("Opened the reranking model in \(ContinuousClock.now - started)")
                } catch {
                    logger.error("Could not open the reranking model: \(error.localizedDescription)")
                }
                self.finishSpecialization(of: directory)
            }
        }
    }

    private func finishSpecialization(of directory: URL) {
        if self.directory == directory { specialization = nil }
    }

    /// The Neural Engine: the GPU is not offered, as for the embedding model (`Lessons.md`,
    /// "Tests and tools").
    private static var specializationOptions: SpecializationOptions { SpecializationOptions(preferredComputeUnitKind: .neuralEngine) }

    /// Whether the model is installed and ready to judge without a wait of minutes: false
    /// while a newly installed model is specialized for this Mac.
    var isReady: Bool { directory != nil && specialization == nil }

    /// Loads the tokenizer and every function, so that the search that follows does not
    /// wait for them; it takes about a second. Nothing while a newly installed model is
    /// specialized for this Mac (`isReady`).
    func prepare() async {
        guard isReady else { return }
        do {
            try await load()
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
        let entrySet = Set(entries)
        var crossEntriesByEntry: [Int64: [Int64]] = [:]
        for result in results.prefix(RerankedOrder.resultDepth) {
            for moment in [result] + result.others {
                if let entry = moment.entryID, entrySet.contains(entry), !moment.crossPassageEntryIDs.isEmpty, crossEntriesByEntry[entry] == nil {
                    crossEntriesByEntry[entry] = moment.crossPassageEntryIDs
                }
            }
        }
        var neededEntries = Set(entries)
        for extra in crossEntriesByEntry.values { neededEntries.formUnion(extra) }
        let documents = try await library.entryTexts(identifiers: Array(neededEntries))
        let entryMap = Dictionary(uniqueKeysWithValues: documents.map { ($0.id, $0) })
        var texts: [Int64: String] = [:]
        for entry in entries {
            if let extra = crossEntriesByEntry[entry] {
                let parts = extra.compactMap { entryMap[$0] }
                if var first = parts.first {
                    first.passage = parts.compactMap(\.passage).joined(separator: "\n")
                    texts[entry] = first.words
                }
            } else if let text = entryMap[entry]?.words {
                texts[entry] = text
            }
        }
        try Task.checkCancellation()
        do {
            try await load()
        } catch {
            logger.error("Could not load the reranking model: \(error.localizedDescription)")
            return nil
        }
        let overhead = tokenizer?.encode(RerankerModel.body(query: query, document: "")).count
        var probabilities: [Int64: Float] = [:]
        for entry in entries {
            guard let text = texts[entry] else { continue }
            try Task.checkCancellation()
            probabilities[entry] = try await probability(query: query, document: text, preferCompact: crossEntriesByEntry[entry] != nil, overhead: overhead)
        }
        return RerankedOrder.order(results, probabilities: probabilities)
    }

    /// The probability that `document` answers `query`, as the model's publisher scores it:
    /// the prompt cut at the model's longest input, and the model's log-odds of "yes"
    /// against "no" at its last token.
    func probability(query: String, document: String) async throws -> Float {
        try await load()
        return try await probability(query: query, document: document, preferCompact: false, overhead: nil)
    }

    private func probability(query: String, document: String, preferCompact: Bool, overhead: Int?) async throws -> Float {
        let tokens = try tokens(query: query, document: document, preferCompact: preferCompact, overhead: overhead)
        guard let length = model.inputLengths.sorted().first(where: { $0 >= tokens.count }), let prompt, let function = functions[length] else {
            throw CocoaError(.featureUnsupported)
        }
        var identifiers = [Int32](repeating: prompt.padding, count: length)
        identifiers.replaceSubrange(0..<tokens.count, with: tokens)
        var last = [Float16](repeating: 0, count: length)
        last[tokens.count - 1] = 1
        var output = try await function.run(inputs: [
            "ids": NDArray(scalars: identifiers, shape: [1, length]), "last": NDArray(scalars: last, shape: [1, length]),
        ])
        guard let score = output.remove("score")?.ndArray else { throw CocoaError(.featureUnsupported) }
        // One number, which is always laid out contiguously.
        let logOdds = switch score.scalarType {
        case .float16: Float(score.view(as: Float16.self).contiguousElements![0])
        case .float32: score.view(as: Float.self).contiguousElements![0]
        default: throw CocoaError(.featureUnsupported)
        }
        return 1 / (1 + exp(-logOdds))
    }

    /// The tokens of the prompt for one pair. Documents that fit the longest input are
    /// encoded whole; longer documents use a query-biased excerpt (`RerankedOrder.focusedDocument`)
    /// so query matches beyond the input limit are preserved, falling back to the start when
    /// no query word appears literally.
    func tokens(query: String, document: String) throws -> [Int32] {
        try tokens(query: query, document: document, preferCompact: false, overhead: nil)
    }

    private func tokens(query: String, document: String, preferCompact: Bool, overhead: Int?) throws -> [Int32] {
        try loadTokenizer()
        let sortedLengths = model.inputLengths.sorted()
        guard let tokenizer, let prompt, let longest = sortedLengths.last else { throw CocoaError(.featureUnsupported) }
        let promptCount = prompt.prefix.count + prompt.suffix.count
        let maxBudget = longest - promptCount
        let compactLength = sortedLengths.count >= 2 ? sortedLengths[sortedLengths.count - 2] : longest
        let triggerBudget = preferCompact ? (compactLength - promptCount) : maxBudget
        let bodyText = RerankerModel.body(query: query, document: document)
        let full = tokenizer.encode(bodyText, limit: triggerBudget)
        if full.count <= triggerBudget {
            return prompt.prefix + full + prompt.suffix
        }
        let queryOverhead = overhead ?? tokenizer.encode(RerankerModel.body(query: query, document: "")).count
        let docBudget = max(0, maxBudget - queryOverhead)
        let contextDocBudget = max(0, compactLength - promptCount - queryOverhead - 4)
        if let focused = RerankedOrder.focusedDocument(
            document, for: query, budget: docBudget, contextBudget: contextDocBudget, measure: { tokenizer.encode($0).count }
        ) {
            let body = tokenizer.encode(RerankerModel.body(query: query, document: focused), limit: maxBudget)
            return prompt.prefix + body.prefix(maxBudget) + prompt.suffix
        }
        let fallback = triggerBudget < maxBudget ? tokenizer.encode(bodyText, limit: maxBudget) : full
        return prompt.prefix + fallback.prefix(maxBudget) + prompt.suffix
    }

    /// Loads the tokenizer and every function. Counts as a use.
    private func load() async throws {
        try loadTokenizer()
        guard functions.count < model.inputLengths.count else { return }
        // A newly installed model is opened once, by its specialization.
        await specialization?.value
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        let started = ContinuousClock.now
        let opening = opening ?? Task {
            try await AIModel(contentsOf: RerankerModel.modelURL(in: directory), options: Self.specializationOptions)
        }
        self.opening = opening
        let file: AIModel
        do {
            file = try await opening.value
        } catch {
            if self.opening == opening { self.opening = nil }
            throw error
        }
        // The model was changed or released meanwhile, or a search that waited too has loaded the functions.
        guard self.opening == opening, functions.count < model.inputLengths.count else { return }
        for length in model.inputLengths where functions[length] == nil {
            guard let function = try file.loadFunction(named: RerankerModel.functionName(forLength: length)) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            functions[length] = function
        }
        logger.info("Loaded the reranking model in \(ContinuousClock.now - started)")
    }

    /// Loads the tokenizer and the prompt's tokens. Counts as a use.
    private func loadTokenizer() throws {
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        useCount += 1
        scheduleRelease(after: useCount)
        guard tokenizer == nil else { return }
        let tokenizer = try RerankerTokenizer(contentsOf: RerankerModel.tokenizerURL(in: directory))
        guard let padding = tokenizer.specialToken(RerankerModel.paddingToken) else { throw CocoaError(.fileReadCorruptFile) }
        prompt = (
            tokenizer.encode(RerankerModel.promptPrefix, specialTokens: true), tokenizer.encode(RerankerModel.promptSuffix, specialTokens: true),
            padding
        )
        self.tokenizer = tokenizer
    }

    private func release() {
        functions = [:]
        opening = nil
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
