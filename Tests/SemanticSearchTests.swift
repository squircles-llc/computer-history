import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import App

struct SemanticSearchTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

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
            try await library.setReading(content.reading, forFrame: id)
        }
        return (library, directory)
    }

    @Test func relatedPassagesJoinWordMatchesAndAgreementRisesToTheTop() async throws {
        let (library, directory) = try await makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let query = SearchQuery(text: "budget")
        #expect(Set(try await library.search(query).map(\.frame.id)) == [1, 2])

        // The index finds the screen without the word, and prefers the second of the two with it.
        // Each window stored its title, then each screen its text: the texts are passages 2, 4 and 6.
        let related = [RelatedPassage(passageID: 6, score: 0.8), RelatedPassage(passageID: 4, score: 0.75)]
        let merged = try await library.search(query) { related }
        #expect(merged.count == 3)
        #expect(merged.first?.frame.id == 2)
        #expect(Set(merged.map(\.frame.id)) == [1, 2, 3])
        #expect(merged.first { $0.frame.id == 3 }?.matches.isEmpty == true)

        // Filters apply to related passages too, and one that is gone is passed over.
        let filtered = try await library.search(SearchQuery(text: "budget", bundleIDs: ["a"])) {
            related + [RelatedPassage(passageID: 99, score: 0.7)]
        }
        #expect(filtered.map(\.frame.id) == [1])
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
        let folder = FileManager.default.temporaryDirectory.appending(path: "SemanticSearchTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let index = try VectorStore(directory: folder, dimension: EmbeddingModel.dimension)
        for (offset, passage) in passages.enumerated() {
            let vector = try await embedder.embed(passage, as: .passage)
            #expect(vector.count == EmbeddingModel.dimension)
            try index.append([(Int64(offset + 1), VectorStore.quantized(vector))])
        }
        for (query, expected) in [("how do I bake bread", 1), ("version control command", 2), ("when does my plane leave", 3)] {
            let hits = index.nearest(to: try await embedder.embed(query, as: .query), minimumScore: 0, margin: 2, limit: 3)
            #expect(hits.first?.passageID == Int64(expected), "\(query): \(hits)")
        }
    }
}
