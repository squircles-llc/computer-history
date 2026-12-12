import AVFoundation

/// Encodes the tracks of a sound into one AAC file at speech quality: mono, 16 kHz,
/// 24 kbit/s, about 10.6 MB an hour for a track that holds sound and 0.6 MB for one that is
/// silent, as the track of what this app played mostly is.
///
/// The file is written in fragments, so that a crash loses at most the last few seconds.
/// The tracks start at the file's start and are as long as each other: a source that gave
/// nothing gives silence.
nonisolated final class SoundFileWriter {
    static let bitRate = 24_000
    /// How much sound a fragment holds: 10 seconds. A reader of the file while it is written
    /// sees it a fragment at a time.
    static let fragmentLength = 10 * SoundTrack.sampleRate

    let url: URL
    /// The tracks the file holds, in order.
    let tracks: [SoundTrack]
    /// How many samples each track holds.
    private(set) var sampleCount = 0

    private let writer: AVAssetWriter
    private let receivers: [SoundTrack: AVAssetWriterInput.SampleBufferReceiver]
    private let format: CMAudioFormatDescription

    /// - Parameter tracks: The tracks the file holds, in order: every track; the files written
    ///   before what this app played was kept hold the first two.
    init(url: URL, tracks: [SoundTrack] = SoundTrack.allCases) async throws {
        self.url = url
        self.tracks = tracks
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        writer.movieFragmentInterval = CMTime(value: CMTimeValue(Self.fragmentLength), timescale: CMTimeScale(SoundTrack.sampleRate))
        // The header goes to disk with the first second, so a file cut short before its
        // first full fragment can be read back.
        writer.initialMovieFragmentInterval = CMTime(value: 1, timescale: 1)
        var receivers: [SoundTrack: AVAssetWriterInput.SampleBufferReceiver] = [:]
        for track in tracks {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: SoundTrack.sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: Self.bitRate,
            ])
            receivers[track] = writer.inputReceiver(for: input)
        }
        self.receivers = receivers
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

    /// Appends the same length of sound to each track.
    func append(_ samples: [SoundTrack: [Float]]) async throws {
        let count = samples.values.map(\.count).max() ?? 0
        guard count > 0 else { return }
        let time = CMTime(value: CMTimeValue(sampleCount), timescale: CMTimeScale(SoundTrack.sampleRate))
        for track in tracks {
            var trackSamples = samples[track] ?? []
            if trackSamples.count < count { trackSamples.append(contentsOf: repeatElement(0, count: count - trackSamples.count)) }
            let data = trackSamples.withUnsafeBufferPointer { Data(buffer: $0) }
            let buffer = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(
                audioDataBuffer: CMReadOnlyDataBlockBuffer(data), formatDescription: format, sampleCount: count,
                presentationTimeStamp: time
            )
            try await receivers[track]?.append(CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(buffer))
        }
        sampleCount += count
    }

    /// Finishes the file and returns its size in bytes.
    func finish() async -> Int64 {
        if writer.status == .writing {
            // Ending the session waits until the encoders have given every packet (`AssetThread`).
            await AssetThread.writing.run {
                for receiver in receivers.values { receiver.finish() }
                writer.endSession(atSourceTime: CMTime(value: CMTimeValue(sampleCount), timescale: CMTimeScale(SoundTrack.sampleRate)))
                await writer.finishWriting()
            }
        }
        return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }
}
