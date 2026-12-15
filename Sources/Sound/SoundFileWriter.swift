import AVFoundation

/// Encodes one track of sound into an AAC file of its own at speech quality: mono, 16 kHz,
/// 24 kbit/s, about 10.6 MB an hour.
///
/// The file is written in fragments, so that a crash loses at most the last few seconds.
nonisolated final class SoundFileWriter {
    static let bitRate = 24_000
    /// How much sound a fragment holds: 10 seconds. A reader of the file while it is written
    /// sees it a fragment at a time.
    static let fragmentLength = 10 * SoundTrack.sampleRate

    let url: URL
    /// How many samples the track holds.
    private(set) var sampleCount = 0

    private let writer: AVAssetWriter
    private let receiver: AVAssetWriterInput.SampleBufferReceiver
    private let format: CMAudioFormatDescription

    init(url: URL) async throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        writer.movieTimeScale = CMTimeScale(SoundTrack.sampleRate)
        writer.movieFragmentInterval = CMTime(value: CMTimeValue(Self.fragmentLength), timescale: CMTimeScale(SoundTrack.sampleRate))
        // The header goes to disk with the first second, so a file cut short before its
        // first full fragment can be read back.
        writer.initialMovieFragmentInterval = CMTime(value: 1, timescale: 1)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: SoundTrack.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: Self.bitRate,
        ])
        receiver = writer.inputReceiver(for: input)
        format = try CMAudioFormatDescription(audioStreamBasicDescription: AudioStreamBasicDescription(
            mSampleRate: Double(SoundTrack.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1,
            mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
        ))
        // Starting makes the encoders and waits for them (`AssetThread`).
        try await AssetThread.writing.run { [writer] in
            try writer.start()
            writer.startSession(atSourceTime: .zero)
        }
    }

    /// Appends sound to the track.
    func append(_ samples: [Float]) async throws {
        guard !samples.isEmpty else { return }
        let time = CMTime(value: CMTimeValue(sampleCount), timescale: CMTimeScale(SoundTrack.sampleRate))
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let buffer = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(
            audioDataBuffer: CMReadOnlyDataBlockBuffer(data), formatDescription: format, sampleCount: samples.count,
            presentationTimeStamp: time
        )
        try await receiver.append(CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(buffer))
        sampleCount += samples.count
    }

    /// Finishes the file and returns its size in bytes. When this throws, the file holds what
    /// reached the disk before the failure.
    func finish() async throws -> Int64 {
        if writer.status == .writing {
            // Ending the session waits until the encoders have given every packet (`AssetThread`).
            await AssetThread.writing.run {
                receiver.finish()
                writer.endSession(atSourceTime: CMTime(value: CMTimeValue(sampleCount), timescale: CMTimeScale(SoundTrack.sampleRate)))
                await writer.finishWriting()
            }
        }
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        guard let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 else { throw CocoaError(.fileReadUnknown) }
        return size
    }
}
