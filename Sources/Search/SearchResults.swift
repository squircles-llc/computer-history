/// Keep the two lists apart until each has its own order. Ranking can change
/// which moment stands for a group of look-alikes, and so which moments repeat.
nonisolated struct SearchResults: Sendable {
    typealias Matches = (query: SearchQuery, results: [SearchResult])

    let first: Matches
    let second: Matches?

    /// The first ten results for the corrected words, then the first five of those for the
    /// typed words, then the rest of each. A word the library lacks can be spelled right; its
    /// best results stay in view, and a misspelling keeps the corrected results below them.
    var ordered: [SearchResult] {
        guard let second else { return first.results }
        let leading = Array(first.results.prefix(Self.correctedFirst))
        let typed = Array(Library.following(leading, with: second.results).prefix(Self.typedNext))
        let shown = leading + typed
        let corrected = Library.following(shown, with: first.results)
        return shown + corrected + Library.following(shown + corrected, with: second.results)
    }

    /// The length of the first page the search was measured on.
    static let correctedFirst = 10
    /// Measured against ten and against taking turns: five gave back most of the depth.
    static let typedNext = 5

    /// Both searches inherit the caller's exclusions and stop with the caller.
    static func find(
        _ typed: SearchQuery, using chosen: SearchQuery, in library: Library,
        semanticIndex: SemanticIndex?, pictureSearch: PictureSearch?, limit: Int = 300
    ) async throws -> Self {
        @Sendable func matches(_ query: SearchQuery) async throws -> Matches {
            try Task.checkCancellation()
            let related: (@concurrent @Sendable (Int, @escaping Library.Scope) async throws -> [RelatedEntry])? = semanticIndex.map { index in
                { @concurrent @Sendable limit, scope in try await index.related(to: query.text, limit: limit, among: { try await scope()?.entries }) }
            }
            let pictures: (@concurrent @Sendable (Int, @escaping Library.Scope) async throws -> [PictureMatch])? = pictureSearch.map { search in
                { @concurrent @Sendable limit, scope in try await search.matches(for: query.text, in: scope, limit: limit) }
            }
            return (query, try await library.search(query, limit: limit, related: related, pictures: pictures))
        }

        guard chosen.text != typed.text else { return try await Self(first: matches(typed), second: nil) }
        async let corrected = matches(chosen)
        async let original = matches(typed)
        return try await Self(first: corrected, second: original)
    }

    /// A moment is judged against the words that found it. For a corrected search only the
    /// corrected words' results are judged: the model judges one pair at a time, so judging
    /// the typed words' too doubled the wait, and judging their first five or eight found no
    /// more right moments than the first stage's order. The typed results keep that order.
    func reranked(by reranker: Reranker?, in library: Library) async throws -> Self? {
        guard let reranker, first.query.canBeReranked else { return nil }

        @Sendable func rank(_ matches: Matches) async throws -> Matches? {
            guard !matches.results.isEmpty else { return matches }
            guard let results = try await reranker.rerank(matches.results, query: matches.query.text, in: library) else { return nil }
            return (matches.query, results)
        }

        guard let second else {
            guard !first.results.isEmpty, let ranked = try await rank(first) else { return nil }
            return Self(first: ranked, second: nil)
        }
        guard !first.results.isEmpty || !second.results.isEmpty else { return nil }
        guard let leading = try await rank(first) else { return nil }
        return Self(first: leading, second: second)
    }
}
