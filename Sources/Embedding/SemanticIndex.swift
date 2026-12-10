import Foundation
import OSLog

/// Finds recorded text by meaning: keeps a vector for every passage of recorded text and
/// compares a query's vector with them.
///
/// It works only while the embedding model is installed. Without it nothing is indexed and
/// `related(to:limit:among:)` finds nothing, which leaves search matching words alone.
///
/// The vectors are in a `VectorStore`, in a folder named by their provenance: the files
/// and the code that made them.
/// The store is their only record; the library says which passages there are. A passage
/// without a vector gets one, and a vector without a passage goes. A passage longer than
/// the model reads at once has a vector for each window of it.
///
/// Passages get their vectors in two ways, both at background priority. Those recorded since
/// the vectors were last compared with the library get theirs from `indexRecent`, as it is
/// asked, every few minutes. Search asks too when it opens, at a higher priority, and a pass
/// in work is raised to it. Those found without a vector when every passage is compared (at
/// launch, after a deletion, and all of them after a change of model or code) get theirs from
/// `indexWaiting`, when the system has the work that waits done (`WaitingWork`), and it stops
/// when the system asks.
actor SemanticIndex {
    private static let batchSize = 32
    private static let identifierPageSize = 100_000

    private let library: Library
    /// Makes the vectors of passages, in the background, on the units Core ML chooses: the
    /// Neural Engine for this model, where many vectors cost the least energy.
    private var passageEmbedder: TextEmbedder?
    /// Makes the vector of a search's query, on the processor. On the Neural Engine a query
    /// waited for whatever other work held it, this app's indexing or other processes'
    /// models: 0.1 to 0.85 s a query on a busy Mac, against about 65 ms on the processor at
    /// any load. A query has an embedder of its own, so it never waits for a passage.
    private var queryEmbedder: TextEmbedder?
    private var store: VectorStore?
    /// The passages found without a vector when every passage was compared, the newest first.
    private var waiting: [Int64] = []
    /// The passages recorded since the passages were last compared, the newest first.
    private var recent: [Int64] = []
    /// The passages whose vectors are being made now, so that the two ways never take the same.
    private var inWork: Set<Int64> = []
    /// What the store was last compared with: the newest passage seen, and how many times
    /// passages had been deleted. `nil` until every passage was compared.
    private var compared: WordIndex.Marks?
    /// Whether every row was checked against its checksum since the store was opened.
    private var isVerified = false
    /// The pass of `indexRecent` in work.
    private var recentPass: Task<Void, Never>?
    private var isIndexingWaiting = false
    private let logger = Logger(subsystem: "Embedding", category: "SemanticIndex")
    private static let signposter = OSSignposter(subsystem: "Search", category: .pointsOfInterest)

    init(library: Library) {
        self.library = library
    }

    /// Starts using an installed model, or stops when `installed` is `nil`. The vectors are
    /// kept in a folder named by their provenance: vectors made by any other files or code
    /// cannot be traced to these, so their folders are removed, and every passage gets a
    /// vector from these files and this code.
    func setModel(_ model: EmbeddingModel, installed: (directory: URL, provenance: Provenance)?) async {
        forget()
        store = nil
        guard let installed else {
            passageEmbedder = nil
            queryEmbedder = nil
            return
        }
        do {
            let folder = library.location.passageVectorsDirectory(for: installed.provenance)
            let others = (try? FileManager.default.contentsOfDirectory(at: library.location.passageVectorsDirectory, includingPropertiesForKeys: nil)) ?? []
            for other in others where other.lastPathComponent != folder.lastPathComponent { try? FileManager.default.removeItem(at: other) }
            store = try VectorStore(directory: folder, format: .signedBytes, dimension: EmbeddingModel.dimension)
            passageEmbedder = TextEmbedder(directory: installed.directory, functionName: model.functionName, computeUnits: .all)
            queryEmbedder = TextEmbedder(directory: installed.directory, functionName: model.functionName, computeUnits: .cpuOnly)
        } catch {
            logger.error("Could not open the vectors: \(String(describing: error))")
        }
    }

    /// Removes every vector, after the library's passages were deleted.
    func reset() {
        forget()
        do {
            if let store {
                try store.removeAll()
            } else if FileManager.default.fileExists(atPath: library.location.passageVectorsDirectory.path) {
                // No model is in use, so no store is open: the files go as they are.
                try FileManager.default.removeItem(at: library.location.passageVectorsDirectory)
            }
        } catch {
            logger.error("Could not remove the vectors: \(String(describing: error))")
        }
    }

    private func forget() {
        waiting = []
        recent = []
        compared = nil
        isVerified = false
    }

    /// Loads the model for queries, so that the first query typed does not wait for it.
    func prepareForQueries() async {
        do {
            try await queryEmbedder?.prepare()
        } catch {
            logger.error("Could not load the model for queries: \(error.localizedDescription)")
        }
    }

    /// The passages closest in meaning to `text`, best first. Nothing is left out by how
    /// close it is: the nearest `limit` are given, and the order says how related each is.
    /// - Parameter among: Gives the passages to rank, or `nil` for all. It is asked once the
    ///   query's vector is made, so that what it waits for is worked out in the meantime.
    func related(
        to text: String, limit: Int, among: @Sendable () async throws -> IdentifierSet? = { nil }
    ) async throws -> [RelatedPassage] {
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
        return store?.nearest(to: query, limit: limit, among: allowed).map { RelatedPassage(passageID: $0.identifier, score: $0.score) } ?? []
    }

    /// How many of the library's passages have a vector. Unknown until the passages were
    /// compared with the vectors, which the first pass of `indexRecent` does; passages
    /// that came after that comparison have none yet.
    func stage() async throws -> IndexingProgress.Stage {
        guard passageEmbedder != nil, store != nil else { return .needsModel }
        guard let compared else { return .checking }
        let total = try await library.passageCount(after: 0)
        let newer = try await library.passageCount(after: compared.lastIdentifier)
        return .counted(.init(done: max(total - waiting.count - recent.count - newer, 0), total: total))
    }

    /// Makes a vector for each passage recorded since the vectors were last compared with the
    /// library, newest first, and removes the vectors of passages that are gone. The first
    /// pass, and the first after passages were deleted, compares every passage: those it finds
    /// without a vector wait for `indexWaiting`.
    ///
    /// The pass runs at the caller's priority. A pass in work compared the passages before
    /// this was asked, so it is waited for and another follows; the wait raises it to the
    /// caller's priority (Swift raises a task that a task of higher priority waits for).
    func indexRecent() async {
        while let recentPass { await recentPass.value }
        guard let passageEmbedder, let store else { return }
        let pass = Task {
            do {
                try await compare(store)
                try await makeVectors(for: .recent, with: passageEmbedder, in: store) { false }
            } catch {
                logger.error("Indexing stopped: \(String(describing: error))")
            }
            recentPass = nil
        }
        recentPass = pass
        await pass.value
    }

    /// Makes a vector for each passage that waits for one, newest first, until none is left
    /// or `shouldDefer` says to stop. Returns whether none is left.
    func indexWaiting(shouldDefer: @Sendable () -> Bool) async -> Bool {
        // Without a model nothing waits for it.
        guard let passageEmbedder, let store else { return true }
        guard !isIndexingWaiting else { return false }
        isIndexingWaiting = true
        defer { isIndexingWaiting = false }
        do {
            try await compare(store)
            try await makeVectors(for: .waiting, with: passageEmbedder, in: store, shouldStop: shouldDefer)
            return waiting.isEmpty
        } catch {
            logger.error("Indexing stopped: \(String(describing: error))")
            return false
        }
    }

    private enum List {
        case recent, waiting
    }

    private func makeVectors(for list: List, with passageEmbedder: TextEmbedder, in store: VectorStore, shouldStop: @Sendable () -> Bool) async throws {
        while self.passageEmbedder === passageEmbedder, self.store === store, !shouldStop() {
            let batch = Array((list == .recent ? recent : waiting).lazy.filter { !self.inWork.contains($0) }.prefix(Self.batchSize))
            guard !batch.isEmpty else { return }
            inWork.formUnion(batch)
            defer { inWork.subtract(batch) }
            // A passage deleted since it was listed is not among those returned.
            let passages = try await library.passages(identifiers: batch).sorted { $0.id > $1.id }
            var rows: [(identifier: Int64, vector: Data)] = []
            for passage in passages {
                for vector in try await passageEmbedder.embed(passage: passage.text) { rows.append((passage.id, VectorStore.quantized(vector))) }
            }
            guard self.store === store else { return }
            try store.append(rows)
            try store.synchronize()
            let done = Set(batch)
            recent.removeAll(where: done.contains)
            waiting.removeAll(where: done.contains)
        }
    }

    /// Finds the passages that have no vector, and removes the vectors whose passage is gone.
    ///
    /// Every passage is compared at first use and after passages were deleted: those without a
    /// vector wait. Otherwise only the passages that came since the last time are new: those
    /// are recent. Both ways of indexing compare, and their comparisons may overlap, so each
    /// keeps only what the other has not kept yet.
    private func compare(_ store: VectorStore) async throws {
        if !isVerified || store.hasDamage {
            let removed = try store.verify()
            if removed > 0 { logger.error("Removed \(removed) vectors that were not what was written.") }
            isVerified = true
            compared = nil
        }
        let marks = try await library.passageMarks()
        let isComplete = compared?.removalCount != marks.removalCount
        var existing: [Int64] = []
        var last = isComplete ? 0 : compared?.lastIdentifier ?? 0
        while true {
            let page = try await library.passageIdentifiers(after: last, upTo: marks.lastIdentifier, limit: Self.identifierPageSize)
            guard let highest = page.last else { break }
            existing += page
            last = highest
        }
        guard self.store === store else { return }
        if isComplete {
            let held = store.storedIdentifiers.sorted()
            let (missing, extra) = Self.differences(between: existing, and: held)
            try store.remove(identifiers: Set(extra))
            waiting = missing.reversed()
            recent = []
        } else {
            // Another comparison may have finished while this one read the library.
            let seen = compared?.lastIdentifier ?? 0
            recent = existing.filter { $0 > seen }.reversed() + recent
        }
        compared = WordIndex.Marks(lastIdentifier: max(last, marks.lastIdentifier, compared?.lastIdentifier ?? 0), removalCount: marks.removalCount)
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
