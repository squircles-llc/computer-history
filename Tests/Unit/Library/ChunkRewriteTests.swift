import AVFoundation
import Foundation
import Testing
@testable import App

@Suite(.temporaryFolder) struct ChunkRewriteTests {
    private let width = 320
    private let height = 192
    /// Frame `n` is of grey 20 + 2n, which tells it when decoded.
    private let greys = (0..<100).map { 20 + 2 * $0 }
    private let keyFrames: Set = [0, 30, 60, 90]

    private func folder() -> URL { TemporaryFolder.current.appending(path: "ChunkRewriteTests-\(UUID().uuidString)") }

    /// Every kept frame decodes to the grey its frame of `source` decodes to, at its new place.
    private func expectKeptFramesDecode(_ kept: [Int], of source: URL, at destination: URL, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let shown = try await TestImages.greys(ofChunkAt: source, count: greys.count)
        let written = try await TestImages.greys(ofChunkAt: destination, count: kept.count)
        let expected = kept.map { shown[$0] }
        #expect(written.count == kept.count && zip(written, expected).allSatisfy { abs($0 - $1) <= 2 }, "\(written) for \(expected)", sourceLocation: sourceLocation)
    }

    /// Runs of frames from a key frame that keep every frame up to their last kept one are
    /// copied byte for byte; the others are encoded again from their key frame, the first after
    /// a copied run as a key frame, so every kept frame decodes to its own picture, at its new place.
    @Test(.timeLimit(.minutes(1))) func keptRunsAreCopiedAndTheRestEncodedAgain() async throws {
        let folder = folder()
        let source = folder.appending(path: "chunk.mov")
        try await TestMovie.write(to: source, greys: greys, keyFrames: keyFrames, width: width, height: height)
        let stored = try await TestMovie.samples(of: source)
        #expect(stored.indices.filter { stored[$0].isKeyFrame } == [0, 30, 60, 90])

        // Encoded again: 0 to 29 and 60 to 89, which lose a frame. Copied: 30 to 59, whole, and
        // 90 to 95, which lose only the frames after them.
        let kept = (0..<100).filter { ![5, 70, 96, 97, 98, 99].contains($0) }
        let destination = folder.appending(path: "rewritten.mov")
        _ = try await ChunkRewrite.write(kept, ofChunkAt: source, to: destination, width: width, height: height)

        let written = try await TestMovie.samples(of: destination)
        try #require(written.count == kept.count)
        for (place, index) in kept.enumerated() where (30..<60).contains(index) || (90..<96).contains(index) {
            #expect(written[place].bytes == stored[index].bytes, "frame \(index) at \(place)")
        }
        // The frame encoded first after a copied one cannot be coded from it.
        #expect(written[try #require(kept.firstIndex(of: 60))].isKeyFrame)
        try await expectKeptFramesDecode(kept, of: source, at: destination)
    }

    /// A movie that stores frames before ones shown before them is decoded whole, in the order
    /// it is shown, and every kept frame encoded again, in that order.
    @Test(.timeLimit(.minutes(1)), arguments: [[1], [5, 70, 96, 97, 98, 99], Array(0..<10), Array(stride(from: 0, to: 100, by: 7))])
    func aReorderedMovieIsWrittenAgainInTheOrderItIsShown(deleting gone: [Int]) async throws {
        let folder = folder()
        let source = folder.appending(path: "chunk.mov")
        try await TestMovie.write(to: source, greys: greys, keyFrames: keyFrames, width: width, height: height, reordered: true)
        #expect(try await TestMovie.samples(of: source).contains { $0.isReordered })

        let kept = (0..<100).filter { !gone.contains($0) }
        let destination = folder.appending(path: "rewritten.mov")
        _ = try await ChunkRewrite.write(kept, ofChunkAt: source, to: destination, width: width, height: height)

        let written = try await TestMovie.samples(of: destination)
        #expect(written.count == kept.count && !written.contains { $0.isReordered })
        try await expectKeptFramesDecode(kept, of: source, at: destination)
    }

    /// Frames copied from a movie of other colors keep their own format beside the format of
    /// those encoded again, and such a movie can be written again.
    @Test(.timeLimit(.minutes(1))) func copiedAndEncodedFramesKeepTheirFormats() async throws {
        let folder = folder()
        let source = folder.appending(path: "chunk.mov")
        try await TestMovie.write(
            to: source, greys: greys, keyFrames: keyFrames, width: width, height: height, colorPrimaries: kCVImageBufferColorPrimaries_P3_D65
        )
        // Encoded again: 0 to 29. Copied, in their own format: 30 to 99.
        let kept = (0..<100).filter { $0 != 5 }
        let mixed = folder.appending(path: "mixed.mov")
        _ = try await ChunkRewrite.write(kept, ofChunkAt: source, to: mixed, width: width, height: height)
        let track = try #require(try await AVURLAsset(url: mixed).loadTracks(withMediaType: .video).first)
        #expect(try await track.load(.formatDescriptions).count == 2)
        try await expectKeptFramesDecode(kept, of: source, at: mixed)

        // Encoded again: the places 0 to 28, of the encoder's format, and 29 to 58, of the source's.
        let again = (0..<kept.count).filter { $0 != 5 && $0 != 40 }
        let rewritten = folder.appending(path: "rewritten.mov")
        _ = try await ChunkRewrite.write(again, ofChunkAt: mixed, to: rewritten, width: width, height: height)
        try await expectKeptFramesDecode(again.map { kept[$0] }, of: source, at: rewritten)
    }

    /// A frame of the source that cannot be decoded is copied as it is with its run, so the new
    /// movie shows each kept frame as the source does. In a run that is encoded again it fails
    /// the rewrite, which keeps the source.
    @Test(.timeLimit(.minutes(1))) func aDamagedFrameIsCopiedAsItIsOrFailsTheRewrite() async throws {
        let folder = folder()
        let source = folder.appending(path: "chunk.mov")
        try await TestMovie.write(to: source, greys: greys, keyFrames: keyFrames, width: width, height: height)
        // The key frame at 30 loses its middle bytes.
        let stored = try await TestMovie.samples(of: source)
        var file = try Data(contentsOf: source)
        let damaged = try #require(file.range(of: stored[30].bytes))
        let middle = damaged.lowerBound + damaged.count / 4..<damaged.lowerBound + damaged.count * 3 / 4
        file.replaceSubrange(middle, with: Data(repeating: 0xFF, count: middle.count))
        try file.write(to: source)
        let damagedBytes = try await TestMovie.samples(of: source)[30].bytes
        let shown = try await TestMovie.shownLumas(of: source)
        try #require(shown.count == greys.count && shown[30] == nil, "\(shown)")

        // Copied: 0 to 59 and 90 to 99. Encoded again: 60 to 89.
        let kept = (0..<100).filter { $0 != 70 }
        let copied = folder.appending(path: "copied.mov")
        _ = try await ChunkRewrite.write(kept, ofChunkAt: source, to: copied, width: width, height: height)
        let written = try await TestMovie.samples(of: copied)
        #expect(written.count == kept.count && written[30].bytes == damagedBytes)
        // Each kept frame decodes as it did, or not at all where it did not.
        let writtenShown = try await TestMovie.shownLumas(of: copied)
        let expected = kept.map { shown[$0] }
        let same = writtenShown.count == expected.count && zip(writtenShown, expected).allSatisfy { written, shown in
            switch (written, shown) {
            case (nil, nil): true
            case let (written?, shown?): abs(written - shown) <= 2
            default: false
            }
        }
        #expect(same, "\(writtenShown) for \(expected)")

        // Encoded again: 30 to 59, from the damaged key frame.
        let decoded = (0..<100).filter { $0 != 40 }
        await #expect(throws: (any Error).self) {
            try await ChunkRewrite.write(decoded, ofChunkAt: source, to: folder.appending(path: "decoded.mov"), width: width, height: height)
        }
    }

    /// A frame the file does not hold fails the rewrite.
    @Test(.timeLimit(.minutes(1))) func aFrameTheFileDoesNotHoldFailsTheRewrite() async throws {
        let folder = folder()
        let source = folder.appending(path: "chunk.mov")
        try await TestMovie.write(to: source, greys: Array(greys.prefix(10)), keyFrames: [0], width: width, height: height)
        await #expect {
            try await ChunkRewrite.write([2, 4, 12], ofChunkAt: source, to: folder.appending(path: "rewritten.mov"), width: width, height: height)
        } throws: { error in
            guard case ChunkRewrite.Failure.framesMissing(let missing) = error else { return false }
            return missing == [12]
        }
    }
}
