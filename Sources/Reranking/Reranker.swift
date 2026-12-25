import Foundation
import OSLog
import Synchronization

/// Judges search results with the reranking model: for each entry of text, the probability
/// that it answers the query, and from those the order a search's results end in
/// (`RerankedOrder`).
///
/// It works only while the model is installed and opened; otherwise `rerank(_:query:in:)`
/// gives `nil` and the first stage's order stands. The model's file holds one function for
/// each length of input (`RerankerModel.inputLengths`), and a pair runs on the function with
/// the shortest input that holds it, on the Neural Engine. The model runs through Core AI
/// (`RerankerRuntime`), whose functions share the weights in memory: the tokenizer and all
/// the functions take about 1.4 GB while loaded. The file is opened in the background as soon
/// as the model is set: the first opening on a Mac specializes the model for it, for minutes,
/// and no search waits for that. The functions are loaded when a search first needs them, and
/// released a minute after the last search that used them.
actor Reranker {
    private let model: RerankerModel
    private let runtime: any RerankerRuntime
    /// How long a search waits for the model's file to be opened before it keeps its own order.
    /// An opening that specializes the model goes on in the background.
    private let openingLimit: Duration
    private let idleInterval: Duration
    private var directory: URL?
    /// Counts the models set, so that an opening or a load of an earlier one changes nothing.
    private var generation = 0
    /// The opening of the model's file under way, which every search that needs it shares.
    private var opening: Task<any RerankerProgram, any Error>?
    /// When the opening under way began: one that has outlasted `openingLimit` is specializing
    /// the model, and a search does not wait for it at all.
    private var openingStarted: ContinuousClock.Instant?
    /// The model's file, opened.
    private var program: (any RerankerProgram)?
    /// The tokenizer and the functions, while loaded.
    private var loaded: Loaded?
    private var useCount = 0
    private let logger = Logger(subsystem: "Search", category: "Reranker")
    private static let signposter = OSSignposter(subsystem: "Search", category: .pointsOfInterest)

    /// What one search judges with, held by it to its end whatever happens to the model meanwhile.
    struct Loaded: Sendable {
        let tokenizer: RerankerTokenizer
        /// The prompt's tokens before and after a pair's, and the token that fills an input out.
        let prompt: (prefix: [Int32], suffix: [Int32], padding: Int32)
        /// By the length of their input.
        let functions: [Int: any RerankerFunction]
    }

    init(model: RerankerModel, runtime: any RerankerRuntime = CoreAIRerankerRuntime(), openingLimit: Duration = .seconds(10), idleInterval: Duration = .seconds(60)) {
        self.model = model
        self.runtime = runtime
        self.openingLimit = openingLimit
        self.idleInterval = idleInterval
    }

    /// Starts using the model installed in `directory`, or stops when it is `nil`. Its file is
    /// opened at once, in the background.
    func setModel(directory: URL?) {
        generation += 1
        opening?.cancel()
        opening = nil
        openingStarted = nil
        program = nil
        loaded = nil
        self.directory = directory
        if directory != nil { _ = startOpening() }
    }

    /// Whether the model's file is open, so that a search judges without waiting for it.
    var isOpen: Bool { program != nil }

    /// Waits for the opening under way, however it ends: after a download, the model is
    /// shown as being installed until then.
    func waitForOpening() async {
        _ = await opening?.result
    }

    /// The opening under way, or a new one. Its end is recorded for the model it was started for.
    private func startOpening() -> Task<any RerankerProgram, any Error>? {
        if let opening { return opening }
        guard let directory else { return nil }
        let runtime = runtime, url = RerankerModel.modelURL(in: directory), generation = generation
        let started = ContinuousClock.now
        let opening = Task(priority: .utility) { try await runtime.open(url) }
        self.opening = opening
        openingStarted = started
        Task { [weak self] in
            let result = await opening.result
            await self?.opened(result, generation: generation, after: ContinuousClock.now - started)
        }
        return opening
    }

    private func opened(_ result: Result<any RerankerProgram, any Error>, generation: Int, after duration: Duration) {
        guard generation == self.generation else { return }
        opening = nil
        openingStarted = nil
        switch result {
        case .success(let program):
            self.program = program
            useCount += 1
            scheduleRelease(after: useCount)
            logger.info("Opened the reranking model in \(duration)")
        case .failure(let error):
            // The next search that needs the model starts another opening.
            logger.error("Could not open the reranking model: \(error.localizedDescription)")
        }
    }

    /// Loads the tokenizer and every function, so that the search that follows does not
    /// wait for them; it takes about a second. Nothing while the file is being opened.
    func prepare() async {
        guard program != nil else { return }
        do {
            _ = try await load(waitingAtMost: nil)
        } catch {
            logger.error("Could not load the reranking model: \(error.localizedDescription)")
        }
    }

    /// The results of a search in the order the model gives them (`RerankedOrder`), or `nil`
    /// when the model is not installed, is not opened in time, or fails: the search then keeps
    /// its own order.
    /// - Throws: `CancellationError` when the task is cancelled, which a newer query does;
    ///   the model stops between two pairs. A library that cannot be read throws its error.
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
        var judged: [Document] = []
        for entry in entries {
            if let extra = crossEntriesByEntry[entry] {
                let parts = extra.compactMap { entryMap[$0] }
                if var first = parts.first {
                    first.passage = parts.compactMap(\.passage).joined(separator: "\n")
                    judged.append(Document(entry: entry, text: first.words, prefersCompact: true))
                }
            } else if let text = entryMap[entry]?.words {
                judged.append(Document(entry: entry, text: text, prefersCompact: false))
            }
        }
        try Task.checkCancellation()
        guard let probabilities = try await probabilities(of: judged, query: query) else { return nil }
        return RerankedOrder.order(results, probabilities: probabilities)
    }

    /// One text to judge: an entry's, or several entries' joined (`prefersCompact`).
    struct Document: Sendable {
        let entry: Int64
        let text: String
        let prefersCompact: Bool
    }

    /// The probability that each document answers `query`, or `nil` when the model is not
    /// installed, is not opened in time, or fails. A score that is not a number leaves its
    /// document unjudged.
    /// - Throws: `CancellationError` only.
    func probabilities(of documents: [Document], query: String) async throws -> [Int64: Float]? {
        do {
            guard let loaded = try await load(waitingAtMost: openingLimit) else { return nil }
            let overhead = loaded.tokenizer.encode(RerankerModel.body(query: query, document: "")).count
            var probabilities: [Int64: Float] = [:]
            // The model is kept for a minute from the end of the search, not from its start.
            defer {
                useCount += 1
                scheduleRelease(after: useCount)
            }
            for document in documents {
                try Task.checkCancellation()
                let probability = try await Self.probability(
                    query: query, document: document.text, preferCompact: document.prefersCompact, overhead: overhead, in: loaded
                )
                if probability.isFinite { probabilities[document.entry] = probability }
            }
            return probabilities
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            logger.error("The reranking model failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// The probability that `document` answers `query`, as the model's publisher scores it:
    /// the prompt cut at the model's longest input, and the model's log-odds of "yes"
    /// against "no" at its last token. Waits for the model's file however long it takes.
    func probability(query: String, document: String) async throws -> Float {
        guard let loaded = try await load(waitingAtMost: nil) else { throw CocoaError(.fileNoSuchFile) }
        return try await Self.probability(query: query, document: document, preferCompact: false, overhead: nil, in: loaded)
    }

    private static func probability(query: String, document: String, preferCompact: Bool, overhead: Int?, in loaded: Loaded) async throws -> Float {
        let tokens = try tokens(query: query, document: document, preferCompact: preferCompact, overhead: overhead, in: loaded)
        guard let length = loaded.functions.keys.sorted().first(where: { $0 >= tokens.count }), let function = loaded.functions[length] else {
            throw CocoaError(.featureUnsupported)
        }
        var identifiers = [Int32](repeating: loaded.prompt.padding, count: length)
        identifiers.replaceSubrange(0..<tokens.count, with: tokens)
        var last = [Float16](repeating: 0, count: length)
        last[tokens.count - 1] = 1
        let logOdds = try await function.logOdds(identifiers: identifiers, last: last)
        return 1 / (1 + exp(-logOdds))
    }

    /// The tokens of the prompt for one pair. Documents that fit the longest input are
    /// encoded whole; longer documents use a query-biased excerpt (`RerankedOrder.focusedDocument`)
    /// so query matches beyond the input limit are preserved, falling back to the start when
    /// no query word appears literally.
    func tokens(query: String, document: String) async throws -> [Int32] {
        guard let loaded = try await load(waitingAtMost: nil) else { throw CocoaError(.fileNoSuchFile) }
        return try Self.tokens(query: query, document: document, preferCompact: false, overhead: nil, in: loaded)
    }

    private static func tokens(query: String, document: String, preferCompact: Bool, overhead: Int?, in loaded: Loaded) throws -> [Int32] {
        let tokenizer = loaded.tokenizer, prompt = loaded.prompt
        let sortedLengths = loaded.functions.keys.sorted()
        guard let longest = sortedLengths.last else { throw CocoaError(.featureUnsupported) }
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

    /// The tokenizer and every function, loaded now if they are not; `nil` when the model is not
    /// installed, or its file is not opened within `limit`. Counts as a use. A release meanwhile
    /// does not take them from the search that loaded them.
    private func load(waitingAtMost limit: Duration?) async throws -> Loaded? {
        useCount += 1
        scheduleRelease(after: useCount)
        if let loaded { return loaded }
        guard let directory else { return nil }
        let generation = generation
        let program: any RerankerProgram
        if let opened = self.program {
            program = opened
        } else {
            // An opening that has already outlasted the limit is not waited for again.
            let remaining = limit.map { limit in openingStarted.map { limit - (ContinuousClock.now - $0) } ?? limit }
            if let remaining, remaining <= .zero { return nil }
            guard let opening = startOpening(), let opened = try await Self.value(of: opening, waitingAtMost: remaining) else { return nil }
            program = opened
        }
        let started = ContinuousClock.now
        let tokenizer = try RerankerTokenizer(contentsOf: RerankerModel.tokenizerURL(in: directory))
        guard let padding = tokenizer.specialToken(RerankerModel.paddingToken) else { throw CocoaError(.fileReadCorruptFile) }
        var functions: [Int: any RerankerFunction] = [:]
        for length in model.inputLengths { functions[length] = try program.function(forLength: length) }
        let loaded = Loaded(
            tokenizer: tokenizer,
            prompt: (tokenizer.encode(RerankerModel.promptPrefix, specialTokens: true), tokenizer.encode(RerankerModel.promptSuffix, specialTokens: true), padding),
            functions: functions
        )
        // Kept only for the model still set; a search that loaded them meanwhile keeps its own.
        if generation == self.generation, self.loaded == nil {
            self.program = program
            self.loaded = loaded
            logger.info("Loaded the reranking model in \(ContinuousClock.now - started)")
        }
        return self.loaded ?? loaded
    }

    /// The task's value, or `nil` when it has not ended within `limit`; the task goes on. A task
    /// group would wait for its child that awaits the task, so the two waits race on their own.
    private static func value<Value: Sendable>(of task: Task<Value, any Error>, waitingAtMost limit: Duration?) async throws -> Value? {
        guard let limit else { return try await task.value }
        let race = Race<Value?>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.start(continuation)
                Task { race.finish(await task.result.map { Optional($0) }) }
                Task {
                    try? await Task.sleep(for: limit)
                    race.finish(.success(nil))
                }
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    /// Lets the tokenizer, the functions and the opened file go; an opening under way goes on.
    private func release() {
        loaded = nil
        program = nil
    }

    /// Releases the model unless it has been used again by the time the interval is over.
    private func scheduleRelease(after count: Int) {
        Task {
            try? await Task.sleep(for: idleInterval)
            if useCount == count, loaded != nil || program != nil {
                release()
                logger.info("Released the reranking model")
            }
        }
    }
}

/// Resumes a continuation with the first of several results; the others are dropped.
private nonisolated final class Race<Value: Sendable>: Sendable {
    private let state = Mutex<(continuation: CheckedContinuation<Value, any Error>?, result: Result<Value, any Error>?)>((nil, nil))

    func start(_ continuation: CheckedContinuation<Value, any Error>) {
        let early = state.withLock { state -> Result<Value, any Error>? in
            if let result = state.result { return result }
            state.continuation = continuation
            return nil
        }
        if let early { continuation.resume(with: early) }
    }

    func finish(_ result: Result<Value, any Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<Value, any Error>? in
            if state.result != nil { return nil }
            state.result = result
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(with: result)
    }
}
