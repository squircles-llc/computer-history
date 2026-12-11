import Accelerate
import Foundation

/// The sound the library holds, as playback hears it: both tracks of every recording added
/// together, each sample at its moment, and silence where nothing was recorded.
///
/// Nothing of an app the user excludes is heard, also from before it was excluded: while
/// such an app played sound or used a microphone (the activity log's spans), both tracks
/// are silent, since the microphone heard what the Mac played.
nonisolated struct LibrarySound: PlaybackSource {
    let library: Library
    /// The apps excluded now.
    let excludedBundleIDs: @Sendable () async -> Set<String>

    func block(_ index: Int) async -> [Float]? {
        let length = PlaybackTime.blockLength
        let first = index * length
        let start = PlaybackTime.date(ofSample: Double(first))
        let end = PlaybackTime.date(ofSample: Double(first + length))
        guard let sounds = try? await library.sounds(from: start, to: end), !sounds.isEmpty else { return nil }
        var block = [Float](repeating: 0, count: length)
        var holdsSound = false
        for sound in sounds {
            let soundFirst = Int(PlaybackTime.sample(at: sound.startDate).rounded())
            let from = max(first - soundFirst, 0)
            let offset = soundFirst + from - first
            guard offset < length else { continue }
            let url = library.location.soundURL(relativePath: sound.relativePath)
            for track in SoundTrack.allCases {
                // Whoever asked no longer wants the block: nothing more of it is read.
                guard !Task.isCancelled else { return nil }
                guard let samples = try? await SoundFileReader.samples(of: track, in: url, from: from, limit: length - offset), !samples.isEmpty else { continue }
                let range = offset..<(offset + samples.count)
                block.replaceSubrange(range, with: vDSP.add(samples, block[range]))
                holdsSound = true
            }
        }
        guard holdsSound else { return nil }
        let excluded = await excludedBundleIDs()
        if !excluded.isEmpty {
            // A span found by asking began and ended up to its resolution away from its times.
            let reach: TimeInterval = 10
            let spans = (try? await library.spans(
                from: start.addingTimeInterval(-reach), to: end.addingTimeInterval(reach),
                kinds: [AudioStateSource.inputUseKind, AudioStateSource.outputUseKind]
            )) ?? []
            for span in spans where Self.isOfAny(excluded, span) {
                let from = PlaybackTime.sample(at: span.startDate.addingTimeInterval(-span.resolution)) - Double(first)
                let to = span.endDate.map { PlaybackTime.sample(at: $0.addingTimeInterval(span.resolution)) - Double(first) } ?? Double(length)
                let range = Int(max(from, 0))..<Int(min(max(to, 0), Double(length)))
                if !range.isEmpty { vDSP.clear(&block[range]) }
            }
        }
        // Two tracks added together can pass full scale.
        vDSP.clip(block, to: -1...1, result: &block)
        return block
    }

    /// Whether a span of sound in use is of a process that worked for an excluded app.
    static func isOfAny(_ excluded: Set<String>, _ span: SpanRecord) -> Bool {
        let value = Data(span.value.utf8)
        guard let app = (try? JSONSerialization.jsonObject(with: value) as? [String: Any])?["bundleID"] as? String else { return false }
        return excluded.contains(app)
    }
}
