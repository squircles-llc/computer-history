import AVFoundation
import CoreVideo

/// Writes a chunk again with some of its frames, so that the others are gone from the disk.
///
/// A movie of HEVC frames cannot lose a frame in place: every frame between two key frames
/// is coded from the one before it, so a frame's pixels are in the frames that follow it, and
/// passing the kept samples through unchanged would leave frames that decode from one that is
/// gone. So the kept frames are decoded and encoded again, by the writer that capture uses
/// (`ChunkWriter`), in the encoder's own pixel format, so nothing is converted on the way.
/// The kept frames go in their order, one after another, at the places 0, 1, 2…
nonisolated enum ChunkRewrite {
    enum Failure: Error, LocalizedError {
        /// The chunk's file does not hold every frame to keep.
        case framesMissing([Int])
        /// The new file holds another number of frames than were written to it.
        case writtenFrameCount(expected: Int, found: Int)

        var errorDescription: String? {
            switch self {
            case .framesMissing(let indexes): "The chunk's file does not hold the frames at \(indexes)."
            case .writtenFrameCount(let expected, let found): "The new chunk holds \(found) frames, not \(expected)."
            }
        }
    }

    /// Writes the frames at `indexes` of the chunk at `source` into a new chunk at
    /// `destination`, and returns its size in bytes. The source is not changed. When the
    /// writing fails, nothing is left at `destination`.
    /// - Parameter indexes: The frames to keep, in ascending order.
    static func write(_ indexes: [Int], ofChunkAt source: URL, to destination: URL, width: Int, height: Int) async throws -> Int64 {
        var writer: ChunkWriter?
        do {
            let frames = try await ChunkFrames(indexes, ofChunkAt: source, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            writer = try await ChunkWriter(url: destination, width: width, height: height)
            while let frame = try await frames.next() {
                _ = try await writer?.append(frame.pixelBuffer)
            }
            guard frames.missing.isEmpty else { throw Failure.framesMissing(frames.missing) }
            let byteCount = try await writer?.finish() ?? 0
            writer = nil
            // What was written is read back before the old file can go.
            let found = await ChunkRecovery.measure(destination).frameCount
            guard found == indexes.count else { throw Failure.writtenFrameCount(expected: indexes.count, found: found) }
            return byteCount
        } catch {
            // The writer is finished before its file goes, so that it does not write after.
            _ = try? await writer?.finish()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}
