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
/// An excluded app's own tracks are left out. The microphone is silent while an excluded
/// app used it. On older recordings where every app played into one track, that track is
/// silent while an excluded app used a microphone or played sound.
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
        let canceller = await canceller()
        // Line every file up by time, including the references from before the microphone
        // opened and the settling time after the block. Feed the canceller whole steps.
        let context = canceller == nil ? 0 : Self.leadIn + EchoDelay.longest
        let first = index * length - context
        let run = Self.runStart(from: context, start: 0)
        let step = EchoCancellation.step
        let count = canceller == nil ? total : run + (context + total - run + EchoCancellation.settlingLength + step - 1) / step * step
        let start = PlaybackTime.date(ofSample: Double(first))
        let end = PlaybackTime.date(ofSample: Double(first + count))
        let excluded = ExcludedApps(await excludedBundleIDs())
        guard let sounds = try? await library.sounds(from: start, to: end), !sounds.isEmpty,
              let spans = try? await library.excludedSoundUse(excluded, from: start, to: end) else { return nil }
        var system = [Float](repeating: 0, count: count)
        var played = system
        var microphone = system
        var holdsSound = false
        var holdsMicrophone = false
        for sound in sounds {
            if let app = sound.track.bundleID, excluded.isExcluded(app) { continue }
            let delta = Int(PlaybackTime.sample(at: sound.startDate).rounded()) - first
            let offset = max(0, delta)
            guard offset < count else { continue }
            let url = library.location.soundURL(relativePath: sound.relativePath)
            guard var samples = try? await SoundFileReader.samples(
                ofTrack: sound.trackIndex, in: url, from: max(0, -delta), limit: count - offset
            ), !samples.isEmpty else { continue }
            guard !Task.isCancelled else { return nil }
            let range = offset..<(offset + samples.count)
            if sound.track == .microphone || sound.track == .mixed {
                for span in spans where sound.track == .mixed || span.kind == AudioStateSource.inputUseKind {
                    let from = PlaybackTime.sample(at: span.startDate.addingTimeInterval(-span.resolution)) - Double(first + offset)
                    let to = span.endDate.map { PlaybackTime.sample(at: $0.addingTimeInterval(span.resolution)) - Double(first + offset) } ?? Double(samples.count)
                    let lower = Int(max(0, from.rounded(.down)))
                    let upper = Int(min(Double(samples.count), to.rounded(.up)))
                    if lower < upper { vDSP.clear(&samples[lower..<upper]) }
                }
            }
            if sound.track != .played, range.overlaps(context..<(context + total)) { holdsSound = true }
            switch sound.track {
            case .played:
                played.replaceSubrange(range, with: vDSP.add(played[range], samples))
            case .microphone:
                microphone.replaceSubrange(range, with: vDSP.add(microphone[range], samples))
                holdsMicrophone = true
            case .system, .mixed, .application:
                system.replaceSubrange(range, with: vDSP.add(system[range], samples))
            }
        }
        guard holdsSound else { return nil }
        if let canceller, holdsMicrophone {
            do {
                microphone = try await Self.clean(microphone, of: [system, played], start: 0, from: context, with: canceller)
            } catch is CancellationError {
                return nil
            } catch {
                Self.logger.error("Could not take the Mac's sound out of the microphone's: \(error.localizedDescription)")
            }
        }
        guard !Task.isCancelled else { return nil }
        let heard = context..<(context + total)
        var block = vDSP.add(system[heard], microphone[heard])
        vDSP.clip(block, to: -1...1, result: &block)
        return block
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
}
