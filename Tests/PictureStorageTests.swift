import CoreGraphics
import Foundation
import Testing
@testable import App

/// Pictures in the library: each kept once, where each frame shows it, and what goes when
/// frames go.
@Suite(.temporaryFolder)
struct PictureStorageTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let whole = CGRect(x: 0, y: 0, width: 1, height: 1)

    private func makeLibrary() async throws -> (Library, URL) {
        let directory = TemporaryFolder.current.appending(path: "PictureStorageTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        for chunk in [Int64(1), 2] {
            let date = start.addingTimeInterval(Double(chunk - 1) * 3600)
            try await library.insert(ChunkRecord(id: chunk, relativePath: "\(chunk).mov", displayID: 1, width: 10, height: 10, startDate: date))
            try await library.sealChunk(id: chunk, frameCount: 100, byteCount: 0)
        }
        return (library, directory)
    }

    private func insertFrame(_ id: Int64, chunk: Int64, in library: Library) async throws {
        let date = start.addingTimeInterval(Double(chunk - 1) * 3600 + Double(id))
        try await library.insert(FrameRecord(id: id, date: date, chunkID: chunk, chunkIndex: Int(id), windowSpanID: nil))
    }

    private func vector(_ values: [Float]) -> Data { PictureIndex.stored(values) }

    /// The provenance of model files that differ by their bytes alone, run by code of a version.
    private func files(_ digest: String, processingVersion: Int = 1) -> Provenance {
        Provenance(identifier: "pictures", digest: digest, processingVersion: processingVersion)
    }

    @Test(.timeLimit(.minutes(1))) func aPictureIsStoredOnceForTheFramesThatShowIt() async throws {
        let (library, _) = try await makeLibrary()
        try await library.preparePictures(for: files("a"))
        for id in [Int64(1), 2] { try await insertFrame(id, chunk: 1, in: library) }
        try await insertFrame(3, chunk: 2, in: library)
        // A chunk at a time, the chunk of the newest frame first, its frames in the order it
        // holds them.
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [3])
        try await library.setPictureState(.unreadable, forFrame: 3)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [1, 2])
        try await library.setPictureState(.notLookedAt, forFrame: 3)

        let pear = Data([1]), screenOne = Data([2]), screenTwo = Data([3])
        let pearBox = CGRect(x: 0.5, y: 0.25, width: 0.25, height: 0.25)
        try await library.setPictures([
            FramePicture(hash: screenOne, vector: vector([0, 1]), box: whole), FramePicture(hash: pear, vector: vector([1, 0]), box: pearBox),
        ], forFrame: 1)
        // The second frame shows the same pear: it is known, and comes without a vector.
        #expect(try await library.knownPictures(amongHashes: [pear, screenTwo]) == Set([pear]))
        try await library.setPictures([
            FramePicture(hash: screenTwo, vector: vector([0, 1]), box: whole), FramePicture(hash: pear, vector: nil, box: pearBox),
        ], forFrame: 2)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [3])
        #expect(try await library.pictureProgress().lookedAt == 2)

        let stored = try await library.pictureVectors(after: 0)
        #expect(stored.count == 3)
        let pearID = try #require(stored.first { $0.vector == vector([1, 0]) }?.id)
        let seen = try #require(try await library.appearances(ofPictures: [pearID], limit: 5)[pearID])
        #expect(seen.map(\.frame.id) == [2, 1])
        #expect(abs(seen[0].box.minX - 0.5) < 0.001 && abs(seen[0].box.width - 0.25) < 0.001)
        let latest = try await library.appearances(ofPictures: [pearID], limit: 1)[pearID] ?? []
        #expect(latest.map(\.frame.id) == [2])
        #expect(try await library.pictureVectors(after: stored[1].id).count == 1)

        // A picture named without a vector that is not stored leaves its frame waiting.
        try await library.setPictures([FramePicture(hash: Data([9]), vector: nil, box: whole)], forFrame: 3)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [3])
    }

    @Test(.timeLimit(.minutes(1))) func picturesGoWithTheirLastFrameAndWithTheFilesAndCodeThatMadeThem() async throws {
        let (library, _) = try await makeLibrary()
        try await library.preparePictures(for: files("a"))
        try await insertFrame(1, chunk: 1, in: library)
        try await insertFrame(2, chunk: 2, in: library)
        let pear = Data([1])
        try await library.setPictures([
            FramePicture(hash: Data([2]), vector: vector([0, 1]), box: whole), FramePicture(hash: pear, vector: vector([1, 0]), box: whole),
        ], forFrame: 1)
        try await library.setPictures([FramePicture(hash: pear, vector: nil, box: whole)], forFrame: 2)

        // The first chunk goes: its screen goes with it, the pear stays for the frame left.
        try await library.purge(before: start.addingTimeInterval(1800))
        let left = try await library.pictureVectors(after: 0)
        #expect(left.map(\.vector) == [vector([1, 0])])
        let remaining = try await library.appearances(ofPictures: left.map(\.id), limit: 5)[left[0].id] ?? []
        #expect(remaining.map(\.frame.id) == [2])

        // The same files again change nothing; vectors made by other files cannot be traced
        // to these, so they go and every frame waits again.
        try await library.preparePictures(for: files("a"))
        #expect(try await library.pictureVectors(after: 0).count == 1)
        try await library.preparePictures(for: files("b"))
        #expect(try await library.pictureVectors(after: 0).isEmpty)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [2])

        try await library.setPictures([FramePicture(hash: pear, vector: vector([1, 0]), box: whole)], forFrame: 2)
        // An identifier is not given to another picture.
        #expect(try await library.pictureVectors(after: 0).map(\.id).allSatisfy { $0 > left[0].id })

        // The same files run by new code: the pictures go as well.
        try await library.preparePictures(for: files("b", processingVersion: 2))
        #expect(try await library.pictureVectors(after: 0).isEmpty)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [2])
        try await library.deleteAll()
        #expect(try await library.pictureVectors(after: 0).isEmpty)
    }
}
