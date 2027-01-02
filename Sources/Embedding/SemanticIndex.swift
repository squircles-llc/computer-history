import Foundation
import OSLog
import Synchronization

/// Finds recorded text by meaning: keeps a vector for every entry (a passage of recorded
/// text in the document it was read in, or a document's description by itself) and
/// compares a query's vector with them. The model reads an entry as its documented prompt
/// for a text to be found: the document's title in the place of the title, and the passage
/// as the text (`EntryText.content`).
///
/// It works only while the embedding model is installed. Without it nothing is indexed and
/// `related(to:limit:among:)` finds nothing, which leaves search matching words alone.
///
/// The vectors are in a `VectorStore`, in a folder named by their provenance: the files
/// and the code that made them.
/// The store is their only record; the library says which entries there are. An entry
/// without a vector gets one, and a vector without an entry goes. An entry longer than
/// the model reads at once has a vector for each window of it.
///
/// Entries get their vectors in two ways, both at background priority. Those recorded since
/// the first comparison with the library get theirs from `indexRecent`, as it is
/// asked, every few minutes. Search asks too when it opens, at a higher priority, and a pass
/// in work is raised to it. Older entries without a vector get theirs from
/// `indexWaiting`, when the system has the work that waits done (`WaitingWork`), and it stops
/// when the system asks.
actor SemanticIndex {
    /// How many entries get their vectors, and are stored, at once. The work that waits takes
    /// more at a time, about half a minute's: a batch loads each of the model's functions it
    /// needs once, and one load costs as much energy as the vectors of about 400 entries. When
    /// the work is asked to stop, what a batch has finished is stored.
    private static let recentBatchSize = 32
    private static let waitingBatchSize = 2048
    static let identifierPageSize = 100_000
    /// How many rows are checked against their checksums between two chances for a search:
    /// about 25 MB of vectors, some tens of milliseconds when they are read from the disk.
    static let verificationPart = 32_768

    private let library: Library
    /// Makes the vectors of entries, in the background, on the Neural Engine, where many
    /// vectors cost the least energy. The GPU is not offered: Core ML never chose it for
    /// this model, and with it offered the first load of a function can crash inside Core
    /// ML (`Lessons.md`, "Tests and tools").
    ///
    /// Given a batch of entries, it leaves out those it had not finished when it was asked to
    /// stop or failed. A batch that goes first is made before one that does not.
    private typealias EmbedBatch = @Sendable ([EntryText], _ goesFirst: Bool, _ shouldStop: @escaping @Sendable () -> Bool) async -> EmbeddedBatch
    private var entryEmbedder: EmbedBatch?
    /// Makes the vectors of one entry, from its text and its title.
    typealias Embed = @Sendable (String, String?) async throws -> [[Float]]
    private var generation = 0
    /// Set when the generation ends, so that a batch in work stops at its next text.
    private var retirement = Retirement()
    private final nonisolated class Retirement: Sendable {
        private let flag = Atomic(false)
        var hasCome: Bool { flag.load(ordering: .relaxed) }
        func come() { flag.store(true, ordering: .relaxed) }
    }
    /// Makes the vector of a search's query, on the processor. On the Neural Engine a query
    /// waited for whatever other work held it, this app's indexing or other processes'
    /// models: 0.1 to 0.85 s a query on a busy Mac, against about 65 ms on the processor at
    /// any load. A query has an embedder of its own, so it never waits for an entry.
    private(set) var queryEmbedder: TextEmbedder?
    /// Whether the model for queries is kept loaded, while search is open: a model set
    /// meanwhile is held too.
    private var holdsQueryModel = false
    /// The model for queries that holds one hold for this index, which `settleHold()` brings
    /// in line with `holdsQueryModel` and `queryEmbedder`.
    private var heldQueryEmbedder: TextEmbedder?
    private var isSettlingHold = false
    private var store: VectorStore?
    /// Oldest first, so completing a batch removes entries from the end.
    private var waiting: [Int64] = []
    /// The entries recorded since the first comparison, also oldest first.
    private var recent: [Int64] = []
    /// A full comparison after a removal changes which entries survive, not
    /// which pass is responsible for them. Identifiers increase across deletions.
    private var initialIdentifier: Int64?
    /// What the store was last compared with: the newest entry seen, and how many times
    /// entries had been deleted. `nil` until every entry was compared.
    private var compared: WordIndex.Marks?
    /// A progress refresh can retire deleted entries without rescanning the
    /// vectors. A full comparison still has to remove their rows from disk.
    private var checkedRemovals = 0
    /// Whether every row was checked against its checksum since the store was opened.
    private var isVerified = false
    /// The check of every vector in work.
    private var verification: Task<Void, any Error>?
    /// The pass of `indexRecent` in work.
    private var recentPass: Task<Void, Never>?
    private var isIndexingWaiting = false
    private let logger = Logger(subsystem: "Embedding", category: "SemanticIndex")
    private static let signposter = OSSignposter(subsystem: "Search", category: .pointsOfInterest)

    init(library: Library, store: sending VectorStore? = nil, embed: Embed? = nil) {
        self.library = library
        self.store = store
        guard let embed else { return }
        entryEmbedder = { entries, _, shouldStop in
            var batch = EmbeddedBatch(vectors: [:])
            for (index, entry) in entries.enumerated() {
                if Task.isCancelled || shouldStop() { break }
                do {
                    batch.vectors[index] = try await embed(entry.content, entry.title)
                } catch {
                    batch.failure = error
                    break
                }
            }
            return batch
        }
    }

    /// Starts using an installed model, or stops when `installed` is `nil`. The vectors are
    /// kept in a folder named by their provenance: vectors made by any other files or code
    /// cannot be traced to these, so their folders are removed, and every entry gets a
    /// vector from these files and this code.
    func setModel(_ model: EmbeddingModel, installed: (directory: URL, provenance: Provenance)?) async {
        forget()
        initialIdentifier = nil
        store = nil
        guard let installed else {
            entryEmbedder = nil
            queryEmbedder = nil
            Task { await self.settleHold() }
            return
        }
        do {
            let folder = library.location.entryVectorsDirectory(for: installed.provenance)
            let others = (try? FileManager.default.contentsOfDirectory(at: library.location.entryVectorsDirectory, includingPropertiesForKeys: nil)) ?? []
            for other in others where other.lastPathComponent != folder.lastPathComponent { try? FileManager.default.removeItem(at: other) }
            store = try VectorStore(directory: folder, format: .signedBytes, dimension: EmbeddingModel.dimension)
            let embedder = TextEmbedder(directory: installed.directory, inputLengths: model.inputLengths, computeUnits: .cpuAndNeuralEngine)
            entryEmbedder = { await embedder.embed(passages: $0, goesFirst: $1, shouldStop: $2) }
            queryEmbedder = TextEmbedder(directory: installed.directory, inputLengths: model.inputLengths, computeUnits: .cpuOnly)
        } catch {
            logger.error("Could not open the vectors: \(String(describing: error))")
        }
        // Not waited for: a change of model runs between deletions, and a load that hangs
        // must hold neither them nor the close.
        Task { await self.settleHoldAndLoad() }
    }

    /// A retry can follow new indexing. Only vectors whose committed entries
    /// disappeared may be removed, even when the original deletion was of everything.
    func reset() async throws {
        forget()
        let generation = generation
        if let store {
            try await compare(store, generation: generation)
        } else {
            let marks = try await library.entryMarks()
            guard self.generation == generation else { throw CancellationError() }
            let entries = try await library.entryIdentifiers(after: 0, upTo: marks.lastIdentifier, limit: .max)
            guard self.generation == generation else { throw CancellationError() }
            try VectorStore.removeUnreferenced(in: library.location.entryVectorsDirectory, keeping: Set(entries))
        }
    }

    /// Also runs at launch when a deletion outlived the app or its model.
    func finishRemovalIfNeeded() async throws {
        guard let token = try await library.pendingEntryRemoval() else { return }
        try await reset()
        try await library.finishedEntryRemoval(token)
    }

    private func forget() {
        generation += 1
        retirement.come()
        retirement = Retirement()
        waiting = []
        recent = []
        compared = nil
        isVerified = false
        // A check of the retired generation stops at its next part.
        verification = nil
    }

    /// Loads the model for queries, so that the first query typed does not wait for it, and
    /// keeps it loaded until `letGoOfModelForQueries()`, however long no query comes.
    func holdModelForQueries() async {
        guard !holdsQueryModel else { return }
        holdsQueryModel = true
        await settleHoldAndLoad()
    }

    /// Lets the model for queries go a minute after its last use.
    func letGoOfModelForQueries() async {
        guard holdsQueryModel else { return }
        holdsQueryModel = false
        await settleHold()
    }

    /// Holds the model for queries while search is open and loads it.
    private func settleHoldAndLoad() async {
        await settleHold()
        guard holdsQueryModel, let queryEmbedder else { return }
        do {
            try await queryEmbedder.prepareForQueries()
        } catch {
            logger.error("Could not load the model for queries: \(error.localizedDescription)")
        }
    }

    /// Brings the one hold of this index to the model it should hold: the model for queries
    /// while search is open, none otherwise. One settling runs at a time and goes on until
    /// nothing changed while it waited, so that every hold it takes is let go once, whatever
    /// opens, closes or replaces meanwhile.
    private func settleHold() async {
        guard !isSettlingHold else { return }
        isSettlingHold = true
        defer { isSettlingHold = false }
        while true {
            let wanted = holdsQueryModel ? queryEmbedder : nil
            if heldQueryEmbedder === wanted { return }
            if let held = heldQueryEmbedder {
                heldQueryEmbedder = nil
                await held.letGo()
            } else if let wanted {
                heldQueryEmbedder = wanted
                await wanted.hold()
            }
        }
    }

    /// The entries closest in meaning to `text`, best first. Nothing is left out by how
    /// close it is: the nearest `limit` are given, and the order says how related each is.
    /// - Parameter among: Gives the entries to rank, or `nil` for all. It is asked once the
    ///   query's vector is made, so that what it waits for is worked out in the meantime.
    func related(
        to text: String, limit: Int, among: @Sendable () async throws -> IdentifierSet? = { nil }
    ) async throws -> [RelatedEntry] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let queryEmbedder, !text.isEmpty else { return [] }
        let signpost = Self.signposter.beginInterval("Meaning")
        defer { Self.signposter.endInterval("Meaning", signpost) }
        let query: [Float]
        do {
            query = try await queryEmbedder.embed(query: text)
        } catch {
            logger.error("Semantic search failed: \(error.localizedDescription)")
            return []
        }
        let allowed = try await among()
        // For an agent the entries as near as the last are all given, and its search orders them
        // by where they were last shown: the identifiers can say where a hidden row showed them first.
        let nearest = store?.nearest(to: query, limit: limit, among: allowed, keepingTies: Library.hiddenApps != nil) ?? []
        return nearest.map { RelatedEntry(entryID: $0.identifier, score: $0.score) }
    }

    /// How many of the library's entries have a vector. Unknown until the entries were
    /// compared with the vectors, which the first pass of `indexRecent` does; entries
    /// that came after that comparison have none yet.
    func stage() async throws -> IndexingProgress.Stage {
        guard entryEmbedder != nil, store != nil else { return .checking }
        guard let compared else { return .checking }
        let generation = generation
        let progress = try await library.vectorProgress(
            through: compared.lastIdentifier, checkedRemovals: checkedRemovals,
            waiting: waiting, recent: recent
        )
        guard self.generation == generation else { return .checking }
        if self.compared == compared, progress.removals > checkedRemovals {
            Self.retire(progress.retired, from: &waiting)
            Self.retire(progress.retired, from: &recent)
            checkedRemovals = progress.removals
        }
        return .counted(.init(done: progress.done, total: progress.total))
    }

    /// Makes vectors for new entries, including retries after a removal.
    ///
    /// The pass runs at the caller's priority. A pass in work compared the entries before
    /// this was asked, so it is waited for and another follows; the wait raises it to the
    /// caller's priority (Swift raises a task that a task of higher priority waits for).
    func indexRecent() async {
        while let recentPass { await recentPass.value }
        guard let entryEmbedder, let store else { return }
        let generation = generation
        let pass = Task {
            do {
                try await compare(store, generation: generation)
                try await makeVectors(for: .recent, with: entryEmbedder, in: store, generation: generation) { false }
            } catch is CancellationError where generation != self.generation {
                // A deletion or a new model retired this pass.
            } catch {
                logger.error("Indexing stopped: \(String(describing: error))")
            }
            recentPass = nil
        }
        recentPass = pass
        await pass.value
    }

    /// Makes a vector for each entry that waits for one, newest first, until none is left
    /// or `shouldDefer` says to stop. Returns whether none is left.
    func indexWaiting(shouldDefer: @escaping @Sendable () -> Bool) async -> Bool {
        // Without a model nothing waits for it.
        guard let entryEmbedder, let store else { return true }
        guard !isIndexingWaiting else { return false }
        let generation = generation
        isIndexingWaiting = true
        defer { isIndexingWaiting = false }
        do {
            try await compare(store, generation: generation)
            try await makeVectors(for: .waiting, with: entryEmbedder, in: store, generation: generation, shouldStop: shouldDefer)
            return waiting.isEmpty
        } catch is CancellationError where generation != self.generation || Task.isCancelled {
            return false
        } catch {
            logger.error("Indexing stopped: \(String(describing: error))")
            return false
        }
    }

    private enum List {
        case recent, waiting
    }

    private func makeVectors(
        for list: List, with embed: EmbedBatch, in store: VectorStore, generation: Int,
        shouldStop: @escaping @Sendable () -> Bool
    ) async throws {
        // One pass at a time for each list. A comparison never moves an entry
        // from one list to the other. A new generation retires both passes.
        guard let boundary = compared?.lastIdentifier else { return }
        let retirement = retirement
        while self.generation == generation, !Task.isCancelled, !shouldStop() {
            guard let marks = compared else { break }
            let batch = Array((list == .recent ? recent : waiting).reversed().lazy
                .drop(while: { $0 > boundary }).prefix(list == .recent ? Self.recentBatchSize : Self.waitingBatchSize))
            guard !batch.isEmpty else { break }
            // An entry deleted since it was listed is not among those returned.
            let entries = try await library.entryTexts(identifiers: batch).sorted { $0.id > $1.id }
            guard self.generation == generation else { throw CancellationError() }
            var rows: [(identifier: Int64, vector: Data)] = []
            var done = Set(batch)
            let result = await embed(entries, list == .recent) { shouldStop() || retirement.hasCome }
            let vectors = result.vectors
            try Task.checkCancellation()
            guard self.generation == generation else { throw CancellationError() }
            for (index, entry) in entries.enumerated() {
                guard let made = vectors[index] else {
                    done.remove(entry.id)
                    continue
                }
                for vector in made { rows.append((entry.id, VectorStore.quantized(vector))) }
            }
            // A comparison may retire a member of this batch during an
            // await. Only a request to yield should end the pass early.
            let interrupted = vectors.count < entries.count
            guard !done.isEmpty else {
                if let failure = result.failure { throw failure }
                break
            }
            let live = try await library.survivingEntries(done, since: marks.removalCount)
            try Task.checkCancellation()
            guard self.generation == generation else { throw CancellationError() }
            // A newer comparison may have retired entries after the library
            // replied but before this actor resumed.
            if self.compared?.removalCount != marks.removalCount {
                done.formIntersection(list == .recent ? recent : waiting)
            }
            rows.removeAll { !live.contains($0.identifier) || !done.contains($0.identifier) }
            if !rows.isEmpty {
                try store.append(rows)
                try store.synchronize()
            }
            if list == .recent {
                Self.retire(done, from: &recent)
            } else {
                Self.retire(done, from: &waiting)
            }
            // What was finished before a failure is stored; the rest waits.
            if let failure = result.failure { throw failure }
            if interrupted { break }
        }
    }

    /// The queues are in identifier order. A local replacement must not
    /// require a lookup in a set for every entry in the older queue.
    static func position(of id: Int64, in list: [Int64]) -> Int? {
        var low = 0
        var high = list.count
        while low < high {
            let middle = (low + high) / 2
            if list[middle] < id { low = middle + 1 } else { high = middle }
        }
        return low < list.count && list[low] == id ? low : nil
    }

    private static func retire(_ identifiers: Set<Int64>, from list: inout [Int64]) {
        guard !identifiers.isEmpty, !list.isEmpty else { return }
        if list.count >= identifiers.count, list.suffix(identifiers.count).allSatisfy(identifiers.contains) {
            list.removeLast(identifiers.count)
        } else if identifiers.count <= Self.recentBatchSize {
            for id in identifiers {
                if let i = position(of: id, in: list) { list.remove(at: i) }
            }
        } else {
            // A bulk removal should shift a surviving entry at most once.
            list.removeAll(where: identifiers.contains)
        }
    }

    /// Finds the entries that have no vector, and removes the vectors whose entry is gone.
    ///
    /// Compare everything at first use and after a removal. A slower scan
    /// cannot replace the lists already found by a newer one.
    private func compare(_ store: VectorStore, generation: Int) async throws {
        guard self.generation == generation else { throw CancellationError() }
        if !isVerified || store.hasDamage {
            // One check at a time, which every comparison that comes meanwhile waits for.
            let check = verification ?? Task { try await verify(store, generation: generation) }
            verification = check
            defer { if verification == check { verification = nil } }
            try await check.value
        }
        let marks = try await library.entryMarks()
        guard self.generation == generation else { throw CancellationError() }
        if initialIdentifier == nil { initialIdentifier = marks.lastIdentifier }
        if let compared, compared.lastIdentifier >= marks.lastIdentifier, compared.removalCount >= marks.removalCount { return }
        let isComplete = compared?.removalCount != marks.removalCount
        var existing: [Int64] = []
        var last = isComplete ? 0 : compared?.lastIdentifier ?? 0
        while true {
            let page = try await library.entryIdentifiers(after: last, upTo: marks.lastIdentifier, limit: Self.identifierPageSize)
            guard self.generation == generation else { throw CancellationError() }
            guard let highest = page.last else { break }
            existing += page
            last = highest
        }
        if let compared, compared.lastIdentifier >= marks.lastIdentifier, compared.removalCount >= marks.removalCount { return }
        if isComplete {
            let held = store.storedIdentifiers.filter { $0 <= marks.lastIdentifier }.sorted()
            let (missing, extra) = Self.differences(between: existing, and: held)
            try store.remove(identifiers: Set(extra))
            let boundary = initialIdentifier ?? marks.lastIdentifier
            let firstNew = missing.firstIndex { $0 > boundary } ?? missing.endIndex
            waiting = Array(missing[..<firstNew])
            recent = Array(missing[firstNew...])
        } else {
            // Another comparison may have finished while this one read the library.
            let seen = compared?.lastIdentifier ?? 0
            recent.append(contentsOf: existing.filter { $0 > seen })
        }
        compared = marks
        checkedRemovals = marks.removalCount
    }

    /// Checks every vector against its checksum, in parts, letting searches in between: the
    /// whole check reads every vector, which takes seconds on a large store whose pages are
    /// not in memory, as after a launch.
    private func verify(_ store: VectorStore, generation: Int) async throws {
        var removed: Int?
        while removed == nil {
            var verification = try store.beginVerification()
            while !store.verify(&verification, rowCount: Self.verificationPart) {
                await Task.yield()
                guard self.generation == generation else { throw CancellationError() }
            }
            removed = try store.endVerification(verification)
        }
        if let removed, removed > 0 { logger.error("Removed \(removed) vectors that were not what was written.") }
        isVerified = true
        compared = nil
    }

    /// What each of two ascending lists holds that the other does not.
    static func differences(between first: [Int64], and second: [Int64]) -> (onlyFirst: [Int64], onlySecond: [Int64]) {
        var (onlyFirst, onlySecond): ([Int64], [Int64]) = ([], [])
        var (i, j) = (0, 0)
        while i < first.count || j < second.count {
            if j == second.count || (i < first.count && first[i] < second[j]) {
                onlyFirst.append(first[i])
                i += 1
            } else if i == first.count || second[j] < first[i] {
                onlySecond.append(second[j])
                j += 1
            } else {
                i += 1
                j += 1
            }
        }
        return (onlyFirst, onlySecond)
    }
}
