import AVFoundation
import CoreVideo

/// Encodes captured frames of one display into a single HEVC movie.
///
/// Each captured frame becomes one video frame at `ChunkRecord.frameRate`, regardless of
/// when it was captured, so a frame is addressed by its index alone. The movie is written
/// in fragments so that a crash loses at most the last few frames.
nonisolated final class ChunkWriter {
    let url: URL
    let width: Int
    let height: Int
    private(set) var frameCount = 0

    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let receiver: AVAssetWriterInput.PixelBufferReceiver

    init(url: URL, width: Int, height: Int) throws {
        self.url = url
        self.width = width
        self.height = height
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // One fragment per 5 frames: about 10 seconds of activity at the default capture interval.
        writer.movieFragmentInterval = CMTime(value: 5, timescale: ChunkRecord.frameRate)
        // The movie header goes to disk with the first frame, so even a chunk that is cut
        // short before its first full fragment can be read back.
        writer.initialMovieFragmentInterval = CMTime(value: 1, timescale: ChunkRecord.frameRate)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                // Constant quality keeps text sharp while static screens cost almost nothing.
                AVVideoQualityKey: 0.5,
                AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoExpectedSourceFrameRateKey: ChunkRecord.frameRate,
                // With reordering the encoder keeps three frames until a fourth follows them, so
                // the last frames before a screen goes still would wait in memory, out of the
                // file. Without it the encoder keeps one frame, and lets go of it when nothing
                // follows. On recorded screens reordering made files no smaller.
                AVVideoAllowFrameReorderingKey: false,
            ],
        ])
        receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
    }

    /// Appends a frame, waiting for the encoder if needed, and returns the frame's index.
    func append(_ pixelBuffer: CVReadOnlyPixelBuffer) async throws -> Int {
        let time = CMTime(value: CMTimeValue(frameCount), timescale: ChunkRecord.frameRate)
        try await receiver.append(pixelBuffer, with: time)
        defer { frameCount += 1 }
        return frameCount
    }

    /// Finishes the movie and returns its size in bytes.
    /// - Throws: When the movie could not be finished (the disk was full, for one): then the
    ///   file holds only the fragments written before (`ChunkRecovery.measure`).
    func finish() async throws -> Int64 {
        if writer.status == .writing {
            receiver.finish()
            writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frameCount), timescale: ChunkRecord.frameRate))
            await writer.finishWriting()
        }
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        return try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 ?? 0
    }
}

nonisolated enum ChunkRecovery {
    /// Seals chunks left open by a crash or forced quit, keeping the frames that reached disk.
    static func sealInterruptedChunks(in library: Library) async {
        for chunk in (try? await library.unsealedChunks()) ?? [] {
            let url = library.location.chunkURL(relativePath: chunk.relativePath)
            let (frameCount, byteCount) = await measure(url)
            try? await library.sealChunk(id: chunk.id, frameCount: frameCount, byteCount: byteCount)
        }
        // Sealing deletes the frames that did not reach the disk; a deletion of recordings
        // that was stopped leaves rows that nothing shows as well.
        try? await library.deleteOrphanedRowsIfNoted()
    }

    /// How many frames the movie at `url` holds, as far as it was written, and its size.
    static func measure(_ url: URL) async -> (frameCount: Int, byteCount: Int64) {
        let duration = (try? await AVURLAsset(url: url).load(.duration)) ?? .zero
        let frameCount = duration.isNumeric ? Int((duration.seconds * Double(ChunkRecord.frameRate)).rounded()) : 0
        let byteCount = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        return (frameCount, byteCount)
    }
}
