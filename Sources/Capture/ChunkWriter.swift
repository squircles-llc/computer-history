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
/// The session gives each frame it has encoded to a handler on a thread of its own, later
/// than the call that handed it over and as late as the Mac is busy; a task of the writer's
/// own stores each frame as soon as it is given, in order. So no frame waits in memory for a
/// later call: the file holds every frame the encoder has let go of, as far as the movie's
/// fragments have reached the disk. After the first frame that could not be encoded or
/// stored, nothing more is stored and every call fails: the movie holds the frames before
/// it, without a gap.
nonisolated final class ChunkWriter {
    enum Failure: Error, Equatable {
        /// The compression session could not be made or set up, with VideoToolbox's status.
        case session(OSStatus)
        /// A frame could not be encoded, with VideoToolbox's status.
        case encoding(OSStatus)
    }

    let url: URL
    let width: Int
    let height: Int
    /// How many frames were handed to the encoder or stored as they were.
    private(set) var frameCount = 0
    /// Whether the next frame encoded must be a key frame, as one stored as it was came before it.
    private var keyFrameIsDue = false

    private let session: VTCompressionSession
    private let writer: AVAssetWriter
    /// What the session gives, in order, for `storing`.
    private let given: AsyncStream<Frame>.Continuation
    /// Stores what the session gives, as it is given, until `given` ends.
    private let storing: Task<Int, Never>
    /// The encoder and the file can each fail while the other is still working.
    private let stored = OSAllocatedUnfairLock(initialState: Stored())

    typealias Frame = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>
    /// Stores an encoded frame in the movie.
    typealias Store = @Sendable (AVAssetWriterInput.SampleBufferReceiver, Frame) async throws -> Void

    /// What anyone can ask of the writer while it works.
    struct Watch: Sendable {
        fileprivate let stored: OSAllocatedUnfairLock<Stored>
        /// Its status, the one thing read of it here, can be read from any thread.
        nonisolated(unsafe) fileprivate let writer: AVAssetWriter

        /// Whether a frame taken by `append` was lost after it, or the file can take no more.
        var hasFailed: Bool { writer.status == .failed || stored.withLock { $0.failure != nil } }
    }

    var watch: Watch { Watch(stored: stored, writer: writer) }

    fileprivate struct Stored: Sendable {
        private(set) var failure: (any Error)?

        /// A later failure, including one while finishing, must not hide the first report.
        mutating func fail(_ error: any Error) {
            if failure == nil { failure = error }
        }
    }

    init(
        url: URL, width: Int, height: Int,
        store: @escaping Store = { try await $0.append($1) }
    ) async throws {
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
        let receiver = writer.inputReceiver(for: AVAssetWriterInput(mediaType: .video, outputSettings: nil))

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
        let (frames, given) = AsyncStream.makeStream(of: Frame.self)
        self.given = given
        storing = Task { [stored] in
            var count = 0
            do {
                for await frame in frames {
                    // With reordering off, each timestamp must be the next index.
                    // Never store a later image in the place of a missing one.
                    let expected = CMTime(value: CMTimeValue(count), timescale: ChunkRecord.frameRate)
                    guard frame.presentationTimeStamp == expected else { throw Failure.encoding(kVTVideoEncoderMalfunctionErr) }
                    try await store(receiver, frame)
                    count += 1
                }
            } catch {
                stored.withLock { $0.fail(error) }
                given.finish()
            }
            receiver.finish()
            return count
        }
    }

    deinit {
        given.finish()
        VTCompressionSessionInvalidate(session)
    }

    /// Each frame the session accepts uses one index, even if encoding it fails.
    /// Returns the index only if no failure has been reported. A failure reported
    /// after this call returns is seen by the next append, by `finish()` or by `watch`.
    func append(_ pixelBuffer: CVReadOnlyPixelBuffer) async throws -> Int {
        let properties = keyFrameIsDue ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let index = try await append { session, time, duration, output in
            pixelBuffer.withUnsafeBuffer { buffer in
                VTCompressionSessionEncodeFrame(
                    session, imageBuffer: buffer, presentationTimeStamp: time, duration: duration, frameProperties: properties, infoFlagsOut: nil,
                    outputHandler: output
                )
            }
        }
        keyFrameIsDue = false
        return index
    }

    /// Stores a frame encoded before, as it is, at the next index. The frames it was coded
    /// from must be stored right before it, unchanged: it is a key frame, or follows one
    /// stored by this call with every frame between. Fails as `append(_:)` does.
    func append(copying frame: Frame) async throws -> Int {
        let index = frameCount
        let time = CMTime(value: CMTimeValue(index), timescale: ChunkRecord.frameRate)
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: ChunkRecord.frameRate), presentationTimeStamp: time, decodeTimeStamp: time)
        let placed = try frame.withUnsafeSampleBuffer { buffer in
            // The copy is new, and shares only the frame's bytes, which nothing changes.
            nonisolated(unsafe) let copy = try CMSampleBuffer(copying: buffer, withNewTiming: [timing])
            return Frame(unsafeBuffer: copy)
        }
        // Completing waits until the encoder has given every frame handed to it (`AssetThread`),
        // so that this one is stored after them.
        try await AssetThread.writing.run {
            try failIfAnyFailed()
            let completed = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            guard completed == noErr else {
                stored.withLock { $0.fail(Failure.encoding(completed)) }
                return
            }
            given.yield(placed)
            frameCount += 1
        }
        // The encoder does not hold this frame, so the next it encodes may not be coded from it.
        keyFrameIsDue = true
        try failIfAnyFailed()
        return index
    }

    /// The session can give a frame back before the call returns or after it.
    func append(encoding encode: (VTCompressionSession, CMTime, CMTime, @escaping VTCompressionOutputHandler) -> OSStatus) async throws -> Int {
        let index = frameCount
        let time = CMTime(value: CMTimeValue(index), timescale: ChunkRecord.frameRate)
        let duration = CMTime(value: 1, timescale: ChunkRecord.frameRate)
        // The session takes the frame at once, unless its encoder holds as many as it can:
        // then the call waits for it (`AssetThread`).
        try await AssetThread.writing.run {
            try failIfAnyFailed()
            let status = encode(session, time, duration) { [given, stored] status, _, sample in
                // The session hands the encoded frame over and changes it no more.
                nonisolated(unsafe) let sample = sample
                if status == noErr, let frame = Self.ready(sample) {
                    given.yield(frame)
                } else {
                    // Callbacks arrive in order. Stop submissions now and end the stream
                    // here, so all earlier frames still drain and no later one is stored.
                    let failure = Failure.encoding(status == noErr ? kVTVideoEncoderMalfunctionErr : status)
                    stored.withLock { $0.fail(failure) }
                    given.finish()
                }
            }
            if status == noErr {
                frameCount += 1
            } else {
                // A rejected submission can precede the callbacks of accepted frames.
                // Leave the stream open for those callbacks until finish().
                stored.withLock { $0.fail(Failure.encoding(status)) }
            }
        }
        try failIfAnyFailed()
        return index
    }

    private static func ready(_ sample: sending CMSampleBuffer?) -> Frame? {
        guard let sample else { return nil }
        return CMReadySampleBuffer(unsafeBuffer: sample)
    }

    private func failIfAnyFailed() throws {
        let writeFailure = writer.status == .failed ? writer.error ?? CocoaError(.fileWriteUnknown) : nil
        try stored.withLock { state in
            if let writeFailure { state.fail(writeFailure) }
            if let failure = state.failure { throw failure }
        }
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
        if completed != noErr { stored.withLock { $0.fail(Failure.encoding(completed)) } }
        VTCompressionSessionInvalidate(session)
        // Every frame is given by now; the input is finished once they are stored.
        given.finish()
        let storedCount = await storing.value
        let failure = stored.withLock { $0.failure }
        if writer.status == .writing {
            // The movie ends after the last frame stored, so that its length counts them.
            // Ending the session waits for the writer to take every frame (`AssetThread`).
            await AssetThread.writing.run { [writer] in
                writer.endSession(atSourceTime: CMTime(value: CMTimeValue(storedCount), timescale: ChunkRecord.frameRate))
            }
            await writer.finishWriting()
        }
        if let failure { throw failure }
        // The session may accept a submission without producing a frame. In that
        // case recovery counts only the samples the file actually holds.
        guard storedCount == frameCount else { throw Failure.encoding(kVTVideoEncoderMalfunctionErr) }
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        let bytes = try ChunkRecord.byteCount(at: url)
        guard storedCount == 0 || bytes > 0 else { throw CocoaError(.fileWriteUnknown) }
        return bytes
    }
}

nonisolated enum ChunkRecovery {
    enum Failure: Error { case unknownLength }

    /// How many frames the movie at `url` holds, as far as it was written, and its size. A
    /// file that is not there, or that ends before the movie's header does, holds none. The
    /// header is written with the first frame, so a movie with one holds some.
    /// - Throws: When that cannot be said now, for one because the disk gives an error. The
    ///   movie can be whole then.
    static func measure(_ url: URL) async throws -> (frameCount: Int, byteCount: Int64) {
        let bytes: Int64
        do { bytes = try ChunkRecord.byteCount(at: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return (0, 0) }
        guard try hasMovieHeader(url, byteCount: bytes) else { return (0, bytes) }
        let duration = try await AVURLAsset(url: url).load(.duration)
        guard duration.isNumeric else { throw Failure.unknownLength }
        let frameCount = Int((duration.seconds * Double(ChunkRecord.frameRate)).rounded())
        guard frameCount > 0 else { throw Failure.unknownLength }
        return (frameCount, bytes)
    }

    /// Whether the file holds a whole movie header. A QuickTime file is a row of boxes, each
    /// with its length and its type before its content.
    private static func hasMovieHeader(_ url: URL, byteCount: Int64) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var start: UInt64 = 0
        let end = UInt64(byteCount)
        while start + 8 <= end {
            try file.seek(toOffset: start)
            // The size says that these bytes are there.
            let headLength = Int(min(16, end - start))
            guard let head = try file.read(upToCount: headLength), head.count == headLength else { throw CocoaError(.fileReadUnknown) }
            func number(_ bytes: Data) -> UInt64 { bytes.reduce(0) { $0 << 8 | UInt64($1) } }
            var length = number(head.prefix(4))
            // A length of 1 says that the length follows the type, and 0 that the box is the last.
            if length == 1, head.count == 16 { length = number(head.suffix(8)) } else if length == 0 { length = end - start }
            guard length >= 8 else { throw CocoaError(.fileReadCorruptFile) }
            // The file ends within this box.
            guard length <= end - start else { return false }
            if head.dropFirst(4).prefix(4) == Data("moov".utf8) { return true }
            start += length
        }
        return false
    }
}
