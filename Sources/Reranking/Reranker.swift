import Foundation
import OSLog
import Synchronization

/// Judges search results with the reranking model: for each entry of text, the probability
/// that it answers the query, and from those the order a search's results end in
/// (`RerankedOrder`).
///
/// It works only while the model is installed and specialized for this Mac; otherwise
/// `rerank(_:query:in:)` gives `nil` and the first stage's order stands. The model's file holds
/// one function for each length of input (`RerankerModel.inputLengths`), and a pair runs on the
/// function with the shortest input that holds it, on the Neural Engine. The model runs through
/// Core AI (`RerankerRuntime`), whose functions share the weights in memory: the tokenizer and
/// all the functions take about 1.4 GB while loaded. Core AI specializes a model for the Mac
/// once, for minutes, and keeps the result: that runs in the background as soon as the model is
/// set, and no search waits for it. The functions are loaded from what Core AI kept when
/// search opens (`hold()`) or a search first needs them, kept while search is open, and
/// released a minute after the last search that used them once it is not.
/// Searches judge one at a time, so that two never hold the Neural Engine's memory twice.
actor Reranker {
    private let model: RerankerModel
    private let runtime: any RerankerRuntime
    /// How long the model stays loaded after the last search that used it.
    static let idleInterval: Duration = .seconds(60)
    /// The time, and a wait until a time, which tests set.
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (ContinuousClock.Instant) async throws -> Void
    private var directory: URL?
    /// Counts the models set, so that the end of an earlier model's specialization changes nothing.
    private var generation = 0
    /// The specialization under way, in the background.
    private var specialization: Task<Void, Never>?
    /// When a specialization may be tried again after one failed: later after each failure.
    private var retry: (after: ContinuousClock.Instant, failures: Int)?
    /// The tokenizer and the functions, while loaded.
    private var loaded: Loaded?
    private var useCount = 0
    /// Whether search is open: the model is not released while it is.
    private var isHeld = false
    /// The searches judging now: the model is not released under them.
    private var judging = 0
    /// The end of the last search's turn to judge.
    private var lastTurn: Task<Void, Never>?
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

    init(
        model: RerankerModel, runtime: any RerankerRuntime = CoreAIRerankerRuntime(),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { try await Task.sleep(until: $0, clock: .continuous) }
    ) {
        self.model = model
        self.runtime = runtime
        self.now = now
        self.sleep = sleep
    }

    /// Starts using the model installed in `directory`, or stops when it is `nil`. When it is
    /// not yet specialized for this Mac, that starts at once, in the background.
    func setModel(directory: URL?) {
        generation += 1
        specialization?.cancel()
        specialization = nil
        retry = nil
        loaded = nil
        self.directory = directory
        if directory != nil, (try? specialized()) == nil { startSpecialization() }
    }

    /// Lets Core AI forget what it specialized from the model in `directory`; before the
    /// model's files are deleted, as Core AI's cache finds its entries by them.
    nonisolated func forgetSpecialized(in directory: URL) {
        do { try runtime.forget(RerankerModel.modelURL(in: directory)) } catch {
            Logger(subsystem: "Search", category: "Reranker").error("Could not remove the specialized reranking model: \(error.localizedDescription)")
        }
    }

    /// Whether the model is being specialized for this Mac, in the background.
    var isSpecializing: Bool { specialization != nil }

    /// The model as Core AI kept it for this Mac, or `nil`.
    private func specialized() throws -> (any RerankerProgram)? {
        guard let directory else { return nil }
        return try runtime.specialized(RerankerModel.modelURL(in: directory))
    }

    private func startSpecialization() {
        guard specialization == nil, let directory else { return }
        if let retry, now() < retry.after { return }
        let runtime = runtime, url = RerankerModel.modelURL(in: directory), generation = generation
        let started = now()
        specialization = Task(priority: .utility) { [weak self, now] in
            let result = await Result { try await runtime.specialize(url) }
            await self?.specialized(result, generation: generation, after: now() - started)
        }
    }

    private func specialized(_ result: Result<any RerankerProgram, any Error>, generation: Int, after duration: Duration) {
        guard generation == self.generation else { return }
        specialization = nil
        switch result {
        case .success:
            // Core AI may not have kept it, as when the disk is nearly full.
            if (try? specialized()) != nil {
                retry = nil
                logger.info("Specialized the reranking model in \(duration)")
            } else {
                failed(because: "Core AI did not keep it")
            }
        case .failure(let error):
            failed(because: error.localizedDescription)
        }
    }

    /// Specializing is tried again by a later search: after a minute, then twice as long each
    /// time, up to a day.
    private func failed(because reason: String) {
        let failures = (retry?.failures ?? 0) + 1
        let wait = min(Duration.seconds(60 * (1 << min(failures - 1, 11))), .seconds(86_400))
        retry = (now() + wait, failures)
        logger.error("Could not specialize the reranking model: \(reason)")
    }

    /// Waits for the specialization under way, however it ends.
    func waitForSpecialization() async {
        await specialization?.value
    }

    /// Loads the tokenizer and every function, so that the search that follows does not
    /// wait for them (about two seconds from what Core AI kept), and keeps them until
    /// `letGo()`, however long no search comes.
    func hold() async {
        isHeld = true
        do {
            _ = try await load()
        } catch {
            logger.error("Could not load the reranking model: \(error.localizedDescription)")
        }
    }

    /// Lets the model go a minute after the last search that used it.
    func letGo() {
        guard isHeld else { return }
        isHeld = false
        useCount += 1
        scheduleRelease(after: useCount)
    }

    /// The results of a search in the order the model gives them (`RerankedOrder`), or `nil`
    /// when the model is not installed, not yet specialized for this Mac, or fails: the search
    /// then keeps its own order.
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
    /// installed, not yet specialized, or fails, or when no document got a score that is a
    /// number (such a score leaves its document unjudged). Searches take turns.
    /// - Throws: `CancellationError` only, when this search is cancelled.
    func probabilities(of documents: [Document], query: String) async throws -> [Int64: Float]? {
        guard directory != nil else { return nil }
        // A turn ends when this search ends, cancelled or not, and the next waits for it.
        let previous = lastTurn
        let (ended, end) = AsyncStream<Void>.makeStream()
        lastTurn = Task {
            await previous?.value
            for await _ in ended {}
        }
        defer { end.finish() }
        if let previous { try await Self.wait(for: previous) }
        do {
            guard let loaded = try await load() else { return nil }
            try Task.checkCancellation()
            let overhead = loaded.tokenizer.encode(RerankerModel.body(query: query, document: "")).count
            var probabilities: [Int64: Float] = [:]
            // The model is kept for a minute from the end of the search, not from its start.
            judging += 1
            defer {
                judging -= 1
                useCount += 1
                scheduleRelease(after: useCount)
            }
            for document in documents {
                try Task.checkCancellation()
                let probability = try await Self.probability(
                    query: query, document: document.text, preferCompact: document.prefersCompact, overhead: overhead, in: loaded
                )
                if let probability { probabilities[document.entry] = probability }
            }
            try Task.checkCancellation()
            return probabilities.isEmpty && !documents.isEmpty ? nil : probabilities
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // Loaded again by the next search, not held broken.
            loaded = nil
            logger.error("The reranking model failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Waits for `task`, or throws `CancellationError` as soon as this task is cancelled.
    private static func wait(for task: Task<Void, Never>) async throws {
        let race = Race<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.start(continuation)
                Task {
                    await task.value
                    race.finish(.success(()))
                }
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    /// The probability that `document` answers `query`, as the model's publisher scores it:
    /// the prompt cut at the model's longest input, and the model's log-odds of "yes"
    /// against "no" at its last token. Waits for the model's specialization however long it takes.
    func probability(query: String, document: String) async throws -> Float {
        guard let loaded = try await loadWaitingForSpecialization() else { throw CocoaError(.fileNoSuchFile) }
        guard let probability = try await Self.probability(query: query, document: document, preferCompact: false, overhead: nil, in: loaded) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return probability
    }

    private static func probability(query: String, document: String, preferCompact: Bool, overhead: Int?, in loaded: Loaded) async throws -> Float? {
        let tokens = try tokens(query: query, document: document, preferCompact: preferCompact, overhead: overhead, in: loaded)
        guard let length = loaded.functions.keys.sorted().first(where: { $0 >= tokens.count }), let function = loaded.functions[length] else {
            throw CocoaError(.featureUnsupported)
        }
        var identifiers = [Int32](repeating: loaded.prompt.padding, count: length)
        identifiers.replaceSubrange(0..<tokens.count, with: tokens)
        var last = [Float16](repeating: 0, count: length)
        last[tokens.count - 1] = 1
        let logOdds = try await function.logOdds(identifiers: identifiers, last: last)
        // A score that is not a finite number leaves the document unjudged.
        guard logOdds.isFinite else { return nil }
        return 1 / (1 + exp(-logOdds))
    }

    /// The tokens of the prompt for one pair. Documents that fit the longest input are
    /// encoded whole; longer documents use a query-biased excerpt (`RerankedOrder.focusedDocument`)
    /// so query matches beyond the input limit are preserved, falling back to the start when
    /// no query word appears literally.
    func tokens(query: String, document: String) async throws -> [Int32] {
        guard let loaded = try await loadWaitingForSpecialization() else { throw CocoaError(.fileNoSuchFile) }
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

    /// The tokenizer and every function, loaded now if they are not, from what Core AI kept for
    /// this Mac; `nil` when the model is not installed or not yet specialized, which then starts
    /// in the background unless it runs or failed lately. Counts as a use. A release meanwhile
    /// does not take them from the search that loaded them.
    private func load() async throws -> Loaded? {
        useCount += 1
        scheduleRelease(after: useCount)
        if let loaded { return loaded }
        guard let directory, specialization == nil else { return nil }
        let started = now()
        let tokenizer = try RerankerTokenizer(contentsOf: RerankerModel.tokenizerURL(in: directory))
        guard let padding = tokenizer.specialToken(RerankerModel.paddingToken) else { throw CocoaError(.fileReadCorruptFile) }
        var functions: [Int: any RerankerFunction] = [:]
        do {
            // Missing when Core AI has not specialized the model yet or has purged it.
            guard let program = try specialized() else {
                startSpecialization()
                return nil
            }
            for length in model.inputLengths {
                try Task.checkCancellation()
                functions[length] = try program.function(forLength: length)
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // What Core AI kept is damaged: it is specialized again, under the same waits.
            forgetSpecialized(in: directory)
            failed(because: "what was specialized could not be loaded: \(error.localizedDescription)")
            return nil
        }
        let loaded = Loaded(
            tokenizer: tokenizer,
            prompt: (tokenizer.encode(RerankerModel.promptPrefix, specialTokens: true), tokenizer.encode(RerankerModel.promptSuffix, specialTokens: true), padding),
            functions: functions
        )
        self.loaded = loaded
        logger.info("Loaded the reranking model in \(self.now() - started)")
        return loaded
    }

    /// Like `load()`, after the specialization under way or one started now, however long it takes.
    private func loadWaitingForSpecialization() async throws -> Loaded? {
        if let loaded = try await load() { return loaded }
        await specialization?.value
        return try await load()
    }

    /// Lets the tokenizer and the functions go.
    private func release() {
        loaded = nil
    }

    /// Releases the model unless it has been used again by the time the interval is over,
    /// counted from now.
    private func scheduleRelease(after count: Int) {
        let deadline = now() + Self.idleInterval
        Task {
            try? await sleep(deadline)
            if useCount == count, judging == 0, !isHeld, loaded != nil {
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
