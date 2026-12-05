import Foundation
import OSLog

/// Finds recorded text by meaning: keeps a vector for every passage of recorded text and
/// compares a query's vector with them.
///
/// It works only while the embedding model is installed. Without it nothing is indexed and
/// `related(to:)` finds nothing, which leaves search matching words alone.
actor SemanticIndex {
    /// A passage is about this many characters, a size at which a screen of text makes a
    /// few passages and each stays well within what the model reads at once.
    static let passageLength = 800
    /// Similarities below this are unrelated text. Queries about nothing in a library still
    /// score up to about 0.7 against it; right answers average 0.76.
    private static let minimumScore: Float = 0.68
    /// Only vectors this close to the best match count, so a query with one clear answer
    /// does not drag in everything that clears the minimum.
    private static let scoreMargin: Float = 0.05
    private static let maximumResultCount = 100
    private static let batchSize = 32

    private let library: Library
    private var embedder: TextEmbedder?
    private var index: VectorIndex?
    private var isIndexing = false
    private let logger = Logger(subsystem: "Embedding", category: "SemanticIndex")

    init(library: Library) {
        self.library = library
    }

    /// Starts using an installed model, or stops when `directory` is `nil`.
    func setModel(_ model: EmbeddingModel, directory: URL?) async {
        index = nil
        guard let directory else {
            embedder = nil
            return
        }
        do {
            try await library.prepareEmbeddings(forModel: model.identifier)
            embedder = TextEmbedder(directory: directory, functionName: model.functionName)
        } catch {
            logger.error("Could not prepare the embeddings: \(error.localizedDescription)")
        }
    }

    /// Forgets the vectors in memory, after the library's were deleted.
    func reset() {
        index = nil
    }

    /// The contents whose text is close in meaning to `text`, best first.
    func related(to text: String) async -> [RelatedContent] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let embedder, !text.isEmpty else { return [] }
        do {
            let query = try await embedder.embed(text, as: .query)
            var index = self.index ?? VectorIndex()
            for embedding in try await library.embeddings(after: index.lastRowID) { index.append(embedding) }
            self.index = index
            return index.nearest(
                to: query, minimumScore: Self.minimumScore, margin: Self.scoreMargin, limit: Self.maximumResultCount
            )
        } catch {
            logger.error("Semantic search failed: \(error.localizedDescription)")
            return []
        }
    }

    /// Makes vectors for the contents that have none, newest first, until none are left.
    func indexPending() async {
        guard let embedder, !isIndexing else { return }
        isIndexing = true
        defer { isIndexing = false }
        do {
            while self.embedder === embedder {
                let sources = try await library.contentsAwaitingEmbedding(limit: Self.batchSize)
                guard !sources.isEmpty else { return }
                for source in sources {
                    var vectors: [Data] = []
                    for passage in source.passages(ofLength: Self.passageLength) {
                        vectors.append(VectorIndex.quantized(try await embedder.embed(passage, as: .passage)))
                    }
                    try await library.insertEmbeddings(vectors, forContent: source.contentID)
                }
            }
        } catch {
            logger.error("Indexing stopped: \(error.localizedDescription)")
        }
    }
}

nonisolated extension EmbeddingSource {
    /// The text cut into passages at line ends, each headed by the app and window it was
    /// shown in, which is often what a search names. The frontmost window's text comes first.
    func passages(ofLength length: Int) -> [String] {
        let header = [appName, title].filter { !$0.isEmpty }.joined(separator: " — ")
        var passages: [String] = []
        var current = ""
        func close() {
            guard !current.isEmpty else { return }
            passages.append(header.isEmpty ? current : header + "\n" + current)
            current = ""
        }
        for line in (frontText + "\n" + otherText).split(separator: "\n") {
            var rest = Substring(line)
            // A line longer than a passage is cut where the passage is full.
            while current.count + rest.count + 1 > length {
                let room = max(length - current.count - 1, 0)
                if current.isEmpty || room > length / 2 {
                    current += (current.isEmpty ? "" : "\n") + rest.prefix(room)
                    rest = rest.dropFirst(room)
                }
                close()
            }
            if !rest.isEmpty { current += (current.isEmpty ? "" : "\n") + rest }
        }
        close()
        return passages.isEmpty ? [header] : passages
    }
}
