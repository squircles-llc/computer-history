import CWordIndex
import Foundation
import OSLog

/// The words of the library's passages, indexed so that the passages that best match a
/// query's words are found without reading every passage that holds one of them.
///
/// The index is a folder beside the database, written by a search engine library
/// (`WordIndex/` in the repository). It holds no text and is made from the passages: the
/// database stays the only record. Before each answer the index is brought up to date with
/// the passages, and a folder that cannot be read, or an engine that reports a failure, is
/// answered by removing the folder and making the index again. While many passages are
/// being added, as when the index is made again, answers do not wait: they come from the
/// passages added so far, and `progress` says how far that is.
actor WordIndex {
    /// The engine reported a failure. The index is made again at its next use.
    nonisolated struct Failure: Error {}
    /// Another process has the index open.
    nonisolated struct InUse: Error {}

    /// What an index holds of the library, to tell when the library has moved on.
    nonisolated struct Marks: Sendable, Equatable {
        /// The highest identifier a passage has had.
        var lastIdentifier: Int64
        /// How many times passages were deleted.
        var removalCount: Int
    }

    /// How far a long addition of passages has come.
    nonisolated struct Progress: Sendable, Equatable {
        var addedCount: Int
        var totalCount: Int
    }

    /// How many passages are read from the library at a time.
    private static let batchSize = 1_000
    /// How many passages are added between commits while many are added, so that an
    /// interrupted build does not start over.
    private static let commitInterval = 20_000

    private let directory: URL
    private var handle: OpaquePointer?
    /// `nil` until the index was compared with the library once.
    private var marks: Marks?
    private var update: Task<Void, any Error>?
    /// Set while more passages are being added than an answer should wait for.
    private(set) var progress: Progress?
    private let logger = Logger(subsystem: "Library", category: "WordIndex")

    init(directory: URL) {
        self.directory = directory
    }

    isolated deinit {
        if let handle { word_index_close(handle) }
    }

    /// The passages that hold any of the words, best first by BM25: a rare word counts for
    /// more than a common one, a word counts for more the more often a passage holds it,
    /// and a short passage for more than a long one. The last word stands for every word
    /// that begins with it, so results appear while it is typed.
    func passages(rankedBy terms: [String], limit: Int, in library: Library) async throws -> [Int64] {
        try await prepareToAnswer(from: library)
        return try guarding {
            let words = Array(terms.joined(separator: " ").utf8)
            var found = [UInt64](repeating: 0, count: limit)
            let count = word_index_search(try open(), words, words.count, true, &found, limit)
            guard count >= 0 else { throw Failure() }
            return found.prefix(Int(count)).map(Int64.init)
        }
    }

    /// Which of the passages hold a word.
    func passages(holding term: String, asPrefix: Bool, among passageIDs: [Int64], in library: Library) async throws -> Set<Int64> {
        guard !passageIDs.isEmpty else { return [] }
        try await prepareToAnswer(from: library)
        return try guarding {
            let word = Array(term.utf8)
            let among = passageIDs.map(UInt64.init)
            var found = [UInt64](repeating: 0, count: among.count)
            let count = word_index_holding(try open(), word, word.count, asPrefix, among, among.count, &found)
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

    /// Makes the index hold the library's passages as they are now. Calls are served one
    /// after another, so that no passage is added twice.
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
        let current = try await library.passageMarks()
        guard current != marks else { return }
        defer { progress = nil }
        do {
            let handle = try open()
            var lastIdentifier = current.lastIdentifier
            if let marks, marks.removalCount == current.removalCount {
                // Identifiers only rise, so what is new is what lies above the last one held.
                var added = 0
                var last = marks.lastIdentifier
                while true {
                    let passages = try await library.passages(after: last, limit: Self.batchSize)
                    if passages.count == Self.batchSize, progress == nil {
                        progress = Progress(addedCount: added, totalCount: added + (try await library.passageCount(after: last)))
                    }
                    guard let highest = try add(passages, to: handle, countingFrom: &added) else { break }
                    last = highest
                }
                lastIdentifier = max(lastIdentifier, last)
            } else {
                lastIdentifier = max(lastIdentifier, try await reconcile(handle, with: library))
            }
            guard word_index_commit(handle) == 0 else { throw Failure() }
            marks = Marks(lastIdentifier: lastIdentifier, removalCount: current.removalCount)
        } catch let failure as Failure {
            discard()
            throw failure
        }
    }

    /// Compares the identifiers in the index with the library's, removes what the library
    /// no longer has and adds what the index lacks. Returns the highest identifier seen.
    private func reconcile(_ handle: OpaquePointer, with library: Library) async throws -> Int64 {
        let indexed = try identifiers(in: handle).sorted()
        var place = 0
        var extra: [UInt64] = []
        var missing: [Int64] = []
        var last: Int64 = 0
        while true {
            let identifiers = try await library.passageIdentifiers(after: last, limit: Self.batchSize * 50)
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
            guard word_index_remove(handle, extra, extra.count) == 0 else { throw Failure() }
        }
        var added = 0
        if missing.count > Self.batchSize { progress = Progress(addedCount: 0, totalCount: missing.count) }
        for start in stride(from: 0, to: missing.count, by: Self.batchSize) {
            let passages = try await library.passages(identifiers: Array(missing[start..<min(start + Self.batchSize, missing.count)]))
            _ = try add(passages, to: handle, countingFrom: &added)
        }
        if !extra.isEmpty || !missing.isEmpty {
            logger.info("Reconciled the word index: \(missing.count) passages added, \(extra.count) removed")
        }
        return last
    }

    /// Adds passages and returns the identifier of the last, or `nil` when there are none.
    private func add(_ passages: [(id: Int64, text: String)], to handle: OpaquePointer, countingFrom added: inout Int) throws -> Int64? {
        for passage in passages {
            let text = Array(passage.text.utf8)
            guard word_index_add(handle, UInt64(passage.id), text, text.count) == 0 else { throw Failure() }
            added += 1
            progress?.addedCount = added
            if added.isMultiple(of: Self.commitInterval) {
                guard word_index_commit(handle) == 0 else { throw Failure() }
            }
        }
        return passages.last?.id
    }

    private func identifiers(in handle: OpaquePointer) throws -> [Int64] {
        let count = word_index_count(handle)
        guard count >= 0 else { throw Failure() }
        var found = [UInt64](repeating: 0, count: Int(count))
        guard word_index_identifiers(handle, &found, found.count) == count else { throw Failure() }
        return found.map(Int64.init)
    }

    private func open() throws -> OpaquePointer {
        if let handle { return handle }
        let path = directory.path(percentEncoded: false)
        var isInUse = false
        if let opened = word_index_open(path, &isInUse) {
            handle = opened
            return opened
        }
        // The index of a library that another process has open is that process's to keep.
        guard !isInUse else { throw InUse() }
        // Another design, or damage: the index is made again from the passages.
        logger.notice("The word index could not be opened and is made again")
        try? FileManager.default.removeItem(at: directory)
        guard let made = word_index_open(path, &isInUse) else { throw Failure() }
        handle = made
        return made
    }

    /// Runs a use of the engine; when it fails, the index is given up so that the next use
    /// makes it again.
    private func guarding<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let failure as Failure {
            discard()
            throw failure
        }
    }

    private func discard() {
        logger.error("The word index failed and will be made again")
        if let handle { word_index_close(handle) }
        handle = nil
        marks = nil
        try? FileManager.default.removeItem(at: directory)
    }
}
