import AVFoundation
import CoreVideo
import os
import VideoToolbox

/// Encodes captured frames of one display into a single HEVC movie.
///
/// Each captured frame becomes one video frame at `ChunkRecord.frameRate`, regardless of
/// when it was captured, so a frame is addressed by its index alone. The movie is written
/// in fragments so that a crash loses at most the last few frames.
///
/// The frames are encoded by a compression session of VideoToolbox, and the asset writer
/// only stores what it gives. An asset writer that encodes does so on threads of its own,
/// at a priority that nothing waiting for it raises: while every core was busy, ending a
/// chunk of four frames waited 14 s for them, against 0.7 s with the session's own encoder
/// (`Documentation/Lessons.md`, "An asset writer encodes on threads nothing raises"). The
/// session gives the same bytes as the writer's encoder with the same settings.
///
/// The session gives each frame it has encoded to a handler on a thread of its own; the
/// writer stores what it has been given at the next call (`append`, `finish`), so the file
/// holds every frame but the last one or two. After the first frame that could not be
/// encoded or stored, nothing more is stored and every call fails: the movie holds the
/// frames before it, without a gap.
nonisolated final class ChunkWriter {
    enum Failure: Error {
        /// The compression session could not be made or set up, with VideoToolbox's status.
        case session(OSStatus)
        /// A frame could not be encoded, with VideoToolbox's status.
        case encoding(OSStatus)
    }

    let url: URL
    let width: Int
    let height: Int
    /// How many frames were handed to the encoder.
    private(set) var frameCount = 0
    /// How many frames are stored in the movie: the first ones handed to the encoder.
    private var storedCount = 0

    private let session: VTCompressionSession
    private let writer: AVAssetWriter
    private let receiver: AVAssetWriterInput.SampleBufferReceiver
    /// What the session's handler has given and nothing has stored yet.
    private let given = OSAllocatedUnfairLock(initialState: Given())

    private struct Given: Sendable {
        /// The encoded frames, in the order the session gave them.
        var frames: [CMReadySampleBuffer<CMSampleBuffer.DynamicContent>] = []
        /// The first frame the session could not encode, with its status: from there on what
        /// the session gives is dropped.
        var failure: OSStatus?
    }

    init(url: URL, width: Int, height: Int) async throws {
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
        // The input stores the frames as the session encoded them; a QuickTime movie takes
        // their format from the first one.
        receiver = writer.inputReceiver(for: AVAssetWriterInput(mediaType: .video, outputSettings: nil))

        var made: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made
        )
        guard status == noErr, let session = made else { throw Failure.session(status) }
        self.session = session
        do {
            let properties: [CFString: Any] = [
                // Constant quality keeps text sharp while static screens cost almost nothing.
                kVTCompressionPropertyKey_Quality: 0.5,
                kVTCompressionPropertyKey_MaxKeyFrameInterval: 30,
                kVTCompressionPropertyKey_ExpectedFrameRate: ChunkRecord.frameRate,
                // With reordering the encoder keeps three frames until a fourth follows them, so
                // the last frames before a screen goes still would wait in memory, out of the
                // file. Without it the encoder keeps one frame, and lets go of it when nothing
                // follows. On recorded screens reordering made files no smaller.
                kVTCompressionPropertyKey_AllowFrameReordering: false,
                // The encoder lets go of a frame once one more follows it: the capture stream
                // has only a few surfaces, and stops when none is free.
                kVTCompressionPropertyKey_MaxFrameDelayCount: 1,
                kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
                kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
                kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            ]
            let set = VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary)
            guard set == noErr else { throw Failure.session(set) }
            // Starting waits for the writer to be ready (`AssetThread`).
            try await AssetThread.writing.run { [writer] in
                try writer.start()
                writer.startSession(atSourceTime: .zero)
            }
        } catch {
            VTCompressionSessionInvalidate(session)
            throw error
        }
    }

    deinit {
        VTCompressionSessionInvalidate(session)
    }

    /// Hands a frame to the encoder, stores the frames encoded before it, and returns the
    /// frame's index.
    /// - Throws: When this frame or an earlier one could not be encoded or stored: the movie
    ///   then holds only the frames before the first that failed.
    func append(_ pixelBuffer: CVReadOnlyPixelBuffer) async throws -> Int {
        try await storeGiven()
        let time = CMTime(value: CMTimeValue(frameCount), timescale: ChunkRecord.frameRate)
        let duration = CMTime(value: 1, timescale: ChunkRecord.frameRate)
        let (session, given) = (session, given)
        // The session takes the frame at once, unless its encoder holds as many as it can:
        // then the call waits for it (`AssetThread`).
        let status = await AssetThread.writing.run {
            pixelBuffer.withUnsafeBuffer { buffer in
                VTCompressionSessionEncodeFrame(
                    session, imageBuffer: buffer, presentationTimeStamp: time, duration: duration, frameProperties: nil, infoFlagsOut: nil
                ) { status, _, sample in
                    // The session hands the encoded frame over and changes it no more.
                    nonisolated(unsafe) let sample = sample
                    let frame = status == noErr ? Self.ready(sample) : nil
                    given.withLock { given in
                        guard given.failure == nil else { return }
                        guard let frame else {
                            given.failure = status == noErr ? kVTVideoEncoderMalfunctionErr : status
                            return
                        }
                        given.frames.append(frame)
                    }
                }
            }
        }
        if status != noErr { given.withLock { $0.failure = $0.failure ?? status } }
        try failIfAnyFailed()
        defer { frameCount += 1 }
        return frameCount
    }

    private static func ready(_ sample: sending CMSampleBuffer?) -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? {
        guard let sample else { return nil }
        return CMReadySampleBuffer(unsafeBuffer: sample)
    }

    /// Stores every frame the session has given, and fails when one could not be encoded.
    private func storeGiven() async throws {
        try failIfAnyFailed()
        let frames = given.withLock { given in
            defer { given.frames = [] }
            return given.frames
        }
        for frame in frames {
            do {
                try await receiver.append(frame)
            } catch {
                given.withLock { $0.failure = $0.failure ?? kVTVideoEncoderMalfunctionErr }
                throw error
            }
            storedCount += 1
        }
        try failIfAnyFailed()
    }

    private func failIfAnyFailed() throws {
        if let status = given.withLock({ $0.failure }) { throw Failure.encoding(status) }
        if writer.status == .failed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    /// Finishes the movie and returns its size in bytes.
    /// - Throws: When the movie could not be finished (the disk was full, for one), or a frame
    ///   could not be encoded or stored: then the file holds the frames before the first that
    ///   failed, as far as they reached the disk (`ChunkRecovery.measure`).
    func finish() async throws -> Int64 {
        // Completing waits until the encoder has given every frame (`AssetThread`).
        let completed = await AssetThread.writing.run { [session] in
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        }
        if completed != noErr { given.withLock { $0.failure = $0.failure ?? completed } }
        let stored = await Result { try await storeGiven() }
        VTCompressionSessionInvalidate(session)
        receiver.finish()
        if writer.status == .writing {
            // The movie ends after the last frame stored, so that its length counts them.
            // Ending the session waits for the writer to take every frame (`AssetThread`).
            await AssetThread.writing.run { [writer, storedCount] in
                writer.endSession(atSourceTime: CMTime(value: CMTimeValue(storedCount), timescale: ChunkRecord.frameRate))
            }
            await writer.finishWriting()
        }
        try stored.get()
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
