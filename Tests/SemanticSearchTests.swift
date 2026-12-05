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

    @Test func theIndexReturnsEachContentOnceByItsClosestVector() {
        var index = VectorIndex(dimension: 8)
        let stored: [(Int64, [Float])] = [
            (10, vector(axis: 0, tilt: 0.6)), (10, vector(axis: 0, tilt: 0.1)), (20, vector(axis: 0, tilt: 0.3)),
            (30, vector(axis: 4)),
        ]
        for (row, (contentID, values)) in stored.enumerated() {
            index.append(StoredEmbedding(rowID: Int64(row + 1), contentID: contentID, vector: VectorIndex.quantized(values)))
        }
        #expect(index.lastRowID == 4)
        let hits = index.nearest(to: vector(axis: 0), minimumScore: 0.5, margin: 1, limit: 10)
        #expect(hits.map(\.contentID) == [10, 20])
        #expect(abs(hits[0].score - 0.995) < 0.01)
        // Only what is close to the best match counts, however much clears the minimum.
        #expect(index.nearest(to: vector(axis: 0), minimumScore: 0.5, margin: 0.02, limit: 10).map(\.contentID) == [10])
        #expect(index.nearest(to: vector(axis: 2), minimumScore: 0.5, margin: 1, limit: 10).isEmpty)
    }

    @Test func textIsCutIntoPassagesAtLineEndsUnderAHeader() {
        let lines = (1...30).map { "line \($0) " + String(repeating: "x", count: 40) }
        let source = EmbeddingSource(
            contentID: 1, title: "Notes", frontText: lines.prefix(20).joined(separator: "\n"),
            otherText: lines.suffix(10).joined(separator: "\n"), appName: "Editor"
        )
        let passages = source.passages(ofLength: 300)
        #expect(passages.count > 3)
        #expect(passages.allSatisfy { $0.hasPrefix("Editor — Notes\n") && $0.count <= 300 + "Editor — Notes\n".count })
        let body = passages.map { $0.dropFirst("Editor — Notes\n".count) }.joined(separator: "\n")
        #expect(body == lines.joined(separator: "\n"))

        let long = EmbeddingSource(contentID: 2, title: "", frontText: String(repeating: "y", count: 700), otherText: "", appName: "")
        #expect(long.passages(ofLength: 300).map(\.count) == [299, 299, 102])
        let empty = EmbeddingSource(contentID: 3, title: "Empty", frontText: "", otherText: "", appName: "Editor")
        #expect(empty.passages(ofLength: 300) == ["Editor — Empty"])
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
            try await library.insert(SegmentRecord(
                id: id, bundleID: app, appName: app, windowTitle: "Window \(id)", url: nil, displayID: 1, startDate: date, endDate: date
            ))
            try await library.insert(
                FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id), segmentID: id), extendingSegmentTo: date
            )
            let content = FrameContent(lines: [
                FrameContent.Line(text: text, box: CGRect(x: 0.1, y: 0.1, width: width, height: 0.02)),
            ]).partitioned(byFrontWindow: CGRect(x: 0, y: 0, width: 1, height: 1))
            try await library.setContent(id: id, inserting: (content, "Window \(id)"), forFrame: id)
        }
        return (library, directory)
    }

    @Test func relatedContentsJoinWordMatchesAndAgreementRisesToTheTop() async throws {
        let (library, directory) = try await makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let query = SearchQuery(text: "budget")
        #expect(Set(try await library.search(query).map(\.frame.id)) == [1, 2])

        // The index finds the screen without the word, and prefers the second of the two with it.
        let related = [RelatedContent(contentID: 3, score: 0.8), RelatedContent(contentID: 2, score: 0.75)]
        let merged = try await library.search(query, related: related)
        #expect(merged.count == 3)
        #expect(merged.first?.frame.id == 2)
        #expect(Set(merged.map(\.frame.id)) == [1, 2, 3])
        #expect(merged.first { $0.frame.id == 3 }?.matches.isEmpty == true)

        // Filters apply to related contents too, and one that is gone is passed over.
        let filtered = try await library.search(
            SearchQuery(text: "budget", bundleIDs: ["a"]), related: related + [RelatedContent(contentID: 99, score: 0.7)]
        )
        #expect(filtered.map(\.frame.id) == [1])
    }

    @Test func vectorsAreStoredPerContentAndDiscardedWhenTheModelChanges() async throws {
        let (library, directory) = try await makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await library.prepareEmbeddings(forModel: "first")
        #expect(try await library.contentsAwaitingEmbedding(limit: 10).map(\.contentID) == [3, 2, 1])
        let source = try #require(try await library.contentsAwaitingEmbedding(limit: 1).first)
        #expect(source.appName == "c" && source.title == "Window 3" && source.frontText == "spending plan and costs")
        try await library.insertEmbeddings([Data([1, 2]), Data([3, 4])], forContent: 3)
        #expect(try await library.contentsAwaitingEmbedding(limit: 10).map(\.contentID) == [2, 1])
        #expect(try await library.embeddings(after: 0).map(\.contentID) == [3, 3])
        #expect(try await library.embeddings(after: 1).map(\.vector) == [Data([3, 4])])
        #expect(try await library.embeddingProgress() == (1, 3))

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
            index.append(StoredEmbedding(rowID: Int64(offset + 1), contentID: Int64(offset + 1), vector: VectorIndex.quantized(vector)))
        }
        for (query, expected) in [("how do I bake bread", 1), ("version control command", 2), ("when does my plane leave", 3)] {
            let hits = index.nearest(to: try await embedder.embed(query, as: .query), minimumScore: 0, margin: 2, limit: 3)
            #expect(hits.first?.contentID == Int64(expected), "\(query): \(hits)")
        }
    }
}
