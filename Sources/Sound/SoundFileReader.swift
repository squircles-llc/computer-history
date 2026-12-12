import AVFoundation

/// Reads the tracks of a sound file back as samples, mono at `SoundTrack.sampleRate`.
nonisolated enum SoundFileReader {
    enum ReadError: Error {
        case missingTrack
        case failed((any Error)?)
    }

    /// The samples of one track from the sample `start` on, at most `limit` of them. A file
    /// that is still being written gives what of it is on disk: its finished fragments.
    /// Cancelling the task that asks ends the reading at once, with `CancellationError`.
    static func samples(of track: SoundTrack, in url: URL, from start: Int = 0, limit: Int = .max) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let index = SoundTrack.allCases.firstIndex(of: track), index < tracks.count else { throw ReadError.missingTrack }
        // Cancelling is the one thing a reader takes from another thread than its own.
        nonisolated(unsafe) let reader = try AVAssetReader(asset: asset)
        let rate = CMTimeScale(SoundTrack.sampleRate)
        reader.timeRange = CMTimeRange(
            start: CMTime(value: CMTimeValue(start), timescale: rate),
            duration: limit == .max ? .positiveInfinity : CMTime(value: CMTimeValue(limit), timescale: rate)
        )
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
        return try await withTaskCancellationHandler {
            try await AssetThread.reading.run {
                try Task.checkCancellation()
                try reader.start()
                var samples: [Float] = []
                while samples.count < limit, let buffer = try await provider.next() {
                    guard case .dataBuffer(let data) = buffer.content else { continue }
                    let start = samples.count
                    samples.append(contentsOf: repeatElement(0, count: data.count / MemoryLayout<Float>.size))
                    samples.withUnsafeMutableBytes { bytes in _ = data.copyBytes(to: UnsafeMutableRawBufferPointer(rebasing: bytes[(start * 4)...])) }
                }
                if samples.count >= limit {
                    reader.cancelReading()
                    samples.removeLast(samples.count - limit)
                } else if reader.status != .completed {
                    try Task.checkCancellation()
                    throw ReadError.failed(reader.error)
                }
                return samples
            }
        } onCancel: {
            reader.cancelReading()
        }
    }

    /// The samples of a track, as `samples` reads them, or `count` samples of silence when the
    /// file has no such track: a file recorded before the track was kept.
    static func samplesOrSilence(of track: SoundTrack, in url: URL, from start: Int, limit: Int, count: Int) async throws -> [Float] {
        do {
            return try await samples(of: track, in: url, from: start, limit: limit)
        } catch ReadError.missingTrack {
            return [Float](repeating: 0, count: count)
        }
    }

    /// An unreadable file may still hold audio. Only a known zero duration is empty.
    static func duration(of url: URL) async throws -> TimeInterval {
        let duration = try await AVURLAsset(url: url).load(.duration)
        guard duration.isNumeric, duration.seconds >= 0 else { throw ReadError.failed(nil) }
        return duration.seconds
    }
}
