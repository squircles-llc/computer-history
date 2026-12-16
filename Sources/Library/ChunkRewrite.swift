import AVFoundation
import CoreVideo
import os
import VideoToolbox

/// Writes a chunk again with some of its frames, so that the others are gone from the disk.
///
/// A movie of HEVC frames cannot lose a frame in place: every frame between two key frames
/// is coded from the one before it, so a frame's pixels are in the frames that follow it.
/// Where every frame from a key frame to a kept frame is kept, those frames are stored as
/// they were encoded, byte for byte. A kept frame after one that is gone would decode from a
/// frame that is no longer there: the frames from its key frame on are decoded and the kept
/// ones encoded again by the writer that capture uses (`ChunkWriter`), in the encoder's own
/// pixel format, so nothing is converted on the way. The kept frames go in their order, one
/// after another, at the places 0, 1, 2…
///
/// Frames are decoded one at a time by a decompression session (`FrameDecoder`), which holds
/// no more frames than their coding needs. An asset reader that decodes keeps decoding ahead
/// of what is taken from it: for a 5K chunk its decoder held about 0.5 GB while the frames
/// were encoded again.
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

    private typealias Sample = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>

    /// Writes the frames at `indexes` of the chunk at `source` into a new chunk at
    /// `destination`, and returns its size in bytes. The library owns removal
    /// of a replacement that never becomes the chunk's file.
    /// - Parameter indexes: The frames to keep, in ascending order, at least one.
    static func write(_ indexes: [Int], ofChunkAt source: URL, to destination: URL, width: Int, height: Int) async throws -> Int64 {
        precondition(zip(indexes, indexes.dropFirst()).allSatisfy { $0 < $1 }, "The frames of a chunk are kept in the order it holds them.")
        guard let last = indexes.last else { preconditionFailure("A chunk written again keeps a frame.") }
        // A movie interrupted before its first fragment has no header or samples.
        guard try ChunkRecord.byteCount(at: source) > 0 else { throw Failure.framesMissing(indexes) }
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: source])
        }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: .zero, end: CMTime(value: CMTimeValue(last + 1), timescale: ChunkRecord.frameRate))
        // The frames as they are stored, not decoded.
        let samples = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
        try reader.start()

        let kept = Set(indexes)
        var found = Set<Int>()
        var writer: ChunkWriter?
        do {
            let decoder = FrameDecoder()
            let output = try await ChunkWriter(url: destination, width: width, height: height)
            writer = output
            // The frames from one key frame to the next, with their places in the chunk.
            var run: [(index: Int, sample: Sample)] = []
            while let sample = try await AssetThread.reading.run({ try await samples.next() }) {
                try Task.checkCancellation()
                guard sample.withUnsafeSampleBuffer({ CMSampleBufferGetNumSamples($0) }) > 0 else { continue }
                let index = Int((sample.presentationTimeStamp.seconds * Double(ChunkRecord.frameRate)).rounded())
                guard index <= last else { break }
                if isKeyFrame(sample) {
                    try await store(run, keeping: kept, decoder: decoder, writer: output)
                    run = []
                }
                run.append((index, sample))
                if kept.contains(index) { found.insert(index) }
            }
            try await store(run, keeping: kept, decoder: decoder, writer: output)
            guard found.count == indexes.count else { throw Failure.framesMissing(indexes.filter { !found.contains($0) }) }
            let byteCount = try await output.finish()
            writer = nil
            // What was written is read back before the old file can go.
            let written = try await ChunkRecovery.measure(destination).frameCount
            guard written == indexes.count else { throw Failure.writtenFrameCount(expected: indexes.count, found: written) }
            return byteCount
        } catch {
            reader.cancelReading()
            // The writer is finished before its file goes, so that it does not write after.
            _ = try? await writer?.finish()
            throw error
        }
    }

    /// Stores the kept frames of a run from a key frame to the frame before the next. A run
    /// whose kept frames all come before its first frame that goes is copied. Any other run
    /// is decoded from its key frame and encoded again: copying the frames before the gap
    /// would take one more key frame after it, which costs more than the frames copied save.
    private static func store(_ run: [(index: Int, sample: Sample)], keeping kept: Set<Int>, decoder: FrameDecoder, writer: ChunkWriter) async throws {
        guard let lastKept = run.lastIndex(where: { kept.contains($0.index) }) else { return }
        let frames = run[...lastKept]
        let isWhole = frames.first.map { isKeyFrame($0.sample) } == true && frames.allSatisfy { kept.contains($0.index) }
        for frame in frames {
            if isWhole {
                _ = try await writer.append(copying: frame.sample)
            } else {
                let picture = try await decoder.decode(frame.sample)
                if kept.contains(frame.index) { _ = try await writer.append(picture) }
            }
        }
    }

    private static func isKeyFrame(_ sample: Sample) -> Bool {
        sample.withUnsafeSampleBuffer { buffer in
            let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]]
            return attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        }
    }
}

/// Decodes the frames of a movie in the order they are coded, one at a time, into the
/// encoder's own 4:2:0 pixel format.
nonisolated private final class FrameDecoder {
    enum Failure: Error {
        /// The decompression session could not be made, or a frame decoded, with VideoToolbox's status.
        case decoding(OSStatus)
    }

    private var session: VTDecompressionSession?

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    func decode(_ sample: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>) async throws -> CVReadOnlyPixelBuffer {
        // Decoding waits for the decoder (`AssetThread`).
        try await AssetThread.reading.run {
            let session = try session(for: sample)
            let decoded = OSAllocatedUnfairLock<(status: OSStatus, image: CVImageBuffer?)>(uncheckedState: (noErr, nil))
            let status = sample.withUnsafeSampleBuffer { buffer in
                VTDecompressionSessionDecodeFrame(session, sampleBuffer: buffer, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                    nonisolated(unsafe) let image = image
                    decoded.withLockUnchecked { $0 = (status, image) }
                }
            }
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            let (frameStatus, image) = decoded.withLockUnchecked { $0 }
            guard status == noErr else { throw Failure.decoding(status) }
            guard frameStatus == noErr, let image else { throw Failure.decoding(frameStatus == noErr ? kVTVideoDecoderBadDataErr : frameStatus) }
            // Nothing writes to the decoded frame.
            nonisolated(unsafe) let finished = image
            return CVReadOnlyPixelBuffer(unsafeBuffer: finished)
        }
    }

    /// A session for the sample's format: a movie written again can hold samples of two formats.
    private func session(for sample: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>) throws -> VTDecompressionSession {
        guard let format = sample.formatDescription else { throw Failure.decoding(kVTVideoDecoderBadDataErr) }
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: format) { return session }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var made: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &made
        )
        guard status == noErr, let made else { throw Failure.decoding(status) }
        session = made
        return made
    }
}
