import AVFoundation
import Foundation
import Testing
@testable import App

@Suite(.temporaryFolder) struct ChunkRewriteTests {
    private let width = 320
    private let height = 192

    /// A frame's grey, which tells it when decoded.
    private func grey(ofFrame index: Int) -> Int { 20 + 2 * index }

    /// Runs of frames from a key frame that keep every frame up to their last kept one are
    /// copied byte for byte; the others are encoded again from their key frame, the first after
    /// a copied run as a key frame, so every kept frame decodes to its own picture, at its new place.
    @Test(.timeLimit(.minutes(1))) func keptRunsAreCopiedAndTheRestEncodedAgain() async throws {
        let folder = TemporaryFolder.current.appending(path: "ChunkRewriteTests-\(UUID().uuidString)")
        let source = folder.appending(path: "chunk.mov")
        let writer = try await ChunkWriter(url: source, width: width, height: height)
        for index in 0..<100 { _ = try await writer.append(TestImages.grey(grey(ofFrame: index), width: width, height: height)) }
        _ = try await writer.finish()
        let stored = try await samples(of: source)
        let sourceGreys = try await TestImages.greys(ofChunkAt: source, count: 100)
        // The encoder makes a key frame every 30 frames, and under load sometimes more often,
        // so the runs come from the file. Of four runs of five frames or more: the first and
        // the third lose their second frame and are encoded again, the second is copied whole,
        // and the fourth loses every frame after its third, to the end, and is copied.
        let starts = stored.indices.filter { stored[$0].isKeyFrame }
        let runs = zip(starts, starts.dropFirst().map { $0 } + [stored.count]).map { $0..<$1 }
        let long = runs.filter { $0.count >= 5 }
        try #require(long.count >= 4, "key frames \(starts)")
        let gone = Set([long[0].lowerBound + 1, long[2].lowerBound + 1] + Array((long[3].lowerBound + 3)..<stored.count))
        let kept = (0..<stored.count).filter { !gone.contains($0) }
        // A run is copied when no frame of it goes before its last kept frame.
        let copied = Set(runs.filter { run in
            guard let lastKept = run.last(where: { !gone.contains($0) }) else { return false }
            return !(run.lowerBound...lastKept).contains { gone.contains($0) }
        }.flatMap { $0 }).subtracting(gone)
        #expect(copied.isSuperset(of: long[1]) && copied.contains(long[3].lowerBound) && !copied.contains(long[2].upperBound - 1))

        let destination = folder.appending(path: "rewritten.mov")
        _ = try await ChunkRewrite.write(kept, ofChunkAt: source, to: destination, width: width, height: height)

        let written = try await samples(of: destination)
        try #require(written.count == kept.count, "\(written.count) frames written of \(kept.count)")
        for (place, index) in kept.enumerated() where copied.contains(index) {
            #expect(written[place].bytes == stored[index].bytes, "frame \(index) at \(place)")
        }
        // The frame encoded first after a copied one cannot be coded from it.
        let encodedAfterCopies = kept.indices.dropFirst().filter { copied.contains(kept[$0 - 1]) && !copied.contains(kept[$0]) }
        #expect(!encodedAfterCopies.isEmpty && encodedAfterCopies.allSatisfy { written[$0].isKeyFrame }, "\(encodedAfterCopies) of key frames \(starts)")
        let greys = try await TestImages.greys(ofChunkAt: destination, count: kept.count)
        let expected = kept.map { sourceGreys[$0] }
        #expect(greys.count == kept.count && zip(greys, expected).allSatisfy { abs($0 - $1) <= 2 }, "\(greys) for \(expected)")
    }

    /// A frame the file does not hold fails the rewrite.
    @Test(.timeLimit(.minutes(1))) func aFrameTheFileDoesNotHoldFailsTheRewrite() async throws {
        let folder = TemporaryFolder.current.appending(path: "ChunkRewriteTests-\(UUID().uuidString)")
        let source = folder.appending(path: "chunk.mov")
        let writer = try await ChunkWriter(url: source, width: width, height: height)
        for index in 0..<10 { _ = try await writer.append(TestImages.grey(grey(ofFrame: index), width: width, height: height)) }
        _ = try await writer.finish()
        await #expect {
            try await ChunkRewrite.write([2, 4, 12], ofChunkAt: source, to: folder.appending(path: "rewritten.mov"), width: width, height: height)
        } throws: { error in
            guard case ChunkRewrite.Failure.framesMissing(let missing) = error else { return false }
            return missing == [12]
        }
    }

    /// The frames of a movie as stored, in order: their bytes and whether each is a key frame.
    private func samples(of url: URL) async throws -> [(bytes: Data, isKeyFrame: Bool)] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
        try reader.start()
        var samples: [(Data, Bool)] = []
        while let sample = try await provider.next() {
            let read: (Data, Bool)? = sample.withUnsafeSampleBuffer { buffer in
                guard CMSampleBufferGetNumSamples(buffer) > 0, let block = CMSampleBufferGetDataBuffer(buffer) else { return nil }
                var bytes = Data(count: CMBlockBufferGetDataLength(block))
                let copied = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
                guard copied == kCMBlockBufferNoErr else { return nil }
                let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]]
                return (bytes, attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true)
            }
            if let read { samples.append(read) }
        }
        return samples
    }
}
