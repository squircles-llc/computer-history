import CoreGraphics
import Foundation
import Testing
@testable import App

/// The second stage of search: which entries are judged, the order the judgments give, and
/// the model that makes them.
struct RerankerTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let box = CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3)

    /// A result at `id` seconds, of the window `title`, led to by entry `entry`.
    private func result(_ id: Int64, title: String, entry: Int64?, picture: Float? = nil, others: [SearchResult] = []) -> SearchResult {
        let frame = FrameReference(
            id: id, date: start.addingTimeInterval(Double(id)), chunkRelativePath: "1.mov", chunkIndex: Int(id),
            bundleID: "a", appName: "a", windowTitle: title, url: nil
        )
        var result = SearchResult(
            frame: frame, date: frame.date, matches: [], picture: picture.map { FoundPicture(box: box, probability: $0) }, entryID: entry
        )
        result.others = others
        return result
    }

    @Test func theFirstResultsAreJudgedBeforeTheirOtherMoments() {
        let results = [
            result(1, title: "A", entry: 10, others: [result(2, title: "A", entry: 11), result(3, title: "A", entry: 12)]),
            result(100, title: "B", entry: 20, others: [result(101, title: "B", entry: 10)]),
            result(200, title: "C", entry: nil),
        ]
        // Two moments can share an entry. The model need only judge it once.
        #expect(RerankedOrder.judgedEntries(of: results, depth: 3, budget: 10) == [10, 20, 11, 12])
        #expect(RerankedOrder.judgedEntries(of: results, depth: 3, budget: 2) == [10, 20])
        #expect(RerankedOrder.judgedEntries(of: results, depth: 1, budget: 10) == [10, 11, 12])
    }

    @Test func aLookAlikeStandsBehindTheResultItLooksLike() {
        let candidates = [result(1, title: "A", entry: 1), result(500, title: "B", entry: 2), result(2, title: "A", entry: 3), result(3, title: "A", entry: 4)]
        let collapsed = Library.collapsing(candidates)
        #expect(collapsed.map(\.frame?.id) == [1, 500])
        #expect(collapsed[0].others.map(\.frame?.id) == [2, 3])
        // A result that a picture led to is its own thing to find.
        var picture = result(4, title: "A", entry: nil, picture: 0.9)
        picture.isFoundByPicture = true
        #expect(Library.collapsing(candidates + [picture]).map(\.frame?.id) == [1, 500, 4])
        // The limit counts results, not the moments behind them.
        #expect(Library.collapsing(candidates, limit: 1).map(\.frame?.id) == [1])
        #expect(Library.collapsing(candidates, limit: 1)[0].others.count == 2)
    }

    @Test func theModelsJudgmentDecidesTheOrderAndTheMomentShown() {
        // Entry 11 answers the query better than the first match in window A.
        let results = [
            result(1, title: "A", entry: 10, others: [result(2, title: "A", entry: 11)]),
            result(100, title: "B", entry: 20),
            result(200, title: "C", entry: 30),
        ]
        let ordered = RerankedOrder.order(results, probabilities: [10: 0.2, 11: 0.7, 20: 0.9])
        #expect(ordered.map(\.frame?.id) == [100, 2, 200])
        #expect(ordered[1].others.map(\.frame?.id) == [1])
    }

    @Test func pictureResultsKeepTheirPlaces() {
        var led = result(300, title: "D", entry: nil, picture: 0.8)
        led.isFoundByPicture = true
        let results = [
            result(1, title: "A", entry: 10), led, result(200, title: "C", entry: 30, picture: 0.6), result(400, title: "E", entry: 40),
        ]
        let ordered = RerankedOrder.order(results, probabilities: [10: 0.2, 30: 0.1, 40: 0.9])
        // The picture that led and the picture the model is sure of stay second and third;
        // the text's places are filled in the reranking model's order.
        #expect(ordered.map(\.frame?.id) == [400, 300, 200, 1])
        // The picture is called out only where it led.
        #expect(ordered.map(\.pictureBox) == [nil, box, nil, nil])
    }

    @Test func theJudgmentOrdersAndNeverRemoves() {
        let results = [result(1, title: "A", entry: 10), result(100, title: "B", entry: 20, picture: 0.3), result(200, title: "C", entry: nil)]
        let ordered = RerankedOrder.order(results, probabilities: [10: 0.004, 20: 0.1])
        // Nothing answers the query, and every result is still shown, in the model's order.
        #expect(ordered.map(\.frame?.id) == [100, 1, 200])
        // Each moment judged keeps the model's probability; one not judged has none.
        #expect(ordered.map(\.answerProbability) == [0.1, 0.004, nil])
    }

    @Test func theResultsJudgedCloseComeFirst() {
        // A keeps its place for the picture behind it. Only the moment shown counts as a close match.
        var led = result(300, title: "D", entry: nil, picture: 0.7)
        led.isFoundByPicture = true
        let results = [
            result(1, title: "A", entry: 10, others: [result(2, title: "A", entry: nil, picture: 0.9)]),
            result(100, title: "B", entry: 20), led, result(200, title: "C", entry: 30), result(400, title: "E", entry: nil),
        ]
        let ordered = RerankedOrder.order(results, probabilities: [10: 0.1, 20: 0.3, 30: 0.8])
        #expect(ordered.map(\.frame?.id) == [200, 300, 1, 100, 400])
        #expect(ordered.map(\.isJudgedClose) == [true, true, false, false, false])
        // The model's own decision point: a "yes" more likely than a "no".
        var even = result(500, title: "F", entry: 50)
        even.answerProbability = RerankedOrder.decisionProbability
        #expect(!even.isJudgedClose)
        even.answerProbability = 0.51
        #expect(even.isJudgedClose)
    }

    @Test func focusedDocumentPreservesMatchesBeyondBudgetAndFallsBackWhenNoWordMatches() throws {
        var lines = ["Safari", "Example Page"]
        lines += (0..<20).map { "filler line number \($0) with ordinary background text" }
        lines.append("target term alpha appears here")
        lines += (0..<6).map { "more middle filler text line \($0)" }
        lines.append("second term beta appears deep down")
        let document = lines.joined(separator: "\n")
        let words: (String) -> Int = { $0.split(whereSeparator: \.isWhitespace).count }

        let focused = try #require(RerankedOrder.focusedDocument(document, for: "alpha beta", budget: 25, measure: words))
        #expect(focused.contains("Safari"))
        #expect(focused.contains("alpha"))
        #expect(focused.contains("beta"))
        let alphaRange = try #require(focused.range(of: "alpha"))
        let betaRange = try #require(focused.range(of: "beta"))
        #expect(alphaRange.lowerBound < betaRange.lowerBound)
        // A smaller contextBudget caps surrounding filler expansion while keeping seeds and header.
        let compact = try #require(RerankedOrder.focusedDocument(document, for: "alpha beta", budget: 100, contextBudget: 20, measure: words))
        #expect(compact.contains("Safari") && compact.contains("alpha") && compact.contains("beta"))
        #expect(words(compact) < words(document))
        // A described query with no literal word overlap returns nil so the caller keeps the start.
        #expect(RerankedOrder.focusedDocument(document, for: "unrelated synonym", budget: 25, measure: words) == nil)
    }

    @Test func theModelsOrderIsCombinedWithTheSearchsOwn() {
        let results = (1...5 as ClosedRange<Int64>).map { id in
            result(id * 100, title: "W\(id)", entry: id * 10)
        }
        // A small difference between two scores does not overturn a strong word match, weak or close.
        let weak = RerankedOrder.order(results, probabilities: [10: 0.20, 20: 0.10, 30: 0.05, 40: 0.02, 50: 0.25])
        #expect(weak.first?.frame?.id == 100)
        let close = RerankedOrder.order(results, probabilities: [10: 0.65, 20: 0.10, 30: 0.05, 40: 0.02, 50: 0.95])
        #expect(close.prefix(2).compactMap(\.frame?.id) == [100, 500])
        // Only the last is close: it stands first whatever the search's own order.
        let one = RerankedOrder.order(results, probabilities: [10: 0.45, 20: 0.40, 30: 0.35, 40: 0.30, 50: 0.55])
        #expect(one.prefix(2).compactMap(\.frame?.id) == [500, 100])
    }

    @Test func ofTwoCloseLookAlikesTheVisibleMomentLeads() {
        var hidden = result(1, title: "Page", entry: 10)
        hidden.reasons = [.hiddenWindowText]
        let visible = result(2, title: "Page", entry: 11)
        hidden.others = [visible]
        let chosen = RerankedOrder.order([hidden], probabilities: [10: 0.85, 11: 0.70])
        #expect(chosen.first?.frame?.id == 2)
        #expect(chosen.first?.others.map(\.frame?.id) == [1])
    }

    /// Reads the real tokenizer when `TEST_RUNNER_RERANKER_MODEL_DIRECTORY` names the folder
    /// of an installed model.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RERANKER_MODEL_DIRECTORY"] != nil))
    func theTokenizerSplitsTextAsThePublishersDoes() throws {
        let directory = ProcessInfo.processInfo.environment["RERANKER_MODEL_DIRECTORY"]!
        let tokenizer = try RerankerTokenizer(contentsOf: RerankerModel.tokenizerURL(in: URL(fileURLWithPath: directory)))
        let text = "It's 3.14 o'clock — 東京で会議。\n  café <|im_end|>"
        // The publisher's tokenizer gives these, with its special tokens read as text.
        let expected: [Int32] = [2132, 594, 220, 18, 13, 16, 19, 297, 62410, 1959, 60596, 109, 46553, 16161, 36993, 101791, 8997, 220, 51950, 82639, 318, 6213, 91, 29]
        #expect(tokenizer.encode(text) == expected)
        #expect(Array(tokenizer.encode(text, limit: 5).prefix(5)) == Array(expected.prefix(5)))
        // The prompt's own special tokens are honoured where the app asks for them.
        #expect(tokenizer.encode("<|im_end|>", specialTokens: true) == [151645])
    }

    /// Runs the real model when `TEST_RUNNER_RERANKER_MODEL_DIRECTORY` names the folder of an
    /// installed one; the model is too large to keep with the tests.
    @Test(.timeLimit(.minutes(30)), .enabled(if: ProcessInfo.processInfo.environment["RERANKER_MODEL_DIRECTORY"] != nil))
    func theModelJudgesWhatAnswersAQuery() async throws {
        let reranker = Reranker(model: .standard)
        await reranker.setModel(directory: URL(fileURLWithPath: ProcessInfo.processInfo.environment["RERANKER_MODEL_DIRECTORY"]!))
        let flight = "Flights\nTAP flight TP 1351 to Lisbon departs at 12:05 from gate 12. Seat 14C."
        let bread = "Recipes\nFeed the sourdough starter twice a day and keep it warm"
        #expect(try await reranker.probability(query: "when does my flight to Lisbon depart", document: flight) > 0.5)
        #expect(try await reranker.probability(query: "when does my flight to Lisbon depart", document: bread) < 0.5)
        // Inputs of every length the file has a function for, and longer: the publisher's
        // prompt cut at the longest, with the end of the prompt kept.
        let lengths = RerankerModel.standard.inputLengths.sorted()
        var used: Set<Int> = []
        for count in [5, 25, 40, 200] {
            let document = String(repeating: "The departure board lists every flight from Lisbon this afternoon. ", count: count)
            let tokens = try await reranker.tokens(query: "flights from Lisbon", document: document)
            #expect(tokens.count <= lengths.last!)
            used.insert(try #require(lengths.first { $0 >= tokens.count }))
            #expect(try await reranker.probability(query: "flights from Lisbon", document: document) > 0.5, "\(count) sentences")
        }
        // Every function of the file ran.
        #expect(used == Set(lengths))
    }
}
