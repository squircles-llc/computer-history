import CryptoKit
import Foundation
import Testing
@testable import App

/// The name of a model's exact files and code, and what is kept under it.
@Suite(.temporaryFolder)
struct ProvenanceTests {
    /// A model folder as the app installs one: a compiled model and a tokenizer.
    private func makeModel() throws -> URL {
        let directory = TemporaryFolder.current.appending(path: "ProvenanceTests-\(UUID().uuidString)")
        let compiled = directory.appending(path: "Model.mlmodelc")
        try FileManager.default.createDirectory(at: compiled.appending(path: "weights"), withIntermediateDirectories: true)
        try Data("program".utf8).write(to: compiled.appending(path: "model.mil"))
        try Data("weights".utf8).write(to: compiled.appending(path: "weights/weight.bin"))
        try Data("compiled at one time".utf8).write(to: compiled.appending(path: "coremldata.bin"))
        try Data("tokens".utf8).write(to: directory.appending(path: "tokenizer.json"))
        return directory
    }

    private func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    @Test(.timeLimit(.minutes(1))) func theDigestIsTheOneShasumGivesForTheFiles() async throws {
        let directory = try makeModel()
        let provenance = try await EmbeddingModel.standard.provenance(in: directory)
        // `find Model.mlmodelc tokenizer.json -type f ! -name coremldata.bin | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256`
        let lines = [("Model.mlmodelc/model.mil", "program"), ("Model.mlmodelc/weights/weight.bin", "weights"), ("tokenizer.json", "tokens")]
            .map { "\(hex(Data($0.1.utf8)))  \($0.0)\n" }.joined()
        let version = TextEmbedder.processingVersion
        #expect(provenance == Provenance(identifier: "embeddinggemma-2-text", digest: hex(Data(lines.utf8)), processingVersion: version))
        #expect(provenance.description == "embeddinggemma-2-text-\(provenance.digest)-processing\(version)")
    }

    @Test(.timeLimit(.minutes(1))) func onlyWhatTheModelComputesCounts() async throws {
        let directory = try makeModel()
        let first = try await EmbeddingModel.standard.provenance(in: directory)
        // Core ML writes other bytes into this file each time it compiles the same package.
        try Data("compiled at another time".utf8).write(to: directory.appending(path: "Model.mlmodelc/coremldata.bin"))
        #expect(try await EmbeddingModel.standard.provenance(in: directory) == first)

        // Other weights of the same size, written in place of the file as an install does.
        let weights = directory.appending(path: "Model.mlmodelc/weights/weight.bin")
        let replacement = directory.appending(path: "weight.new")
        try Data("Weights".utf8).write(to: replacement)
        _ = try FileManager.default.replaceItemAt(weights, withItemAt: replacement)
        let second = try await EmbeddingModel.standard.provenance(in: directory)
        #expect(second != first && second.identifier == first.identifier)

        // The digests are kept beside the files, and stand for them while the files stay the same.
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "FileDigests.json").path))
        #expect(try await EmbeddingModel.standard.provenance(in: directory) == second)
    }

    @Test(.timeLimit(.minutes(1))) func aMissingFileIsAnError() async throws {
        let directory = try makeModel()
        try FileManager.default.removeItem(at: directory.appending(path: "tokenizer.json"))
        await #expect(throws: (any Error).self) { try await EmbeddingModel.standard.provenance(in: directory) }
    }

    @Test(.timeLimit(.minutes(1))) func vectorsOfOtherFilesOrCodeGoWhenAModelIsSet() async throws {
        let model = try makeModel()
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library-\(UUID().uuidString)")))
        let index = SemanticIndex(library: library)
        let new = try await EmbeddingModel.standard.provenance(in: model)
        let otherFiles = Provenance(identifier: new.identifier, digest: "0", processingVersion: new.processingVersion)
        let otherCode = Provenance(identifier: new.identifier, digest: new.digest, processingVersion: new.processingVersion - 1)
        for old in [otherFiles, otherCode] {
            await index.setModel(.standard, installed: (model, old))
            #expect(FileManager.default.fileExists(atPath: library.location.passageVectorsDirectory(for: old).path))
            await index.setModel(.standard, installed: (model, new))
            let folders = try FileManager.default.contentsOfDirectory(atPath: library.location.passageVectorsDirectory.path)
            #expect(folders == [new.description])
        }
    }

    /// The passages found without a vector when all are compared are catch-up: they wait for the system to have them
    /// done, and are not made with the live work.
    @Test(.timeLimit(.minutes(1))) func passagesFoundWithoutAVectorWaitForCatchUp() async throws {
        let model = try makeModel()
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library-\(UUID().uuidString)")))
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for id in 1...2 {
            try await library.insert(FrameRecord(id: Int64(id), date: start.addingTimeInterval(Double(id)), chunkID: 1, chunkIndex: id - 1, windowSpanID: nil))
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "Frame \(id)")]), forFrame: Int64(id))
        }
        let index = SemanticIndex(library: library)
        await index.setModel(.standard, installed: (model, try await EmbeddingModel.standard.provenance(in: model)))
        #expect(try await index.stage() == .checking)
        // The live pass compares, finds both without a vector, and leaves them: the model of this test cannot be
        // loaded, so making a vector would have ended the pass before the count.
        await index.indexRecent()
        #expect(try await index.stage() == .counted(.init(done: 0, total: 2)))
        // Catch-up stops before a passage when the system asks, and says that passages still wait.
        #expect(await index.indexWaiting(shouldDefer: { true }) == false)
        #expect(try await index.stage() == .counted(.init(done: 0, total: 2)))
    }
}
