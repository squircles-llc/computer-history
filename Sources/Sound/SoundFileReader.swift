import AVFoundation

/// Reads the tracks of a sound file back as samples, mono at `SoundTrack.sampleRate`.
nonisolated enum SoundFileReader {
    enum ReadError: Error {
        case missingTrack
        case failed((any Error)?)
    }

    /// The samples of one track, from the start of the file.
    static func samples(of track: SoundTrack, in url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let index = SoundTrack.allCases.firstIndex(of: track), index < tracks.count else { throw ReadError.missingTrack }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: tracks[index], outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: SoundTrack.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var samples: [Float] = []
        while let buffer = try await provider.next() {
            guard case .dataBuffer(let data) = buffer.content else { continue }
            let start = samples.count
            samples.append(contentsOf: repeatElement(0, count: data.count / MemoryLayout<Float>.size))
            samples.withUnsafeMutableBytes { bytes in _ = data.copyBytes(to: UnsafeMutableRawBufferPointer(rebasing: bytes[(start * 4)...])) }
        }
        guard reader.status == .completed else { throw ReadError.failed(reader.error) }
        return samples
    }

    /// How long the file's sound lasts, in seconds; zero when it cannot be read.
    static func duration(of url: URL) async -> TimeInterval {
        let duration = (try? await AVURLAsset(url: url).load(.duration)) ?? .zero
        return duration.isNumeric ? duration.seconds : 0
    }
}
