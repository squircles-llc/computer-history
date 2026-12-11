import Foundation

/// The second stage of search: the order of the first stage's results after the reranking
/// model judged their text, as a cascade of a fast first stage and a cross-encoder over its
/// best candidates (Nogueira and Cho, "Passage Re-ranking with BERT", 2019).
///
/// What is judged is entries, the units of text the first stage ranks: the entry that led
/// to each of the first visits, and then the entries that led to the other moments of
/// those visits (`SearchResult.others`), as far as the budget goes.
///
/// The model reads text only, so it orders only the visits that text brought. A visit that
/// shows a picture the picture model is sure of, or that a picture led to, keeps the place
/// the first stage gave it, and the visits of text fill the other places in the model's
/// order. Within those, each moment stands by its own judgment and the look-alike rule
/// groups the moments into visits again, so that each visit is shown at its moment that
/// answers best (`Library.collapsing`), as a search engine collapses a group to its best
/// hit. The moments not judged follow those judged, in the first stage's order.
///
/// The visits whose moment shown a model judged to answer the query, each model at its own
/// decision point (`SearchResult.isJudgedClose`), come first, each group in that order.
///
/// The model's judgment orders the results and never removes one. Each moment judged keeps
/// its probability (`SearchResult.answerProbability`).
nonisolated enum RerankedOrder {
    /// The probability above which the reranking model answers "yes": its publisher's own
    /// decision point between a text that answers the query and one that does not.
    static let decisionProbability: Float = 0.5
    /// How many of the first stage's visits are judged.
    static let visitDepth = 20
    /// The most entries judged for one search, the first visits' own first.
    static let entryBudget = 20

    /// The entries to judge, in the order they are judged: the entry that led to each of the
    /// first `depth` visits, then for each of them its next other moment's entry, and so on,
    /// without repeating an entry, until `budget` are chosen.
    static func judgedEntries(of results: [SearchResult], depth: Int = visitDepth, budget: Int = entryBudget) -> [Int64] {
        let visits = results.prefix(depth).map { result in ([result] + result.others).compactMap(\.entryID) }
        var chosen: [Int64] = []
        var seen = Set<Int64>()
        var round = 0
        while chosen.count < budget, visits.contains(where: { $0.count > round }) {
            for visit in visits where visit.count > round && chosen.count < budget {
                if seen.insert(visit[round]).inserted { chosen.append(visit[round]) }
            }
            round += 1
        }
        return chosen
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
        let results = results.map { result in
            var result = judging(result)
            result.others = result.others.map(judging)
            return result
        }
        let text = { (moment: SearchResult) in moment.answerProbability }
        let isSure = { (picture: FoundPicture?) in (picture?.probability ?? 0) >= Library.surePictureProbability }
        let moments = { (result: SearchResult) -> [SearchResult] in
            var lead = result
            lead.others = []
            return [lead] + result.others
        }
        let isPictureVisit = { (result: SearchResult) in result.isFoundByPicture || moments(result).contains { isSure($0.picture) } }
        // The moments of the visits of text, judged first, best first; equal judgments, and the
        // moments not judged, keep the first stage's order.
        let textMoments = results.filter { !isPictureVisit($0) }.flatMap(moments)
        let judged = textMoments.enumerated().compactMap { place, moment in text(moment).map { (moment, $0, place) } }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2 }.map(\.0)
        var textVisits = Library.collapsing(judged + textMoments.filter { text($0) == nil }).makeIterator()
        var ordered: [SearchResult] = []
        for result in results {
            if isPictureVisit(result) {
                ordered.append(result)
            } else if let visit = textVisits.next() {
                ordered.append(visit)
            }
        }
        while let visit = textVisits.next() { ordered.append(visit) }
        return ordered.filter(\.isJudgedClose) + ordered.filter { !$0.isJudgedClose }
    }
}
