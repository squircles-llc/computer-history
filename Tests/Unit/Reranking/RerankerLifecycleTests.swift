import Foundation
import Synchronization
import Testing
@testable import App

/// The ranking model's life in the app, with a stand-in for Core AI: it is specialized in the
/// background and no search waits for that, searches take turns, and whatever happens to the
/// model during a search, the search ends with an order or with its own, never with an error.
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
        var specializations = 0
        var runs = 0
        var running = 0
        var mostRunning = 0
        var failsSpecializations = 0
        var specializationGates: [Gate] = []
        var runGate: Gate?
        var logOdds: Float = 2
        var failsRuns = false

        func set(failsSpecializations: Int = 0, specializationGates: [Gate] = [], runGate: Gate? = nil, logOdds: Float = 2, failsRuns: Bool = false) {
            self.failsSpecializations = failsSpecializations
            self.specializationGates = specializationGates
            self.runGate = runGate
            self.logOdds = logOdds
            self.failsRuns = failsRuns
        }

        func specialize(_ url: URL) async throws {
            specializations += 1
            if !specializationGates.isEmpty { await specializationGates.removeFirst().wait() }
            try Task.checkCancellation()
            if failsSpecializations > 0 {
                failsSpecializations -= 1
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }

        func run() async throws -> Float {
            runs += 1
            running += 1
            mostRunning = max(mostRunning, running)
            defer { running -= 1 }
            await runGate?.wait()
            if failsRuns { throw CocoaError(.fileReadCorruptFile) }
            return logOdds
        }
    }

    /// Core AI's cache is looked up at once, so the stand-in keeps what was specialized where
    /// a synchronous lookup can read it.
    final class StandIn: RerankerRuntime, RerankerProgram, RerankerFunction, @unchecked Sendable {
        let record: Record
        private let lock = NSLock()
        private var specialized: Set<URL> = []
        private var forgotten: Set<URL> = []

        init(record: Record) { self.record = record }

        func specialized(_ url: URL) throws -> (any RerankerProgram)? {
            lock.withLock { specialized.contains(url) } ? self : nil
        }

        func specialize(_ url: URL) async throws -> any RerankerProgram {
            try await record.specialize(url)
            lock.withLock { _ = specialized.insert(url) }
            return self
        }

        func forget(_ url: URL) throws {
            lock.withLock {
                specialized.remove(url)
                forgotten.insert(url)
            }
        }

        var forgottenURLs: Set<URL> { lock.withLock { forgotten } }

        func function(forLength length: Int) throws -> any RerankerFunction {
            loads.withLock { $0 += 1 }
            return self
        }

        let loads = Mutex(0)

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

    @Test func aSearchDoesNotWaitForTheSpecializationAndJudgesOnceItEnded() async throws {
        let record = Record(), gate = Gate()
        await record.set(specializationGates: [gate])
        let reranker = Reranker(model: model, runtime: StandIn(record: record))
        await reranker.setModel(directory: try modelFolder())
        #expect(await reranker.isSpecializing)
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
        #expect(try await reranker.probabilities(of: documents, query: "bread") == nil)
        await gate.open()
        await reranker.waitForSpecialization()
        #expect(try await reranker.probabilities(of: documents, query: "flight")?.count == 2)
        // Started by the model being set; neither search started another.
        #expect(await record.specializations == 1)
    }

    @Test func aModelSpecializedBeforeIsNotSpecializedAgain() async throws {
        let record = Record(), standIn = StandIn(record: record), directory = try modelFolder()
        let first = Reranker(model: model, runtime: standIn)
        await first.setModel(directory: directory)
        await first.waitForSpecialization()
        // As after a relaunch.
        let second = Reranker(model: model, runtime: standIn)
        await second.setModel(directory: directory)
        #expect(await !second.isSpecializing)
        #expect(try await second.probabilities(of: documents, query: "flight")?.count == 2)
        #expect(await record.specializations == 1)
    }

    @Test func aFailedSpecializationIsTriedAgainOnlyAfterAWait() async throws {
        let record = Record()
        await record.set(failsSpecializations: 1)
        let reranker = Reranker(model: model, runtime: StandIn(record: record))
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
        #expect(await !reranker.isSpecializing)
        #expect(await record.specializations == 1)
    }

    @Test func aSpecializationOfAnEarlierModelIsCancelledAndCountsForNothing() async throws {
        let record = Record(), first = Gate(), second = Gate()
        await record.set(specializationGates: [first, second])
        let standIn = StandIn(record: record)
        let reranker = Reranker(model: model, runtime: standIn)
        let earlier = try modelFolder(), later = try modelFolder()
        await reranker.setModel(directory: earlier)
        while await record.specializations < 1 { try await Task.sleep(for: .milliseconds(5)) }
        await reranker.setModel(directory: later)
        await first.open()
        while await record.specializations < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try standIn.specialized(RerankerModel.modelURL(in: earlier)) == nil)
        #expect(await reranker.isSpecializing)
        await second.open()
        await reranker.waitForSpecialization()
        #expect(try await reranker.probabilities(of: documents, query: "flight")?.count == 2)
    }

    @Test func deletingTheModelMakesCoreAIForgetIt() async throws {
        let record = Record(), standIn = StandIn(record: record), directory = try modelFolder()
        let reranker = Reranker(model: model, runtime: standIn)
        await reranker.setModel(directory: directory)
        await reranker.waitForSpecialization()
        await reranker.deleteModel()
        #expect(standIn.forgottenURLs == [RerankerModel.modelURL(in: directory)])
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
    }

    @Test func aSearchKeepsWhatItLoadedWhenTheModelIsDeletedMeanwhile() async throws {
        let record = Record(), gate = Gate()
        let reranker = Reranker(model: model, runtime: StandIn(record: record))
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        await record.set(runGate: gate)
        let search = Task { try await reranker.probabilities(of: documents, query: "flight") }
        while await record.runs < 1 { try await Task.sleep(for: .milliseconds(5)) }
        await reranker.deleteModel()
        await gate.open()
        #expect(try await search.value?.count == 2)
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
    }

    @Test func aModelThatFailsDuringASearchLeavesTheSearchItsOwnOrder() async throws {
        let record = Record()
        let reranker = Reranker(model: model, runtime: StandIn(record: record))
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        await record.set(failsRuns: true)
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
    }

    @Test func aCancelledSearchIsCancelled() async throws {
        let record = Record(), gate = Gate()
        let reranker = Reranker(model: model, runtime: StandIn(record: record))
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        await record.set(runGate: gate)
        let search = Task { try await reranker.probabilities(of: documents, query: "flight") }
        while await record.runs < 1 { try await Task.sleep(for: .milliseconds(5)) }
        search.cancel()
        await gate.open()
        await #expect(throws: CancellationError.self) { try await search.value }
    }

    @Test func searchesTakeTurnsAndShareOneLoad() async throws {
        let record = Record(), gate = Gate()
        let standIn = StandIn(record: record)
        let reranker = Reranker(model: model, runtime: standIn)
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        await record.set(runGate: gate)
        async let first = reranker.probabilities(of: documents, query: "flight")
        async let second = reranker.probabilities(of: documents, query: "bread")
        while await record.runs < 1 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        // The second waits for the first's turn to end.
        #expect(await record.runs == 1)
        await gate.open()
        #expect(try await first?.count == 2)
        #expect(try await second?.count == 2)
        #expect(await record.mostRunning == 1)
        #expect(standIn.loads.withLock { $0 } == model.inputLengths.count)
    }

    @Test func aCancelledSearchWaitingForItsTurnGivesItUp() async throws {
        let record = Record(), gate = Gate()
        let reranker = Reranker(model: model, runtime: StandIn(record: record))
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        await record.set(runGate: gate)
        let first = Task { try await reranker.probabilities(of: documents, query: "flight") }
        while await record.runs < 1 { try await Task.sleep(for: .milliseconds(5)) }
        let waiting = Task { try await reranker.probabilities(of: documents, query: "bread") }
        try await Task.sleep(for: .milliseconds(20))
        waiting.cancel()
        // Cancelled while the first still runs.
        await #expect(throws: CancellationError.self) { try await waiting.value }
        await gate.open()
        #expect(try await first.value?.count == 2)
    }

    @Test func theModelIsReleasedAMinuteAfterTheLastSearchEnds() async throws {
        let record = Record(), gate = Gate()
        let standIn = StandIn(record: record)
        let reranker = Reranker(model: model, runtime: standIn, idleInterval: .milliseconds(100))
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        await record.set(runGate: gate)
        let search = Task { try await reranker.probabilities(of: documents, query: "flight") }
        // The search runs longer than the interval and still holds the model at its end.
        try await Task.sleep(for: .milliseconds(250))
        await gate.open()
        _ = try await search.value
        #expect(try await reranker.probabilities(of: documents, query: "flight")?.count == 2)
        #expect(standIn.loads.withLock { $0 } == model.inputLengths.count)
        try await Task.sleep(for: .milliseconds(400))
        #expect(try await reranker.probabilities(of: documents, query: "flight")?.count == 2)
        #expect(standIn.loads.withLock { $0 } == 2 * model.inputLengths.count)
    }

    @Test func aScoreThatIsNotANumberLeavesItsDocumentUnjudged() async throws {
        let record = Record()
        let reranker = Reranker(model: model, runtime: StandIn(record: record))
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        await record.set(logOdds: .nan)
        // No document judged at all: the search keeps its own order.
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
    }
}
