import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import App

struct SemanticSearchTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// A unit vector along one axis, tilted toward the next by `tilt`.
    private func vector(axis: Int, tilt: Float = 0, dimension: Int = 8) -> [Float] {
        var values = [Float](repeating: 0, count: dimension)
        values[axis] = (1 - tilt * tilt).squareRoot()
        values[(axis + 1) % dimension] = tilt
        return values
    }

    @Test func theIndexReturnsThePassagesClosestToTheQuery() {
        var index = VectorIndex(dimension: 8)
        let stored: [(Int64, [Float])] = [
            (40, vector(axis: 0, tilt: 0.6)), (10, vector(axis: 0, tilt: 0.1)), (20, vector(axis: 0, tilt: 0.3)),
            (30, vector(axis: 4)),
        ]
        for (row, (passageID, values)) in stored.enumerated() {
            index.append(StoredEmbedding(rowID: Int64(row + 1), passageID: passageID, vector: VectorIndex.quantized(values)))
        }
        #expect(index.lastRowID == 4)
        let hits = index.nearest(to: vector(axis: 0), minimumScore: 0.5, margin: 1, limit: 10)
        #expect(hits.map(\.passageID) == [10, 20, 40])
        #expect(abs(hits[0].score - 0.995) < 0.01)
        // Only what is close to the best match counts, however much clears the minimum.
        #expect(index.nearest(to: vector(axis: 0), minimumScore: 0.5, margin: 0.02, limit: 10).map(\.passageID) == [10])
        #expect(index.nearest(to: vector(axis: 2), minimumScore: 0.5, margin: 1, limit: 10).isEmpty)
    }

    /// A library with three screens: two mention "budget", one is about money in other words.
    private func makeLibrary() async throws -> (Library, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "SemanticSearchTests-\(UUID().uuidString)")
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
            try await library.setReading(content.reading(title: "Window \(id)"), forFrame: id)
        }
        return (library, directory)
    }

    @Test func relatedPassagesJoinWordMatchesAndAgreementRisesToTheTop() async throws {
        let (library, directory) = try await makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let query = SearchQuery(text: "budget")
        #expect(Set(try await library.search(query).map(\.frame.id)) == [1, 2])

        // The index finds the screen without the word, and prefers the second of the two with it.
        // Each screen stored its window's title, then its text: the texts are passages 2, 4 and 6.
        let related = [RelatedPassage(passageID: 6, score: 0.8), RelatedPassage(passageID: 4, score: 0.75)]
        let merged = try await library.search(query, related: related)
        #expect(merged.count == 3)
        #expect(merged.first?.frame.id == 2)
        #expect(Set(merged.map(\.frame.id)) == [1, 2, 3])
        #expect(merged.first { $0.frame.id == 3 }?.matches.isEmpty == true)

        // Filters apply to related passages too, and one that is gone is passed over.
        let filtered = try await library.search(
            SearchQuery(text: "budget", bundleIDs: ["a"]), related: related + [RelatedPassage(passageID: 99, score: 0.7)]
        )
        #expect(filtered.map(\.frame.id) == [1])
    }

    @Test func vectorsAreStoredPerPassageAndDiscardedWhenTheModelChanges() async throws {
        let (library, directory) = try await makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await library.prepareEmbeddings(forModel: "first")
        #expect(try await library.passagesAwaitingEmbedding(limit: 10).map(\.id) == [6, 5, 4, 3, 2, 1])
        #expect(try await library.passagesAwaitingEmbedding(limit: 1).first?.text == "spending plan and costs")
        try await library.insertEmbedding(Data([1, 2]), forPassage: 6)
        try await library.insertEmbedding(Data([3, 4]), forPassage: 4)
        #expect(try await library.passagesAwaitingEmbedding(limit: 10).map(\.id) == [5, 3, 2, 1])
        #expect(try await library.embeddings(after: 0).map(\.passageID) == [6, 4])
        #expect(try await library.embeddings(after: 1).map(\.vector) == [Data([3, 4])])
        #expect(try await library.embeddingProgress() == (2, 6))

        try await library.prepareEmbeddings(forModel: "first")
        #expect(try await library.embeddings(after: 0).count == 2)
        try await library.prepareEmbeddings(forModel: "second")
        #expect(try await library.embeddings(after: 0).isEmpty)
    }

    @Test func downloadedFilesAreCheckedAndKeptAcrossAttempts() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "SemanticSearchTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let remote = directory.appending(path: "remote")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        let contents = Data("model weights".utf8)
        try contents.write(to: remote.appending(path: "weights.bin"))
        let checksum = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        func file(sha256: String?) -> EmbeddingModel.File {
            EmbeddingModel.File(
                path: "package/weights.bin", url: remote.appending(path: "weights.bin"), byteCount: Int64(contents.count), sha256: sha256
            )
        }

        let downloader = EmbeddingModelDownloader()
        let local = directory.appending(path: "local")
        try await downloader.fetch([file(sha256: checksum)], into: local)
        #expect(try Data(contentsOf: local.appending(path: "package/weights.bin")) == contents)
        #expect(downloader.receivedByteCount == Int64(contents.count))

        // A second attempt finds the file intact and does not need the source any more.
        try FileManager.default.removeItem(at: remote.appending(path: "weights.bin"))
        try await EmbeddingModelDownloader().fetch([file(sha256: checksum)], into: local)

        // A file that is not what the description says is refused and removed.
        try contents.write(to: remote.appending(path: "weights.bin"))
        let other = directory.appending(path: "other")
        await #expect(throws: EmbeddingModelDownloader.Failure.self) {
            try await EmbeddingModelDownloader().fetch([file(sha256: String(repeating: "0", count: 64))], into: other)
        }
        #expect(!FileManager.default.fileExists(atPath: other.appending(path: "package/weights.bin").path))
    }

    /// Runs the real model when `TEST_RUNNER_EMBEDDING_MODEL_DIRECTORY` names the folder of
    /// an installed one; the model is too large to keep with the tests.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["EMBEDDING_MODEL_DIRECTORY"] != nil))
    func theModelPlacesTextNearQueriesAboutIt() async throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["EMBEDDING_MODEL_DIRECTORY"]!)
        let embedder = TextEmbedder(directory: directory, functionName: nil)
        let passages = [
            "Editor — Recipes\nFeed the sourdough starter twice a day and keep it warm",
            "Terminal — zsh\ngit rebase --interactive origin/main",
            "Safari — Flights\nDeparture from Lisbon at noon, seat 14C",
        ]
        var index = VectorIndex()
        for (offset, passage) in passages.enumerated() {
            let vector = try await embedder.embed(passage, as: .passage)
            #expect(vector.count == EmbeddingModel.dimension)
            index.append(StoredEmbedding(rowID: Int64(offset + 1), passageID: Int64(offset + 1), vector: VectorIndex.quantized(vector)))
        }
        for (query, expected) in [("how do I bake bread", 1), ("version control command", 2), ("when does my plane leave", 3)] {
            let hits = index.nearest(to: try await embedder.embed(query, as: .query), minimumScore: 0, margin: 2, limit: 3)
            #expect(hits.first?.passageID == Int64(expected), "\(query): \(hits)")
        }
    }
}
