import CoreGraphics
import CoreML
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import App

@Suite(.temporaryFolder)
struct SemanticSearchTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// A library with three screens: two mention "budget", one is about money in other words.
    private func makeLibrary() async throws -> (Library, URL) {
        let directory = TemporaryFolder.current.appending(path: "SemanticSearchTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
        let screens: [(String, String, CGFloat)] = [
            ("a", "budget for the quarter", 0.1), ("b", "the budget meeting moved", 0.3), ("c", "spending plan and costs", 0.5),
        ]
        for (offset, (app, text, width)) in screens.enumerated() {
            let id = Int64(offset + 1)
            let date = start.addingTimeInterval(Double(offset) * 3600)
            try await library.insert(frontWindow(
                id: id, bundleID: app, appName: app, windowTitle: "Window \(id)", url: nil, displayID: 1, startDate: date, endDate: date
            ))
            try await library.insert(
                FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id), windowSpanID: id))
            let content = FrameContent(lines: [
                FrameContent.Line(text: text, box: CGRect(x: 0.1, y: 0.1, width: width, height: 0.02)),
            ]).partitioned(byFrontWindow: CGRect(x: 0, y: 0, width: 1, height: 1))
            try await library.setReading(content.reading, forFrame: id)
        }
        return (library, directory)
    }

    @MainActor @Test func anInterruptedDeletionRemovesVectorsAtNextLaunchWithoutAModel() async throws {
        let (library, directory) = try await makeLibrary()
        let folder = library.location.entryVectorsDirectory.appending(path: "saved")
        do {
            let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
            try store.append([(identifier: 1, vector: Data(repeating: 1, count: 64))])
            try store.synchronize()
        }
        try await library.deleteAll().requireComplete()
        try await library.close()
        let reopened = try Library(location: LibraryLocation(directory: directory))
        #expect(try await reopened.pendingEntryRemoval() != nil)
        let defaults = try #require(UserDefaults(suiteName: "SemanticSearchTests-\(UUID().uuidString)"))
        let services = await AppServices(
            preferences: Preferences(defaults: defaults), library: reopened, seeds: try await reopened.identifierSeeds(), system: .test()
        )
        #expect(services.searchModel.state == .notDownloaded)
        #expect(try await reopened.pendingEntryRemoval() == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        try await reopened.close()
    }

    /// A failure reading the store must leave both the files and the obligation to
    /// clean them up. Entries can have more than one vector, including on a retry.
    @Test func aFailedRemovalKeepsItsNoteAndRetriesWithoutLosingNewVectors() async throws {
        let (library, _) = try await makeLibrary()
        let old = try #require(try await library.entryIdentifiers(after: 0, upTo: .max, limit: 1).first)
        try await library.deleteAll().requireComplete()
        let token = try #require(try await library.pendingEntryRemoval())
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.insert(FrameRecord(id: 4, date: start, chunkID: 2, chunkIndex: 0, windowSpanID: nil))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "New entry")]), forFrame: 4)
        let new = try #require(try await library.entryIdentifiers(after: old, upTo: .max, limit: 1).first)
        let folder = library.location.entryVectorsDirectory.appending(path: "saved")
        let vectors = folder.appending(path: "vectors")
        let first = Data(repeating: 42, count: 64), second = Data(repeating: 43, count: 64)
        let gone = Data(repeating: 1, count: 64)
        do {
            let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
            try store.append([(identifier: old, vector: gone), (identifier: new, vector: first), (identifier: new, vector: second)])
            try store.synchronize()
        }
        let state = folder.appending(path: "state")
        let saved = try Data(contentsOf: state)
        try FileManager.default.removeItem(at: state)
        let index = SemanticIndex(library: library)
        await #expect(throws: CocoaError.self) { try await index.finishRemovalIfNeeded() }
        #expect(try await library.pendingEntryRemoval() == token)
        #expect(try Data(contentsOf: vectors) == gone + first + second)

        try saved.write(to: state)
        try await index.finishRemovalIfNeeded()
        #expect(try await library.pendingEntryRemoval() == nil)
        let reopened = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
        #expect(try reopened.verify() == 0)
        #expect(reopened.storedIdentifiers == [new])
        let remaining = try Data(contentsOf: vectors)
        #expect(remaining == first + second || remaining == second + first)
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1))) func aResetRejectsSuspendedEmbeddingsAndKeepsNewEntriesOnRetry() async throws {
        let (library, directory) = try await makeLibrary()
        let folder = directory.appending(path: "vectors-for-test")
        let held = TestSuspension()
        defer { held.release() }
        let index = SemanticIndex(library: library, store: try VectorStore(directory: folder, format: .signedBytes, dimension: 64)) { _, _ in
            await held.suspendOnce()
            return [[Float](repeating: 0.125, count: 64)]
        }
        let work = Task { await index.indexWaiting(shouldDefer: { false }) }
        try await held.waitForArrival(during: work)
        try await library.deleteAll().requireComplete()
        try await index.reset()
        held.release()
        _ = await work.value
        #expect(try Data(contentsOf: folder.appending(path: "identifiers")).isEmpty)
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.insert(FrameRecord(id: 4, date: start, chunkID: 2, chunkIndex: 0, windowSpanID: nil))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "New entry")]), forFrame: 4)
        await index.indexRecent()
        _ = await index.indexWaiting(shouldDefer: { false })
        let before = try Data(contentsOf: folder.appending(path: "identifiers"))
        #expect(!before.isEmpty)
        try await index.reset()
        #expect(try Data(contentsOf: folder.appending(path: "identifiers")) == before)
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1))) func relatedEntriesJoinWordMatchesAndAgreementRisesToTheTop() async throws {
        let (library, _) = try await makeLibrary()
        let query = SearchQuery(text: "budget")
        #expect(Set(try await library.search(query).map(\.frame?.id)) == [1, 2])

        // The index finds the screen without the word, and prefers the second of the two with it.
        // Each window made the entry of its title, then each screen that of its text: the texts are entries 2, 4 and 6.
        let related = [RelatedEntry(entryID: 6, score: 0.8), RelatedEntry(entryID: 4, score: 0.75)]
        let merged = try await library.search(query) { _, _ in related }
        #expect(merged.count == 3)
        #expect(merged.first?.frame?.id == 2)
        #expect(Set(merged.map(\.frame?.id)) == [1, 2, 3])
        #expect(merged.first { $0.frame?.id == 3 }?.matches.isEmpty == true)

        // Apps apply to related entries too, even those that the semantic index gave from
        // outside them, and one that is gone is passed over.
        let filtered = try await library.search(SearchQuery(text: "budget", bundleIDs: ["a"])) { _, _ in
            related + [RelatedEntry(entryID: 99, score: 0.7)]
        }
        #expect(filtered.map(\.frame?.id) == [1])
    }

    /// A text the semantic index gives that holds only some of the words is found by its
    /// meaning alone while another text holds every word, as the word order counts it; it
    /// is found by its words when no text holds every word.
    @Test(.timeLimit(.minutes(1))) func aTextHoldingSomeWordsIsFoundByMeaningWhileAnotherHoldsEvery() async throws {
        let (library, _) = try await makeLibrary()
        // Entry 2 is "budget for the quarter", entry 4 "the budget meeting moved".
        let related = [RelatedEntry(entryID: 2, score: 0.8)]
        let both = try await library.search(SearchQuery(text: "budget meeting")) { _, _ in related }
        #expect(both.first { $0.frame?.id == 1 }?.reasons.contains(.similarWording) == true)
        #expect(both.first { $0.frame?.id == 2 }?.reasons.contains(.similarWording) == false)
        let any = try await library.search(SearchQuery(text: "budget lunch")) { _, _ in related }
        #expect(any.first { $0.frame?.id == 1 }?.reasons.contains(.similarWording) == false)
    }

    @Test(.timeLimit(.minutes(1))) func describedQueryWithStopwordOverlapSurfacesMeaningAbovePartialWordFallback() async throws {
        let directory = TemporaryFolder.current.appending(path: "SemanticSearchTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
        let screens: [(String, String, CGFloat)] = [
            ("a", "the quarterly schedule", 0.1),
            ("b", "the weekly status", 0.3),
            ("c", "cetacean ocean migration", 0.5),
        ]
        for (offset, (app, text, width)) in screens.enumerated() {
            let id = Int64(offset + 1)
            let date = start.addingTimeInterval(Double(offset) * 3600)
            try await library.insert(frontWindow(
                id: id, bundleID: app, appName: app, windowTitle: "Window \(id)", url: nil, displayID: 1, startDate: date, endDate: date
            ))
            try await library.insert(FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id), windowSpanID: id))
            let content = FrameContent(lines: [
                FrameContent.Line(text: text, box: CGRect(x: 0.1, y: 0.1, width: width, height: 0.02)),
            ]).partitioned(byFrontWindow: CGRect(x: 0, y: 0, width: 1, height: 1))
            try await library.setReading(content.reading, forFrame: id)
        }
        // Entry 6 is frame 3 ("cetacean ocean migration"); frames 1 and 2 match only the common word "the".
        let found = try await library.search(SearchQuery(text: "the whales")) { _, _ in [RelatedEntry(entryID: 6, score: 0.85)] }
        #expect(found.first?.frame?.id == 3)
        #expect(found.first?.reasons.contains(.similarWording) == true)
    }

    @Test(.timeLimit(.minutes(1))) func semanticRepresentativeKeepsHighestCosinePassageOverWeakerVisiblePassage() async throws {
        let directory = TemporaryFolder.current.appending(path: "SemanticSearchTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: 10, byteCount: 0)
        try await library.insert(frontWindow(
            id: 1, bundleID: "a", appName: "Browser", windowTitle: "News", url: nil,
            displayID: 1, startDate: start, endDate: start.addingTimeInterval(50)
        ))
        _ = try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device,
            startDate: start.addingTimeInterval(0.5), endDate: start.addingTimeInterval(50),
            resolution: 0, identifier: nil,
            value: StateReading.encoded(WindowContentValue(bundleID: "a", reading: nil, elementCount: 1, isTruncated: nil)),
            source: "test"
        ), text: TextReading(windowLines: ["detailed bridge collapse report"]))
        try await library.insert(FrameRecord(id: 1, date: start.addingTimeInterval(1), chunkID: 1, chunkIndex: 1, windowSpanID: 1))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "generic front banner")]), forFrame: 1)

        let texts = try await library.entryTexts(after: 0, upTo: .max, limit: 10)
        let axEntry = try #require(texts.first { $0.passage?.contains("bridge") == true }?.id)
        let recEntry = try #require(texts.first { $0.passage?.contains("banner") == true }?.id)
        let found = try await library.search(SearchQuery(text: "viaduct failure")) { _, _ in
            [RelatedEntry(entryID: axEntry, score: 0.88), RelatedEntry(entryID: recEntry, score: 0.52)]
        }
        #expect(found.first?.frame?.id == 1)
        #expect(found.first?.entryID == axEntry)
    }

    /// Runs the real model when `TEST_RUNNER_EMBEDDING_MODEL_DIRECTORY` names the folder of
    /// an installed one; the model is too large to keep with the tests. Passages and queries
    /// are embedded on the units the app uses for each: passages on the Neural Engine, queries
    /// on the processor.
    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["EMBEDDING_MODEL_DIRECTORY"] != nil))
    func theModelPlacesTextNearQueriesAboutIt() async throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["EMBEDDING_MODEL_DIRECTORY"]!)
        let embedder = TextEmbedder(directory: directory, inputLengths: EmbeddingModel.standard.inputLengths, computeUnits: .cpuAndNeuralEngine)
        let queryEmbedder = TextEmbedder(directory: directory, inputLengths: EmbeddingModel.standard.inputLengths, computeUnits: .cpuOnly)
        let passages = [
            (title: "Recipes", text: "Feed the sourdough starter twice a day and keep it warm"),
            (title: "zsh", text: "git rebase --interactive origin/main"),
            (title: "Flights", text: "Departure from Lisbon at noon, seat 14C"),
        ]
        let folder = TemporaryFolder.current.appending(path: "SemanticSearchTests-\(UUID().uuidString)")
        let index = try VectorStore(directory: folder, format: .signedBytes, dimension: EmbeddingModel.dimension)
        for (offset, passage) in passages.enumerated() {
            let vectors = try await embedder.embed(passage: passage.text, title: passage.title)
            #expect(vectors.count == 1 && vectors[0].count == EmbeddingModel.dimension)
            try index.append([(Int64(offset + 1), VectorStore.quantized(vectors[0]))])
        }
        for (query, expected) in [("how do I bake bread", 1), ("version control command", 2), ("when does my plane leave", 3)] {
            let vector = try await queryEmbedder.embed(query: query)
            let hits = index.nearest(to: vector, limit: 3)
            #expect(hits.first?.identifier == Int64(expected), "\(query): \(hits)")
            // The processor gives the vector the other units give.
            let elsewhere = try await embedder.embed(query: query)
            let cosine = zip(vector, elsewhere).reduce(0) { $0 + $1.0 * $1.1 }
            #expect(cosine > 0.999, "\(query): \(cosine)")
        }
        // Texts of every length the model's file has a function for: each function loads, and
        // gives on the processor the vector it gives on the Neural Engine.
        for count in [6, 12, 30] {
            let text = String(repeating: "The departure board lists every flight from Lisbon this afternoon. ", count: count)
            let vector = try await queryEmbedder.embed(query: text)
            let elsewhere = try await embedder.embed(query: text)
            let cosine = zip(vector, elsewhere).reduce(0) { $0 + $1.0 * $1.1 }
            #expect(cosine > 0.999, "\(count) sentences: \(cosine)")
        }
        // A passage longer than the model reads at once is read in windows, and what stands
        // at its end is found as well as what stands at its start.
        let filler = String(repeating: "天气预报说明天会下雨，请记得带伞。", count: 60)
        let long = "关于酸面包的做法：每天喂两次酵种。" + filler + "从里斯本出发的航班在中午起飞，座位是十四C。"
        // Its title, longer than the model is given, is cut, and every window has room for text.
        let windows = try await embedder.embed(passage: long, title: String(repeating: "A very long title of a window. ", count: 40))
        #expect(windows.count > 1)
        // Texts given together, run in the order of their lengths, get the vectors each gets alone.
        let together = [
            EntryText(id: 1, passage: filler), EntryText(id: 2, title: "Flights", passage: "Seat 14C"), EntryText(id: 3, passage: long),
            EntryText(id: 4, title: "Lisbon", passage: String(repeating: "The departure board lists every flight. ", count: 12)),
        ]
        let batch = await embedder.embed(passages: together) { false }.vectors
        #expect(batch.count == together.count)
        for (offset, entry) in together.enumerated() {
            #expect(batch[offset] == (try await embedder.embed(passage: entry.content, title: entry.title)))
        }
        #expect(await embedder.embed(passages: together) { true }.vectors.isEmpty)
        // A batch that comes while a large one is made ends before that one goes on: each
        // loads a function it needs once, and the large one those again that it had left.
        let many = (0..<400).map { EntryText(id: Int64($0), passage: String(repeating: "word \($0) ", count: [4, 60, 120, 400][$0 % 4])) }
        let loads = await embedder.loadCount
        let asked = Mutex(0)
        let (starts, start) = AsyncStream.makeStream(of: Void.self)
        let large = Task {
            await embedder.embed(passages: many) {
                // One question for each text while they are cut into tokens, then one for each row.
                if asked.withLock({ $0 += 1; return $0 }) == many.count + 20 { start.yield() }
                return false
            }
        }
        for await _ in starts { break }
        let before = asked.withLock { $0 }
        #expect(await embedder.embed(passages: together, goesFirst: true) { false }.vectors.count == together.count)
        #expect(asked.withLock { $0 } - before < 20)
        #expect(await large.value.vectors.count == many.count)
        #expect(await embedder.loadCount - loads <= 3 * EmbeddingModel.standard.inputLengths.count)
        let store = try VectorStore(directory: folder.appending(path: "long"), format: .signedBytes, dimension: EmbeddingModel.dimension)
        try store.append(windows.map { (Int64(9), VectorStore.quantized($0)) } + [(Int64(10), VectorStore.quantized(try await embedder.embed(passage: filler, title: nil)[0]))])
        let plane = store.nearest(to: try await queryEmbedder.embed(query: "when does my plane leave Lisbon"), limit: 2)
        #expect(plane.first?.identifier == 9)
    }

    /// With the real model (see above): the entries found without a vector are made as catch-up, at the priority
    /// it is asked at, and an entry recorded afterwards by the live pass.
    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["EMBEDDING_MODEL_DIRECTORY"] != nil))
    func vectorsAreMadeAsCatchUpAndAsLiveWork() async throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["EMBEDDING_MODEL_DIRECTORY"]!)
        let (library, _) = try await makeLibrary()
        let index = SemanticIndex(library: library)
        await index.setModel(.standard, installed: (directory, try await EmbeddingModel.standard.provenance(in: directory)))
        await index.indexRecent()
        let total = try await library.entryCount(after: 0)
        #expect(try await index.stage() == .counted(.init(done: 0, total: total)))
        let isDone = await Task(priority: .background) { await index.indexWaiting(shouldDefer: { false }) }.value
        #expect(isDone)
        #expect(try await index.stage() == .counted(.init(done: total, total: total)))
        #expect(try await index.related(to: "money to spend", limit: 3).isEmpty == false)

        let date = start.addingTimeInterval(4 * 3600)
        try await library.insert(FrameRecord(id: 4, date: date, chunkID: 1, chunkIndex: 4, windowSpanID: nil))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "A recipe for sourdough bread")]), forFrame: 4)
        await index.indexRecent()
        let grown = try await library.entryCount(after: 0)
        #expect(grown > total)
        #expect(try await index.stage() == .counted(.init(done: grown, total: grown)))
        // Nothing waits any more.
        #expect(await index.indexWaiting(shouldDefer: { false }))
    }
}
