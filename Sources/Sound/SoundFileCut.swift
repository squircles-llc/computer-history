import AVFoundation

/// Writes parts of one track of a sound file to files of their own, so that the rest is gone
/// from the disk. The encoded packets of the parts are copied as they are, so what is kept is
/// not encoded again and loses nothing.
///
/// A packet is placed by its time less the encoder's delay, which the track's first packets
/// say to leave out: the sound it holds lies there. An AAC packet holds `packetLength`
/// samples, but is coded in a window twice as long that
/// overlaps the packets on each side. So where a part is cut out of the track, it keeps only
/// the packets that lie wholly inside it at least a packet away from the cut (`keeps(_:packetAt:)`):
/// nothing of what is cut out is left in a packet that is kept. The first packet after a cut
/// is decoded without the one before it, so its first samples fade in. A part that goes from
/// the track's start or to its end keeps the packets there as they are, with what the file
/// says of the encoder's delay and of the last packet's length.
nonisolated enum SoundFileCut {
    /// The samples of one AAC packet.
    static let packetLength = 1024

    enum Failure: Error, LocalizedError {
        case missingTrack
        /// The file is gone, or its track holds no sound.
        case noSound
        case writing((any Error)?)

        var errorDescription: String? {
            switch self {
            case .missingTrack: "The sound file does not hold the track."
            case .noSound: "The sound file holds no sound."
            case .writing(let error): "A part of the sound file could not be written: \(error?.localizedDescription ?? "unknown error")"
            }
        }
    }

    /// One part written: where its first sample was in the track, how many samples it holds,
    /// and its size in bytes.
    struct Part: Sendable, Equatable {
        let start: Int
        let sampleCount: Int
        let byteCount: Int64
    }

    /// Whether keeping `range` of a track keeps the packet whose sound begins at `position`:
    /// whether it begins a packet or more after the range's start and ends a packet or more
    /// before its end. A range from 0 keeps every packet from the track's start, and one to
    /// `Int.max` every packet to its end. The encoder's delay puts the packets' starts off
    /// whole multiples of a packet.
    static func keeps(_ range: Range<Int>, packetAt position: Int) -> Bool {
        (range.lowerBound <= 0 || position >= range.lowerBound + packetLength)
            && (range.upperBound == .max || position <= range.upperBound - 2 * packetLength)
    }

    /// Writes the packets of the track at `trackIndex` of `source` that `keeps(_:packetAt:)` keeps of each
    /// of `ranges`, in samples from the track's start, to the file of the same place in
    /// `destinations`, and returns what each holds, from its first sample after the encoder's
    /// delay; `nil` for a range that keeps no packet, whose file is not made. The source is not changed. When the writing fails, the files
    /// made are left for the caller to remove.
    static func write(
        trackIndex: Int, of source: URL, ranges: [Range<Int>], to destinations: [URL]
    ) async throws -> [Part?] {
        guard try SoundFileReader.byteCount(of: source) > 0 else { throw Failure.noSound }
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.indices.contains(trackIndex) else { throw Failure.missingTrack }
        let track = tracks[trackIndex]
        let hint = try await track.load(.formatDescriptions).first
        let duration = try await track.load(.timeRange).duration
        guard duration.isNumeric else { throw Failure.missingTrack }
        let length = Int(duration.convertScale(Int32(SoundTrack.sampleRate), method: .roundHalfAwayFromZero).value)
        guard length > 0 else { throw Failure.noSound }
        nonisolated(unsafe) let reader = try AVAssetReader(asset: asset)
        let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
        // Each part's writer, made at its first packet.
        var writers: [Int: Writer] = [:]
        // The encoder's delay: the samples the track's first packets say to leave out. A packet
        // stamped at a time holds the sound of the delay before it. So the first packets wait
        // until the delay is known.
        var delay: Int?
        var waiting: [(packet: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>, time: CMTime, trim: Int)] = []
        func place(_ packet: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>, at time: CMTime, delay: Int) async throws {
            let position = Int(time.value) - delay
            guard position < length, let part = ranges.firstIndex(where: { keeps($0, packetAt: position) }) else { return }
            // An earlier file may express its final padding by its edit list alone.
            // A new file starting midstream needs the trim on the packet itself.
            let padding = position + packetLength - length
            if padding > 0 {
                let trim = CMTime(value: CMTimeValue(padding), timescale: CMTimeScale(SoundTrack.sampleRate))
                packet.withUnsafeSampleBuffer {
                    CMSetAttachment($0, key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd, value: CMTimeCopyAsDictionary(trim, allocator: nil), attachmentMode: kCMAttachmentMode_ShouldPropagate)
                }
            }
            if writers[part] == nil {
                writers[part] = try await Writer(url: destinations[part], hint: hint, at: time, position: position)
            }
            try await writers[part]?.append(packet, end: min(length, position + packetLength), rawEnd: min(Int(time.value) + packetLength, length + delay))
        }
        try await AssetThread.reading.run {
            try reader.start()
            while let buffer = try await provider.next() {
                let packets = try buffer.withUnsafeSampleBuffer { try Self.packets(of: $0) }
                for (packet, trim) in packets {
                    let time = packet.presentationTimeStamp.convertScale(Int32(SoundTrack.sampleRate), method: .roundHalfAwayFromZero)
                    if let delay {
                        try await place(packet, at: time, delay: delay)
                    } else if trim > 0 {
                        waiting.append((packet, time, trim))
                    } else {
                        let known = waiting.reduce(0) { $0 + $1.trim }
                        delay = known
                        for first in waiting { try await place(first.packet, at: first.time, delay: known) }
                        waiting = []
                        try await place(packet, at: time, delay: known)
                    }
                }
            }
            // A track of only trimmed packets.
            let known = waiting.reduce(0) { $0 + $1.trim }
            for first in waiting { try await place(first.packet, at: first.time, delay: known) }
            if reader.status != .completed { throw Failure.writing(reader.error) }
        }
        var parts = [Part?](repeating: nil, count: ranges.count)
        for (part, writer) in writers {
            try await writer.finish()
            let byteCount = (try? FileManager.default.attributesOfItem(atPath: destinations[part].path)[.size] as? Int64) ?? 0
            let start = max(writer.first, 0)
            parts[part] = Part(start: start, sampleCount: max(writer.end - start, 0), byteCount: byteCount)
        }
        return parts
    }

    /// Each packet of a buffer as a buffer of its own, with what it says of the samples to
    /// leave out of it, which only the track's first and last packets say; and how many
    /// samples to leave out at its start.
    private static func packets(of buffer: CMSampleBuffer) throws -> [(CMReadySampleBuffer<CMSampleBuffer.DynamicContent>, trim: Int)] {
        try (0..<CMSampleBufferGetNumSamples(buffer)).map { index in
            var packet: CMSampleBuffer?
            guard CMSampleBufferCopySampleBufferForRange(
                allocator: nil, sampleBuffer: buffer, sampleRange: CFRange(location: index, length: 1), sampleBufferOut: &packet
            ) == noErr, let packet else { throw Failure.writing(nil) }
            // The copy is this function's own: nothing else holds it.
            let trim = (CMGetAttachment(packet, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, attachmentModeOut: nil) as? NSDictionary)
                .map { CMTimeMakeFromDictionary($0).convertScale(Int32(SoundTrack.sampleRate), method: .roundHalfAwayFromZero).value } ?? 0
            nonisolated(unsafe) let owned = packet
            return (CMReadySampleBuffer(unsafeBuffer: owned), Int(trim))
        }
    }

    /// The writer of one part: its packets as they are.
    private final class Writer {
        let first: Int
        private(set) var end: Int
        /// Session times use packet timestamps. Only the audible extent removes priming
        /// and the last packet's padding.
        private var rawEnd = 0
        private let writer: AVAssetWriter
        private let receiver: AVAssetWriterInput.SampleBufferReceiver

        init(url: URL, hint: CMFormatDescription?, at time: CMTime, position: Int) async throws {
            first = position
            end = position
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
            // The default movie time scale rounds an edit to 1/600 s. A part's boundaries
            // have to be exact samples even for a cut only two packets long.
            writer.movieTimeScale = CMTimeScale(SoundTrack.sampleRate)
            receiver = writer.inputReceiver(for: AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint))
            try await AssetThread.writing.run { [writer] in
                try writer.start()
                writer.startSession(atSourceTime: time)
            }
        }

        func append(_ packet: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>, end: Int, rawEnd: Int) async throws {
            try await receiver.append(packet)
            self.end = end
            self.rawEnd = rawEnd
        }

        func finish() async throws {
            try await AssetThread.writing.run {
                receiver.finish()
                writer.endSession(atSourceTime: CMTime(value: CMTimeValue(rawEnd), timescale: CMTimeScale(SoundTrack.sampleRate)))
                await writer.finishWriting()
                guard writer.status == .completed else { throw Failure.writing(writer.error) }
            }
        }
    }
}
