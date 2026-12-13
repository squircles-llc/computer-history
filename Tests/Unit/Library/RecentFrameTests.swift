import Foundation
import Testing
@testable import App

@Suite(.temporaryFolder)
struct RecentFrameTests {
    private let device = DeviceIdentity(identifier: "TEST", model: "Test1,1")
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    private func insert(
        _ offsets: [TimeInterval], startingAt firstID: Int64, display: UInt32, into library: Library
    ) async throws {
        try await library.insert(ChunkRecord(
            id: firstID, relativePath: "\(firstID).mov", displayID: display,
            width: 10, height: 10, startDate: start + offsets[0]
        ))
        for (index, offset) in offsets.enumerated() {
            try await library.insert(FrameRecord(
                id: firstID + Int64(index), date: start + offset, chunkID: firstID, chunkIndex: index, windowSpanID: nil
            ))
        }
    }

    private func expectBatch(
        _ ids: [Int64], in library: Library, since date: Date, skipping skipped: [Int64] = []
    ) async throws {
        #expect(try await library.framesAwaitingText(limit: 60, since: date, skipping: skipped).map(\.frame.id) == ids)
        #expect(try await library.framesAwaitingPictures(limit: 60, since: date, skipping: skipped).map(\.id) == ids)
    }

    @Test func lateSamplesOnAnotherDisplayDoNotHideNewerFrames() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current), device: device)
        try await insert([0, 2, 4], startingAt: 1, display: 1, into: library)
        try await library.sealChunk(id: 1, frameCount: 3, byteCount: 1)
        try await insert([1], startingAt: 4, display: 2, into: library)

        // An open movie counts toward progress but cannot be decoded yet.
        let pending = try await library.framesAwaiting(since: start + 1)
        #expect(pending.text == 3 && pending.pictures == 3)
        try await expectBatch([2, 3], in: library, since: start + 1)
        try await library.sealChunk(id: 4, frameCount: 1, byteCount: 1)
        try await expectBatch([4], in: library, since: start + 1)
        try await expectBatch([2, 3], in: library, since: start + 1, skipping: [4])
        try await expectBatch([2, 3], in: library, since: start + 2)

        try await library.setNoText(forFrame: 4)
        try await library.setPictureState(.lookedAt, forFrame: 2)
        let remaining = try await library.framesAwaiting(since: start + 2)
        #expect(remaining.text == 2 && remaining.pictures == 1)
        try await library.setPictureState(.lookedAt, forFrame: 4)
        let recent = try await library.framesAwaiting(since: start + 1)
        #expect(recent.text == 2 && recent.pictures == 1)
        #expect(try await library.framesAwaitingText(limit: 1, since: start + 1).map(\.frame.id) == [2])
        #expect(try await library.framesAwaitingPictures(limit: 1, since: start + 1).map(\.id) == [3])
        try await library.close()
    }

    @Test func theCutoffAppliesInsideTheMovieWithoutReorderingItsFrames() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current), device: device)
        try await insert([0, 2, 3, 1, 2, 3], startingAt: 1, display: 1, into: library)
        try await library.sealChunk(id: 1, frameCount: 6, byteCount: 1)
        try await expectBatch([2, 3, 5, 6], in: library, since: start + 2)
        try await expectBatch([2, 5, 6], in: library, since: start + 2, skipping: [3])
        try await expectBatch([3, 6], in: library, since: start + 3)
        try await expectBatch([], in: library, since: start + 4)
        try await expectBatch([2, 3, 4, 5, 6], in: library, since: start + 1)
        try await library.close()
    }
}
