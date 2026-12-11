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

    @Test func theFirstVisitsAreJudgedBeforeTheirOtherMoments() {
        let results = [
            result(1, title: "A", entry: 10, others: [result(2, title: "A", entry: 11), result(3, title: "A", entry: 12)]),
            result(100, title: "B", entry: 20, others: [result(101, title: "B", entry: 10)]),
            result(200, title: "C", entry: nil),
        ]
        // Each visit's own entry first, then each visit's next moment; an entry is judged once.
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
        // The first stage showed visit A at the moment of entry 10; the moment of entry 11
        // answers the query better, and stands for the visit now.
        let results = [
            result(1, title: "A", entry: 10, others: [result(2, title: "A", entry: 11)]),
            result(100, title: "B", entry: 20),
            result(200, title: "C", entry: 30),
        ]
        let ordered = RerankedOrder.order(results, probabilities: [10: 0.2, 11: 0.7, 20: 0.9])
        #expect(ordered.map(\.frame?.id) == [100, 2, 200])
        #expect(ordered[1].others.map(\.frame?.id) == [1])
    }

    @Test func visitsOfPicturesKeepTheirPlaces() {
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
        // Visit A keeps its place for the picture among its moments, but the moment it shows
        // was judged not to answer; B and C were judged by their text, D by its picture alone.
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
        for count in [5, 25, 40, 200] {
            let document = String(repeating: "The departure board lists every flight from Lisbon this afternoon. ", count: count)
            let tokens = try await reranker.tokens(query: "flights from Lisbon", document: document)
            #expect(tokens.count <= RerankerModel.standard.inputLengths.max()!)
            #expect(try await reranker.probability(query: "flights from Lisbon", document: document) > 0.5, "\(count) sentences")
        }
    }
}
