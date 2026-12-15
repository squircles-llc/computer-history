import AVFoundation

/// Reads the tracks of a sound file back as samples, mono at `SoundTrack.sampleRate`. A file
/// holds one track, or two or three for sound recorded before each app had a track of its own
/// (`SoundRecord.trackIndex`).
nonisolated enum SoundFileReader {
    enum ReadError: Error {
        case missingTrack
        case failed((any Error)?)
    }

    /// The samples of the track at `trackIndex` from the sample `start` on, at most `limit` of them. A file
    /// that is still being written gives what of it is on disk: its finished fragments.
    /// Cancelling the task that asks ends the reading at once, with `CancellationError`.
    static func samples(ofTrack index: Int = 0, in url: URL, from start: Int = 0, limit: Int = .max) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.indices.contains(index) else { throw ReadError.missingTrack }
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

    /// Whether an earlier file holds a third track, this app's echo reference.
    static func hasPlaybackTrack(in url: URL) -> Bool {
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { return false }
        defer { AudioFileClose(file) }
        var count: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioFileGetProperty(file, kAudioFilePropertyAudioTrackCount, &size, &count) == noErr && count >= 3
    }

    /// The size of a sound file; 0 when there is none.
    static func byteCount(of url: URL) throws -> Int64 {
        do {
            guard let count = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 else { throw ReadError.failed(nil) }
            return count
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return 0
        }
    }

    /// An unreadable file may still hold audio. Only a known zero duration is empty.
    static func duration(of url: URL) async throws -> TimeInterval {
        let duration = try await AVURLAsset(url: url).load(.duration)
        guard duration.isNumeric, duration.seconds >= 0 else { throw ReadError.failed(nil) }
        return duration.seconds
    }
}
