import Accelerate
import Foundation
import os

/// The sound the library holds, as playback hears it: the Mac's track and the microphone's of
/// every recording added together, each sample at its moment, and silence where nothing was
/// recorded.
///
/// The microphone is heard with what it heard of the speakers taken out: the Mac's sound and
/// what this app played (`EchoCancellation`), so that what the Mac played is heard once, from
/// its own track. A reference the microphone did not hear (`EchoCoherence`), as with
/// headphones, is not taken out. A block is cleaned on its own, from `leadIn` before it, so that it is the
/// same whichever way playback came to it; where nothing played through the speakers, or
/// without the transcription model, whose echo canceller this is, the microphone is heard as
/// it was recorded. What this app played is not heard: it is sound of the library played
/// again.
///
/// Nothing of an app the user excludes is heard, also from before it was excluded: while
/// such an app played sound or used a microphone (the activity log's spans), both tracks
/// are silent, since the microphone heard what the Mac played.
nonisolated struct LibrarySound: PlaybackSource {
    /// How long the canceller runs before a block, so that it has learned the echo by the
    /// block's start: 8 s. Measured on recordings with loudspeakers, each block cleaned from
    /// 8 s before it took out within 4.8 dB of the echo that the cleaning of the whole recording
    /// took out, and at least 23 dB; from 4 s before, within 20 dB.
    static let leadIn = 8 * SoundTrack.sampleRate
    /// The least stretch tested for an echo: 4 s, 125 segments of the test.
    static let leastTested = 4 * SoundTrack.sampleRate
    private static let logger = Logger(subsystem: "Playback", category: "LibrarySound")

    let library: Library
    /// The apps excluded now.
    let excludedBundleIDs: @Sendable () async -> Set<String>
    /// The echo canceller, or `nil` while there is none.
    var canceller: @Sendable () async -> (any EchoCanceller)? = { nil }

    func block(_ index: Int) async -> [Float]? {
        let length = PlaybackTime.blockLength
        let total = length + PlaybackTime.fadeLength
        let first = index * length
        let start = PlaybackTime.date(ofSample: Double(first))
        let end = PlaybackTime.date(ofSample: Double(first + total))
        guard let sounds = try? await library.sounds(from: start, to: end), !sounds.isEmpty else { return nil }
        var block = [Float](repeating: 0, count: total)
        var holdsSound = false
        for sound in sounds {
            let soundFirst = Int(PlaybackTime.sample(at: sound.startDate).rounded())
            let from = max(first - soundFirst, 0)
            let offset = soundFirst + from - first
            guard offset < total else { continue }
            let url = library.location.soundURL(relativePath: sound.relativePath)
            let heard = await heardSamples(in: url, from: from, count: total - offset)
            // Whoever asked no longer wants the block: nothing more of it is read.
            guard !Task.isCancelled else { return nil }
            guard !heard.isEmpty else { continue }
            let range = offset..<(offset + heard.count)
            block.replaceSubrange(range, with: vDSP.add(heard, block[range]))
            holdsSound = true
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
                let to = span.endDate.map { PlaybackTime.sample(at: $0.addingTimeInterval(span.resolution)) - Double(first) } ?? Double(total)
                let lower = Int(min(max(from, 0), Double(total)))
                let upper = Int(min(max(to, 0), Double(total)))
                if lower < upper { vDSP.clear(&block[lower..<upper]) }
            }
        }
        // Two tracks added together can pass full scale.
        vDSP.clip(block, to: -1...1, result: &block)
        return block
    }

    /// What is heard of one sound file from `from` on, at most `count` samples: its Mac's
    /// track and its microphone's, cleaned. Empty when the file holds none of it or cannot be
    /// read.
    private func heardSamples(in url: URL, from: Int, count: Int) async -> [Float] {
        let canceller = await canceller()
        // The canceller's lead-in, and before it as much of the references as the longest
        // delay of an echo reaches back.
        let context = canceller == nil ? 0 : Self.leadIn + EchoDelay.longest
        let readFrom = max(0, from - context)
        // The canceller's output is whole only up to its settling length before the input's
        // end, given whole steps from where its run starts; so the run is given that much more.
        var limit = count + from - readFrom
        if canceller != nil {
            let runFrom = Self.runStart(from: from, start: readFrom)
            let step = EchoCancellation.step
            limit = runFrom + (from + count - runFrom + EchoCancellation.settlingLength + step - 1) / step * step - readFrom
        }
        let system = (try? await SoundFileReader.samples(of: .system, in: url, from: readFrom, limit: limit)) ?? []
        var microphone = (try? await SoundFileReader.samples(of: .microphone, in: url, from: readFrom, limit: limit)) ?? []
        if let canceller, !microphone.isEmpty {
            let played = (try? await SoundFileReader.samplesOrSilence(of: .played, in: url, from: readFrom, limit: limit, count: system.count)) ?? []
            do {
                microphone = try await Self.clean(microphone, of: [system, played], start: readFrom, from: max(from, readFrom), with: canceller)
            } catch is CancellationError {
                return []
            } catch {
                Self.logger.error("Could not take the Mac's sound out of the microphone's: \(error.localizedDescription)")
            }
        }
        // Whoever asked no longer wants the samples.
        guard !Task.isCancelled else { return [] }
        let skip = from - readFrom
        let heardCount = min(max(system.count, microphone.count) - skip, count)
        guard heardCount > 0 else { return [] }
        var heard = [Float](repeating: 0, count: heardCount)
        for track in [system, microphone] where track.count > skip {
            let range = 0..<min(track.count - skip, heardCount)
            heard.replaceSubrange(range, with: vDSP.add(heard[range], track[(skip + range.lowerBound)..<(skip + range.upperBound)]))
        }
        return heard
    }

    /// The microphone's samples, which start at `start` in the sound, with what it heard of
    /// `references` taken out from `from` on, the canceller having run from `leadIn` before
    /// that; before `from` they are as given. Where a stretch the canceller ran over begins or
    /// ends, the microphone as heard and its cleaned samples are crossed over
    /// `PlaybackTime.fadeLength`, after the canceller's output has settled, so that the change
    /// makes no click.
    static func clean(
        _ microphone: [Float], of references: [[Float]], start: Int, from: Int, with canceller: any EchoCanceller
    ) async throws -> [Float] {
        let end = start + microphone.count
        // A file still being written may hold less than was asked for.
        guard from < end else { return microphone }
        let runFrom = runStart(from: from, start: start)
        // What is tested for an echo: the samples asked for, and before them as much of the
        // lead-in as makes `leastTested`. The rest of the lead-in only readies the canceller: an
        // echo heard only there, as through speakers before headphones were put on, does not
        // count for what is heard after it.
        let tested = (min(from, max(runFrom, end - leastTested)) - start)..<microphone.count
        var echoes: [EchoReference] = []
        for samples in references {
            try Task.checkCancellation()
            // A reference that ends first goes on in silence.
            let lined = Array(samples.prefix(microphone.count)) + [Float](repeating: 0, count: max(0, microphone.count - samples.count))
            // Left out when the microphone did not hear it, as with headphones: the microphone
            // is then heard as it was recorded. Taken out at the delay the test found it at.
            let delay = EchoCoherence.heardDelay(microphone[tested], reference: lined[tested])
            echoes.append(EchoReference(samples: TrackSamples(start: start, samples: lined), delay: delay))
        }
        var cleaning = EchoCancellation(from: runFrom)
        try await cleaning.clean(
            to: end, microphone: TrackSamples(start: start, samples: microphone), references: echoes, isEnd: true, with: canceller
        )
        let taken = cleaning.take(runFrom..<end)
        var heard = microphone
        let settling = canceller.settlingLength
        let fade = PlaybackTime.fadeLength
        for stretch in taken.cleaned {
            // A stretch cut by the run's start or end goes on past it: no crossing there.
            let isWholeStart = stretch.lowerBound > runFrom
            let isWholeEnd = stretch.upperBound < end
            let lower = stretch.lowerBound + (isWholeStart ? settling : 0)
            let upper = stretch.upperBound - (isWholeEnd ? settling : 0)
            // A stretch of the lead-in that ends before `from` changes nothing that is heard.
            guard max(lower, from) < upper else { continue }
            for position in max(lower, from)..<upper {
                var weight: Float = 1
                if isWholeStart, position - lower < fade { weight = Float(position - lower) / Float(fade) }
                if isWholeEnd, upper - position <= fade { weight = min(weight, Float(upper - position - 1) / Float(fade)) }
                let raw = microphone[position - start]
                heard[position - start] = raw + weight * (taken.samples[position - runFrom] - raw)
            }
        }
        return heard
    }

    /// Where the canceller's run starts for samples asked for from `from`, in a stretch read
    /// from `start`.
    static func runStart(from: Int, start: Int) -> Int {
        max(start, from - leadIn)
    }

    /// Whether a span of sound in use is of a process that worked for an excluded app.
    static func isOfAny(_ excluded: Set<String>, _ span: SpanRecord) -> Bool {
        let value = Data(span.value.utf8)
        guard let app = (try? JSONSerialization.jsonObject(with: value) as? [String: Any])?["bundleID"] as? String else { return false }
        return excluded.contains(app)
    }
}
