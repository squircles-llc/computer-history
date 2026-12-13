import AVFoundation
import CoreMedia

/// Decodes chosen frames of one chunk in the order the chunk holds them, with one decoding
/// session for all of them: for work that goes through many stored frames, such as reading
/// the text of frames that were passed over. A single frame at a time, as the timeline asks
/// for them, comes from `FrameImageProvider`.
///
/// One request to an image generator sets up a whole decoding pipeline for one frame;
/// reading the frames of a chunk in order sets it up once. On recorded chunks that took
/// about a fifteenth of the energy and an eighth of the processor time per frame.
nonisolated final class ChunkFrames {
    /// How far a value of a decoded pixel can be from the same pixel of the frame before it
    /// where the screen did not change there: the encoder's error, which differs from frame
    /// to frame. Measured on 2,077 pairs of recorded 5K frames, the largest difference in a
    /// region of a tile was 15 or less in most regions and 24 or more where something on
    /// screen changed, with few between.
    static let decodingNoise: UInt8 = 16

    private let wanted: [Int]
    private var position = 0
    /// Frames asked for that the file went past without holding.
    private var skipped: [Int] = []
    private typealias Provider = AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
    private let decoding: (reader: AVAssetReader, provider: Provider)?

    /// - Parameter indexes: The frames' places in the chunk, in ascending order.
    /// - Parameter pixelFormat: The format the frames are decoded into. Four bytes a pixel
    ///   is what the text reader and the picture models read; a chunk written again takes
    ///   the encoder's own 4:2:0, which the decoder gives without a conversion.
    init(_ indexes: [Int], ofChunkAt url: URL, pixelFormat: OSType = kCVPixelFormatType_32BGRA) async throws {
        precondition(zip(indexes, indexes.dropFirst()).allSatisfy { $0 < $1 }, "The frames of a chunk are read in the order it holds them.")
        wanted = indexes
        // A movie interrupted before its first fragment has no header or samples.
        // Report every requested frame as missing without starting a decoder.
        guard try ChunkRecord.byteCount(at: url) > 0 else {
            decoding = nil
            return
        }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
        }
        let reader = try AVAssetReader(asset: asset)
        // A frame just captured is 4:2:0, as the encoder takes it, and its pixels are converted
        // to four bytes a pixel on the processor when read (7 to 8 ms for 5,120 × 2,880); here
        // the decoder converts as it decodes, off the processor (2 ms for decoding and reading
        // together), and the values are the same.
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat])
        if let first = indexes.first, let last = indexes.last {
            // Decoding starts at the key frame before the first frame asked for.
            reader.timeRange = CMTimeRange(start: Self.time(of: first), end: Self.time(of: last + 1))
        }
        decoding = (reader, reader.outputProvider(for: output))
        try reader.start()
    }

    /// The next of the frames asked for, or `nil` once the file holds no more of them.
    func next() async throws -> (index: Int, pixelBuffer: CVReadOnlyPixelBuffer)? {
        guard let provider = decoding?.provider else { return nil }
        while position < wanted.count, let sample = try await AssetThread.reading.run({ try await provider.next() }) {
            try Task.checkCancellation()
            guard let frame = CMReadySampleBuffer<CVReadOnlyPixelBuffer>(sample) else { continue }
            let index = Int((frame.presentationTimeStamp.seconds * Double(ChunkRecord.frameRate)).rounded())
            while position < wanted.count, wanted[position] < index {
                skipped.append(wanted[position])
                position += 1
            }
            guard position < wanted.count, wanted[position] == index else { continue }
            position += 1
            return (index, frame.content)
        }
        return nil
    }

    /// The frames asked for that the file does not hold, once `next()` returned `nil`.
    var missing: [Int] { skipped + wanted[position...] }

    private static func time(of index: Int) -> CMTime {
        CMTime(value: CMTimeValue(index), timescale: ChunkRecord.frameRate)
    }
}
