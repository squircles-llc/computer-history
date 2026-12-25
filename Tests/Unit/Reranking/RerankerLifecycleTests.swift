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
    final class StandIn: RerankerRuntime, RerankerProgram, @unchecked Sendable {
        let record: Record
        private let lock = NSLock()
        private var specialized: Set<URL> = []
        private var forgotten: Set<URL> = []

        init(record: Record) { self.record = record }

        func specialized(_ url: URL) throws -> (any RerankerProgram)? {
            lock.withLock { specialized.contains(url) } ? self : nil
        }

        /// Whether a specialization's result is kept, as Core AI may not when the disk is full.
        let keeps = Mutex(true)
        /// Whether what was kept fails to load.
        let damaged = Mutex(false)

        func specialize(_ url: URL) async throws -> any RerankerProgram {
            try await record.specialize(url)
            if keeps.withLock({ $0 }) { lock.withLock { _ = specialized.insert(url) } }
            return self
        }

        /// As macOS purges Core AI's cache.
        func purge() {
            lock.withLock { specialized.removeAll() }
        }

        func forget(_ url: URL) throws {
            lock.withLock {
                specialized.remove(url)
                forgotten.insert(url)
            }
        }

        var forgottenURLs: Set<URL> { lock.withLock { forgotten } }

        func function(forLength length: Int) throws -> any RerankerFunction {
            if damaged.withLock({ $0 }) { throw CocoaError(.fileReadCorruptFile) }
            loads.withLock { $0 += 1 }
            held.withLock { $0 += 1 }
            return Function(program: self)
        }

        let loads = Mutex(0)
        /// The functions that something still holds.
        let held = Mutex(0)

        /// Waits until nothing holds a function: the model has been released, however late
        /// a busy Mac runs the release once its time has come. A test that waits here has a
        /// time limit, which a model never released exceeds.
        func waitForRelease() async throws {
            while held.withLock({ $0 }) > 0 { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    /// A loaded function, which tells its program when it goes.
    final class Function: RerankerFunction {
        private let program: StandIn

        init(program: StandIn) { self.program = program }

        deinit { program.held.withLock { $0 -= 1 } }

        func logOdds(identifiers: [Int32], last: [Float16]) async throws -> Float {
            try await program.record.run()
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

    /// A clock that moves only when a test moves it, and the waits for it, which end when it
    /// reaches their time.
    final class Clock: Sendable {
        private let state = Mutex<(instant: ContinuousClock.Instant, waits: [(until: ContinuousClock.Instant, continuation: CheckedContinuation<Void, Never>)])>(
            (ContinuousClock.now, [])
        )

        func now() -> ContinuousClock.Instant { state.withLock { $0.instant } }

        func advance(by duration: Duration) {
            let ended = state.withLock { state in
                state.instant += duration
                let now = state.instant
                let ended = state.waits.filter { $0.until <= now }
                state.waits.removeAll { $0.until <= now }
                return ended
            }
            ended.forEach { $0.continuation.resume() }
        }

        func sleep(until instant: ContinuousClock.Instant) async {
            await withCheckedContinuation { continuation in
                let hasPassed = state.withLock { state in
                    guard state.instant < instant else { return true }
                    state.waits.append((instant, continuation))
                    return false
                }
                if hasPassed { continuation.resume() }
            }
        }
    }

    /// Searches until one has started a specialization, or none does.
    private func search(_ reranker: Reranker) async throws -> [Int64: Float]? {
        let found = try await reranker.probabilities(of: documents, query: "flight")
        await reranker.waitForSpecialization()
        return found
    }

    @Test func aFailedSpecializationIsTriedAgainAfterAMinuteThenTwiceAsLongEachTime() async throws {
        let record = Record(), clock = Clock()
        await record.set(failsSpecializations: 3)
        let reranker = Reranker(model: model, runtime: StandIn(record: record), now: clock.now)
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        for (failures, wait) in [(1, 60), (2, 120), (3, 240)] {
            #expect(await record.specializations == failures)
            clock.advance(by: .seconds(wait - 1))
            #expect(try await search(reranker) == nil)
            #expect(await record.specializations == failures, "not before \(wait) s")
            clock.advance(by: .seconds(1))
            _ = try await search(reranker)
        }
        // The fourth try succeeded.
        #expect(await record.specializations == 4)
        #expect(try await search(reranker)?.count == 2)
    }

    @Test func aSpecializationCoreAIDidNotKeepCountsAsAFailure() async throws {
        let record = Record(), clock = Clock(), standIn = StandIn(record: record)
        standIn.keeps.withLock { $0 = false }
        let reranker = Reranker(model: model, runtime: standIn, now: clock.now)
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        #expect(try await search(reranker) == nil)
        #expect(await record.specializations == 1)
        standIn.keeps.withLock { $0 = true }
        clock.advance(by: .seconds(60))
        #expect(try await search(reranker) == nil)
        #expect(await record.specializations == 2)
        #expect(try await search(reranker)?.count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func aModelPurgedWhileTheAppRunsIsSpecializedAgain() async throws {
        let record = Record(), clock = Clock(), standIn = StandIn(record: record)
        let reranker = Reranker(model: model, runtime: standIn, now: clock.now, sleep: clock.sleep)
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        #expect(try await search(reranker)?.count == 2)
        clock.advance(by: Reranker.idleInterval)
        try await standIn.waitForRelease()
        standIn.purge()
        #expect(try await search(reranker) == nil)
        #expect(await record.specializations == 2)
        #expect(try await search(reranker)?.count == 2)
    }

    @Test func aDamagedCacheEntryIsForgottenAndSpecializedAgainAfterAWait() async throws {
        let record = Record(), clock = Clock(), standIn = StandIn(record: record), directory = try modelFolder()
        let reranker = Reranker(model: model, runtime: standIn, now: clock.now)
        await reranker.setModel(directory: directory)
        await reranker.waitForSpecialization()
        standIn.damaged.withLock { $0 = true }
        #expect(try await search(reranker) == nil)
        #expect(standIn.forgottenURLs == [RerankerModel.modelURL(in: directory)])
        standIn.damaged.withLock { $0 = false }
        #expect(try await search(reranker) == nil)
        #expect(await record.specializations == 1)
        clock.advance(by: .seconds(60))
        #expect(try await search(reranker) == nil)
        #expect(await record.specializations == 2)
        #expect(try await search(reranker)?.count == 2)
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
        reranker.forgetSpecialized(in: directory)
        await reranker.setModel(directory: nil)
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
        await reranker.setModel(directory: nil)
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
        // A third search after it waits for the first alone, and then runs.
        let third = Task { try await reranker.probabilities(of: documents, query: "bread") }
        try await Task.sleep(for: .milliseconds(20))
        #expect(await record.runs == 1)
        await gate.open()
        #expect(try await first.value?.count == 2)
        #expect(try await third.value?.count == 2)
        #expect(await record.mostRunning == 1)
    }

    @Test(.timeLimit(.minutes(1))) func theModelIsReleasedAMinuteAfterTheLastSearchEnds() async throws {
        let record = Record(), gate = Gate(), clock = Clock()
        let standIn = StandIn(record: record)
        let reranker = Reranker(model: model, runtime: standIn, now: clock.now, sleep: clock.sleep)
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        await record.set(runGate: gate)
        let search = Task { try await reranker.probabilities(of: documents, query: "flight") }
        // The search runs longer than the interval and still holds the model at its end.
        while await record.runs < 1 { try await Task.sleep(for: .milliseconds(5)) }
        clock.advance(by: Reranker.idleInterval * 2)
        await gate.open()
        _ = try await search.value
        clock.advance(by: Reranker.idleInterval - .seconds(1))
        #expect(try await reranker.probabilities(of: documents, query: "flight")?.count == 2)
        #expect(standIn.loads.withLock { $0 } == model.inputLengths.count)
        clock.advance(by: Reranker.idleInterval)
        try await standIn.waitForRelease()
        #expect(try await reranker.probabilities(of: documents, query: "flight")?.count == 2)
        #expect(standIn.loads.withLock { $0 } == 2 * model.inputLengths.count)
    }

    @Test(.timeLimit(.minutes(1))) func aHeldModelIsLoadedAtOnceAndKeptUntilLetGo() async throws {
        let standIn = StandIn(record: Record()), clock = Clock()
        let reranker = Reranker(model: model, runtime: standIn, now: clock.now, sleep: clock.sleep)
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        await reranker.hold()
        #expect(standIn.loads.withLock { $0 } == model.inputLengths.count)
        // Held for longer than the interval, with a search in between: never released.
        clock.advance(by: Reranker.idleInterval * 2)
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await reranker.probabilities(of: documents, query: "flight")?.count == 2)
        clock.advance(by: Reranker.idleInterval * 2)
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await reranker.probabilities(of: documents, query: "flight")?.count == 2)
        #expect(standIn.loads.withLock { $0 } == model.inputLengths.count)
        // Let go, it is released once the interval has passed.
        await reranker.letGo()
        clock.advance(by: Reranker.idleInterval)
        try await standIn.waitForRelease()
        #expect(try await reranker.probabilities(of: documents, query: "flight")?.count == 2)
        #expect(standIn.loads.withLock { $0 } == 2 * model.inputLengths.count)
    }

    @Test(arguments: [Float.infinity, -.infinity])
    func anInfiniteScoreLeavesItsDocumentUnjudged(_ logOdds: Float) async throws {
        let record = Record()
        let reranker = Reranker(model: model, runtime: StandIn(record: record))
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        await record.set(logOdds: logOdds)
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
    }

    @Test func aModelThatFailedIsLoadedAgainByTheNextSearch() async throws {
        let record = Record(), standIn = StandIn(record: record)
        let reranker = Reranker(model: model, runtime: standIn)
        await reranker.setModel(directory: try modelFolder())
        await reranker.waitForSpecialization()
        await record.set(failsRuns: true)
        #expect(try await reranker.probabilities(of: documents, query: "flight") == nil)
        await record.set()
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
