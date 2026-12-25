import CWordIndex
import Foundation
import OSLog

/// The words of the library's entries, indexed so that the entries that best match a
/// query's words are found without reading every entry that holds one of them. The words
/// of an entry are those of its apps' names, its document's title, address and file and its passage
/// (`EntryText.words`).
///
/// The index is a folder beside the database, written by a search engine library
/// (`Packages/WordIndex/` in the repository). It holds no text and is made from the entries: the
/// database stays the only record. Before each answer the index is brought up to date with
/// the entries, and a folder that is damaged is removed and the index made again. Any other
/// failure leaves the folder as it was last committed. While many entries are
/// being added, as when the index is made again, answers do not wait: they come from the
/// entries added so far, and `progress` says how far that is.
///
/// Every call into the engine runs on `engineThread`. The engine waits on threads of its
/// own, which run at the default quality of service; calls made from a task would be raised
/// to the priority of a search that awaits them and wait on those threads from above.
actor WordIndex {
    /// The engine reported a failure.
    nonisolated struct Failure: Error {}
    /// The files hold what no index of entries does.
    nonisolated struct Damaged: Error {}
    /// Another process has the index open.
    nonisolated struct InUse: Error {}
    /// The index is as it should be, and a file that it no longer names could not be removed.
    /// It may hold words of deleted entries.
    nonisolated struct FilesLeft: Error {}
    /// The index was given up after a failure while the work was under way.
    nonisolated struct GivenUp: Error {}

    /// An open index: the engine's writer, with all that is true only as long as it is the
    /// one in use. Giving it up ends everything in it together, and the next one starts with
    /// nothing. The actor alone uses its state, and `engineThread` alone its pointer.
    private nonisolated final class Engine: @unchecked Sendable {
        /// `nil` once the index is closed.
        private var pointer: OpaquePointer?
        /// `nil` until the index was compared with the library once.
        var marks: Marks?
        /// The newest window span whose app's name every entry in the index holds, when the
        /// entry's document was shown in it; `nil` until it is read from the files.
        var windowMark: Int64?
        /// Which segments the next round of merges writes again, because they may hold words of
        /// entries that were removed.
        var rewrites = WordIndexRewrites.none

        /// Has the next round of merges write at least these segments again.
        func ask(for rewrites: WordIndexRewrites) {
            if rewrites.rawValue > self.rewrites.rawValue { self.rewrites = rewrites }
        }
        /// The merges under way, from before the first is started until none writes in the
        /// folder any more.
        var merging: Task<Void, any Error>?

        init(_ pointer: OpaquePointer) { self.pointer = pointer }

        func use<T: Sendable>(_ body: @escaping @Sendable (OpaquePointer) throws -> T) async throws -> T {
            try await WordIndex.engineThread.run {
                guard let pointer = self.pointer else { throw GivenUp() }
                return try body(pointer)
            }
        }

        /// Holds each merge as it begins to write, or lets it go on (`word_index_hold_merges`).
        func holdMerges(_ holds: Bool) {
            if let pointer { word_index_hold_merges(pointer, holds) }
        }

        /// Waits until a merge is held, on a thread of its own; says whether one is.
        func waitForHeldMerge() async throws -> Bool {
            try await WordIndex.mergeThread.run { self.pointer.map { word_index_wait_for_held_merge($0, 5) } ?? false }
        }

        /// Closes the index after the uses handed over before. What is queued and not
        /// committed is lost. No merge may be under way.
        func close() {
            WordIndex.engineThread.submit {
                if let pointer = self.pointer { word_index_close(pointer) }
                self.pointer = nil
            }
        }
    }

    /// The thread that every call into the engine runs on, at the quality of service of the
    /// engine's own threads.
    static let engineThread = EngineThread(name: "Word index", qualityOfService: .default)
    /// The thread that waits for the engine's merges, so that searches go on meanwhile.
    private static let mergeThread = EngineThread(name: "Word index merges", qualityOfService: .default)

    /// A merge the engine works on. It is finished once.
    private nonisolated struct Merge: @unchecked Sendable {
        let pointer: OpaquePointer
    }

    /// What an index holds of the library, to tell when the library has moved on.
    nonisolated struct Marks: Sendable, Equatable {
        /// The highest identifier an entry has had.
        var lastIdentifier: Int64
        /// How many times entries were deleted.
        var removalCount: Int
    }

    /// How far a long addition of entries has come.
    nonisolated struct Progress: Sendable, Equatable {
        var addedCount: Int
        var totalCount: Int
    }

    /// A lexical match returned by the word index, with its BM25 score and matched-IDF coverage.
    nonisolated struct ScoredEntry: Sendable, Equatable {
        let id: Int64
        let score: Float
        let coverage: Float
    }

    /// The outcome of a scored search in the word index.
    nonisolated struct SearchOutcome: Sendable, Equatable {
        let entries: [ScoredEntry]
        let rule: WordIndexRule
        /// The leading entries that match by one edit.
        let promotedCount: Int
        /// Whether every returned entry holds every required word of the query.
        var matchedAll: Bool { !entries.isEmpty && (rule == .every || rule == .forgiving) }
        /// How many required words the query parsed into.
        let requiredTermCount: Int
        /// Top entries matching the rarest required word when `requiredTermCount >= 2`.
        let rarestTermSeeds: [Int64]

        /// The two groups have independent BM25 scores. Keep their order when
        /// readings are scored together, preserving score ratios within each.
        var rankedEntries: [(id: Int64, score: Double, coverage: Double)] {
            var scale = 1.0
            if promotedCount > 0, promotedCount < entries.count {
                let firstPartial = entries[promotedCount].score
                let lastEdit = entries[promotedCount - 1].score
                if firstPartial >= lastEdit, firstPartial > 0 {
                    scale = Double(lastEdit.nextDown) / Double(firstPartial)
                }
            }
            return entries.enumerated().map { index, entry in
                (entry.id, Double(entry.score) * (index < promotedCount ? 1 : scale), Double(entry.coverage))
            }
        }
    }

    /// How many entries are read from the library at a time.
    private static let batchSize = 1_000
    /// How many entries are added between commits while many are added, so that an
    /// interrupted build does not start over.
    private static let commitInterval = 20_000
    /// How long a merge that failed, as on a full disk, waits before it is tried again,
    /// unless a deletion asks for it.
    private static let mergePause: Duration = .seconds(600)
    /// How long closing waits for a merge under way, which cannot be broken off. It is less
    /// than the app has to quit in.
    private static let closingLimit: Duration = .seconds(5)

    private let directory: URL
    /// The index in use, and the only one whose state counts.
    private var engine: Engine?
    private var opening: Task<Engine, any Error>?
    private var update: Task<Engine, any Error>?
    /// Set after a merge failed. It holds for the next engine too.
    private var mergesAgainAt: ContinuousClock.Instant?
    /// The closing of an index that was given up: the folder is free after it.
    private var release: Task<Void, Never>?
    /// Set while more entries are being added than an answer should wait for.
    private(set) var progress: Progress?
    private let logger = Logger(subsystem: "Library", category: "WordIndex")
    /// Set by `close`: the index is not opened again.
    private var isClosed = false

    /// Awaited inside each merge, for a test to do work beside it: the engine's merge is held
    /// as it begins to write meanwhile. Given whether it was.
    private let duringMerge: (@Sendable (_ isHeld: Bool) async -> Void)?

    init(directory: URL, duringMerge: (@Sendable (_ isHeld: Bool) async -> Void)? = nil) {
        self.directory = directory
        self.duringMerge = duringMerge
    }

    // A merge under way holds the actor, so none is when it goes.
    isolated deinit {
        engine?.close()
    }

    /// Closes the index now rather than when it is released, so that its folder can be
    /// opened again at once. What asks the index after finds it given up. A merge under way
    /// is waited for up to a limit; when it takes longer, the folder stays in use until the
    /// merge has ended, or until the app has, and the next opening removes what it left.
    func close() async {
        isClosed = true
        update?.cancel()
        // An index being opened is closed once it is open.
        if engine == nil, let opening { engine = try? await opening.value }
        if let engine { giveUp(engine) }
        guard let release else { return }
        let (ends, end) = AsyncStream.makeStream(of: Void.self)
        let released = Task {
            await release.value
            end.finish()
        }
        let limit = Task {
            try await Task.sleep(for: Self.closingLimit)
            end.finish()
        }
        for await _ in ends {}
        released.cancel()
        limit.cancel()
    }

    /// Gives an index up with all that is in it: what it has queued and not committed, its
    /// marks and, once they have ended, its merges. The folder stays as it was last
    /// committed, unless it is damaged; the next use opens it again and compares all of it
    /// with the library.
    private func giveUp(_ engine: Engine, removingFolder isDamaged: Bool = false) {
        guard engine === self.engine else { return }
        self.engine = nil
        let merging = engine.merging
        release = Task {
            _ = await merging?.result
            engine.close()
            // After the closing: the engine's thread runs one call at a time.
            try? await Self.engineThread.run { [directory] in
                if isDamaged { try? FileManager.default.removeItem(at: directory) }
            }
        }
        if isDamaged { logger.error("The word index is damaged and will be made again") }
    }

    /// Gives an index up after what changes it has failed, whatever the reason: the engine
    /// may hold entries that were queued, or name segments otherwise than its files do, and
    /// neither may come into a later commit. The folder goes only when it is damaged.
    private func giveUp(_ engine: Engine, after error: any Error) async {
        giveUp(engine, removingFolder: await isDamaged(engine, after: error))
    }

    /// After an error, whether the files are the cause.
    private func isDamaged(_ engine: Engine, after error: any Error) async -> Bool {
        switch error {
        case is Damaged: true
        case is Failure: (try? await engine.use { word_index_is_damaged($0) }) ?? false
        default: false
        }
    }

    /// The identifier of an entry as the library has it. The engine's have one bit more.
    private static func entryID(_ identifier: UInt64) throws -> Int64 {
        guard let entryID = Int64(exactly: identifier) else { throw Damaged() }
        return entryID
    }

    /// Check a set of candidate spellings in one turn of the engine. A word
    /// shared by several candidates needs only one lookup for each use.
    func withDictionary<T: Sendable>(
        among entries: IdentifierSet?, in library: Library,
        _ body: @escaping @Sendable (_ holds: ([String]) throws -> Bool) throws -> T
    ) async throws -> T {
        let engine = try await engineToAnswer(from: library)
        let allowed = entries?.words
        return try await read(engine, among: entries, in: library) { index in
            var finished: [String: Bool] = [:]
            var prefixes: [String: Bool] = [:]
            return try body { terms in
                for (position, term) in terms.enumerated() {
                    let prefix = position == terms.count - 1
                    if let held = prefix ? prefixes[term] : finished[term] {
                        if !held { return false }
                        continue
                    }
                    let word = Array(term.utf8)
                    let answer = Self.withOptionalWords(allowed) { bits, count in
                        word_index_contains(index, word, word.count, prefix, bits, count)
                    }
                    guard answer >= 0 else { throw Failure() }
                    if prefix { prefixes[term] = answer != 0 } else { finished[term] = answer != 0 }
                    if answer == 0 { return false }
                }
                return !terms.isEmpty
            }
        }
    }

    /// When no entry holds every word, matches one edit short lead the partial
    /// matches. Each group comes by BM25 and then by recency. The last word stands
    /// for every word that begins with it, so results appear while it is typed.
    /// - Parameters:
    ///   - among: When given, only these entries are ranked, and the entries that
    ///     hold any word are given only when none of these holds every word.
    ///   - weights: When given, a word is weighed by these entries alone, their lengths as the
    ///     index stores them (exact up to 40 tokens in a field), so that no other entry
    ///     changes a score.
    ///   - recency: When given, it says which of two entries of equal scores is the newer.
    func entries(
        rankedBy terms: [String], limit: Int, among: IdentifierSet? = nil, weights: IdentifierSet? = nil, recency: Recency? = nil, in library: Library
    ) async throws -> [Int64] {
        let engine = try await engineToAnswer(from: library)
        let words = Array(terms.joined(separator: " ").utf8)
        guard among?.isEmpty != true else { return [] }
        let allowed = among?.words, weighing = weights?.words
        return try await read(engine, among: weights ?? among, in: library) { index in
            let recent = recency?.values ?? []
            var found = [UInt64](repeating: 0, count: limit)
            let count = Self.withOptionalWords(allowed) { allowed, allowedCount in
                Self.withOptionalWords(weighing) { weighing, weighingCount in
                    word_index_search(index, words, words.count, true, allowed, allowedCount, weighing, weighingCount, recent, recent.count, &found, limit)
                }
            }
            guard count >= 0 else { throw Failure() }
            return try found.prefix(Int(count)).map(Self.entryID)
        }
    }

    /// Like `entries(rankedBy:...)`, also returning each entry's BM25 score, matched-IDF
    /// coverage, the matching rule, the required word count, and (when
    /// `seedLimit > 0` and there are at least two required words) the top entries matching the
    /// rarest required word.
    func entriesScored(
        rankedBy terms: [String], limit: Int, seedLimit: Int = 0,
        among: IdentifierSet? = nil, weights: IdentifierSet? = nil, recency: Recency? = nil, in library: Library
    ) async throws -> SearchOutcome {
        let engine = try await engineToAnswer(from: library)
        guard limit > 0, among?.isEmpty != true else {
            return SearchOutcome(entries: [], rule: .every, promotedCount: 0, requiredTermCount: 0, rarestTermSeeds: [])
        }
        let words = Array(terms.joined(separator: " ").utf8)
        let allowed = among?.words, weighing = weights?.words
        return try await read(engine, among: weights ?? among, in: library) { index in
            let recent = recency?.values ?? []
            var found = [UInt64](repeating: 0, count: limit)
            var scores = [Float](repeating: 0, count: limit)
            var coverages = [Float](repeating: 0, count: limit)
            var seeds = [UInt64](repeating: 0, count: max(0, seedLimit))
            var rule = WordIndexRule.every
            var promotedCount = 0
            var requiredTermCount: Int64 = 0
            var seedCount: Int64 = 0
            let count: Int64 = Self.withOptionalWords(allowed) { allowed, allowedCount in
                Self.withOptionalWords(weighing) { weighing, weighingCount in
                    seeds.withUnsafeMutableBufferPointer { buffer in
                        word_index_search_scored(
                            index, words, words.count, true, allowed, allowedCount, weighing, weighingCount, recent, recent.count,
                            &found, &scores, &coverages, &rule, &promotedCount, &requiredTermCount, limit,
                            buffer.baseAddress, buffer.count, &seedCount
                        )
                    }
                }
            }
            guard count >= 0, seedCount >= 0 else { throw Failure() }
            let entries = try (0..<Int(count)).map { slot in
                ScoredEntry(id: try Self.entryID(found[slot]), score: scores[slot], coverage: coverages[slot])
            }
            let rarestSeeds = try seeds.prefix(Int(seedCount)).map(Self.entryID)
            return SearchOutcome(
                entries: entries, rule: rule, promotedCount: promotedCount, requiredTermCount: Int(requiredTermCount), rarestTermSeeds: rarestSeeds
            )
        }
    }

    /// Computes row-major per-required-term BM25 scores (`entryIDs.count * termCount`) and
    /// optional-form scores (`entryIDs.count`) for the entries `entryIDs`.
    func termScores(
        for terms: [String], requiredTermCount: Int, among entryIDs: [Int64], weights: IdentifierSet? = nil, in library: Library
    ) async throws -> (terms: [Float], other: [Float], termCount: Int) {
        guard !entryIDs.isEmpty, requiredTermCount > 0 else { return ([], [], 0) }
        let engine = try await engineToAnswer(from: library)
        let words = Array(terms.joined(separator: " ").utf8)
        let among = entryIDs.map(UInt64.init)
        let weighing = weights?.words
        return try await read(engine, among: weights ?? IdentifierSet(entryIDs), in: library) { index in
            var termScores = [Float](repeating: 0, count: among.count * requiredTermCount)
            var otherScores = [Float](repeating: 0, count: among.count)
            let count = Self.withOptionalWords(weighing) { weighing, weighingCount in
                word_index_term_scores(index, words, words.count, true, among, among.count, weighing, weighingCount, &termScores, requiredTermCount, &otherScores)
            }
            guard count >= 0, Int(count) <= requiredTermCount else { throw Failure() }
            return (termScores, otherScores, Int(count))
        }
    }

    /// The words of a set as a pointer for the engine, null when there is no set.
    private nonisolated static func withOptionalWords<Result>(_ words: [UInt64]?, _ body: (UnsafePointer<UInt64>?, Int) -> Result) -> Result {
        guard let words else { return body(nil, 0) }
        return words.withUnsafeBufferPointer { body($0.baseAddress, $0.count) }
    }

    /// Each matching entry and the word to mark by an edit, or zero for an ordinary
    /// match. The word number is the engine's, since a single name can give many words.
    func entries(
        holding term: String, asPrefix: Bool, among entryIDs: [Int64], rule: WordIndexRule = .automatic, in library: Library
    ) async throws -> [Int64: Int] {
        guard !entryIDs.isEmpty else { return [:] }
        let engine = try await engineToAnswer(from: library)
        let word = Array(term.utf8)
        let among = entryIDs.map(UInt64.init)
        return try await read(engine, among: IdentifierSet(entryIDs), in: library) { index in
            var found = [WordIndexHit](repeating: WordIndexHit(), count: among.count)
            let count = word_index_holding(index, word, word.count, asPrefix, among, among.count, rule, &found)
            guard count >= 0 else { throw Failure() }
            return try Dictionary(found.prefix(Int(count)).map { (try Self.entryID($0.identifier), $0.edit) }, uniquingKeysWith: min)
        }
    }

    /// Which of the lines hold any of the words, by the rules of a search: as numbers into `lines`.
    nonisolated static func lines(holdingAnyOf terms: [String], among lines: [String], rule: WordIndexRule = .automatic, edit: Int = 0) -> [Int] {
        guard !terms.isEmpty, !lines.isEmpty else { return [] }
        let words = Array(terms.joined(separator: " ").utf8)
        let text = Array(lines.joined(separator: "\n").utf8)
        var found = [UInt32](repeating: 0, count: lines.count)
        let count = word_index_lines(words, words.count, true, text, text.count, rule, edit, &found, found.count)
        return count > 0 ? found.prefix(Int(count)).map(Int.init) : []
    }

    /// The words of a text as the index splits them, in lower case and folded to ASCII, each
    /// once, in the order they first appear, as numbers (a hash of each word): what two texts
    /// have in common, by the index's rules, without making a string of each word.
    nonisolated static func words(of text: String) -> [UInt64] {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return [] }
        var capacity = bytes.count / 2 + 1
        while true {
            var written = [UInt64](repeating: 0, count: capacity)
            let count = word_index_words(bytes, bytes.count, &written, capacity)
            guard count >= 0 else { return [] }
            if Int(count) <= capacity { return Array(written.prefix(Int(count))) }
            capacity = Int(count)
        }
    }

    /// Makes the index hold the library's entries as they are now.
    func bringUpToDate(with library: Library) async throws {
        _ = try await engineUpToDate(with: library)
    }

    /// The index, holding the library's entries as they are now. Calls are served one after
    /// another, so that no entry is added twice.
    private func engineUpToDate(with library: Library) async throws -> Engine {
        let previous = update
        let task = Task {
            _ = await previous?.result
            do {
                return try await self.catchUp(with: library)
            } catch {
                // Most who ask for this go on without it.
                if !(error is GivenUp) { self.logger.error("The word index could not be brought up to date: \(String(describing: error))") }
                throw error
            }
        }
        update = task
        return try await task.value
    }

    /// Makes the index hold the library's entries as they are now, and takes the words that
    /// only deleted entries held out of its files. Done when recordings were deleted: an
    /// entry removed is at once left out of every answer, but its words stay in the files
    /// until the part of the index that holds them is written again, which takes seconds for
    /// a large one. Searches go on meanwhile.
    /// - Parameter rewrites: After a deletion of old recordings only the old parts, so that
    ///   words of such recordings can stay in the files for about a week.
    func removeDeletedWords(with library: Library, rewriting rewrites: WordIndexRewrites) async throws {
        let engine = try await engineUpToDate(with: library)
        engine.ask(for: rewrites)
        try await merge(engine).value
    }

    /// Merges the parts of an index, one merge at a time, until it needs no more, and then
    /// removes the files that were replaced. A call while merges are under way joins them;
    /// they look at `rewrites` again at their end.
    private func merge(_ engine: Engine) -> Task<Void, any Error> {
        if let merging = engine.merging { return merging }
        let task = Task {
            defer { engine.merging = nil }
            do {
                repeat {
                    let rewrites = engine.rewrites
                    engine.rewrites = .none
                    var hasMerged = false
                    while try await mergeNext(in: engine, rewrites: rewrites) { hasMerged = true }
                    guard rewrites != .none || hasMerged else { continue }
                    // No merge is under way here, and the engine's thread runs one call at a
                    // time, so no search has the old files open.
                    try await change(engine) { index in
                        let outcome = word_index_remove_replaced_files(index)
                        guard outcome >= 0 else { throw Failure() }
                        guard outcome == 0 else { throw FilesLeft() }
                    }
                } while engine.rewrites != .none
                mergesAgainAt = nil
            } catch let error as FilesLeft {
                // The index goes on to answer. The files are tried again after the next merge or
                // deletion, and when the index is next opened.
                logger.error("A file that the word index replaced could not be removed")
                throw error
            } catch {
                // The files say what is left to do, to the next index opened on them. Nobody may
                // wait for these merges.
                if !(error is GivenUp) { logger.error("The word index could not be merged: \(String(describing: error))") }
                if error is Failure { mergesAgainAt = .now + Self.mergePause }
                await giveUp(engine, after: error)
                throw error
            }
        }
        engine.merging = task
        return task
    }

    /// Merges without anyone waiting for it, unless a merge failed a short time ago.
    private func mergeInBackground(_ engine: Engine) {
        if let mergesAgainAt, ContinuousClock.now < mergesAgainAt { return }
        _ = merge(engine)
    }

    /// Does the next merge the index needs, and says whether there was one. A merge that was
    /// started is always waited for, also when the index was given up meanwhile.
    private func mergeNext(in engine: Engine, rewrites: WordIndexRewrites) async throws -> Bool {
        guard engine === self.engine else { throw GivenUp() }
        let holds = duringMerge != nil
        guard let merge = try await engine.use({ index in
            if holds { word_index_hold_merges(index, true) }
            var merge: OpaquePointer?
            guard word_index_next_merge(index, rewrites, &merge) == 0 else { throw Failure() }
            return merge.map(Merge.init)
        }) else { return false }
        if let duringMerge {
            let isHeld = try await engine.waitForHeldMerge()
            await duringMerge(isHeld)
            engine.holdMerges(false)
        }
        let end = try await Self.mergeThread.run { word_index_finish_merge(merge.pointer) }
        // After an obsolete merge the segments are looked at again.
        guard end != .failed else { throw Failure() }
        return true
    }

    /// The index to answer from: brought up to date, unless a long addition is under way.
    private func engineToAnswer(from library: Library) async throws -> Engine {
        if progress != nil, let engine { return engine }
        return try await engineUpToDate(with: library)
    }

    /// Reads the whole library, whoever's search asks for the index.
    private func catchUp(with library: Library) async throws -> Engine {
        guard Library.hiddenApps == nil else { return try await Library.$hiddenApps.withValue(nil) { try await catchUp(with: library) } }
        // Read before the entries, so that a window recorded meanwhile is looked at next time.
        let newestWindow = try await library.newestSpan()
        let current = try await library.entryMarks()
        // An entry holds the names of the apps whose windows showed its document. When some of
        // those windows go, the entries of the document are given again with the names left.
        let changed = try await library.entriesOfDocumentsWithChangedApplications(upTo: current.lastIdentifier)
        if changed == nil, let engine, engine.marks == current, let mark = engine.windowMark {
            // Most new spans are not windows, and few windows show a document in a new app:
            // the mark then moves with the next commit, which nothing else needs now.
            if mark < newestWindow, try await library.entriesOfDocumentsShownInAnotherApplication(windowsAfter: mark, through: newestWindow).isEmpty {
                try await engine.use { word_index_set_mark($0, newestWindow) }
                engine.windowMark = newestWindow
            }
            if engine.windowMark == newestWindow {
                if engine.rewrites != .none { mergeInBackground(engine) }
                return engine
            }
        }
        defer { progress = nil }
        let engine = try await open()
        do {
            if engine.windowMark == nil {
                let mark = try await engine.use { word_index_mark($0) }
                // An index with no mark holds no entry yet, or was being made from nothing: every
                // entry it is given from now on is read with the apps' names as they are now.
                if mark < 0 { try await engine.use { word_index_set_mark($0, newestWindow) } }
                engine.windowMark = mark < 0 ? newestWindow : mark
            }
            var lastIdentifier = current.lastIdentifier
            if let marks = engine.marks, marks.removalCount == current.removalCount {
                // Identifiers only rise, so what is new is what lies above the last one held.
                var added = 0
                var last = marks.lastIdentifier
                while true {
                    let entries = try await library.entryTexts(after: last, upTo: current.lastIdentifier, limit: Self.batchSize)
                    if entries.count == Self.batchSize, progress == nil {
                        progress = Progress(addedCount: added, totalCount: added + (try await library.entryCount(after: last)))
                    }
                    guard let highest = try await add(entries, to: engine, countingFrom: &added) else { break }
                    last = highest
                }
                lastIdentifier = max(lastIdentifier, last)
            } else {
                lastIdentifier = max(lastIdentifier, try await reconcile(engine, with: library, upTo: current.lastIdentifier))
            }
            try await addApplications(shownAfter: engine.windowMark ?? newestWindow, through: newestWindow, to: engine, from: library)
            if let changed { try await addAgain(changed.entries, to: engine, from: library) }
            try await change(engine) { index in
                guard word_index_commit(index) == 0 else { throw Failure() }
            }
            if let changed { try await library.finishedApplicationChanges(through: changed.through) }
            // The app may have stopped after recordings were deleted and before their words
            // were out of the files. The files say so themselves, by the entries marked as
            // removed, so they are looked at once each time the index is opened. They do not say
            // which deletion it was, so only the old parts are written again.
            if engine.marks == nil { engine.ask(for: .old) }
            engine.marks = Marks(lastIdentifier: lastIdentifier, removalCount: current.removalCount)
            mergeInBackground(engine)
            return engine
        } catch {
            await giveUp(engine, after: error)
            throw error
        }
    }

    /// Compares the identifiers in the index with the library's, removes what the library
    /// no longer has and adds what the index lacks. An entry that the index holds more than
    /// once is removed and added again. Returns the highest identifier seen.
    private func reconcile(_ engine: Engine, with library: Library, upTo newest: Int64) async throws -> Int64 {
        let indexed = try await identifiers(in: engine).sorted()
        var place = 0
        var extra: [UInt64] = []
        var missing: [Int64] = []
        var last: Int64 = 0
        while true {
            let identifiers = try await library.entryIdentifiers(after: last, upTo: newest, limit: Self.batchSize * 50)
            guard let highest = identifiers.last else { break }
            for identifier in identifiers {
                while place < indexed.count, indexed[place] < identifier {
                    extra.append(UInt64(indexed[place]))
                    place += 1
                }
                let first = place
                while place < indexed.count, indexed[place] == identifier { place += 1 }
                if place > first + 1 { extra.append(UInt64(identifier)) }
                if place != first + 1 { missing.append(identifier) }
            }
            last = highest
        }
        extra += indexed[place...].map(UInt64.init)
        if !extra.isEmpty {
            try await change(engine) { [extra] index in
                guard word_index_remove(index, extra, extra.count) == 0 else { throw Failure() }
            }
        }
        var added = 0
        if missing.count > Self.batchSize { progress = Progress(addedCount: 0, totalCount: missing.count) }
        for start in stride(from: 0, to: missing.count, by: Self.batchSize) {
            let entries = try await library.entryTexts(identifiers: Array(missing[start..<min(start + Self.batchSize, missing.count)]))
            _ = try await add(entries, to: engine, countingFrom: &added)
        }
        if !extra.isEmpty || !missing.isEmpty {
            logger.info("Reconciled the word index: \(missing.count) entries added, \(extra.count) removed")
        }
        return last
    }

    /// Writes again the entries of each document that a window of another app showed after
    /// `mark`: an entry holds the names of the apps that had shown its document when it was
    /// added. The new mark is committed with them, so an app that stops between the two finds
    /// the windows still to be looked at.
    private func addApplications(shownAfter mark: Int64, through newest: Int64, to engine: Engine, from library: Library) async throws {
        guard newest > mark else { return }
        try await addAgain(try await library.entriesOfDocumentsShownInAnotherApplication(windowsAfter: mark, through: newest), to: engine, from: library)
        try await engine.use { word_index_set_mark($0, newest) }
        engine.windowMark = newest
    }

    /// Removes entries and adds those the library still has, with their words as they are now.
    private func addAgain(_ stale: [Int64], to engine: Engine, from library: Library) async throws {
        guard !stale.isEmpty else { return }
        let identifiers = stale.map(UInt64.init)
        try await change(engine) { index in
            guard word_index_remove(index, identifiers, identifiers.count) == 0 else { throw Failure() }
        }
        var added = 0
        for start in stride(from: 0, to: stale.count, by: Self.batchSize) {
            let entries = try await library.entryTexts(identifiers: Array(stale[start..<min(start + Self.batchSize, stale.count)]))
            _ = try await add(entries, to: engine, countingFrom: &added)
        }
    }

    /// The index compares bytes. The comparisons in `ExcludedApps` also accept
    /// canonically equivalent spellings.
    private nonisolated static func applications(_ identifiers: Set<String>) -> [UInt8] {
        Array(identifiers.map(\.precomposedStringWithCanonicalMapping).joined(separator: "\0").utf8)
    }

    /// Adds entries and returns the identifier of the last, or `nil` when there are none.
    private func add(_ entries: [EntryText], to engine: Engine, countingFrom added: inout Int) async throws -> Int64? {
        guard let last = entries.last?.id else { return nil }
        let texts = entries.map { (id: UInt64($0.id), text: Array($0.words.utf8), apps: Self.applications($0.applicationIDs)) }
        let first = added
        try await change(engine) { index in
            for (offset, entry) in texts.enumerated() {
                guard word_index_add(index, entry.id, entry.text, entry.text.count, entry.apps, entry.apps.count) == 0 else { throw Failure() }
                if (first + offset + 1).isMultiple(of: Self.commitInterval) {
                    guard word_index_commit(index) == 0 else { throw Failure() }
                }
            }
        }
        // A long addition commits as it goes, and its segments are merged meanwhile.
        if first / Self.commitInterval != (first + entries.count) / Self.commitInterval { mergeInBackground(engine) }
        added += entries.count
        progress?.addedCount = added
        return last
    }

    private func identifiers(in engine: Engine) async throws -> [Int64] {
        try await engine.use { index in
            let count = word_index_count(index)
            guard count >= 0 else { throw Failure() }
            var found = [UInt64](repeating: 0, count: Int(count))
            guard word_index_identifiers(index, &found, found.count) == count else { throw Failure() }
            return try found.map(Self.entryID)
        }
    }

    private func open() async throws -> Engine {
        // An index that was given up has the folder until it is closed. Another may have been
        // opened and given up during the wait.
        while let release {
            await release.value
            if self.release == release { self.release = nil }
        }
        guard !isClosed else { throw GivenUp() }
        if let engine { return engine }
        // Opening waits on the engine's thread, and the index may be opened only once.
        if let opening { return try await opening.value }
        let task = Task { try await Self.open(at: directory, logger: logger) }
        opening = task
        defer { opening = nil }
        let opened = try await task.value
        // Closed meanwhile: `close` closes what was opened.
        guard !isClosed else { throw GivenUp() }
        engine = opened
        return opened
    }

    private static func open(at directory: URL, logger: Logger) async throws -> Engine {
        let path = directory.path(percentEncoded: false)
        let open: @Sendable () -> (engine: Engine?, outcome: WordIndexOpening) = {
            var outcome = WordIndexOpening.failed
            let opened = word_index_open(path, &outcome).map(Engine.init)
            return (opened, outcome)
        }
        var opened = try await engineThread.run(open)
        if opened.outcome == .unreadable {
            // Another design, or damage: the index is made again from the entries.
            logger.notice("The word index could not be read and is made again")
            try? FileManager.default.removeItem(at: directory)
            opened = try await engineThread.run(open)
        }
        // The index of a library that another process has open is that process's to keep.
        if opened.outcome == .inUse { throw InUse() }
        guard let engine = opened.engine else { throw Failure() }
        if opened.outcome == .doneWithFilesLeft { logger.error("A file that the word index does not name could not be removed") }
        return engine
    }

    /// Runs what changes an index. When the index was given up meanwhile, what was done in it
    /// is of no account, and this fails although the engine did not.
    private func change(_ engine: Engine, _ use: @escaping @Sendable (OpaquePointer) throws -> Void) async throws {
        guard engine === self.engine else { throw GivenUp() }
        try await engine.use(use)
        guard engine === self.engine else { throw GivenUp() }
    }

    /// The index keeps every app's name. Read shared entries again under the
    /// agent's permissions, also when checking a spelling or a single frame.
    private func sharedEntries(
        _ engine: Engine, apps: [UInt8], among: [UInt64], in library: Library
    ) async throws -> (generation: Int64, entries: [EntryText]) {
        let (generation, ids) = try await engine.use { index in
            var bits = [UInt64](repeating: 0, count: among.count)
            let generation = word_index_shared(index, apps, apps.count, among, &bits, among.count)
            guard generation >= 0 else { throw Failure() }
            return (generation, IdentifierSet(words: bits).identifiers)
        }
        var entries: [EntryText] = []
        for start in stride(from: 0, to: ids.count, by: Self.batchSize) {
            try Task.checkCancellation()
            entries += try await library.entryTexts(identifiers: Array(ids[start..<min(start + Self.batchSize, ids.count)]))
        }
        guard entries.count == ids.count else { throw Library.PermittedTextChanged() }
        return (generation, entries)
    }

    /// A commit while the library is read can add another app's name. In that
    /// case start again, before giving anything to the caller.
    private func read<T: Sendable>(
        _ engine: Engine, among entries: @autoclosure () -> IdentifierSet?, in library: Library,
        _ use: @escaping @Sendable (OpaquePointer) throws -> T
    ) async throws -> T {
        do {
            let apps = Self.applications(Library.hiddenApps?.identifiers ?? [])
            for _ in 0..<5 {
                let shared: (generation: Int64, entries: [EntryText])?
                if apps.isEmpty {
                    shared = nil
                } else {
                    guard let among = entries()?.words else { throw Library.PermittedTextChanged() }
                    shared = try await sharedEntries(engine, apps: apps, among: among, in: library)
                }
                let answer: T? = try await engine.use { index in
                    if let shared, word_index_generation(index) != shared.generation { return nil }
                    var texts: [UInt8] = []
                    let replacements = (shared?.entries ?? []).map { entry in
                        let start = texts.count
                        texts.append(contentsOf: entry.words.utf8)
                        return WordIndexEntry(identifier: UInt64(entry.id), length: texts.count - start)
                    }
                    guard let read = word_index_read(index, replacements, replacements.count, texts, texts.count) else { throw Failure() }
                    defer { word_index_end_read(read) }
                    return .some(try use(read))
                }
                if let answer { return answer }
            }
            throw Library.PermittedTextChanged()
        } catch {
            if await isDamaged(engine, after: error) { giveUp(engine, removingFolder: true) }
            throw error
        }
    }
}
