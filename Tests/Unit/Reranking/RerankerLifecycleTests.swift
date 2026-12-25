import Foundation
import Testing
@testable import App

/// The ranking model's life in the app, with a stand-in for Core AI: its file is opened in the
/// background, a search waits for that only briefly, and whatever happens to the model during
/// a search, the search ends with an order or with its own, never with an error.
@Suite(.temporaryFolder) struct RerankerLifecycleTests {
    /// A one-way signal that tasks can wait for.
    actor Gate {
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiting.append($0) }
        }

        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    /// Counts what happens to it, and does what a test asks.
    actor Record {
        var openings = 0
        var runs = 0
        var failsOpenings = 0
        var openingGate: Gate?
        var runGate: Gate?
        var logOdds: Float = 2
        var failsRuns = false

        func set(failsOpenings: Int = 0, openingGate: Gate? = nil, runGate: Gate? = nil, logOdds: Float = 2, failsRuns: Bool = false) {
            self.failsOpenings = failsOpenings
            self.openingGate = openingGate
            self.runGate = runGate
            self.logOdds = logOdds
            self.failsRuns = failsRuns
        }

        func opening() async throws {
            openings += 1
            await openingGate?.wait()
            if failsOpenings > 0 {
                failsOpenings -= 1
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }

        func run() async throws -> Float {
            runs += 1
            await runGate?.wait()
            if failsRuns { throw CocoaError(.fileReadCorruptFile) }
            return logOdds
        }
    }

    struct StandIn: RerankerRuntime, RerankerProgram, RerankerFunction {
        let record: Record

        func open(_ url: URL) async throws -> any RerankerProgram {
            try await record.opening()
            return self
        }

        func function(forLength length: Int) throws -> any RerankerFunction { self }

        func logOdds(identifiers: [Int32], last: [Float16]) async throws -> Float {
            try await record.run()
        }
    }

    /// A model folder with a tokenizer of single bytes, which is enough for the prompt.
    private func modelFolder() throws -> URL {
        let directory = TemporaryFolder.current.appending(path: "model-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vocabulary = Dictionary(uniqueKeysWithValues: RerankerTokenizer.byteCharacters.enumerated().map { (String($0.element), $0.offset) })
        let file: [String: Any] = [
            "normalizer": ["type": "NFC"],
            "pre_tokenizer": ["type": "Sequence", "pretokenizers": [["type": "Split", "pattern": ["Regex": "."]], ["type": "ByteLevel"]]],
            "model": ["type": "BPE", "vocab": vocabulary, "merges": [[String]]()],
            "added_tokens": [["id": 256, "content": RerankerModel.paddingToken]],
        ]
        try JSONSerialization.data(withJSONObject: file).write(to: RerankerModel.tokenizerURL(in: directory))
        return directory
    }

    private let model = RerankerModel(identifier: "stand-in", inputLengths: [1024, 2048])
    private let documents = [Reranker.Document(entry: 1, text: "a flight to Lisbon", prefersCompact: false), Reranker.Document(entry: 2, text: "bread", prefersCompact: false)]

    private func reranker(_ record: Record, openingLimit: Duration = .seconds(5), idleInterval: Duration = .seconds(60)) -> Reranker {
        Reranker(model: model, runtime: StandIn(record: record), openingLimit: openingLimit, idleInterval: idleInterval)
    }

    @Test func aSearchJudgesWithTheModelOpenedInTheBackground() async throws {
        let record = Record()
        let reranker = reranker(record)
        await reranker.setModel(directory: try modelFolder())
        let probabilities = try #require(try await reranker.probabilities(of: documents, query: "flight"))
        #expect(probabilities.count == 2)
        #expect(await record.openings == 1)
    }

    @Test func aSearchDoesNotWaitForASlowOpeningWhichGoesOn() async throws {
        let record = Record(), gate = Gate()
        await record.set(openingGate: gate)
        let reranker = reranker(record, openingLimit: .milliseconds(50))
        await reranker.setModel(directory: try modelFolder())
        let started = ContinuousClock.now
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
        #expect(ContinuousClock.now - started < .seconds(2))
        await gate.open()
        while await !reranker.isOpen { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await reranker.probabilities(of: documents, query: "flight")?.count == 2)
        // The search and the background shared one opening.
        #expect(await record.openings == 1)
    }

    @Test func anOpeningThatFailedIsTriedAgainByTheNextSearch() async throws {
        let record = Record()
        await record.set(failsOpenings: 1)
        let reranker = reranker(record)
        await reranker.setModel(directory: try modelFolder())
        while await record.openings < 1 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await !reranker.isOpen)
        #expect(try await reranker.probabilities(of: documents, query: "flight")?.count == 2)
        #expect(await record.openings == 2)
    }

    @Test func aReleaseDoesNotEndAnOpeningUnderWay() async throws {
        let record = Record(), gate = Gate()
        await record.set(openingGate: gate)
        let reranker = reranker(record, openingLimit: .milliseconds(20), idleInterval: .milliseconds(20))
        await reranker.setModel(directory: try modelFolder())
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
        // Past the idle interval, then the opening ends.
        try await Task.sleep(for: .milliseconds(100))
        await gate.open()
        while await !reranker.isOpen { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await record.openings == 1)
    }

    @Test func aSearchKeepsWhatItLoadedWhenTheModelIsDeletedMeanwhile() async throws {
        let record = Record(), gate = Gate()
        await record.set(runGate: gate)
        let reranker = reranker(record)
        await reranker.setModel(directory: try modelFolder())
        let search = Task { try await reranker.probabilities(of: documents, query: "flight") }
        while await record.runs < 1 { try await Task.sleep(for: .milliseconds(5)) }
        await reranker.setModel(directory: nil)
        await gate.open()
        #expect(try await search.value?.count == 2)
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
    }

    @Test func aModelThatFailsDuringASearchLeavesTheSearchItsOwnOrder() async throws {
        let record = Record()
        await record.set(failsRuns: true)
        let reranker = reranker(record)
        await reranker.setModel(directory: try modelFolder())
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
    }

    @Test func aCancelledSearchIsCancelled() async throws {
        let record = Record(), gate = Gate()
        await record.set(runGate: gate)
        let reranker = reranker(record)
        await reranker.setModel(directory: try modelFolder())
        let search = Task { try await reranker.probabilities(of: documents, query: "flight") }
        while await record.runs < 1 { try await Task.sleep(for: .milliseconds(5)) }
        search.cancel()
        await gate.open()
        await #expect(throws: CancellationError.self) { try await search.value }
    }

    @Test func anOpeningOfAnEarlierModelDoesNotCountForTheNewOne() async throws {
        let record = Record(), gate = Gate()
        await record.set(openingGate: gate)
        let reranker = reranker(record, openingLimit: .milliseconds(20))
        await reranker.setModel(directory: try modelFolder())
        await reranker.setModel(directory: nil)
        await reranker.setModel(directory: try modelFolder())
        while await record.openings < 2 { try await Task.sleep(for: .milliseconds(5)) }
        // Both openings wait at the gate; the first ends first, for a model no longer set.
        await gate.open()
        while await !reranker.isOpen { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try await reranker.probabilities(of: documents, query: "flight")?.count == 2)
    }

    @Test func twoSearchesAtOnceShareOneOpeningAndOneLoad() async throws {
        let record = Record(), gate = Gate()
        await record.set(openingGate: gate)
        let reranker = reranker(record)
        await reranker.setModel(directory: try modelFolder())
        async let first = reranker.probabilities(of: documents, query: "flight")
        async let second = reranker.probabilities(of: documents, query: "bread")
        try await Task.sleep(for: .milliseconds(20))
        await gate.open()
        #expect(try await first?.count == 2)
        #expect(try await second?.count == 2)
        #expect(await record.openings == 1)
    }

    @Test func aScoreThatIsNotANumberLeavesItsDocumentUnjudged() async throws {
        let record = Record()
        await record.set(logOdds: .nan)
        let reranker = reranker(record)
        await reranker.setModel(directory: try modelFolder())
        #expect(try await reranker.probabilities(of: documents, query: "flight") == [:])
    }
}
