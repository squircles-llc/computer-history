import CWordIndex
import Foundation
import OSLog

/// The words of the library's entries, indexed so that the entries that best match a
/// query's words are found without reading every entry that holds one of them. The words
/// of an entry are those of its document's title, address and file and of its passage
/// (`EntryText.words`).
///
/// The index is a folder beside the database, written by a search engine library
/// (`Packages/WordIndex/` in the repository). It holds no text and is made from the entries: the
/// database stays the only record. Before each answer the index is brought up to date with
/// the entries, and a folder that cannot be read, or an engine that reports a failure, is
/// answered by removing the folder and making the index again. While many entries are
/// being added, as when the index is made again, answers do not wait: they come from the
/// entries added so far, and `progress` says how far that is.
///
/// Every call into the engine runs on `engineThread`. The engine waits on threads of its
/// own, which run at the default quality of service; calls made from a task would be raised
/// to the priority of a search that awaits them and wait on those threads from above.
actor WordIndex {
    /// The engine reported a failure. The index is made again at its next use.
    nonisolated struct Failure: Error {}
    /// Another process has the index open.
    nonisolated struct InUse: Error {}
    /// The index was given up after a failure while the work was under way.
    nonisolated struct GivenUp: Error {}

    /// An open index. The engine may be used from any thread.
    private nonisolated struct Engine: @unchecked Sendable {
        let pointer: OpaquePointer
    }

    /// The thread that every call into the engine runs on, at the quality of service of the
    /// engine's own threads.
    private static let engineThread = EngineThread(name: "Word index", qualityOfService: .default)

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

    /// How many entries are read from the library at a time.
    private static let batchSize = 1_000
    /// How many entries are added between commits while many are added, so that an
    /// interrupted build does not start over.
    private static let commitInterval = 20_000

    private let directory: URL
    private var engine: Engine?
    private var opening: Task<Engine, any Error>?
    /// `nil` until the index was compared with the library once.
    private var marks: Marks?
    private var update: Task<Void, any Error>?
    /// Set while more entries are being added than an answer should wait for.
    private(set) var progress: Progress?
    private let logger = Logger(subsystem: "Library", category: "WordIndex")
    /// Set by `close`: the index is not opened again.
    private var isClosed = false

    init(directory: URL) {
        self.directory = directory
    }

    isolated deinit {
        if let engine { Self.engineThread.submit { word_index_close(engine.pointer) } }
    }

    /// Closes the index now rather than when it is released, so that its folder can be
    /// opened again at once. What asks the index after finds it given up.
    func close() async {
        isClosed = true
        update?.cancel()
        // An index being opened is closed once it is open.
        var engine = self.engine
        if engine == nil, let opening { engine = try? await opening.value }
        self.engine = nil
        // After any use under way: the engine's thread runs one call at a time.
        if let engine { _ = try? await Self.engineThread.run { word_index_close(engine.pointer) } }
    }

    /// The entries that hold every one of the words, best first by BM25: a rare word counts
    /// for more than a common one, a word counts for more the more often an entry holds it,
    /// and a short entry for more than a long one; among equal scores the newer entry
    /// comes first. When no entry holds every word, the entries that hold any of them, in
    /// the same order (a conjunctive query with a disjunctive fallback). The last word
    /// stands for every word that begins with it, so results appear while it is typed.
    /// - Parameter among: When given, only these entries are ranked, and the entries that
    ///   hold any word are given only when none of these holds every word.
    func entries(rankedBy terms: [String], limit: Int, among: IdentifierSet? = nil, in library: Library) async throws -> [Int64] {
        try await prepareToAnswer(from: library)
        let words = Array(terms.joined(separator: " ").utf8)
        guard among?.isEmpty != true else { return [] }
        let allowed = among?.words
        return try await guarding { index in
            var found = [UInt64](repeating: 0, count: limit)
            let count = allowed.map { allowed in
                word_index_search(index, words, words.count, true, allowed, allowed.count, &found, limit)
            } ?? word_index_search(index, words, words.count, true, nil, 0, &found, limit)
            guard count >= 0 else { throw Failure() }
            return found.prefix(Int(count)).map(Int64.init)
        }
    }

    /// Which of the entries hold a word.
    func entries(holding term: String, asPrefix: Bool, among entryIDs: [Int64], in library: Library) async throws -> Set<Int64> {
        guard !entryIDs.isEmpty else { return [] }
        try await prepareToAnswer(from: library)
        let word = Array(term.utf8)
        let among = entryIDs.map(UInt64.init)
        return try await guarding { index in
            var found = [UInt64](repeating: 0, count: among.count)
            let count = word_index_holding(index, word, word.count, asPrefix, among, among.count, &found)
            guard count >= 0 else { throw Failure() }
            return Set(found.prefix(Int(count)).map(Int64.init))
        }
    }

    /// Which of the lines hold any of the words, by the rules of a search: as numbers into `lines`.
    nonisolated static func lines(holdingAnyOf terms: [String], among lines: [String]) -> [Int] {
        let words = Array(terms.joined(separator: " ").utf8)
        let text = Array(lines.joined(separator: "\n").utf8)
        var found = [UInt32](repeating: 0, count: lines.count)
        let count = word_index_lines(words, words.count, true, text, text.count, &found, found.count)
        return count > 0 ? found.prefix(Int(count)).map(Int.init) : []
    }

    /// Makes the index hold the library's entries as they are now. Calls are served one
    /// after another, so that no entry is added twice.
    func bringUpToDate(with library: Library) async throws {
        let previous = update
        let task = Task {
            _ = await previous?.result
            try await self.catchUp(with: library)
        }
        update = task
        try await task.value
    }

    /// Brings the index up to date before an answer, unless a long addition is under way.
    private func prepareToAnswer(from library: Library) async throws {
        if progress == nil { try await bringUpToDate(with: library) }
    }

    private func catchUp(with library: Library) async throws {
        let current = try await library.entryMarks()
        guard current != marks else { return }
        defer { progress = nil }
        do {
            let engine = try await open()
            var lastIdentifier = current.lastIdentifier
            if let marks, marks.removalCount == current.removalCount {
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
            try await run(on: engine) { index in
                guard word_index_commit(index) == 0 else { throw Failure() }
            }
            marks = Marks(lastIdentifier: lastIdentifier, removalCount: current.removalCount)
        } catch let failure as Failure {
            await discard()
            throw failure
        }
    }

    /// Compares the identifiers in the index with the library's, removes what the library
    /// no longer has and adds what the index lacks. Returns the highest identifier seen.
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
                if place < indexed.count, indexed[place] == identifier {
                    place += 1
                } else {
                    missing.append(identifier)
                }
            }
            last = highest
        }
        extra += indexed[place...].map(UInt64.init)
        if !extra.isEmpty {
            try await run(on: engine) { [extra] index in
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

    /// Adds entries and returns the identifier of the last, or `nil` when there are none.
    private func add(_ entries: [EntryText], to engine: Engine, countingFrom added: inout Int) async throws -> Int64? {
        guard let last = entries.last?.id else { return nil }
        let texts = entries.map { (id: UInt64($0.id), text: Array($0.words.utf8)) }
        let first = added
        try await run(on: engine) { index in
            for (offset, entry) in texts.enumerated() {
                guard word_index_add(index, entry.id, entry.text, entry.text.count) == 0 else { throw Failure() }
                if (first + offset + 1).isMultiple(of: Self.commitInterval) {
                    guard word_index_commit(index) == 0 else { throw Failure() }
                }
            }
        }
        added += entries.count
        progress?.addedCount = added
        return last
    }

    private func identifiers(in engine: Engine) async throws -> [Int64] {
        try await run(on: engine) { index in
            let count = word_index_count(index)
            guard count >= 0 else { throw Failure() }
            var found = [UInt64](repeating: 0, count: Int(count))
            guard word_index_identifiers(index, &found, found.count) == count else { throw Failure() }
            return found.map(Int64.init)
        }
    }

    private func open() async throws -> Engine {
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
        let (opened, isInUse) = try await engineThread.run {
            var isInUse = false
            let opened = word_index_open(path, &isInUse).map(Engine.init)
            return (opened, isInUse)
        }
        if let opened { return opened }
        // The index of a library that another process has open is that process's to keep.
        guard !isInUse else { throw InUse() }
        // Another design, or damage: the index is made again from the entries.
        logger.notice("The word index could not be opened and is made again")
        try? FileManager.default.removeItem(at: directory)
        let made = try await engineThread.run {
            var isInUse = false
            return word_index_open(path, &isInUse).map(Engine.init)
        }
        guard let made else { throw Failure() }
        return made
    }

    /// Runs a use of the engine on its thread. An engine that was given up in the meantime
    /// is closed, or is about to be, and is not used.
    private func run<T: Sendable>(on engine: Engine, _ use: @escaping @Sendable (OpaquePointer) throws -> T) async throws -> T {
        guard engine.pointer == self.engine?.pointer else { throw GivenUp() }
        return try await Self.engineThread.run { try use(engine.pointer) }
    }

    /// Runs a use of the engine; when it fails, the index is given up so that the next use
    /// makes it again.
    private func guarding<T: Sendable>(_ use: @escaping @Sendable (OpaquePointer) throws -> T) async throws -> T {
        do {
            return try await run(on: try await open(), use)
        } catch let failure as Failure {
            await discard()
            throw failure
        }
    }

    private func discard() async {
        logger.error("The word index failed and will be made again")
        if let engine {
            self.engine = nil
            _ = try? await Self.engineThread.run { word_index_close(engine.pointer) }
        }
        marks = nil
        try? FileManager.default.removeItem(at: directory)
    }
}
