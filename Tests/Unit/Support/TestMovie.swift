import AVFoundation
import CoreVideo
import os
import VideoToolbox
@testable import App

/// Movies of grey frames whose coding a test chooses: where the key frames are, whether frames
/// are stored before ones shown before them, and the colors their format names. The frames are
/// encoded in software, which makes key frames exactly where it is asked to, as the hardware
/// encoder does not always while the Mac is busy.
enum TestMovie {
    struct Failure: Error {
        let status: OSStatus
    }

    /// Writes `greys.count` frames, frame `n` of grey `greys[n]` at `n / ChunkRecord.frameRate`
    /// seconds, with a key frame at each of `keyFrames` and nowhere else.
    static func write(
        to url: URL, greys: [Int], keyFrames: Set<Int>, width: Int, height: Int, reordered: Bool = false,
        colorPrimaries: CFString = kCVImageBufferColorPrimaries_ITU_R_709_2
    ) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var made: VTCompressionSession?
        let specification = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: false] as CFDictionary
        let created = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC, encoderSpecification: specification,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made
        )
        guard created == noErr, let session = made else { throw Failure(status: created) }
        defer { VTCompressionSessionInvalidate(session) }
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_Quality: 0.5,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: greys.count + 1,
            kVTCompressionPropertyKey_AllowFrameReordering: reordered,
            kVTCompressionPropertyKey_ColorPrimaries: colorPrimaries,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        let set = VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary)
        guard set == noErr else { throw Failure(status: set) }

        // The encoder gives the frames in the order they are to be stored.
        let encoded = OSAllocatedUnfairLock<[CMReadySampleBuffer<CMSampleBuffer.DynamicContent>]>(initialState: [])
        for (index, grey) in greys.enumerated() {
            let frame = TestImages.grey(grey, width: width, height: height)
            let options = keyFrames.contains(index) ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            let status = frame.withUnsafeBuffer { buffer in
                VTCompressionSessionEncodeFrame(
                    session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: ChunkRecord.frameRate),
                    duration: CMTime(value: 1, timescale: ChunkRecord.frameRate), frameProperties: options, infoFlagsOut: nil
                ) { status, _, sample in
                    guard status == noErr, let sample else { return }
                    nonisolated(unsafe) let given = sample
                    let ready = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: given)
                    encoded.withLock { $0.append(ready) }
                }
            }
            guard status == noErr else { throw Failure(status: status) }
        }
        let completed = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard completed == noErr else { throw Failure(status: completed) }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let receiver = writer.inputReceiver(for: AVAssetWriterInput(mediaType: .video, outputSettings: nil))
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for sample in encoded.withLock({ $0 }) { try await receiver.append(sample) }
        receiver.finish()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(greys.count), timescale: ChunkRecord.frameRate))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    /// The frames of a movie as stored, in that order: their bytes, whether each is a key frame,
    /// and whether it is stored at another time than it is shown.
    static func samples(of url: URL) async throws -> [(bytes: Data, isKeyFrame: Bool, isReordered: Bool)] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let reader = try AVAssetReader(asset: asset)
        let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
        try reader.start()
        var samples: [(Data, Bool, Bool)] = []
        while let sample = try await provider.next() {
            let read: (Data, Bool, Bool)? = sample.withUnsafeSampleBuffer { buffer in
                guard CMSampleBufferGetNumSamples(buffer) > 0, let block = CMSampleBufferGetDataBuffer(buffer) else { return nil }
                var bytes = Data(count: CMBlockBufferGetDataLength(block))
                let copied = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
                guard copied == kCMBlockBufferNoErr else { return nil }
                let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]]
                let decoded = CMSampleBufferGetDecodeTimeStamp(buffer)
                return (bytes, attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true, decoded.isNumeric && decoded != CMSampleBufferGetPresentationTimeStamp(buffer))
            }
            if let read { samples.append(read) }
        }
        return samples
    }

    /// What each frame of a movie stored in the order it is shown decodes to, one frame at a
    /// time: the luma at its middle, or `nil` where it does not decode. An asset reader stops at
    /// the first frame that does not decode, and how many it gave before then varies.
    static func shownLumas(of url: URL) async throws -> [Int?] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let reader = try AVAssetReader(asset: asset)
        let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
        try reader.start()
        var session: VTDecompressionSession?
        defer { if let session { VTDecompressionSessionInvalidate(session) } }
        var lumas: [Int?] = []
        while let sample = try await provider.next() {
            let luma: Int?? = sample.withUnsafeSampleBuffer { buffer in
                guard CMSampleBufferGetNumSamples(buffer) > 0, let format = CMSampleBufferGetFormatDescription(buffer) else { return .none }
                if session.map({ !VTDecompressionSessionCanAcceptFormatDescription($0, formatDescription: format) }) ?? true {
                    if let session { VTDecompressionSessionInvalidate(session) }
                    session = nil
                    let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] as CFDictionary
                    VTDecompressionSessionCreate(
                        allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: attributes, outputCallback: nil,
                        decompressionSessionOut: &session
                    )
                }
                guard let session else { return .some(nil) }
                let decoded = OSAllocatedUnfairLock<Int?>(initialState: nil)
                let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: buffer, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                    guard status == noErr, let image else { return }
                    CVPixelBufferLockBaseAddress(image, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
                    let row = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.advanced(by: CVPixelBufferGetBytesPerRowOfPlane(image, 0) * (CVPixelBufferGetHeight(image) / 2))
                    let value = Int(row.load(fromByteOffset: CVPixelBufferGetWidth(image) / 2, as: UInt8.self))
                    decoded.withLock { $0 = value }
                }
                VTDecompressionSessionWaitForAsynchronousFrames(session)
                return .some(status == noErr ? decoded.withLock { $0 } : nil)
            }
            if let luma { lumas.append(luma) }
        }
        return lumas
    }
}
