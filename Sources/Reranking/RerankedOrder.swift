import Foundation

/// The second stage judges the text of the first results, then the other moments
/// behind them. The first stage already grouped look-alikes. Each group keeps its
/// moments but can show a better one. Of two close matches or two weaker ones,
/// prefer the one the user could see.
///
/// The model reads only text. A result found by picture or with a confident picture
/// match keeps its place while text results change order. Close text matches follow
/// the model’s probability. For weaker matches, reciprocal rank fusion combines the
/// two orders so a low probability alone cannot overturn a strong word match
/// (Cormack et al., 2009). Unjudged text follows in its original order.
///
/// Finally, the results whose leading moment either model judged close come first
/// (`SearchResult.isJudgedClose`). Each moment keeps its probability.
nonisolated enum RerankedOrder {
    /// The probability above which the reranking model answers "yes": its publisher's own
    /// decision point between a text that answers the query and one that does not.
    static let decisionProbability: Float = 0.5
    /// How many of the first stage's results are judged.
    static let resultDepth = 20
    /// The most entries judged for one search.
    static let entryBudget = 20
    /// Maximum character length of a segment when selecting a query-biased snippet from a
    /// long line.
    private static let maxSnippetSegmentLength = 160

    /// The entries to judge, in the order they are judged: the entry that led to each of the
    /// first `depth` results, then for each of them its next other moment's entry, and so on,
    /// without repeating an entry, until `budget` are chosen.
    static func judgedEntries(of results: [SearchResult], depth: Int = resultDepth, budget: Int = entryBudget) -> [Int64] {
        let groups = results.prefix(depth).map { result in ([result] + result.others).compactMap(\.entryID) }
        var chosen: [Int64] = []
        var seen = Set<Int64>()
        var round = 0
        while chosen.count < budget, groups.contains(where: { $0.count > round }) {
            for group in groups where group.count > round && chosen.count < budget {
                if seen.insert(group[round]).inserted { chosen.append(group[round]) }
            }
            round += 1
        }
        return chosen
    }

    /// Selects a query-biased excerpt (Tombros and Sanderson, SIGIR 1998) when `document`
    /// exceeds the model's input budget: covers every query term that appears in `document`
    /// and keeps the leading header lines up to `budget`, then expands additional matches and
    /// surrounding context in document order up to `contextBudget` (defaults to `budget`).
    /// Returns `nil` when no query term matches any line so the caller keeps the document's
    /// start (as for queries phrased in other words).
    static func focusedDocument(
        _ document: String, for query: String, budget: Int, contextBudget: Int? = nil, measure: (String) -> Int
    ) -> String? {
        guard budget > 0 else { return nil }
        let terms = SearchQuery(text: query).terms
        guard !terms.isEmpty else { return nil }
        let segments = snippetSegments(of: document)
        let anyMatching = WordIndex.lines(holdingAnyOf: terms, among: segments)
        guard !anyMatching.isEmpty else { return nil }

        let anySet = Set(anyMatching)
        var uncovered: [Set<Int>] = []
        if terms.count == 1 {
            uncovered = [anySet]
        } else {
            let matchedSegments = anyMatching.map { segments[$0] }
            for term in terms {
                let hits = Set(WordIndex.lines(holdingAnyOf: [term], among: matchedSegments).map { anyMatching[$0] })
                if !hits.isEmpty { uncovered.append(hits) }
            }
            if uncovered.isEmpty { uncovered = [anySet] }
        }

        var costs: [Int: Int] = [:]
        func tokenCost(_ index: Int) -> Int {
            if let cached = costs[index] { return cached }
            let cost = measure(segments[index])
            costs[index] = cost
            return cost
        }

        var selected = Set<Int>()
        var usedTokens = 0
        func tryAdd(_ index: Int, limit: Int) -> Bool {
            guard index >= 0, index < segments.count else { return false }
            if selected.contains(index) { return true }
            let cost = tokenCost(index) + (selected.isEmpty ? 0 : 1)
            if selected.isEmpty || usedTokens + cost <= limit {
                selected.insert(index)
                usedTokens += cost
                return true
            }
            return false
        }

        var seeds: [Int] = []
        while !uncovered.isEmpty {
            var bestIndex: Int?
            var bestCoverage = 0
            for index in anyMatching where !selected.contains(index) {
                let coverage = uncovered.count { $0.contains(index) }
                if coverage > bestCoverage {
                    bestCoverage = coverage
                    bestIndex = index
                }
            }
            guard let chosen = bestIndex, bestCoverage > 0, tryAdd(chosen, limit: budget) else { break }
            seeds.append(chosen)
            uncovered.removeAll { $0.contains(chosen) }
        }

        // Keep leading document header lines (app name and window title) when room remains.
        _ = tryAdd(0, limit: budget)
        if segments.count > 1 { _ = tryAdd(1, limit: budget) }

        let expansionBudget = min(budget, contextBudget ?? budget)
        if usedTokens < expansionBudget {
            for index in anyMatching where !selected.contains(index) {
                if usedTokens >= expansionBudget { break }
                _ = tryAdd(index, limit: expansionBudget)
            }

            for distance in 1..<segments.count {
                if usedTokens >= expansionBudget { break }
                var inBounds = false
                var added = false
                for seed in seeds {
                    if seed - distance >= 0 {
                        inBounds = true
                        if tryAdd(seed - distance, limit: expansionBudget) { added = true }
                    }
                    if seed + distance < segments.count {
                        inBounds = true
                        if tryAdd(seed + distance, limit: expansionBudget) { added = true }
                    }
                }
                if !inBounds || !added { break }
            }
        }

        return selected.sorted().map { segments[$0] }.joined(separator: "\n")
    }

    /// Breaks `document` into lines, splitting very long single lines on whitespace where
    /// possible so query matches deep inside a paragraph can be centered in the excerpt.
    private static func snippetSegments(of document: String) -> [String] {
        var segments: [String] = []
        for rawLine in document.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if rawLine.count <= maxSnippetSegmentLength {
                segments.append(String(rawLine))
                continue
            }
            var start = rawLine.startIndex
            while start < rawLine.endIndex {
                let limit = rawLine.index(start, offsetBy: maxSnippetSegmentLength, limitedBy: rawLine.endIndex) ?? rawLine.endIndex
                var end = limit
                if limit < rawLine.endIndex, let space = rawLine[start..<limit].lastIndex(where: \.isWhitespace), space > start {
                    end = rawLine.index(after: space)
                }
                segments.append(String(rawLine[start..<end]))
                start = end
            }
        }
        return segments
    }

    /// The results in their final order, each moment judged with its probability: those
    /// judged close first (`SearchResult.isJudgedClose`), then the rest.
    /// - Parameter probabilities: The reranking model's probability for each entry judged.
    static func order(_ results: [SearchResult], probabilities: [Int64: Float]) -> [SearchResult] {
        let judging = { (moment: SearchResult) -> SearchResult in
            var moment = moment
            moment.answerProbability = moment.entryID.flatMap { probabilities[$0] }
            return moment
        }
        let judgedResults = results.map { result in
            var result = judging(result)
            result.others = result.others.map(judging)
            return result
        }
        let isSure = { (picture: FoundPicture?) in (picture?.probability ?? 0) >= Library.surePictureProbability }
        let flatten = { (result: SearchResult) -> [SearchResult] in
            var lead = result
            lead.others = []
            return [lead] + result.others
        }
        let keepsPlace = { (result: SearchResult) in
            result.isFoundByPicture || isSure(result.picture) || result.others.contains { isSure($0.picture) }
        }

        var judgedGroups: [(firstStageRank: Int, probability: Float, result: SearchResult)] = []
        var unjudgedGroups: [SearchResult] = []
        for (firstStageRank, result) in judgedResults.filter({ !keepsPlace($0) }).enumerated() {
            let all = flatten(result)
            guard all.contains(where: { $0.answerProbability != nil }) else {
                unjudgedGroups.append(result)
                continue
            }
            let rankedMoments = all.enumerated().sorted { left, right in
                let lp = left.element.answerProbability, rp = right.element.answerProbability
                switch (lp, rp) {
                case let (a?, b?):
                    let aClose = a > decisionProbability, bClose = b > decisionProbability
                    if aClose != bClose { return aClose }
                    let aVisible = !left.element.reasons.contains(.hiddenWindowText)
                    let bVisible = !right.element.reasons.contains(.hiddenWindowText)
                    if aVisible != bVisible { return aVisible }
                    if a != b { return a > b }
                    return left.offset < right.offset
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return left.offset < right.offset
                }
            }.map(\.element)
            var lead = rankedMoments[0]
            lead.others = Array(rankedMoments.dropFirst())
            judgedGroups.append((firstStageRank: firstStageRank, probability: lead.answerProbability ?? 0, result: lead))
        }

        let closeGroups = judgedGroups.filter { $0.probability > decisionProbability }.sorted { a, b in
            a.probability != b.probability ? a.probability > b.probability : a.firstStageRank < b.firstStageRank
        }.map(\.result)
        let otherJudged = judgedGroups.filter { $0.probability <= decisionProbability }
        let otherRerankerOrder = otherJudged.indices.sorted { left, right in
            let a = otherJudged[left], b = otherJudged[right]
            return a.probability != b.probability ? a.probability > b.probability : a.firstStageRank < b.firstStageRank
        }
        var otherRerankerRank = [Int](repeating: 0, count: otherJudged.count)
        for (position, index) in otherRerankerOrder.enumerated() { otherRerankerRank[index] = position }
        let fusedOthers = otherRerankerOrder.sorted { left, right in
            let leftVotes = Library.vote(at: otherRerankerRank[left]) + Library.vote(at: left)
            let rightVotes = Library.vote(at: otherRerankerRank[right]) + Library.vote(at: right)
            if leftVotes != rightVotes { return leftVotes > rightVotes }
            return otherRerankerRank[left] < otherRerankerRank[right]
        }.map { otherJudged[$0].result }

        var textGroups = (closeGroups + fusedOthers + unjudgedGroups).makeIterator()
        var ordered: [SearchResult] = []
        for result in judgedResults {
            if keepsPlace(result) {
                ordered.append(result)
            } else if let next = textGroups.next() {
                ordered.append(next)
            }
        }
        return ordered.filter(\.isJudgedClose) + ordered.filter { !$0.isJudgedClose }
    }
}
